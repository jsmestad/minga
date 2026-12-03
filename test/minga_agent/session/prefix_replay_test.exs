defmodule MingaAgent.Session.PrefixReplayTest do
  use MingaAgent.Test.PrefixSessionCase, async: true

  alias Minga.Config.Options
  alias MingaAgent.ArtifactStore
  alias MingaAgent.ArtifactStore.CaptureSpec
  alias MingaAgent.ArtifactStores
  alias MingaAgent.Checklist
  alias MingaAgent.Credentials
  alias MingaAgent.DraftAttachment
  alias MingaAgent.DraftSnapshot
  alias MingaAgent.Session
  alias MingaAgent.Session.Continuation
  alias MingaAgent.Session.Outcome
  alias MingaAgent.Session.PrefixStore
  alias MingaAgent.SessionStore
  alias MingaAgent.Test.ModelSelectionFixture
  alias MingaAgent.Tool.Registry, as: ToolRegistry
  alias MingaAgent.ToolApproval.Public
  alias MingaAgent.ToolApproval.Target
  alias ReqLLM.StreamChunk

  @timeout 5_000

  for model_id <- ["gpt-6.1-sol", "gpt-5.6-luna", "gpt-5.6-terra"] do
    test "#{model_id} preserves its actual wire prefix and opaque reasoning through restart",
         context do
      model_id = unquote(model_id)
      install_write_tool(context)

      resolver_opts =
        ModelSelectionFixture.resolver_opts(model_id: model_id)
        |> Keyword.delete(:credential_snapshot)

      opts = [
        model: "openai:#{model_id}",
        tool_call?: false,
        wire?: true,
        opaque?: true,
        provider_opts: [model_resolver_opts: resolver_opts]
      ]

      session = start_session(context, opts)
      assert :ok = Session.send_prompt(session, "first")
      assert_receive {:transport_request, 1, _messages, _options}, @timeout
      assert_receive {:wire_request, 1, first_wire}, @timeout
      await_idle(session)
      record = Session.session_id(session)

      assert {:ok, saved} =
               SessionStore.load(record, context.store_dir, artifact_runtime: context.runtime)

      captured =
        PrefixStore.resolve(saved.continuation.prefixes, saved.continuation.prefixes.selected)

      {instructions, tools} = wire_prefix(first_wire)
      assert instructions == captured.instructions
      assert Enum.any?(tools, &(&1["name"] == "prefix_write"))

      # Reproduce records written before these routes were qualified without rewriting their evidence.
      restored =
        if model_id == "gpt-6.1-sol" do
          saved
        else
          assert {:ok, historical_prefix} =
                   PrefixStore.candidate(
                     :unknown,
                     captured.instructions,
                     captured.schemas,
                     Map.put(captured.identity, :native_contract, :unknown),
                     captured.skills
                   )

          assert {:ok, :applied, initial} =
                   Continuation.change_prefix(Continuation.new(), historical_prefix)

          user_id =
            Enum.zip(saved.message_ids, saved.messages)
            |> Enum.find_value(fn
              {id, {:user, "first"}} -> id
              _other -> nil
            end)

          assert {:ok, request, active} =
                   Continuation.begin_request(initial, "historical-request", user_id, "first")

          outcome = Outcome.new(request, saved.continuation.messages)
          boundary = List.last(saved.continuation.boundaries)

          assert {:ok, historical} =
                   Continuation.complete(active, outcome, boundary.transcript_id)

          Map.put(saved, :continuation, Continuation.mark_durable(historical))
        end

      restored = Map.put(restored, :model_selection, GenServer.call(session, :model_selection))

      assert :ok =
               SessionStore.save(restored, context.store_dir, artifact_runtime: context.runtime)

      assert :ok = stop_supervised!({:session, context.suffix})
      restarted = start_session(context, opts)
      assert :ok = Session.load_session(restarted, record)
      assert :ok = Session.send_prompt(restarted, "second")
      assert_receive {:transport_request, 1, second_messages, _options}, @timeout
      assert_receive {:wire_request, 1, second_wire}, @timeout
      await_idle(restarted)

      assert Enum.take(second_messages, length(restored.continuation.messages)) ==
               restored.continuation.messages

      assert wire_prefix(second_wire) == {instructions, tools}

      assert Enum.any?(second_wire["input"], fn item ->
               item["type"] == "reasoning" and item["id"] == "rs_fixture_1" and
                 item["encrypted_content"] == "fixture-opaque-1"
             end)

      assert {:ok, final} =
               SessionStore.load(record, context.store_dir, artifact_runtime: context.runtime)

      assert final.continuation.prefixes == restored.continuation.prefixes

      assert Enum.filter(Session.messages(restarted), &match?({:user, _text}, &1)) ==
               [{:user, "first"}, {:user, "second"}]

      refute_received :callback_built
    end
  end

  defp wire_prefix(%{"instructions" => instructions, "tools" => tools}),
    do: {instructions, tools}

  defp wire_prefix(%{"input" => input, "reasoning" => %{"context" => "all_turns"}} = wire) do
    refute Map.has_key?(wire, "instructions")
    refute Map.has_key?(wire, "tools")

    assert [
             %{"type" => "additional_tools", "role" => "developer", "tools" => tools},
             %{
               "type" => "message",
               "role" => "developer",
               "content" => [%{"type" => "input_text", "text" => instructions}]
             }
             | _
           ] = input

    {instructions, tools}
  end

  test "reopening at Native's tool handoff restores steering once and leaves Queue Next pending",
       context do
    install_write_tool(context)

    assert {:ok, _} =
             Options.set(context.options_name, :agent_tool_permissions, %{"prefix_write" => :ask})

    session = start_session(context, hold_transport: 2)
    assert :ok = Session.send_prompt(session, "write once")

    assert_receive {:agent_event, ^session,
                    {:approval_pending, %Public{target: %Target{} = approval_target}}},
                   @timeout

    assert {:queued, :steering} = Session.send_prompt(session, "steer now")
    record = Session.session_id(session)
    opts = [artifact_runtime: context.runtime]

    draft = %DraftSnapshot{
      text: "after this turn",
      cursor: {0, 0},
      paste_blocks: [],
      attachments: []
    }

    assert {:ok, 1, attachment} =
             SessionStore.attach_text(
               record,
               0,
               draft,
               {:selection, "note.ex", "note.ex", "original bytes"},
               context.store_dir,
               opts
             )

    assert {:ok, target} = Session.queue_target(session, record)
    token = "queue-submission-token01"
    shown = [DraftAttachment.identity(attachment)]

    assert {:ok, {2, ^token, :follow_up, 2}} =
             Session.submit_queued_draft(
               session,
               target,
               :follow_up,
               {1, token, shown, draft.text},
               draft.text
             )

    assert {:ok, 2, nil} = SessionStore.read_presentation(record, context.store_dir, opts)
    refute_received {:agent_event, ^session, :queues_recalled}
    assert :ok = Session.respond_to_approval(session, approval_target, :approve)

    assert_receive {:transport_request, 2, messages, _options}, @timeout

    assert %ReqLLM.Message{role: :user, content: [%{text: "steer now"}]} = List.last(messages)

    # The steering message left the queue in the middle of the turn: its viewers are told.
    assert_receive {:agent_event, ^session, :queues_recalled}, @timeout

    refute Enum.any?(messages, fn message ->
             Enum.any?(message.content || [], &match?(%{text: "after this turn"}, &1))
           end)

    assert :ok = stop_supervised!({:session, context.suffix})
    restored = start_session(context, tool_call?: false)
    assert :ok = Session.load_session(restored, record)

    assert {[], [[%{text: "after this turn"}, %{text: retained}]]} =
             Session.get_queued_messages(restored)

    assert retained =~ "original bytes"

    assert {:ok, saved} =
             SessionStore.load(record, context.store_dir, artifact_runtime: context.runtime)

    assert saved.continuation.tool_checkpoint == nil

    assert Enum.count(saved.continuation.messages, fn
             %ReqLLM.Message{role: :user, content: [%{text: "steer now"}]} -> true
             _ -> false
           end) == 1

    refute_receive {:transport_request, 3, _, _}, 0

    newer = %DraftSnapshot{draft | text: "new composer text", cursor: {0, 4}}
    assert {:ok, 3} = SessionStore.save_presentation(record, 2, newer, context.store_dir, opts)
    stale_recall = make_ref()

    assert :ok =
             Session.request_composer_draft(
               restored,
               record,
               stale_recall,
               {:recall, 2, newer, :keep_running}
             )

    assert_receive {:composer_draft_result, ^restored, ^record, ^stale_recall,
                    {:error, {:stale_draft_revision, 3}}},
                   @timeout

    current = %DraftSnapshot{newer | text: "not yet autosaved"}
    recall = make_ref()

    assert :ok =
             Session.request_composer_draft(
               restored,
               record,
               recall,
               {:recall, 3, current, :keep_running}
             )

    assert_receive {:composer_draft_result, ^restored, ^record, ^recall, {:ok, 4, recalled}},
                   @timeout

    assert recalled.text == "after this turn\n\nnot yet autosaved"
    assert recalled.cursor == {2, 4}
    assert recalled.attachments == [attachment]
    assert Session.get_queued_messages(restored) == {[], []}
    assert {:ok, 4, ^recalled} = SessionStore.read_presentation(record, context.store_dir, opts)

    assert {:ok, ^attachment, "original bytes"} =
             SessionStore.read_draft_attachment(record, hd(shown), context.store_dir, opts)
  end

  test "failed prefix persistence retains the previous record and effective skills", context do
    write_skill(context, "first")
    write_skill(context, "second")
    session = start_session(context)
    assert {:ok, _skill} = Session.activate_skill(session, "first")
    record = Session.session_id(session)

    assert {:ok, original} =
             SessionStore.load(record, context.store_dir, artifact_runtime: context.runtime)

    directory = SessionStore.sessions_dir(context.store_dir)
    backup = directory <> ".saved"
    assert :ok = File.rename(directory, backup)
    File.write!(directory, "blocked fixture directory")
    assert {:error, {:prefix_persistence_failed, _}} = Session.activate_skill(session, "second")
    assert {:ok, _skills, ["first"]} = Session.list_skills(session)
    assert :ok = File.rm(directory)
    assert :ok = File.rename(backup, directory)

    assert {:ok, saved} =
             SessionStore.load(record, context.store_dir, artifact_runtime: context.runtime)

    assert saved.continuation == original.continuation
    assert {:ok, _skill} = Session.activate_skill(session, "second")
    assert {:ok, _skills, ["first", "second"]} = Session.list_skills(session)
    refute_receive {:transport_request, _count, _messages, _options}, 0
  end

  test "an unqualified route keeps active tool signatures but projects retained history on the next turn",
       context do
    install_write_tool(context)

    resolver_opts =
      ModelSelectionFixture.resolver_opts(
        model_id: "gpt-6.1-sol",
        provider_model_id: "unqualified-native-route"
      )
      |> Keyword.delete(:credential_snapshot)

    session =
      start_session(context, opaque?: true, provider_opts: [model_resolver_opts: resolver_opts])

    assert :ok = Session.send_prompt(session, "first")
    await_done(session)
    assert_receive {:transport_request, 1, _messages, _options}, @timeout
    assert_receive {:transport_request, 2, _messages, _options}, @timeout
    assert :ok = Session.send_prompt(session, "second")
    await_idle(session)
    assert_receive {:transport_request, 3, messages, _options}, @timeout
    assert Enum.any?(messages, &(&1.role == :tool and &1.tool_call_id == "prefix-call"))
    assert Enum.all?(messages, &(&1.reasoning_details == nil))

    assert Enum.filter(Session.messages(session), &match?({:user, _}, &1)) == [
             {:user, "first"},
             {:user, "second"}
           ]

    assert File.read!(target(context)) == "written\n"
  end

  test "a rejected first request can recover by selecting another model without clearing its prompt",
       context do
    attempts = :atomics.new(1, [])
    owner = self()

    client = fn model, messages, _options ->
      case :atomics.add_get(attempts, 1, 1) do
        1 ->
          {:error, :model_not_found}

        _ ->
          send(owner, {:recovered_request, model, messages})

          stream_response(model, [
            StreamChunk.text("recovered"),
            StreamChunk.meta(%{finish_reason: :stop})
          ])
      end
    end

    session = start_session(context, provider_opts: [llm_client: client])
    assert :ok = Session.send_prompt(session, "first rejected prompt")
    assert_receive {:agent_event, ^session, {:error, _message}}, @timeout
    assert_receive {:agent_event, ^session, {:resumable_boundary, _boundary}}, @timeout
    record = Session.session_id(session)
    assert :ok = Session.set_model(session, "openai:other-model")
    assert Session.editor_snapshot(session).model_selection.route.model_id == "other-model"
    assert :ok = Session.send_prompt(session, "try again")
    await_idle(session)
    assert_receive {:recovered_request, model, messages}, @timeout
    assert model.id == "other-model"

    assert Enum.filter(messages, &(&1.role == :user)) == [
             ReqLLM.Context.user("first rejected prompt"),
             ReqLLM.Context.user("try again")
           ]

    assert Session.session_id(session) == record
  end

  test "a PDF handoff rejects an image-only transport without saving and preserves bytes on a compatible route",
       context do
    credential_opts =
      Keyword.update!(
        context.credential_opts,
        :env,
        &Map.merge(&1, %{
          "OPENAI_API_KEY" => "fixture-openai-key",
          "OPENROUTER_API_KEY" => "fixture-openrouter-key"
        })
      )

    template = hd(context.resolver_opts[:models])

    router_model = %{
      template
      | id: "openrouter/router-document",
        provider: :openrouter,
        provider_model_id: "router-document",
        execution: %{
          text: %{
            supported: true,
            family: "openai_chat_compatible",
            wire_protocol: "openai_chat",
            transport: "http",
            provider_model_id: "router-document",
            base_url: "https://openrouter.ai/api/v1",
            path: "/chat/completions"
          }
        }
    }

    resolver_opts =
      context.resolver_opts
      |> Keyword.update!(:models, &(&1 ++ [router_model]))
      |> Keyword.update!(
        :providers,
        &(&1 ++ [%{id: :openrouter, runtime: %{"base_url" => "https://openrouter.ai/api/v1"}}])
      )

    context = %{context | credential_opts: credential_opts, resolver_opts: resolver_opts}

    candidates =
      MingaAgent.ModelResolver.candidates(
        Keyword.put(
          context.resolver_opts,
          :credential_snapshot,
          Credentials.snapshot(credential_opts)
        )
      )

    source =
      Enum.find(
        candidates,
        &(&1.selection.route.request_provider == :openai_codex and
            &1.selection.route.model_id == "gpt-6.1-sol")
      )

    incompatible = Enum.find(candidates, &(&1.selection.route.request_provider == :openai))

    compatible =
      Enum.find(
        candidates,
        &(&1.selection.route.request_provider == :openai_codex and
            &1.selection.route.model_id == "other-model")
      )

    router = Enum.find(candidates, &(&1.selection.route.request_provider == :openrouter))
    owner = self()
    attempts = :atomics.new(1, [])

    client = fn model, messages, options ->
      count = :atomics.add_get(attempts, 1, 1)
      send(owner, {:transport_request, count, messages, options})

      if model.provider == :openrouter do
        {:ok, request} =
          ReqLLM.Providers.OpenRouter.prepare_request(:chat, model, messages, options)

        wire =
          request
          |> ReqLLM.Providers.OpenRouter.encode_body()
          |> Req.Steps.encode_body()
          |> Map.fetch!(:body)
          |> IO.iodata_to_binary()
          |> JSON.decode!()

        send(owner, {:openrouter_request, wire})
      end

      stream_response(model, response_chunks(false, count, []))
    end

    session =
      start_session(context,
        model: MingaAgent.ModelSelection.id(source.selection),
        tool_call?: false,
        provider_opts: [llm_client: client]
      )

    assert :ok = Session.set_model(session, source.selection)
    file = ReqLLM.Message.ContentPart.file("%PDF-1.7\nfixture", "notes.pdf", "application/pdf")

    assert :ok =
             Session.send_prompt(session, [
               ReqLLM.Message.ContentPart.text("read this document"),
               file
             ])

    await_idle(session)
    assert_receive {:transport_request, 1, _messages, _options}, @timeout
    record = Session.session_id(session)
    before_selection = Session.editor_snapshot(session).model_selection
    before_messages = Session.messages(session)

    assert {:ok, before_record} =
             SessionStore.load(record, context.store_dir, artifact_runtime: context.runtime)

    assert {:error, reason} = Session.set_model(session, incompatible.selection)
    assert reason =~ "application/pdf"
    assert Session.editor_snapshot(session).model_selection == before_selection
    assert Session.messages(session) == before_messages

    assert {:ok, rejected_record} =
             SessionStore.load(record, context.store_dir, artifact_runtime: context.runtime)

    assert rejected_record.model_selection == before_record.model_selection
    assert rejected_record.continuation == before_record.continuation

    assert :ok = Session.set_model(session, compatible.selection)
    assert :ok = Session.send_prompt(session, "continue on the compatible model")
    await_idle(session)
    assert_receive {:transport_request, 2, messages, _options}, @timeout
    assert Enum.any?(messages, &(file in &1.content))

    assert {:ok, saved} =
             SessionStore.load(record, context.store_dir, artifact_runtime: context.runtime)

    assert Enum.any?(saved.continuation.messages, &(file in &1.content))

    assert :ok = Session.set_model(session, router.selection)

    for prompt <- ["continue with OpenRouter", "keep the document on the next turn"] do
      assert :ok = Session.send_prompt(session, prompt)
      await_idle(session)
      assert_receive {:openrouter_request, wire}, @timeout

      content =
        Enum.flat_map(wire["messages"], fn message ->
          Enum.filter(List.wrap(message["content"]), &is_map/1)
        end)

      expected_data = "data:application/pdf;base64," <> Base.encode64(file.data)

      assert Enum.any?(
               content,
               &match?(
                 %{
                   "type" => "file",
                   "file" => %{"filename" => "notes.pdf", "file_data" => ^expected_data}
                 },
                 &1
               )
             )
    end
  end

  test "a timed-out model preview cannot leave a late reservation blocking future selections",
       context do
    session = start_session(context, tool_call?: false)
    provider = Session.get_provider(session)
    %{prefix_preview_timeout: timeout} = :sys.get_state(session)
    :sys.replace_state(session, &%{&1 | prefix_preview_timeout: 0})
    :ok = :sys.suspend(provider)

    try do
      assert {:error, {:provider_unavailable, {:timeout, _call}}} =
               Session.set_model(session, "openai:other-model", 10_000)
    after
      :sys.resume(provider)
    end

    :sys.replace_state(session, &%{&1 | prefix_preview_timeout: timeout})
    assert :ok = Session.set_model(session, "openai:other-model")
    assert Session.editor_snapshot(session).model_selection.route.model_id == "other-model"
    assert Session.get_provider(session) == provider
  end

  test "a historical branch rejects a mismatched model without changing history, then resumes exactly",
       context do
    session = start_session(context, tool_call?: false, opaque?: true)
    assert :ok = Session.send_prompt(session, "first")
    await_idle(session)
    assert :ok = Session.send_prompt(session, "second")
    await_idle(session)
    assert_receive {:transport_request, 1, _messages, _options}, @timeout
    assert_receive {:transport_request, 2, _messages, _options}, @timeout

    first_answer =
      Enum.find_index(Session.messages(session), &match?({:assistant, "finished"}, &1))

    assert {:ok, _message} = Session.branch_at(session, first_answer)
    assert :ok = Session.set_model(session, "openai:other-model")
    current = Session.messages(session)
    assert {:error, message} = Session.switch_branch(session, 0)
    assert message =~ "another model"
    assert Session.messages(session) == current
    assert Session.editor_snapshot(session).model_selection.route.model_id == "other-model"
    assert :ok = Session.set_model(session, "openai:gpt-6.1-sol")
    assert :ok = Session.switch_branch(session, 0)
    assert :ok = Session.send_prompt(session, "third")
    await_idle(session)
    assert_receive {:transport_request, 3, messages, _options}, @timeout

    assert Enum.any?(messages, fn message ->
             Enum.any?(message.reasoning_details || [], &(&1.signature == "fixture-opaque-2"))
           end)
  end

  test "a fork before a same-user continuation restores its own checklist through restart",
       context do
    requests = :atomics.new(1, [])
    task = %{"id" => "verify", "description" => "Verify the build"}

    client = fn model, _messages, _options ->
      chunks =
        case :atomics.add_get(requests, 1, 1) do
          1 ->
            args = %{"expected_revision" => 0, "tasks" => [Map.put(task, "status", "done")]}
            response_chunks(true, 1, tool_calls: [{"todo_write", args, "branch-initial"}])

          3 ->
            args = %{"expected_revision" => 1, "tasks" => [Map.put(task, "status", "blocked")]}
            response_chunks(true, 3, tool_calls: [{"todo_write", args, "branch-later"}])

          count ->
            response_chunks(false, count, [])
        end

      stream_response(model, chunks)
    end

    session = start_session(context, provider_opts: [llm_client: client])
    assert :ok = Session.send_prompt(session, "Finish the task")
    await_done(session, "todo_write")

    first_answer =
      Enum.find_index(Session.messages(session), &match?({:assistant, "finished"}, &1))

    assert :ok = Session.continue(session)
    await_done(session, "todo_write")

    assert [{:user, "Finish the task"}] =
             Enum.filter(Session.messages(session), &match?({:user, _}, &1))

    assert {2, [%{id: "verify", status: :blocked}]} =
             Checklist.snapshot(Session.editor_snapshot(session).checklist)

    assert {:ok, _message} = Session.branch_at(session, first_answer)

    assert {1, [%{id: "verify", status: :done}]} =
             Checklist.snapshot(Session.editor_snapshot(session).checklist)

    record = Session.session_id(session)
    assert :ok = stop_supervised!({:session, context.suffix})

    session = start_session(context, tool_call?: false)
    assert :ok = Session.load_session(session, record)

    assert {1, [%{id: "verify", status: :done}]} =
             Checklist.snapshot(Session.editor_snapshot(session).checklist)

    assert :ok = Session.switch_branch(session, 0)

    assert {2, [%{id: "verify", status: :blocked}]} =
             Checklist.snapshot(Session.editor_snapshot(session).checklist)
  end

  test "a rejected model change during provider backoff preserves the scheduled restart",
       context do
    session =
      start_session(context,
        tool_call?: false,
        session_opts: [
          provider_restart_backoff_base_ms: 30_000,
          provider_restart_backoff_max_ms: 30_000
        ]
      )

    provider = Session.get_provider(session)
    monitor = Process.monitor(provider)
    Process.exit(provider, :kill)
    assert_receive {:DOWN, ^monitor, :process, ^provider, :killed}, @timeout
    assert_receive {:agent_event, ^session, {:error, _message}}, @timeout
    # This assertion checks the provider lifecycle's owned timer, not editor presentation state.
    {timer, token} =
      :sys.get_state(session).provider |> MingaAgent.Session.ProviderLifecycle.retry_timer()

    directory = SessionStore.sessions_dir(context.store_dir)
    File.mkdir_p!(Path.dirname(directory))
    File.write!(directory, "blocked fixture directory")
    assert {:error, _reason} = Session.set_model(session, "openai:other-model")
    assert is_integer(Process.read_timer(timer))
    assert Session.editor_snapshot(session).model_selection.route.model_id == "gpt-6.1-sol"
    assert :ok = File.rm(directory)
    send(session, {:start_provider, token})
    assert is_pid(Session.get_provider(session))
    assert :ok = Session.set_model(session, "openai:other-model")
    assert Session.editor_snapshot(session).model_selection.route.model_id == "other-model"
  end

  test "switching from Codex to Anthropic sends completed tools but no foreign replay state",
       context do
    install_write_tool(context)
    template = hd(context.resolver_opts[:models])

    anthropic = %{
      template
      | id: "anthropic/target-model",
        provider: :anthropic,
        provider_model_id: "target-model",
        execution: %{
          text: %{
            supported: true,
            family: "anthropic_messages",
            wire_protocol: "anthropic_messages",
            transport: "http",
            provider_model_id: "target-model",
            base_url: "https://api.anthropic.com",
            path: "/v1/messages"
          }
        }
    }

    resolver_opts =
      context.resolver_opts
      |> Keyword.update!(:models, &(&1 ++ [anthropic]))
      |> Keyword.update!(
        :providers,
        &(&1 ++ [%{id: :anthropic, runtime: %{"base_url" => "https://api.anthropic.com"}}])
      )

    credential_opts =
      Keyword.update!(
        context.credential_opts,
        :env,
        &Map.put(&1, "ANTHROPIC_API_KEY", "fixture-key")
      )

    context = %{context | resolver_opts: resolver_opts, credential_opts: credential_opts}
    owner = self()
    attempts = :atomics.new(1, [])

    client = fn model, messages, options ->
      count = :atomics.add_get(attempts, 1, 1)

      if model.provider == :anthropic do
        {:ok, request} =
          ReqLLM.Providers.Anthropic.prepare_request(:chat, model, messages, options)

        wire =
          request
          |> ReqLLM.Providers.Anthropic.encode_body()
          |> Req.Steps.encode_body()
          |> Map.fetch!(:body)
          |> IO.iodata_to_binary()
          |> JSON.decode!()

        send(owner, {:anthropic_request, wire})
      end

      stream_response(model, response_chunks(count == 1, count, opaque?: true))
    end

    session = start_session(context, provider_opts: [llm_client: client])
    assert :ok = Session.send_prompt(session, "inspect the project")
    await_done(session)
    assert :ok = Session.set_model(session, "anthropic:target-model")
    assert Session.editor_snapshot(session).model_selection.route.request_provider == :anthropic
    assert :ok = Session.send_prompt(session, "continue with Anthropic")
    await_idle(session)
    assert_receive {:anthropic_request, wire}, @timeout
    assert wire["model"] == "target-model"

    content =
      Enum.flat_map(wire["messages"], fn message ->
        Enum.filter(List.wrap(message["content"]), &is_map/1)
      end)

    assert Enum.any?(content, &(&1["type"] == "tool_use" and &1["name"] == "prefix_write"))

    assert Enum.any?(
             content,
             &(&1["type"] == "tool_result" and &1["tool_use_id"] == "prefix-call")
           )

    refute JSON.encode!(wire) =~ "fixture-opaque"
    refute Enum.any?(content, &(&1["type"] == "thinking"))
    assert File.read!(target(context)) == "written\n"
  end

  test "model switching preserves completed tools and resumes the same conversation after restart",
       context do
    write_skill(context, "selected")
    install_write_tool(context)
    session = start_session(context, opaque?: true)
    assert :ok = Session.send_prompt(session, "first turn")
    await_done(session)
    assert_receive {:transport_request, 1, _messages, _options}, @timeout
    assert_receive {:transport_request, 2, _messages, _options}, @timeout
    record = Session.session_id(session)

    assert {:ok, saved} =
             SessionStore.load(record, context.store_dir, artifact_runtime: context.runtime)

    assert :ok = Session.set_model(session, "openai:other-model")
    assert Session.editor_snapshot(session).model_selection.route.model_id == "other-model"
    assert Session.session_id(session) == record

    assert {:ok, switched} =
             SessionStore.load(record, context.store_dir, artifact_runtime: context.runtime)

    assert Enum.any?(
             switched.continuation.messages,
             &(&1.role == :tool and &1.tool_call_id == "prefix-call")
           )

    assert Enum.all?(switched.continuation.messages, &(&1.reasoning_details == nil))
    assert Enum.any?(saved.continuation.messages, &(&1.reasoning_details not in [nil, []]))

    assert :ok = stop_supervised!({:session, context.suffix})
    session = start_session(context, model: "openai:other-model", tool_call?: false)
    assert :ok = Session.load_session(session, record)
    assert :ok = Session.send_prompt(session, "continue on the selected model")
    await_idle(session)
    assert_receive {:transport_request, 1, messages, _options}, @timeout

    assert Enum.take(messages, length(switched.continuation.messages)) ==
             Enum.map(
               switched.continuation.messages,
               &MingaAgent.Providers.Native.ReqLLMAdapter.request_message/1
             )

    assert List.last(messages) == ReqLLM.Context.user("continue on the selected model")
    assert File.read!(target(context)) == "written\n"

    assert {:error, {:portable_context_transition_required, _}} =
             Session.activate_skill(session, "selected")

    assert {:ok, before_new} =
             SessionStore.load(record, context.store_dir, artifact_runtime: context.runtime)

    assert :ok = Session.new_session(session)
    refute Session.session_id(session) == record

    assert {:ok, preserved} =
             SessionStore.load(record, context.store_dir, artifact_runtime: context.runtime)

    assert preserved.continuation == before_new.continuation
    assert {:ok, _skill} = Session.activate_skill(session, "selected")
  end

  test "outgoing requests freeze schema order and selected instructions without optional default tools",
       context do
    File.write!(
      Path.join(context.project, "AGENTS.md"),
      "Selected project instructions for this fixture."
    )

    install_write_tool(context)
    session = start_session(context, wire?: true)
    assert :ok = Session.send_prompt(session, "write once")
    assert_receive {:transport_request, 1, messages, options}, @timeout
    names = Enum.map(options[:tools], & &1.name)
    assert names == Enum.sort(names)
    assert "todo_read" in names
    assert "todo_write" in names

    refute Enum.any?(
             names,
             &(&1 in [
                 "memory_write",
                 "memory_read",
                 "describe_runtime",
                 "describe_tools",
                 "cycle_model",
                 "notebook_read",
                 "notebook_write"
               ])
           )

    assert Enum.map_join(hd(messages).content, "", &(&1.text || "")) =~
             "Selected project instructions for this fixture."

    assert_receive {:transport_request, 2, next_messages, next_options}, @timeout
    assert next_options[:tools] == options[:tools]
    assert Enum.take(next_messages, length(messages)) == messages
    await_done(session)
    assert_receive {:wire_request, 1, first_wire}, @timeout
    assert_receive {:wire_request, 2, next_wire}, @timeout
    assert Enum.map(first_wire["tools"], & &1["name"]) == names
    assert next_wire["tools"] == first_wire["tools"]
    assert next_wire["instructions"] == first_wire["instructions"]
    assert first_wire["instructions"] =~ "Selected project instructions for this fixture."
    refute first_wire["instructions"] =~ "notebook_write"
    assert Enum.take(next_wire["input"], length(first_wire["input"])) == first_wire["input"]
  end

  test "the model reads the checklist after compaction and restart and rejects a stale write",
       context do
    items = [
      %{
        "id" => "build",
        "description" => "Build the editor",
        "status" => "done",
        "note" => "Build passed"
      },
      %{
        "id" => "verify",
        "description" => "Verify on hardware",
        "status" => "blocked",
        "note" => "Hardware unavailable"
      }
    ]

    session =
      start_session(context,
        tool_calls: [
          {"todo_write", %{"expected_revision" => 0, "tasks" => items}, "checklist-first"}
        ]
      )

    assert :ok = Session.send_prompt(session, "Save the task state")
    await_done(session, "todo_write")
    assert_receive {:transport_request, 2, written, _options}, @timeout

    assert %{"revision" => 1, "durable" => true, "task_count" => 2} =
             tool_json(written, "checklist-first")

    # Six recent groups keep these ordinary turns, not the checklist tool exchange.
    Enum.each(1..3, fn turn ->
      assert :ok = Session.send_prompt(session, "Ordinary turn #{turn}")
      await_idle(session)
    end)

    assert {:ok, "Context compacted" <> _details} = Session.compact(session)

    record = Session.session_id(session)

    assert :ok = stop_supervised!({:session, context.suffix})

    session =
      start_session(context,
        tool_calls: [
          {"todo_write", %{"expected_revision" => 0, "tasks" => []}, "checklist-stale"},
          {"todo_read", %{}, "checklist-read"}
        ]
      )

    assert :ok = Session.load_session(session, record)
    assert :ok = Session.send_prompt(session, "Continue the restored task list")
    await_done(session, "todo_read")
    assert_receive {:transport_request, 2, restored, _options}, @timeout
    refute Enum.any?(restored, &(&1.role == :tool and &1.tool_call_id == "checklist-first"))

    assert %{"revision" => 1, "durable" => true, "tasks" => restored_tasks, "next_offset" => nil} =
             tool_json(restored, "checklist-read")

    assert Enum.map(restored_tasks, &Map.drop(&1, ["result_ref"])) == items

    assert tool_text(restored, "checklist-stale") =~ "stale_revision"

    assert {:ok, saved} =
             SessionStore.load(record, context.store_dir, artifact_runtime: context.runtime)

    assert {1, [%{id: "build", status: :done}, %{id: "verify", status: :blocked}]} =
             Checklist.snapshot(saved.checklist)
  end

  test "Native follows a checklist page cursor and carries the retained token on the final page",
       context do
    id = "checklist-max-#{context.suffix}"
    {:ok, store} = ArtifactStores.ensure_record(id, context.runtime)

    {:ok, spec} =
      CaptureSpec.new(
        media_type: "text/plain",
        mode: :bytes,
        owner_pid: self(),
        delivery_key: {:delivery, "checklist-fixture", "retained-result"}
      )

    assert {:ok, capture} = ArtifactStore.begin(store, spec)
    assert {:ok, _progress} = ArtifactStore.append(store, capture, "build receipt")
    assert {:ok, %{reference: %{token: token}}} = ArtifactStore.finish(store, capture, :complete)

    description = String.duplicate("d", 512)
    note = String.duplicate("n", 2048)

    tasks =
      for i <- 1..100 do
        %{
          "id" => "task-#{i}",
          "description" => description,
          "status" => "blocked",
          "note" => note,
          "result_ref" => if(i == 100, do: token)
        }
      end

    owner = self()
    requests = :atomics.new(1, [])
    write = {"todo_write", %{"expected_revision" => 0, "tasks" => tasks}, "write-max"}

    client = fn model, messages, _options ->
      count = :atomics.add_get(requests, 1, 1)

      chunks =
        case count do
          1 ->
            response_chunks(true, 1, tool_calls: [write])

          2 ->
            send(owner, {:checklist_write, tool_json(messages, "write-max")})
            response_chunks(true, 2, tool_calls: [{"todo_read", %{}, "first-page"}])

          3 ->
            %{"revision" => revision, "next_offset" => next} = tool_json(messages, "first-page")

            response_chunks(true, 3,
              tool_calls: [
                {"todo_read", %{"offset" => next, "expected_revision" => revision}, "next-page"},
                {"todo_read", %{"offset" => 99, "expected_revision" => revision}, "last-page"},
                {"todo_read", %{"offset" => next, "expected_revision" => 0}, "stale-page"}
              ]
            )

          4 ->
            send(owner, {
              :checklist_reads,
              tool_json(messages, "first-page"),
              tool_json(messages, "next-page"),
              tool_json(messages, "last-page"),
              tool_text(messages, "stale-page")
            })

            response_chunks(false, 4, [])
        end

      stream_response(model, chunks)
    end

    # The maximal checklist payload is ~300KB of JSON. Raise the fixture model's
    # context ceiling so the hosted admission gate does not refuse it.
    resolver_opts =
      Keyword.update!(context.resolver_opts, :models, fn [model | rest] ->
        [%{model | limits: Map.put(model.limits, "context", 1_000_000)} | rest]
      end)

    session =
      start_session(context,
        provider_opts: [llm_client: client, model_resolver_opts: resolver_opts],
        session_opts: [session_id: id]
      )

    assert :ok =
             Session.send_prompt(session, "Follow the checklist cursor and read the last page")

    assert_receive {:checklist_write, %{"revision" => 1, "task_count" => 100}}, @timeout
    assert_receive {:checklist_reads, first, second, last, error}, @timeout
    assert %{"revision" => 1, "tasks" => rows, "next_offset" => next} = first
    assert is_integer(next) and next in 1..99
    assert rows == Enum.take(tasks, next)
    assert %{"revision" => 1, "tasks" => continued, "next_offset" => following} = second
    assert is_integer(following) and following > next
    assert continued == Enum.slice(tasks, next, following - next)
    assert %{"revision" => 1, "tasks" => [final], "next_offset" => nil} = last
    assert [^final] = Enum.drop(tasks, 99)
    assert error =~ "stale_revision"
    await_idle(session)

    assert {:ok, saved} =
             SessionStore.load(id, context.store_dir, artifact_runtime: context.runtime)

    assert {1, saved_items} = Checklist.snapshot(saved.checklist)

    assert Enum.map(saved_items, fn item ->
             %{
               "id" => item.id,
               "description" => item.description,
               "status" => Atom.to_string(item.status),
               "note" => item.note,
               "result_ref" => if(item.result_ref, do: item.result_ref.token)
             }
           end) == tasks
  end

  test "failed checklist publication never replaces in-memory or durable state", context do
    args = %{
      "expected_revision" => 0,
      "tasks" => [%{"id" => "verify", "description" => "Run checks", "status" => "in_progress"}]
    }

    session =
      start_session(context,
        tool_calls: [{"todo_write", args, "checklist-denied-write"}]
      )

    backup = Path.join(context.dir, "records-before-checklist-write")

    restore_store = fn ->
      if File.dir?(backup) do
        File.rm!(context.store_dir)
        File.rename!(backup, context.store_dir)
      end
    end

    on_exit(restore_store)

    debug = fn
      :ready,
      {:in, {:"$gen_call", _worker, {:checklist_invocation, %{name: "todo_write"}}}},
      _metadata ->
        File.rename!(context.store_dir, backup)
        File.write!(context.store_dir, "snapshot storage unavailable")
        :denied

      phase, _event, _metadata ->
        phase
    end

    assert :ok = :sys.install(session, {debug, :ready})
    assert :ok = Session.send_prompt(session, "Save a task while storage is unavailable")

    assert_receive {:agent_event, ^session,
                    {:error, "Tool state could not be saved." <> _recovery}},
                   @timeout

    restore_store.()

    assert Checklist.snapshot(Session.editor_snapshot(session).checklist) == {0, []}
    refute_received {:agent_event, ^session, {:todo_plan_updated, [_ | _]}}
    refute_received {:transport_request, 2, _messages, _options}

    record = Session.session_id(session)

    assert {:ok, saved} =
             SessionStore.load(record, context.store_dir, artifact_runtime: context.runtime)

    assert Checklist.snapshot(saved.checklist) == {0, []}
  end

  defp tool_json(messages, id), do: messages |> tool_text(id) |> JSON.decode!()

  defp tool_text(messages, id) do
    message = Enum.find(messages, &(&1.role == :tool and &1.tool_call_id == id))
    Enum.map_join(message.content, "", & &1.text)
  end

  test "attached send rejects stale revisions and preserves each distinct snapshot kind",
       context do
    session = start_session(context, tool_call?: false)
    id = Session.session_id(session)
    opts = [artifact_runtime: context.runtime]

    draft = %DraftSnapshot{
      text: "Explain this",
      cursor: {0, 12},
      paste_blocks: [],
      attachments: []
    }

    text = "αβ\ntrailing spaces  \n"
    selection = {:selection, "example.ex", "example.ex", text}

    assert {:ok, 1, attachment} =
             SessionStore.attach_text(id, 0, draft, selection, context.store_dir, opts)

    {token, _digest} = identity = DraftAttachment.identity(attachment)
    unsaved_text = "Unsaved edit\n" <> text
    buffer = {:buffer, "example.ex", "example.ex", unsaved_text}

    assert {:ok, 2, whole_buffer} =
             SessionStore.attach_text(
               id,
               1,
               %{draft | attachments: [attachment]},
               buffer,
               context.store_dir,
               opts
             )

    buffer_identity = DraftAttachment.identity(whole_buffer)
    saved_text = "Saved on disk\n" <> text
    file = {:file, "/project/example.ex", "example.ex", saved_text}

    assert {:ok, 3, saved_file} =
             SessionStore.attach_text(
               id,
               2,
               %{draft | attachments: [whole_buffer, attachment]},
               file,
               context.store_dir,
               opts
             )

    file_identity = DraftAttachment.identity(saved_file)
    diagnostic_text = "warning line 2, column 1 (utf8) [fixture linter]: Check this expression\n"
    diagnostics = {:diagnostics, "/project/example.ex", "example.ex", diagnostic_text}

    assert {:ok, 4, retained_diagnostics} =
             SessionStore.attach_text(
               id,
               3,
               %{draft | attachments: [saved_file, whole_buffer, attachment]},
               diagnostics,
               context.store_dir,
               opts
             )

    diagnostic_identity = DraftAttachment.identity(retained_diagnostics)
    messages_before = Session.messages(session)

    assert {:error, :draft_attachments_changed} =
             Session.send_attached_prompt(
               session,
               id,
               [diagnostic_identity, file_identity, buffer_identity, {token, "wrong revision"}],
               draft.text
             )

    refute_received {:transport_request, _, _, _}
    assert Session.messages(session) == messages_before

    assert {:ok, 5} =
             Session.send_attached_prompt(
               session,
               id,
               [diagnostic_identity, file_identity, buffer_identity, identity],
               draft.text
             )

    assert_receive {:transport_request, 1, messages, _options}, @timeout

    assert [
             %{type: :text, text: "Explain this"},
             %{type: :text, text: diagnostic_snapshot},
             %{type: :text, text: file_snapshot},
             %{type: :text, text: buffer_snapshot},
             %{type: :text, text: selection_snapshot}
           ] =
             List.last(messages).content

    assert diagnostic_snapshot == "\n\nDiagnostics snapshot: example.ex\n" <> diagnostic_text
    assert file_snapshot == "\n\nFile snapshot: example.ex\n" <> saved_text
    assert buffer_snapshot == "\n\nBuffer snapshot: example.ex\n" <> unsaved_text
    assert selection_snapshot == "\n\nSelection snapshot: example.ex\n" <> text
    await_idle(session)
    assert {:ok, _conversation} = SessionStore.load(id, context.store_dir, opts)
    assert {:ok, 5, nil} = SessionStore.read_presentation(id, context.store_dir, opts)
  end

  test "equal source reloads and OAuth provider restart preserve opaque history and selected skills",
       context do
    write_skill(context, "selected")
    session = start_session(context, tool_call?: false, opaque?: true, wire?: true)
    assert {:ok, _skill} = Session.activate_skill(session, "selected")
    assert :ok = Session.send_prompt(session, "first")
    await_idle(session)
    record = Session.session_id(session)

    assert {:ok, original} =
             SessionStore.load(record, context.store_dir, artifact_runtime: context.runtime)

    assistant = List.last(original.continuation.messages)

    assert [
             %ReqLLM.Message.ReasoningDetails{
               provider: :openai_codex,
               signature: "fixture-opaque-1",
               encrypted?: true
             }
           ] = assistant.reasoning_details

    assert_receive {:wire_request, 1, first_wire}, @timeout

    for _reload <- 1..3, spec <- ToolRegistry.all(context.registry) do
      assert :ok = ToolRegistry.register(context.registry, spec)
    end

    assert :ok = Session.send_prompt(session, "after identical reloads")
    await_idle(session)
    assert_receive {:wire_request, 2, reloaded_wire}, @timeout
    assert reloaded_wire["instructions"] == first_wire["instructions"]
    assert reloaded_wire["tools"] == first_wire["tools"]

    assert {:ok, reloaded} =
             SessionStore.load(record, context.store_dir, artifact_runtime: context.runtime)

    assert reloaded.continuation.prefixes == original.continuation.prefixes
    assert :ok = stop_supervised({:session, context.suffix})
    restored = start_session(context, tool_call?: false, wire?: true)
    assert :ok = Session.load_session(restored, record)
    assert {:ok, _available, ["selected"]} = Session.list_skills(restored)
    assert :ok = Session.send_prompt(restored, "after restart")
    await_idle(restored)
    assert_receive {:wire_request, 1, restarted_wire}, @timeout
    assert restarted_wire["instructions"] == first_wire["instructions"]
    assert Enum.any?(restarted_wire["input"], &(&1["encrypted_content"] == "fixture-opaque-1"))

    assert {:ok, saved} =
             SessionStore.load(record, context.store_dir, artifact_runtime: context.runtime)

    assert Enum.take(saved.continuation.messages, length(reloaded.continuation.messages)) ==
             reloaded.continuation.messages

    assert saved.continuation.prefixes == original.continuation.prefixes

    assert {:error, {:portable_context_transition_required, _}} =
             Session.deactivate_skill(restored, "selected")

    assert {:ok, _available, ["selected"]} = Session.list_skills(restored)
  end

  test "successful activation and deactivation before history publish only the effective prefix",
       context do
    write_skill(context, "selected")
    session = start_session(context, tool_call?: false, wire?: true)
    assert {:ok, _skill} = Session.activate_skill(session, "selected")
    assert {:ok, _available, ["selected"]} = Session.list_skills(session)
    assert :ok = Session.deactivate_skill(session, "selected")
    assert {:ok, _available, []} = Session.list_skills(session)
    assert :ok = Session.send_prompt(session, "first")
    await_idle(session)
    assert_receive {:wire_request, 1, wire}, @timeout
    refute wire["instructions"] =~ "Apply the selected fixture instructions."

    assert {:ok, saved} =
             SessionStore.load(Session.session_id(session), context.store_dir,
               artifact_runtime: context.runtime
             )

    assert map_size(saved.continuation.prefixes.epochs) == 1
  end

  test "changed skill files are considered at the next boundary without changing last-good selection",
       context do
    write_skill(context, "selected")
    session = start_session(context, tool_call?: false)
    assert {:ok, _skill} = Session.activate_skill(session, "selected")
    assert :ok = Session.send_prompt(session, "first")
    await_idle(session)
    skill_path = Path.join([context.project, ".minga", "skills", "selected", "SKILL.md"])

    File.write!(
      skill_path,
      "---\nname: selected\ndescription: Changed\n---\nChanged fixture instructions.\n"
    )

    assert {:error, {:portable_context_transition_required, _}} =
             Session.send_prompt(session, "next")

    assert {:ok, _available, ["selected"]} = Session.list_skills(session)
    refute_receive {:transport_request, 2, _messages, _options}, 0
  end
end
