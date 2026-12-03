defmodule MingaAgent.Test.PrefixSessionCase do
  @moduledoc false
  use ExUnit.CaseTemplate

  alias Minga.Config.Options
  alias MingaAgent.ArtifactSupervisor
  alias MingaAgent.Credentials
  alias MingaAgent.Event
  alias MingaAgent.EventLog
  alias MingaAgent.OAuth
  alias MingaAgent.Providers.Native
  alias MingaAgent.Session
  alias MingaAgent.SessionStore
  alias MingaAgent.Test.ModelSelectionFixture
  alias MingaAgent.Tool.Registry, as: ToolRegistry
  alias MingaAgent.Tool.Spec
  alias ReqLLM.StreamChunk

  @timeout 5_000
  @source {:extension, :prefix_authority_fixture}

  using do
    quote do
      import MingaAgent.Test.PrefixSessionCase
      @moduletag :tmp_dir
    end
  end

  setup_all do
    # Native stream fixtures and cost calculation use the real catalog before tool events arrive.
    # Load it before tests start their event deadlines.
    assert [_ | _] = LLMDB.models()
    :ok
  end

  setup %{tmp_dir: dir} do
    suffix = System.unique_integer([:positive])
    events = unique_name("Events", suffix)
    start_supervised!({Registry, name: events, keys: :duplicate})
    options_name = unique_name("Options", suffix)
    options_opts = [name: options_name, events_registry: events]
    options_child = {:options, suffix}
    options = start_supervised!({Options, options_opts}, id: options_child)
    assert {:ok, :none} = Options.set(options_name, :agent_tool_approval, :none)
    registry = unique_name("Tools", suffix)
    start_supervised!({ToolRegistry, name: registry})
    journal = unique_name("Journal", suffix)

    start_supervised!(
      {EventLog,
       name: journal,
       db_dir: Path.join(dir, "events"),
       retention_sweep?: false,
       health_check: :none},
      id: {:journal, suffix}
    )

    artifact_opts = [
      name: unique_name("Artifacts", suffix),
      root: Path.join(dir, "artifacts"),
      quota: unique_name("Quota", suffix),
      registry: unique_name("ArtifactRegistry", suffix),
      store_supervisor: unique_name("ArtifactStores", suffix)
    ]

    start_supervised!({ArtifactSupervisor, artifact_opts}, id: {:artifacts, suffix})
    {:ok, runtime} = ArtifactSupervisor.runtime(artifact_opts)
    oauth_path = Path.join(dir, "credentials/oauth.json")

    assert :ok =
             OAuth.write_oauth_file(
               %{
                 access: "fixture-access",
                 refresh: "fixture-refresh",
                 expires: System.system_time(:millisecond) + 3_600_000,
                 account_id: "fixture-account"
               },
               oauth_path
             )

    env =
      Map.new(Credentials.known_providers(), fn provider ->
        {Credentials.env_var_for(provider), nil}
      end)

    credential_opts = [
      config_dir: Path.join(dir, "credentials"),
      env: env,
      oauth_path: oauth_path
    ]

    resolver_opts = ModelSelectionFixture.resolver_opts(model_id: "gpt-6.1-sol")
    other = ModelSelectionFixture.resolver_opts(model_id: "other-model")[:models]

    resolver_opts =
      resolver_opts
      |> Keyword.delete(:credential_snapshot)
      |> Keyword.update!(:models, &(&1 ++ other))

    File.mkdir_p!(Path.join(dir, "project"))

    %{
      dir: dir,
      project: Path.join(dir, "project"),
      runtime: runtime,
      registry: registry,
      journal: journal,
      options: options,
      options_name: options_name,
      options_opts: options_opts,
      options_child: options_child,
      resolver_opts: resolver_opts,
      credential_opts: credential_opts,
      store_dir: Path.join(dir, "records"),
      suffix: suffix
    }
  end

  @spec install_write_tool(map(), binary(), (-> term()), String.t()) :: :ok
  def install_write_tool(
        context,
        bytes \\ "written\n",
        before_write \\ fn -> :ok end,
        name \\ "prefix_write"
      ) do
    parent = self()

    spec =
      Spec.new!(
        source: @source,
        name: name,
        description: "Write one fixture file",
        parameter_schema: %{
          "type" => "object",
          "properties" => %{"path" => %{"type" => "string"}},
          "required" => ["path"]
        },
        category: :filesystem,
        capabilities: [:mutate_project],
        context_requirements: [:tool_context],
        build: fn tool_context ->
          send(parent, :callback_built)

          fn args ->
            before_write.()
            path = Path.expand(args["path"], tool_context.project_root)

            case File.write(path, bytes, [:append]) do
              :ok -> {:ok, "written"}
              {:error, reason} -> {:error, reason}
            end
          end
        end
      )

    assert :ok = ToolRegistry.register(context.registry, spec)
  end

  @spec start_session(map(), keyword()) :: pid()
  def start_session(context, opts \\ []) do
    session_opts = native_session_options(context, opts)
    session = start_supervised!({Session, session_opts}, id: {:session, context.suffix})

    assert :ok =
             Session.subscribe(session, self(), questions?: Keyword.get(opts, :questions?, false))

    if Keyword.get(opts, :provider?, true), do: assert(is_pid(Session.get_provider(session)))
    session
  end

  @spec native_session_options(map(), keyword()) :: keyword()
  def native_session_options(context, opts) do
    owner = self()
    calls = :atomics.new(1, [])
    model = Keyword.get(opts, :model, "openai:gpt-6.1-sol")

    client = fn model, messages, options ->
      count = :atomics.add_get(calls, 1, 1)
      send(owner, {:transport_request, count, messages, options})

      if Keyword.get(opts, :hold_transport) == count do
        receive do
          :release_transport -> :ok
        after
          @timeout -> raise "test did not release Native transport"
        end
      end

      if Keyword.get(opts, :wire?, false) do
        {:ok, request} =
          ReqLLM.Providers.OpenAICodex.prepare_request(:chat, model, messages, options)

        wire =
          request
          |> ReqLLM.Providers.OpenAICodex.encode_body()
          |> Req.Steps.encode_body()
          |> Map.fetch!(:body)
          |> IO.iodata_to_binary()
          |> JSON.decode!()

        send(owner, {:wire_request, count, wire})
      end

      call? =
        Keyword.get(opts, :tool_call?, true) and
          (count == 1 or
             (Keyword.get(opts, :each_prompt?, false) and List.last(messages).role == :user))

      chunks = response_chunks(call?, count, opts)

      stream_response(model, chunks)
    end

    session_opts = [
      provider: Native,
      model_name: model,
      persist?: true,
      session_store_dir: context.store_dir,
      artifact_runtime: context.runtime,
      event_log_server: context.journal,
      options_server: context.options_name,
      hooks_enabled?: false,
      credentials_snapshot_fn: fn -> Credentials.snapshot(context.credential_opts) end,
      provider_opts:
        [
          model: model,
          model_resolver_opts: context.resolver_opts,
          config: %MingaAgent.Config{
            compaction_threshold: nil,
            tool_approval: Options.get(context.options_name, :agent_tool_approval),
            tool_permissions: Options.get(context.options_name, :agent_tool_permissions),
            destructive_tools: Options.get(context.options_name, :agent_destructive_tools)
          },
          credential_opts: context.credential_opts,
          tool_registry: context.registry,
          project_root: context.project,
          llm_client: client,
          max_retries: 0
        ]
        |> Keyword.merge(Keyword.get(opts, :provider_opts, []))
    ]

    Keyword.merge(session_opts, Keyword.get(opts, :session_opts, []))
  end

  @spec response_chunks(boolean(), non_neg_integer(), keyword()) :: [ReqLLM.StreamChunk.t()]
  def response_chunks(true, _count, opts) do
    calls =
      Keyword.get(opts, :tool_calls, [
        {"prefix_write", %{"path" => "effect.txt"}, "prefix-call"}
      ])

    Enum.map(calls, fn {name, args, id} -> StreamChunk.tool_call(name, args, %{id: id}) end) ++
      [StreamChunk.meta(%{finish_reason: :tool_use})]
  end

  def response_chunks(false, count, opts) do
    opaque =
      if Keyword.get(opts, :opaque?, false) do
        [
          StreamChunk.thinking("fixture reasoning summary", %{
            signature: "fixture-opaque-#{count}",
            encrypted?: true,
            provider: :openai_codex,
            format: "openai-responses-v1",
            provider_data: %{"type" => "reasoning", "id" => "rs_fixture_#{count}"}
          })
        ]
      else
        []
      end

    opaque ++ [StreamChunk.text("finished"), StreamChunk.meta(%{finish_reason: :stop})]
  end

  @spec stream_response(LLMDB.Model.t(), [ReqLLM.StreamChunk.t()]) ::
          {:ok, ReqLLM.StreamResponse.t()}
  def stream_response(model, chunks) do
    {:ok, handle} =
      ReqLLM.StreamResponse.MetadataHandle.start_link(fn ->
        %{usage: %{total_cost: 0.0}, finish_reason: :stop}
      end)

    {:ok,
     %ReqLLM.StreamResponse{
       stream: chunks,
       metadata_handle: handle,
       cancel: fn -> :ok end,
       model: model,
       context: ReqLLM.Context.new()
     }}
  end

  @spec await_done(pid(), String.t()) :: true
  def await_done(session, name \\ "prefix_write") do
    assert_receive {:agent_event, ^session, {:tool_ended, %Event.ToolEnd{name: ^name}}}, @timeout
    await_idle(session)
  end

  @spec await_idle(pid()) :: true
  def await_idle(session) do
    assert_receive {:agent_event, ^session, {:resumable_boundary, _boundary}}, @timeout
    assert Session.editor_snapshot(session).status == :idle
  end

  @spec saved_tool_result(map(), pid(), String.t()) :: ReqLLM.Message.t() | nil
  def saved_tool_result(context, session, tool_call_id \\ "prefix-call") do
    assert {:ok, saved} =
             SessionStore.load(Session.session_id(session), context.store_dir,
               artifact_runtime: context.runtime
             )

    Enum.find(
      saved.continuation.messages,
      &(&1.role == :tool and &1.tool_call_id == tool_call_id)
    )
  end

  @spec write_skill(map(), String.t()) :: :ok
  def write_skill(context, name) do
    path = Path.join([context.project, ".minga", "skills", name, "SKILL.md"])
    File.mkdir_p!(Path.dirname(path))

    File.write!(
      path,
      "---\nname: #{name}\ndescription: Selected fixture instructions\n---\nApply the #{name} fixture instructions.\n"
    )
  end

  @spec target(map()) :: Path.t()
  def target(context), do: Path.join(context.project, "effect.txt")

  defp unique_name(label, suffix), do: Module.concat(__MODULE__, "#{label}#{suffix}")
end
