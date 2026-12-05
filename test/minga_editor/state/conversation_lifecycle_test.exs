defmodule MingaEditor.State.ConversationLifecycleTest do
  use ExUnit.Case, async: true

  alias Minga.Buffer.Process, as: BufferProcess
  alias MingaAgent.{ArtifactStore, ArtifactStores, ArtifactSupervisor, TurnUsage}
  alias MingaAgent.ArtifactStore.CaptureSpec
  alias MingaAgent.Session
  alias MingaAgent.Session.Continuation
  alias MingaAgent.SessionManager
  alias MingaAgent.SessionStore
  alias MingaAgent.Tool.Output
  alias MingaAgent.Tool.Output.{Range, Reference}
  alias MingaAgent.ToolCall
  alias MingaEditor.Agent.DraftWorkflow
  alias MingaEditor.Agent.FolderRecovery
  alias MingaEditor.Agent.RetainedOutputTarget
  alias MingaEditor.Agent.SessionEventWorkflow
  alias MingaEditor.Agent.UIState
  alias MingaEditor.Agent.UIState.Panel
  alias MingaEditor.Commands.AgentSession
  alias MingaEditor.Effect.{Outcome, Policy, Request}
  alias MingaEditor.EffectScheduler
  alias MingaEditor.Frontend.Emit.Context, as: EmitContext
  alias MingaEditor.Handlers.EventDispatcher
  alias MingaEditor.Handlers.GuiActionHandler
  alias MingaEditor.PickerUI
  alias MingaEditor.RenderModel.UI.PickerBuilder
  alias MingaEditor.Target
  alias MingaEditor.UI.Picker.{AgentRetainedOutputCopy, AgentRetainedOutputSource}
  alias MingaEditor.UI.Picker.{Candidate, FetchEffect, Item}
  alias MingaEditor.Shell.Traditional
  alias MingaEditor.State, as: EditorState
  alias MingaEditor.State.{Conversation, Conversations}
  alias MingaEditor.State.Windows
  alias MingaEditor.UI.Picker.{AgentSessionSource, Context}
  alias MingaEditor.Window

  test "closing and reopening a conversation keeps the exact draft and returns to its source" do
    {:ok, id, session} = SessionManager.start_session(persist?: false)
    on_exit(fn -> stop_session(session) end)
    %{connection: connection} = Session.editor_snapshot(session)
    state = state_with_named_connection(connection)
    draft = state.workspace.agent_ui.panel.prompt_buffer
    BufferProcess.replace_content(draft, "draft for this conversation")

    closed = MingaEditor.Commands.Agent.return_to_editor(state)
    assert closed.workspace.windows.active == 1
    assert Conversations.focused_id(closed) == nil
    assert {:ok, %{session: ^session}} = Conversations.fetch(closed, id)

    reopened = MingaEditor.Commands.Agent.open_session(closed, id)
    assert Conversations.focused_id(reopened) == id
    assert prompt_text(reopened.workspace.agent_ui) == "draft for this conversation"
  end

  test "a Sessions row captured before attachment replacement cannot open the new PID" do
    {:ok, outgoing_id, outgoing} = SessionManager.start_session(persist?: false)
    {:ok, target, old} = SessionManager.start_session(persist?: false)
    on_exit(fn -> stop_session(outgoing) end)

    %{connection: connection} = Session.editor_snapshot(outgoing)
    state = state_with_named_connection(connection)

    state =
      Conversations.open(state, Conversation.attach(Conversation.new(target, UIState.new()), old))

    item = live_picker_choice(state, target)
    assert %Item{id: {^target, {:live, ^old}}} = item
    assert :ok = SessionManager.stop_session(target)

    assert {:ok, ^target, replacement} =
             SessionManager.start_session(persist?: false, session_id: target)

    on_exit(fn -> stop_session(replacement) end)
    state = Conversations.update(state, target, &Conversation.attach(&1, replacement))

    rejected = AgentSessionSource.on_select(item, state)
    assert Conversations.focused_id(rejected) == outgoing_id
    assert prompt_text(rejected.workspace.agent_ui) == "restart draft"
    assert rejected.shell_runtime.state.notice.message == "Session changed. Reopen Sessions."

    selected = AgentSessionSource.on_select(live_picker_choice(rejected, target), rejected)
    assert Conversations.focused_id(selected) == target
    assert Conversations.session(selected) == replacement
  end

  test "a stop from source after closing the split affects only its retained conversation" do
    Minga.Events.subscribe(:agent_session_stopped)
    {:ok, id, session} = SessionManager.start_session(persist?: false)
    {:ok, other_id, other} = SessionManager.start_session(persist?: false)
    on_exit(fn -> Enum.each([session, other], &stop_session/1) end)
    %{connection: connection} = Session.editor_snapshot(session)

    state =
      connection
      |> state_with_named_connection()
      |> Conversations.open(Conversation.attach(Conversation.new(other_id, UIState.new()), other))
      |> MingaEditor.Commands.Agent.return_to_editor()
      |> AgentSession.stop_current_session()

    assert_receive {:minga_event, :agent_session_stopped,
                    %SessionManager.SessionStoppedEvent{session_id: ^id, pid: ^session} = event} =
                     message,
                   1_000

    ended = EventDispatcher.dispatch(state, :agent_session_stopped, event, message)
    assert ended.workspace.windows.active == 1
    assert {:ok, %{session: nil, status: :idle, ui: ui}} = Conversations.fetch(ended, id)
    assert prompt_text(ui) == "restart draft"
    assert {:ok, %{session: ^other}} = Conversations.fetch(ended, other_id)
  end

  test "leaving the exact conversation dismisses a loaded or pending retained output picker" do
    for phase <- [:loading, :ready] do
      {:ok, id, session} = SessionManager.start_session([])
      on_exit(fn -> stop_session(session) end)
      %{connection: connection} = Session.editor_snapshot(session)
      state = state_with_named_connection(connection)
      context = %{origin: {id, connection.target}}
      {state, revision} = PickerUI.open_loading(state, AgentRetainedOutputSource, context)

      state =
        case phase do
          :loading ->
            state

          :ready ->
            items = [%Item{id: :copy, label: "Copy retained output"}]

            {:ok, ready} =
              PickerUI.apply_fetch_result(
                state,
                AgentRetainedOutputSource,
                revision,
                {:ok, items, Candidate.from_items(items), %{}}
              )

            ready
        end

      assert {:picker, _payload} = state.shell_runtime.state.modal
      closed = MingaEditor.Commands.Agent.return_to_editor(state)
      assert Conversations.focused_id(closed) == nil
      assert {:ok, %{session: ^session}} = Conversations.fetch(closed, id)
      assert closed.shell_runtime.state.modal == :none

      assert :stale ==
               PickerUI.apply_fetch_result(
                 closed,
                 AgentRetainedOutputSource,
                 revision,
                 {:error, "Delayed result from a conversation no longer visible"}
               )
    end
  end

  @tag :tmp_dir
  test "a delayed Copy row activation cannot copy a different retained range", %{tmp_dir: dir} do
    suffix = System.unique_integer([:positive])

    opts = [
      name: Module.concat(__MODULE__, "Artifacts#{suffix}"),
      root: Path.join(dir, "artifacts"),
      quota: Module.concat(__MODULE__, "Quota#{suffix}"),
      registry: Module.concat(__MODULE__, "Registry#{suffix}"),
      store_supervisor: Module.concat(__MODULE__, "Stores#{suffix}")
    ]

    start_supervised!({ArtifactSupervisor, opts})
    {:ok, runtime} = ArtifactSupervisor.runtime(opts)
    record = "retained-picker-ranges"
    {:ok, store} = ArtifactStores.ensure_record(record, runtime)
    first_page = String.duplicate("a", 4096)
    second_page = "Second range"
    bytes = first_page <> second_page

    {:ok, spec} =
      CaptureSpec.new(
        media_type: "text/plain",
        mode: :bytes,
        owner_pid: self(),
        delivery_key: {:delivery, record, "read"}
      )

    {:ok, capture} = ArtifactStore.begin(store, spec)
    {:ok, _progress} = ArtifactStore.append(store, capture, bytes)
    {:ok, %{reference: reference}} = ArtifactStore.finish(store, capture, :complete)
    {:ok, range} = Range.new(:full, :bytes, 0, byte_size(bytes), byte_size(bytes))
    {:ok, output} = Output.new("preview", :complete, range, reference: reference)
    call = ToolCall.new("read", "read_file", %{}) |> ToolCall.complete(output.view, output)

    :ok =
      SessionStore.save(
        %{
          id: record,
          timestamp: DateTime.to_iso8601(DateTime.utc_now()),
          model_name: "test-model",
          messages: [{:tool_call, call}],
          message_ids: [17],
          continuation: Continuation.new(),
          usage: TurnUsage.new()
        },
        dir,
        artifact_runtime: runtime
      )

    session =
      Minga.Test.SessionCase.start_test_session(
        provider: Minga.Test.SessionMockProvider,
        session_store_dir: dir,
        artifact_runtime: runtime
      )

    assert :ok = Session.load_session(session, record)
    %{connection: connection} = Session.editor_snapshot(session)
    tasks = start_supervised!(Task.Supervisor)
    scheduler = start_supervised!({EffectScheduler, task_supervisor: tasks})
    :ok = EffectScheduler.attach(scheduler, self())
    state = %{state_with_named_connection(connection) | effect_scheduler: scheduler}

    first =
      state
      |> AgentRetainedOutputSource.open(record, connection.target, 17, reference)
      |> apply_retained_fetch()

    model = first |> EmitContext.from_editor_state() |> PickerBuilder.build()
    [copy, next | _] = model.items
    assert copy.label =~ "bytes 0–4096"
    assert next.label == "Next retained range"

    old_target = %Target{
      surface: :picker,
      intent: :activate_item,
      generation: model.activation_generation,
      item_id: <<copy.activation_id::32>>
    }

    assert {:ok, {:picker_item, _, %Item{meta: %{copy: ^first_page}}}} =
             Target.resolve(first, old_target)

    second =
      first
      |> GuiActionHandler.dispatch(
        {:picker_item_activate, model.activation_generation, next.activation_id}
      )
      |> apply_retained_fetch()

    assert {:error, :not_found} = Target.resolve(second, old_target)

    model = second |> EmitContext.from_editor_state() |> PickerBuilder.build()
    [copy, _previous, read_all] = model.items
    assert copy.label =~ "bytes 4096–"
    assert read_all.label =~ "Read all"

    fresh_target = %{
      old_target
      | generation: model.activation_generation,
        item_id: <<copy.activation_id::32>>
    }

    assert {:ok, {:picker_item, _, %Item{meta: %{copy: ^second_page}}}} =
             Target.resolve(second, fresh_target)

    all =
      second
      |> GuiActionHandler.dispatch(
        {:picker_item_activate, model.activation_generation, read_all.activation_id}
      )
      |> apply_retained_fetch()

    assert {:error, :not_found} = Target.resolve(all, fresh_target)

    model = all |> EmitContext.from_editor_state() |> PickerBuilder.build()
    [copy] = model.items
    assert copy.label =~ "retained bytes"
    all_target = %{fresh_target | item_id: <<copy.activation_id::32>>}

    assert {:ok, {:picker_item, _, %Item{meta: %{copy: ^bytes}}}} =
             Target.resolve(all, all_target)
  end

  defp apply_retained_fetch(state) do
    scheduler = state.effect_scheduler

    assert_receive {:effect_result, ^scheduler,
                    %Outcome{
                      request: %Request{resource: {:picker_fetch, AgentRetainedOutputSource}}
                    } = outcome},
                   5_000

    assert :ok = EffectScheduler.claim(scheduler, outcome)
    {next, finished} = FetchEffect.apply(state, outcome)
    assert :ok = EffectScheduler.finalize(scheduler, finished)
    next
  end

  test "retained output stays selectable after a read or clipboard failure" do
    {:ok, id, session} = SessionManager.start_session([])
    on_exit(fn -> stop_session(session) end)
    %{connection: connection} = Session.editor_snapshot(session)
    state = state_with_named_connection(connection)
    context = %{origin: {id, connection.target}}
    {state, revision} = PickerUI.open_loading(state, AgentRetainedOutputSource, context)
    items = [%Item{id: :copy, label: "Copy bytes 0–4096", meta: %{view: "last good page"}}]

    assert {:ok, ready} =
             PickerUI.apply_fetch_result(
               state,
               AgentRetainedOutputSource,
               revision,
               {:ok, items, Candidate.from_items(items), %{}}
             )

    assert {:ok, read_failed} =
             PickerUI.apply_fetch_result(
               ready,
               AgentRetainedOutputSource,
               revision,
               {:error, "Retained range expired"}
             )

    assert {:picker,
            %{picker_ui: %{load_status: {:error, "Retained range expired"}, picker: picker}}} =
             read_failed.shell_runtime.state.modal

    assert ^items = picker.filtered

    effect = %AgentRetainedOutputCopy{bytes: "last good page", revision: revision}
    request = Request.new(effect, :system_clipboard, Policy.fifo(0))
    outcome = Outcome.failed(request, :clipboard_unavailable)

    assert {copy_failed, ^outcome} = AgentRetainedOutputCopy.apply(ready, outcome)

    assert {:picker,
            %{picker_ui: %{load_status: {:error, "Copy not confirmed. Retry."}, picker: picker}}} =
             copy_failed.shell_runtime.state.modal

    assert ^items = picker.filtered
  end

  test "a changed connection epoch closes retained output and rejects pending results" do
    {:ok, id, session} = SessionManager.start_session([])
    on_exit(fn -> stop_session(session) end)
    %{connection: connection} = Session.editor_snapshot(session)
    state = state_with_named_connection(connection)
    context = %{origin: {id, connection.target}}
    {state, revision} = PickerUI.open_loading(state, AgentRetainedOutputSource, context)

    refreshed = %{connection | target: %{connection.target | epoch: make_ref()}}
    ui = UIState.project_connection(state.workspace.agent_ui, refreshed)
    projected = MingaEditor.Shell.Traditional.Workflow.install_agent_ui(state, ui)
    assert {:picker, _payload} = projected.shell_runtime.state.modal

    items = [%Item{id: :copy, label: "Output from the previous conversation"}]
    outcome = {:ok, items, Candidate.from_items(items), %{}}

    assert :stale =
             PickerUI.apply_fetch_result(projected, AgentRetainedOutputSource, revision, outcome)

    closed = SessionEventWorkflow.connection_changed(state, session, refreshed)
    assert closed.shell_runtime.state.modal == :none
    assert prompt_text(closed.workspace.agent_ui) == "restart draft"
  end

  test "a captured row action cannot open a same-ID result after a same-PID transcript replacement" do
    {:ok, session_id, session} = SessionManager.start_session([])
    on_exit(fn -> stop_session(session) end)
    %{connection: connection} = Session.editor_snapshot(session)
    state = state_with_named_connection(connection)
    {:ok, token} = Reference.token(session_id, String.duplicate("a", 32))

    {:ok, reference} =
      Reference.new(
        token: token,
        media_type: "text/plain",
        bytes: 3,
        sha256: Reference.digest("old")
      )

    {:ok, range} = Range.new(:full, :bytes, 0, 3, 3)
    {:ok, output} = Output.new("", :complete, range, reference: reference)
    call = ToolCall.new("call", "read_file", %{}) |> ToolCall.complete("", output)
    messages = [{:tool_call, call}]

    old = Minga.Test.TranscriptFixture.projection(messages)

    offer =
      RetainedOutputTarget.offer({session_id, connection.target.epoch, old.generation}, 1, call)

    replacement = Minga.Test.TranscriptFixture.projection(messages)
    panel = Panel.install_transcript(state.workspace.agent_ui.panel, replacement, :keep)
    state = Traditional.Workflow.install_agent_panel(state, panel)

    action = %RetainedOutputTarget{message_id: 1, offer: offer}
    rejected = GuiActionHandler.dispatch(state, {:agent_read_retained_output, action})
    assert rejected.shell_runtime.state.modal == :none

    assert rejected.shell_runtime.state.notice.message ==
             "The displayed tool result changed or is no longer retained."

    fresh =
      RetainedOutputTarget.offer(
        {session_id, connection.target.epoch, replacement.generation},
        1,
        call
      )

    opened =
      GuiActionHandler.dispatch(state, {:agent_read_retained_output, %{action | offer: fresh}})

    assert {:picker, %{picker_ui: %{context: %{message_id: 1, reference: ^reference}}}} =
             opened.shell_runtime.state.modal
  end

  test "folder recovery confirms the pinned directory and copies only the chosen request" do
    {:ok, id, session} =
      SessionManager.start_session(persist?: false, working_folder: {:unavailable, :none})

    on_exit(fn -> stop_session(session) end)
    %{connection: connection} = Session.editor_snapshot(session)
    state = state_with_named_connection(connection)
    dir = Path.join(System.tmp_dir!(), "minga-recovery-#{System.unique_integer([:positive])}")
    File.mkdir!(dir)
    on_exit(fn -> File.rm_rf!(dir) end)
    {:ok, root} = Minga.Project.Root.canonical_path(dir)
    loose = Path.join(root, "loose")
    File.mkdir!(loose)

    call =
      ToolCall.new("duplicate-provider-id", "list_directory", %{"path" => "."})
      |> ToolCall.refuse_without_folder(
        "This conversation has no working folder.",
        nil,
        "First request\nwith a second line"
      )

    later_call =
      ToolCall.new("duplicate-provider-id", "list_directory", %{"path" => "."})
      |> ToolCall.refuse_without_folder(
        "This conversation has no working folder.",
        nil,
        "A later request"
      )

    old_messages = [
      {:user, "First request\nwith a second line\n\nCaptured attachment must not carry over"},
      {:tool_call, call},
      {:user, "A later request"},
      {:tool_call, later_call}
    ]

    old = Minga.Test.TranscriptFixture.projection(old_messages)
    displayed = Minga.Test.TranscriptFixture.projection(old_messages)
    panel = Panel.install_transcript(state.workspace.agent_ui.panel, displayed, :keep)
    state = Traditional.Workflow.install_agent_panel(state, panel)
    previous_offer = FolderRecovery.offer({id, connection.target.epoch, old.generation}, 2, call)
    offer = FolderRecovery.offer({id, connection.target.epoch, displayed.generation}, 2, call)
    stale = FolderRecovery.new(previous_offer, 2)
    target = FolderRecovery.new(offer, 2)

    assert GuiActionHandler.dispatch(state, {:agent_folder_recovery, stale}).shell_runtime.state.modal ==
             :none

    picking = FolderRecovery.choose_step(state)

    assert {:picker,
            %{picker_ui: %{context: %{items: [%{id: ^target}, %{label: "A later request"}]}}}} =
             picking.shell_runtime.state.modal

    opened = GuiActionHandler.dispatch(state, {:agent_folder_recovery, target})

    assert {:prompt, %{prompt_ui: %{context: %{target: ^target}}}} =
             opened.shell_runtime.state.modal

    {canceled, nil} = MingaEditor.PromptUI.handle_key(opened, 27, 0)
    assert canceled.shell_runtime.state.modal == :none
    assert Conversations.focused_id(canceled) == id

    assert {:prompt, %{prompt_ui: %{kind: :text}}} =
             FolderRecovery.choose_folder(canceled, target, "not an absolute folder").shell_runtime.state.modal

    project = Path.join(root, "project")
    nested = Path.join(project, "src")
    File.mkdir_p!(nested)
    File.touch!(Path.join(project, ".minga"))
    project_confirmation = FolderRecovery.choose_folder(canceled, target, nested)

    assert {:prompt,
            %{prompt_ui: %{text: shown_path, context: %{selection: {{:folder, ^nested}, _}}}}} =
             project_confirmation.shell_runtime.state.modal

    assert shown_path == inspect(nested)

    confirmation = FolderRecovery.choose_folder(canceled, target, loose)

    assert {:prompt,
            %{
              prompt_ui: %{
                kind: :review_value,
                text: confirm_path,
                generation: generation,
                context: %{selection: selection}
              }
            }} =
             confirmation.shell_runtime.state.modal

    assert confirm_path == inspect(loose)
    assert {^confirmation, nil} = MingaEditor.PromptUI.handle_key(confirmation, 13, 0)
    assert ^confirmation = MingaEditor.PromptUI.activate(confirmation, generation + 1, "Confirm")

    File.rename!(loose, Path.join(root, "removed"))
    File.mkdir!(loose)
    replaced = MingaEditor.PromptUI.activate(confirmation, generation, "Confirm")

    assert replaced.shell_runtime.state.notice.message ==
             "The working folder changed. Choose it again."

    assert Conversations.focused_id(replaced) == id

    assert :folder_changed = MingaAgent.WorkingFolder.validate_launch(selection)
    {closed, nil} = MingaEditor.PromptUI.handle_key(replaced, 27, 0)
    confirmation = FolderRecovery.choose_folder(closed, target, loose)
    {:prompt, %{prompt_ui: %{generation: fresh}}} = confirmation.shell_runtime.state.modal
    new = MingaEditor.PromptUI.activate(confirmation, fresh, "Confirm")
    new_id = Conversations.focused_id(new)

    assert is_binary(new_id) and new_id != id

    assert {:ok, %{launch_folder: {{:folder, ^loose}, _}, ui: new_ui}} =
             Conversations.fetch(new, new_id)

    assert prompt_text(new_ui) == "First request\nwith a second line"
    assert {:ok, %{ui: original, session: ^session}} = Conversations.fetch(new, id)
    assert prompt_text(original) == "restart draft"
    assert original.panel.transcript == displayed
  end

  defp state_with_named_connection(%{target: %{session: session, session_id: id}} = connection) do
    source = Window.new_empty_state(1, 24, 80)
    windows = Windows.new(MingaEditor.WindowTree.new(1), 1, 2, %{1 => source})
    ui = UIState.new() |> put_prompt("restart draft") |> UIState.project_connection(connection)

    %EditorState{
      frontend: %MingaEditor.State.Frontend{rendering: :disabled},
      workspace: %MingaEditor.Session.State{windows: windows, agent_ui: ui}
    }
    |> Conversations.open(Conversation.attach(Conversation.new(id, ui), session))
    |> Conversations.remember(id)
    |> Conversations.open_in_split(id)
  end

  @tag :tmp_dir
  test "a deferred composer edit saves to its original closed conversation", %{tmp_dir: dir} do
    {state, session, owner, id, buffer} = saved_composer(dir)
    BufferProcess.replace_content(buffer, "last edit in the outgoing conversation")

    closed = MingaEditor.Commands.Agent.return_to_editor(state)
    assert Conversations.focused_id(closed) == nil
    {_state, {:ok, 2}} = save_composer_edit(closed, session, owner, id, buffer)

    assert {:ok, 2, %{text: "last edit in the outgoing conversation"}} =
             MingaAgent.SessionStore.read_presentation(id, dir)
  end

  @tag :tmp_dir
  test "a new edit retries a refused draft write without replacing a newer saved revision", %{
    tmp_dir: dir
  } do
    {state, session, owner, id, buffer} = saved_composer(dir)
    sessions = MingaAgent.SessionStore.sessions_dir(dir)
    displaced = sessions <> ".before-refusal"
    File.rename!(sessions, displaced)
    File.write!(sessions, "not a directory")

    state =
      try do
        BufferProcess.replace_content(buffer, "not written")
        {state, {:error, _reason}} = save_composer_edit(state, session, owner, id, buffer)
        assert prompt_text(state.workspace.agent_ui) == "not written"
        state
      after
        File.rm!(sessions)
        File.rename!(displaced, sessions)
      end

    assert {:ok, 1, %{text: "restart draft"}} = MingaAgent.SessionStore.read_presentation(id, dir)
    BufferProcess.replace_content(buffer, "saved after refusal")
    {state, {:ok, 2}} = save_composer_edit(state, session, owner, id, buffer)
    assert {:ok, 2, saved} = MingaAgent.SessionStore.read_presentation(id, dir)
    assert saved.text == "saved after refusal"

    newer = %{saved | text: "newer durable draft", cursor: {0, 0}}
    assert {:ok, 3} = MingaAgent.SessionStore.save_presentation(id, 2, newer, dir)
    BufferProcess.replace_content(buffer, "live edit conflicting with newer storage")

    {state, {:error, {:stale_draft_revision, 3}}} =
      save_composer_edit(state, session, owner, id, buffer)

    BufferProcess.replace_content(buffer, "still kept live")
    state = DraftWorkflow.edited(state, buffer)
    assert prompt_text(state.workspace.agent_ui) == "still kept live"
    assert {:ok, 3, ^newer} = MingaAgent.SessionStore.read_presentation(id, dir)
    assert state.workspace.agent_ui.draft_save.timer == nil
  end

  @tag :tmp_dir
  test "installs the saved recall in the original conversation", %{tmp_dir: dir} do
    assert_saved_recall(dir, false)
  end

  @tag :tmp_dir
  test "preserves newer live typing on recall acknowledgement", %{tmp_dir: dir} do
    assert_saved_recall(dir, true)
  end

  @tag :tmp_dir
  test "a confirmed Queue Next only clears the submitted composer marker", %{tmp_dir: dir} do
    {state, session, owner, id, buffer} = saved_composer(dir, Minga.Test.SessionSlowMockProvider)
    assert :ok = Session.send_prompt(session, "active turn")
    state = MingaEditor.AgentLifecycle.rebuild_agent_from_session(state, session)
    BufferProcess.replace_content(buffer, "queued snapshot")
    assert {:saved, state} = DraftWorkflow.queue(state, :follow_up, "queued snapshot")

    :sys.get_state(session, :infinity)

    assert_received {:composer_draft_result, ^session, ^id, {^owner, ref},
                     {:ok, {1, _token, :follow_up, 2}} = result}

    BufferProcess.replace_content(buffer, "typing after submit")
    state = DraftWorkflow.handle_result(state, session, id, owner, ref, result)
    assert prompt_text(state.workspace.agent_ui) == "typing after submit"
    assert Session.get_queued_messages(session) == {[], ["queued snapshot"]}
    assert {:ok, 2, nil} = MingaAgent.SessionStore.read_presentation(id, dir)
  end

  @tag :tmp_dir
  test "Session replacement reconciles a lost committed queue reply and saves newer typing", %{
    tmp_dir: dir
  } do
    assert_queue_restart(dir, :committed)
  end

  @tag :tmp_dir
  test "Session replacement refuses a queue submission that never committed", %{tmp_dir: dir} do
    assert_queue_restart(dir, :uncommitted)
  end

  defp assert_queue_restart(dir, disposition) do
    manager = start_manager()
    Minga.Events.subscribe(:agent_session_restarted)
    provider = Minga.Test.SessionSlowMockProvider
    {state, session, owner, id, buffer} = saved_composer(dir, provider, manager)
    assert :ok = Session.send_prompt(session, "active turn")
    state = MingaEditor.AgentLifecycle.rebuild_agent_from_session(state, session)
    BufferProcess.replace_content(buffer, "queued snapshot")

    if disposition == :uncommitted, do: :ok = :sys.suspend(session)
    assert {:saved, pending} = DraftWorkflow.queue(state, :follow_up, "queued snapshot")

    {committed_reply, live_text, queued, saved_revision} =
      case disposition do
        :committed ->
          :sys.get_state(session, :infinity)

          assert_received {:composer_draft_result, ^session, ^id, {^owner, _ref},
                           {:ok, {1, _token, :follow_up, 2}} = reply}

          BufferProcess.replace_content(buffer, "newer live typing")
          {reply, "newer live typing", ["queued snapshot"], 3}

        :uncommitted ->
          {{:error, :queue_receipt_missing}, "queued snapshot", [], 2}
      end

    Process.exit(session, :kill)

    assert_receive {:minga_event, :agent_session_restarted,
                    %SessionManager.SessionRestartedEvent{
                      session_id: ^id,
                      old_pid: ^session,
                      new_pid: replacement
                    } = event} = message,
                   3_000

    restored = EventDispatcher.dispatch(pending, :agent_session_restarted, event, message)
    assert {:ok, %{session: ^replacement}} = Conversations.fetch(restored, id)
    assert Conversations.focused_id(restored) == id
    :sys.get_state(replacement, :infinity)
    assert_received {:composer_draft_result, ^replacement, ^id, {^owner, ref}, ^committed_reply}

    reconciled =
      DraftWorkflow.handle_result(restored, replacement, id, owner, ref, committed_reply)

    assert prompt_text(reconciled.workspace.agent_ui) == live_text
    assert Session.get_queued_messages(replacement) == {[], queued}
    fire_composer_save(reconciled, owner)
    :sys.get_state(replacement, :infinity)

    assert_received {:composer_draft_result, ^replacement, ^id, {^owner, _ref},
                     {:ok, ^saved_revision}}

    assert {:ok, ^saved_revision, %{text: ^live_text}} =
             MingaAgent.SessionStore.read_presentation(id, dir)
  end

  @tag :tmp_dir
  test "Queue Next preserves the draft when the turn target clears before the idle status", %{
    tmp_dir: dir
  } do
    {state, session, _owner, _id, buffer} =
      saved_composer(dir, Minga.Test.SessionSlowMockProvider)

    assert :ok = Session.subscribe(session)
    assert :ok = Session.send_prompt(session, "active turn")

    receive do
      {:agent_event, ^session, {:text_delta, "active turn"}} -> :ok
    end

    state = MingaEditor.AgentLifecycle.rebuild_agent_from_session(state, session)

    assert %{runtime: %{status: :thinking}, queue_target: {^session, {_, _, _}}} =
             Traditional.State.agent(state.shell_runtime.state)

    Minga.Test.SessionSlowMockProvider.proceed(Session.get_provider(session))

    state =
      receive do
        {:agent_event, ^session, {:queue_target_changed, nil} = event} ->
          MingaEditor.Agent.Events.dispatch(state, session, event)

        {:agent_event, ^session, {:status_changed, :idle}} ->
          flunk("turn became idle before clearing its queue target")
      end

    assert %{runtime: %{status: :thinking}, queue_target: nil} =
             Traditional.State.agent(state.shell_runtime.state)

    receive do
      {:agent_event, ^session, {:status_changed, :idle}} -> :ok
    end

    messages = Session.messages(session)
    BufferProcess.replace_content(buffer, "keep this draft")
    state = MingaEditor.Commands.Agent.scope_queue_follow_up(state)

    assert prompt_text(state.workspace.agent_ui) == "keep this draft"
    assert Session.get_queued_messages(session) == {[], []}
    assert Session.messages(session) == messages
    assert Session.status(session) == :idle
  end

  defp assert_saved_recall(dir, later_edit?) do
    {state, session, owner, id, buffer} =
      saved_composer(dir, Minga.Test.SessionSlowMockProvider)

    assert :ok = Session.send_prompt(session, "active turn")
    assert {:queued, :follow_up} = Session.queue_follow_up(session, "pending")
    BufferProcess.replace_content(buffer, "unsaved draft when recall started")

    state = MingaEditor.Commands.Agent.dequeue_to_editor(state)

    :sys.get_state(session, :infinity)

    assert_received {:composer_draft_result, ^session, ^id, {^owner, ref},
                     {:ok, 2, recalled} = result}

    assert recalled.text == "pending\n\nunsaved draft when recall started"

    if later_edit?, do: BufferProcess.replace_content(buffer, "typing after recall")
    state = DraftWorkflow.handle_result(state, session, id, owner, ref, result)
    expected = if later_edit?, do: "typing after recall", else: recalled.text
    assert prompt_text(state.workspace.agent_ui) == expected
    assert {:ok, 2, ^recalled} = MingaAgent.SessionStore.read_presentation(id, dir)
    assert Session.get_queued_messages(session) == {[], []}

    if later_edit? do
      item = live_picker_choice(state, id)
      state = AgentSessionSource.on_select(item, state)
      assert prompt_text(state.workspace.agent_ui) == "typing after recall"

      BufferProcess.replace_content(buffer, "")
      state = AgentSessionSource.on_select(item, state)

      :sys.get_state(session, :infinity)

      assert_received {:composer_draft_result, ^session, ^id, {^id, reload_ref},
                       {:ok, 2, ^recalled} = reload}

      state = DraftWorkflow.handle_result(state, session, id, id, reload_ref, reload)
      assert prompt_text(state.workspace.agent_ui) == recalled.text

      new_buffer = state.workspace.agent_ui.panel.prompt_buffer
      BufferProcess.replace_content(new_buffer, "edited after reloading")
      assert {_state, {:ok, 3}} = save_composer_edit(state, session, id, id, new_buffer)

      assert {:ok, 3, %{text: "edited after reloading"}} =
               MingaAgent.SessionStore.read_presentation(id, dir)
    end
  end

  defp saved_composer(dir, provider \\ Minga.Test.SessionMockProvider, manager \\ nil) do
    opts = [provider: provider, persist?: true, session_store_dir: dir]

    session =
      if manager do
        {:ok, _id, session} = SessionManager.start_session(manager, opts)
        session
      else
        Minga.Test.SessionCase.start_test_session(opts)
      end

    %{connection: connection} = Session.editor_snapshot(session)
    id = Session.session_id(session)
    state = state_with_named_connection(connection)

    state =
      if manager,
        do: %{state | agent_connection: %{state.agent_connection | session_manager: manager}},
        else: state

    buffer = state.workspace.agent_ui.panel.prompt_buffer
    state = DraftWorkflow.bind(state)
    assert_receive {:composer_draft_result, ^session, ^id, {^id, ref}, {:ok, 0, nil}}, 1_000
    state = DraftWorkflow.handle_result(state, session, id, id, ref, {:ok, 0, nil})
    {state, {:ok, 1}} = save_composer_edit(state, session, id, id, buffer)
    {state, session, id, id, buffer}
  end

  defp start_manager do
    supervisor = start_supervised!({DynamicSupervisor, strategy: :one_for_one})
    name = :"conversation_lifecycle_#{System.unique_integer([:positive])}"
    start_supervised!({SessionManager, name: name, session_supervisor: supervisor})
  end

  defp save_composer_edit(state, session, owner, id, buffer) do
    state = DraftWorkflow.edited(state, buffer)
    state = fire_composer_save(state, owner)
    :sys.get_state(session, :infinity)
    assert_received {:composer_draft_result, ^session, ^id, {^owner, ref}, result}

    {DraftWorkflow.handle_result(state, session, id, owner, ref, result), result}
  end

  defp fire_composer_save(state, owner) when is_binary(owner) do
    assert {:ok, %{ui: %{draft_save: %{timer: token}}}} = Conversations.fetch(state, owner)
    assert is_reference(token)
    DraftWorkflow.due(state, owner, token)
  end

  defp live_picker_choice(state, id) do
    state
    |> Context.from_editor_state()
    |> AgentSessionSource.candidates()
    |> Enum.find(fn item -> elem(item.id, 0) == id end)
  end

  defp put_prompt(%UIState{} = ui, text) do
    ui = MingaEditor.Agent.PromptBuffer.ensure(ui)
    BufferProcess.replace_content(ui.panel.prompt_buffer, text)
    ui
  end

  defp stop_session(pid) when is_pid(pid) do
    AgentSession.stop_session_pid(pid)
  end

  defp stop_session(_pid), do: :ok

  defp prompt_text(%UIState{} = ui), do: MingaEditor.Agent.PromptBuffer.input_text(ui.panel)
end
