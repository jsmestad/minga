defmodule MingaAgent.Test.NativeProviderFixture do
  @moduledoc false

  import ExUnit.Assertions
  import ExUnit.Callbacks

  alias Minga.Buffer.FileMutation.Admission
  alias MingaAgent.ArtifactQuota
  alias MingaAgent.ArtifactStore
  alias MingaAgent.Config, as: AgentConfig
  alias MingaAgent.Event
  alias MingaAgent.Providers.Native
  alias MingaAgent.Session.Continuation
  alias MingaAgent.Session.Dispatch
  alias MingaAgent.Session.Request
  alias MingaAgent.Test.ModelSelectionFixture
  alias MingaAgent.Tool.Registry, as: ToolRegistry
  alias ReqLLM.StreamResponse.MetadataHandle

  @spec build_stream_response(list(), map(), map()) :: {:ok, ReqLLM.StreamResponse.t()}
  def build_stream_response(chunks, usage \\ %{total_cost: 0.001}, response_metadata \\ %{}) do
    # MetadataHandle is a GenServer that returns metadata when awaited.
    metadata = Map.merge(%{usage: usage, finish_reason: :stop}, response_metadata)
    {:ok, handle} = MetadataHandle.start_link(fn -> metadata end)

    stream_response = %ReqLLM.StreamResponse{
      stream: chunks,
      metadata_handle: handle,
      cancel: fn -> :ok end,
      model: ModelSelectionFixture.selection().request_model,
      context: ReqLLM.Context.new()
    }

    {:ok, stream_response}
  end

  # Standalone worker tests use the real pure continuation owner. Their subscriber
  # simulates persistence replies, not Session authorization; live policy proofs
  # are in Session.PrefixAuthorizationTest.
  @spec send_prompt(pid(), term()) :: :ok | {:error, term()}
  def send_prompt(pid, content), do: dispatch_request(pid, content, &Native.send_prompt/2)

  @spec continue(pid()) :: :ok | {:error, term()}
  def continue(pid) do
    dispatch_request(
      pid,
      "Your previous response was interrupted mid-stream. Please continue from where you left off. Do not repeat what you already said.",
      &Native.continue/2
    )
  end

  defp dispatch_request(pid, content, dispatch) do
    with {:ok, _prefix} <- admitted_prefix(pid),
         continuation = Process.get({__MODULE__, pid, :continuation}),
         turn_id = System.unique_integer([:positive, :monotonic]),
         request_id = "request-" <> Integer.to_string(turn_id),
         {:ok, request, admitted} <-
           Continuation.begin_request(continuation, request_id, turn_id, content) do
      Process.put({__MODULE__, pid, :active_request}, request)
      Process.put({__MODULE__, :provider_for_request, request_id}, pid)

      case dispatch_registered(pid, request, dispatch) do
        :ok ->
          Process.put({__MODULE__, pid, :continuation}, admitted)
          :ok

        {:error, _reason} = error ->
          error
      end
    end
  end

  @spec dispatch_registered(pid(), Request.t(), (pid(), Request.t() -> term())) :: term()
  def dispatch_registered(pid, request, dispatch) do
    subscriber = Process.get({__MODULE__, pid, :subscriber})
    :ok = GenServer.call(subscriber, {:register_test_request, request})
    dispatch.(pid, request)
  end

  @spec admitted_prefix(pid()) :: {:ok, term()} | {:error, term()}
  def admitted_prefix(pid) do
    subscriber = Process.get({__MODULE__, pid, :subscriber})
    continuation = Process.get({__MODULE__, pid, :continuation}, Continuation.new())

    with {:ok, prefix, token, _result} <-
           GenServer.call(subscriber, {:prefix_preview, pid}) do
      case Continuation.change_prefix(continuation, prefix) do
        {:ok, _status, selected} ->
          :ok = GenServer.call(subscriber, {:commit_prefix_preview, pid, token})
          Process.put({__MODULE__, pid, :continuation}, selected)
          {:ok, prefix}

        {:error, _reason} = error ->
          :ok = GenServer.call(subscriber, {:discard_prefix_preview, pid, token})
          error
      end
    end
  end

  @spec start_provider(keyword()) :: {:ok, pid()} | {:error, term()}
  def start_provider(opts) do
    subscriber =
      Keyword.get_lazy(opts, :subscriber, fn ->
        store =
          if Keyword.get(opts, :tools, []) != [] do
            start_retention_store(opts[:tmp_dir] || System.tmp_dir!())
          end

        start_provider_subscriber(self(), store, Keyword.get(opts, :approval_tools, []))
      end)

    defaults = [
      subscriber: subscriber,
      model: "anthropic:claude-sonnet-4-20250514",
      model_selection:
        ModelSelectionFixture.selection(
          request_provider: :openai_codex,
          model_id: "gpt-6.1-sol"
        ),
      config: %AgentConfig{},
      project_root: opts[:tmp_dir] || System.tmp_dir!(),
      tools: [],
      credential_opts: test_credential_opts(),
      skip_api_key_env: true
    ]

    merged = Keyword.merge(defaults, opts)

    merged =
      case Keyword.pop(merged, :thinking_level) do
        {nil, merged} ->
          merged

        {level, merged} ->
          {:ok, selection} =
            MingaAgent.ModelSelection.with_reasoning(
              Keyword.fetch!(merged, :model_selection),
              level
            )

          Keyword.put(merged, :model_selection, selection)
      end

    case start_supervised({Native, merged}, id: make_ref(), restart: :temporary) do
      {:ok, pid} ->
        Process.put({__MODULE__, pid, :subscriber}, merged[:subscriber])
        {:ok, pid}

      error ->
        error
    end
  end

  defp test_credential_opts do
    [
      env: %{
        "ANTHROPIC_API_KEY" => "fixture-anthropic-key",
        "OPENAI_API_KEY" => "fixture-openai-key",
        "GOOGLE_API_KEY" => "fixture-google-key",
        "OPENROUTER_API_KEY" => "fixture-openrouter-key",
        "GROQ_API_KEY" => "fixture-groq-key",
        "MISTRAL_API_KEY" => "fixture-mistral-key",
        "DEEPSEEK_API_KEY" => "fixture-deepseek-key"
      },
      oauth_resolver: fn :openai_codex, oauth_file: path ->
        {:ok,
         %{
           provider_key: "openai-codex",
           account_id: "fixture-account",
           oauth_file: path,
           token: "fixture-oauth-token"
         }}
      end
    ]
  end

  # `approval_tools` names tools whose live Session policy requires approval, whatever the provider's scheduling hint.
  @spec start_provider_subscriber(pid(), pid() | nil, [String.t()]) :: pid()
  def start_provider_subscriber(owner, store, approval_tools) do
    spawn_link(fn ->
      owner_ref = Process.monitor(owner)
      Process.put(:approval_tools, approval_tools)
      provider_subscriber_loop(owner, owner_ref, store)
    end)
  end

  defp provider_subscriber_loop(owner, owner_ref, store) do
    receive do
      {:agent_provider_event, request_id, %Event.AgentEnd{outcome: outcome} = event} ->
        send(owner, {:native_test_outcome, request_id, outcome})
        send(owner, {:agent_provider_event, event})
        provider_subscriber_loop(owner, owner_ref, store)

      {:agent_provider_event, _request_id, event} ->
        send(owner, {:agent_provider_event, event})
        provider_subscriber_loop(owner, owner_ref, store)

      {:agent_provider_event, event} ->
        send(owner, {:agent_provider_event, event})
        provider_subscriber_loop(owner, owner_ref, store)

      {:"$gen_call", from, {:prefix_preview, provider}} ->
        Process.put(:native_provider, provider)
        GenServer.reply(from, GenServer.call(provider, {:preview_prefix, make_ref(), :current}))
        provider_subscriber_loop(owner, owner_ref, store)

      {:"$gen_call", from, {action, provider, token}}
      when action in [:commit_prefix_preview, :discard_prefix_preview] ->
        result =
          case action do
            :commit_prefix_preview -> GenServer.call(provider, {action, token})
            :discard_prefix_preview -> GenServer.cast(provider, {action, token, self()})
          end

        GenServer.reply(from, result)
        provider_subscriber_loop(owner, owner_ref, store)

      {:"$gen_call", from, {:prepare_tool_invocation, invocation}} ->
        if invocation.name in Process.get(:approval_tools, []),
          do: GenServer.reply(from, {:ok, :approval_required}),
          else: GenServer.reply(from, {:ok, :ready})

        provider_subscriber_loop(owner, owner_ref, store)

      {:"$gen_call", from, {:checkpoint_tool_group, request_id, messages, calls}} ->
        checkpoint_id = "checkpoint-" <> request_id
        remember_checkpoint(request_id, checkpoint_id, messages, calls)
        GenServer.reply(from, {:ok, checkpoint_id})
        provider_subscriber_loop(owner, owner_ref, store)

      {:"$gen_call", from, {:start_tool_invocation, invocation}} ->
        send(owner, {:effect_admitted, invocation.call_id})
        GenServer.reply(from, current_test_tool(invocation.name, store))
        provider_subscriber_loop(owner, owner_ref, store)

      {:"$gen_call", from, {:register_live_effect, invocation, effect_owner, effect}} ->
        admission = Admission.new(self(), invocation.call_id, effect_owner, effect)
        GenServer.reply(from, {:ok, admission})
        provider_subscriber_loop(owner, owner_ref, store)

      {:live_effect_settled, _call_id, _ref, _outcome} ->
        provider_subscriber_loop(owner, owner_ref, store)

      {:"$gen_call", from, {:tool_storage_failed, _invocation, _reason}} ->
        GenServer.reply(from, :ok)
        provider_subscriber_loop(owner, owner_ref, store)

      {:"$gen_call", from,
       {:complete_tool_effect, request_id, checkpoint_id, tool_call_id, result_message, _change}} ->
        remember_completed_result(request_id, checkpoint_id, tool_call_id, result_message)
        GenServer.reply(from, :ok)
        provider_subscriber_loop(owner, owner_ref, store)

      {:"$gen_call", from, :artifact_store} ->
        send(owner, :artifact_store_requested)
        result = if store, do: {:ok, store}, else: {:error, :retention_unavailable}
        GenServer.reply(from, result)
        provider_subscriber_loop(owner, owner_ref, store)

      {:"$gen_call", from, {:register_test_request, request}} ->
        GenServer.reply(from, remember_request(request))
        provider_subscriber_loop(owner, owner_ref, store)

      {:"$gen_call", from, {:assess_native_dispatch, _attempt, _digest, evidence}} ->
        GenServer.reply(from, evidence.decision)
        provider_subscriber_loop(owner, owner_ref, store)

      {:"$gen_call", from, {:begin_native_dispatch, request_id, source}} ->
        GenServer.reply(from, begin_test_dispatch(request_id, source))
        provider_subscriber_loop(owner, owner_ref, store)

      {:DOWN, ^owner_ref, :process, ^owner, _reason} ->
        :ok
    end
  end

  @spec remember_checkpoint(String.t(), String.t(), list(), list()) :: term()
  def remember_checkpoint(request_id, checkpoint_id, messages, calls) do
    Process.put({request_id, checkpoint_id}, {messages, Enum.map(calls, & &1.tool_call_id), %{}})
  end

  @spec remember_completed_result(String.t(), String.t(), String.t(), term()) :: term()
  def remember_completed_result(request_id, checkpoint_id, tool_call_id, result_message) do
    key = {request_id, checkpoint_id}
    {messages, order, results} = Process.get(key)
    Process.put(key, {messages, order, Map.put(results, tool_call_id, result_message)})
  end

  @spec remember_request(Request.t()) :: :ok
  def remember_request(%Request{request_id: id} = request) do
    Process.put({:fixture_request, id}, request)
    :ok
  end

  @spec begin_test_dispatch(String.t(), term()) :: {:ok, Dispatch.t(), list()}
  def begin_test_dispatch(id, source) do
    request = Process.get({:fixture_request, id})

    case source do
      :initial ->
        {:ok, Dispatch.begin(request, source), request.messages}

      {:checkpoint, checkpoint_id} ->
        {:ok, messages} = checkpoint_dispatch_source(id, checkpoint_id)
        {:ok, Dispatch.begin(request, source), messages}
    end
  end

  defp checkpoint_dispatch_source(request_id, checkpoint_id) do
    {messages, order, results} = Process.get({request_id, checkpoint_id})
    {:ok, messages ++ Enum.map(order, &Map.fetch!(results, &1))}
  end

  @spec start_retention_store(Path.t()) :: pid()
  def start_retention_store(root) do
    identity = Base.url_encode64(:crypto.strong_rand_bytes(12), padding: false)
    artifact_root = Path.join(root, "native-test-artifacts-" <> identity)
    on_exit(fn -> File.rm_rf!(artifact_root) end)

    quota =
      start_supervised!(
        Supervisor.child_spec(
          {ArtifactQuota, root: artifact_root},
          id: {:native_test_quota, identity},
          restart: :temporary
        )
      )

    start_supervised!(
      Supervisor.child_spec(
        {ArtifactStore,
         root: artifact_root, quota: quota, session_id: "native-test-session-" <> identity},
        id: {:native_test_store, identity},
        restart: :temporary
      )
    )
  end

  @spec current_test_tool(String.t(), pid() | nil) ::
          {:ok, term(), pid() | nil, String.t()} | {:error, term()}
  def current_test_tool(name, store) do
    case GenServer.call(Process.get(:native_provider), {:resolve_local_tool, name}) do
      {:ok, spec, _registration, _declaration} ->
        {:ok, spec, store, "test-task"}

      {:error, {:tool_not_local, ^name}} ->
        case ToolRegistry.resolve_execution(name) do
          {:ok, spec, _registration} -> {:ok, spec, store, "test-task"}
          error -> error
        end

      error ->
        error
    end
  end

  @spec agent_config(keyword()) :: AgentConfig.t()
  def agent_config(fields) do
    struct!(AgentConfig, fields)
  end

  # Wait for events with a helper that collects all events within a timeout.
  # Waits for a full agent run, collecting every event up to and including the
  # terminal AgentEnd (which the Native provider emits on every path: normal
  # finish, turn/cost limit, stream interruption, LLM error, task crash, abort).
  # Uses an overall deadline rather than an inter-event silence gap, so a
  # slow-but-healthy pause between events (e.g. a real tool execution on a
  # loaded CI runner) can never silently truncate the run mid-collection. If
  # AgentEnd never arrives, this fails loudly with the events collected so far
  # instead of returning a partial list that surfaces as a confusing downstream
  # assertion failure.
  @full_run_deadline_ms 10_000

  @spec collect_run_events(non_neg_integer()) :: list()
  def collect_run_events(deadline_ms \\ @full_run_deadline_ms) do
    deadline = System.monotonic_time(:millisecond) + deadline_ms
    collect_run_events_acc([], deadline, deadline_ms)
  end

  defp collect_run_events_acc(acc, deadline, deadline_ms) do
    timeout = max(deadline - System.monotonic_time(:millisecond), 0)

    receive do
      {:native_test_outcome, request_id, outcome} ->
        Process.put({__MODULE__, request_id, :outcome}, outcome)

        case Process.get({__MODULE__, :provider_for_request, request_id}) do
          nil ->
            :ok

          pid ->
            continuation = Process.get({__MODULE__, pid, :continuation})

            updated =
              case outcome do
                nil ->
                  Continuation.interrupt_request(continuation)

                completed ->
                  {:ok, next} = Continuation.complete(continuation, completed, completed.turn_id)
                  next
              end

            Process.put({__MODULE__, pid, :continuation}, updated)
            Process.put({__MODULE__, pid, :messages}, updated.messages)
            Process.put({__MODULE__, pid, :revision}, updated.revision)
        end

        collect_run_events_acc(acc, deadline, deadline_ms)

      {:agent_provider_event, %Event.AgentEnd{} = event} ->
        Enum.reverse([event | acc])

      {:agent_provider_event, event} ->
        collect_run_events_acc([event | acc], deadline, deadline_ms)
    after
      timeout ->
        flunk("""
        collect_run_events/1 timed out after #{deadline_ms}ms without an AgentEnd.
        Collected #{length(acc)} event(s): #{inspect(Enum.reverse(acc))}
        """)
    end
  end
end
