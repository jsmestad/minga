defmodule MingaEditor.Journeys.AgentOpenTest do
  @moduledoc """
  Exercises real key dispatch through the committed semantic Agent chat frame.

  The test provider and shared warm model catalog do not exercise the first-open freeze in #3610. The shipping-app journey in #3644 owns that check.

  These journeys assert the first frame a timely Agent tab arrival commits. The production arrival budget (250 ms) is wall-clock time that a loaded CI runner can spend before the destination Session answers; the Editor then correctly commits an Unavailable frame first. `MingaEditor.Agent.ConcurrentSessionsTest` covers that timeout path. The Editors here use a generous budget so "timely" does not depend on runner load.
  """

  use Minga.Test.EditorCase, async: true

  alias Minga.Buffer
  alias Minga.Config.Options
  alias Minga.Distribution.Events.NodeDisconnectedEvent
  alias Minga.Project.FileRef
  alias Minga.Test.HeadlessPort
  alias Minga.Test.StubServer
  alias MingaAgent.Session
  alias MingaAgent.Subagent.Handle
  alias MingaAgent.ToolApproval.{Preview, Public, Target}
  alias MingaEditor.Agent.QueueSurface
  alias MingaEditor.FocusOwner
  alias MingaEditor.Frontend.Capabilities
  alias MingaEditor.Shell.Runtime
  alias MingaEditor.Shell.Traditional
  alias MingaEditor.State.AgentConnection
  alias MingaEditor.State.InlineAsk
  alias MingaEditor.State.TabBar
  alias MingaEditor.State.Workspace
  alias MingaEditor.State.Workspace.Persistence
  alias MingaEditor.State.WorkspaceReview

  @moduletag :tmp_dir
  @capabilities %Capabilities{frontend_type: :native_gui, semantic_ui: true}

  @arrival_budget_ms 4_000

  defp open_editor(dir) do
    path = Path.join(dir, "journey.txt")
    contents = "A file open before Agent starts"
    File.write!(path, contents)
    options = start_supervised!(Supervisor.child_spec({Options, name: nil}, id: make_ref()))

    start_editor(contents,
      file_path: path,
      project_root: dir,
      shell: :traditional,
      capabilities: @capabilities,
      options_server: options,
      agent_provider_module: Minga.Test.StubProvider,
      agent_arrival_budget_ms: @arrival_budget_ms
    )
  end

  test "the final key of SPC a v commits a focused Insert composer", %{tmp_dir: dir} do
    ctx = open_editor(dir)
    refute match?(%{visible?: true}, agent_chat(ctx))

    assert %{
             visible?: true,
             lifecycle: :starting,
             prompt: "",
             prompt_vim_mode: 1,
             input_focused?: true
           } = frame_after_open(ctx, "<SPC>a", "v")

    assert %{visible?: true, lifecycle: :conversation, prompt: "", prompt_vim_mode: 1} =
             await_conversation(ctx, prompt: "")
  end

  test "the final key of SPC a S n commits a focused Insert composer", %{tmp_dir: dir} do
    ctx = open_editor(dir)

    assert %{
             visible?: true,
             lifecycle: :starting,
             prompt: "",
             prompt_vim_mode: 1,
             input_focused?: true
           } = frame_after_open(ctx, "<SPC>aS", "n")

    assert %{
             visible?: true,
             lifecycle: :conversation,
             prompt: "",
             prompt_vim_mode: 1,
             input_focused?: true
           } = await_conversation(ctx, prompt: "")
  end

  test "keys typed before the open edit the file and keys after it fill the starting draft", %{
    tmp_dir: dir
  } do
    ctx = open_editor(dir)
    send_keys_async(ctx, "x<SPC>aSnearly draft")

    assert %{visible?: true, prompt: "early draft"} =
             await_conversation(ctx, prompt: "early draft")

    assert Buffer.content(ctx.buffer) == " file open before Agent starts"
  end

  test "the toggle and named cycle command both return to the existing draft", %{tmp_dir: dir} do
    ctx = open_editor(dir)
    send_keys_async(ctx, "<SPC>avunfinished<Esc>")

    assert %{visible?: true, prompt: "unfinished"} =
             await_conversation(ctx, prompt: "unfinished")

    send_keys_async(ctx, "<SPC>av")
    refute match?(%{visible?: true}, agent_chat(ctx))

    send_keys_async(ctx, "<SPC>av")

    assert %{visible?: true, prompt: "unfinished"} =
             await_conversation(ctx, prompt: "unfinished")

    send_keys_async(ctx, "<Esc><SPC>av")
    refute match?(%{visible?: true}, agent_chat(ctx))

    send_gui_action(ctx, {:execute_command, "cycle_agent_tabs"})

    assert %{visible?: true, prompt: "unfinished"} =
             await_conversation(ctx, prompt: "unfinished")
  end

  test "workspace navigation and the Sessions picker restore the intended draft", %{tmp_dir: dir} do
    ctx = open_editor(dir)
    send_keys_async(ctx, "<SPC>aSnarrival draft<Esc>")
    assert %{prompt: "arrival draft"} = await_conversation(ctx, prompt: "arrival draft")
    agent = Runtime.active_tab(editor_state(ctx).shell_runtime)

    send_keys_async(ctx, "<SPC>aSnsecond draft<Esc>")

    assert %{visible?: true, lifecycle: :conversation, prompt: "second draft"} =
             await_conversation(ctx, prompt: "second draft")

    send_gui_action(ctx, {:execute_command, "workspace_prev"})

    assert %{visible?: true, lifecycle: :conversation, prompt: "arrival draft"} =
             await_conversation(ctx, prompt: "arrival draft")

    send_gui_action(ctx, {:execute_command, "workspace_next"})

    assert %{visible?: true, lifecycle: :conversation, prompt: "second draft"} =
             await_conversation(ctx, prompt: "second draft")

    send_gui_action(ctx, {:execute_command, "agent_session_switcher"})
    offer = modal_picker!(ctx).picker_ui.activation_offer
    tab_id = agent.id
    session = agent.payload.session

    {id, _, _} =
      Enum.find(offer.items, fn {_id, _index, item} ->
        match?({_record, {:tab, ^tab_id, ^session}}, item.id)
      end)

    send_gui_action(ctx, %MingaEditor.Target{
      surface: :picker,
      intent: :activate_item,
      generation: offer.generation,
      item_id: <<id::32>>
    })

    refute picker_open?(ctx)

    assert %{visible?: true, lifecycle: :conversation, prompt: "arrival draft"} =
             await_conversation(ctx, prompt: "arrival draft")
  end

  test "an Agent workspace click waits out a Session slower than the default budget and commits its conversation first",
       %{tmp_dir: dir} do
    ctx = open_editor(dir)
    manual = Runtime.active_tab(editor_state(ctx).shell_runtime)
    send_keys_async(ctx, "<SPC>aSnlate draft<Esc>")
    assert %{prompt: "late draft"} = await_conversation(ctx, prompt: "late draft")
    agent = Runtime.active_tab(editor_state(ctx).shell_runtime)

    send_gui_action(ctx, {:execute_command, "workspace_goto_id:#{manual.group_id}"})
    refute match?(%{visible?: true}, agent_chat(ctx))

    # The suspended Session stands in for a loaded runner. The production budget
    # would commit an Unavailable frame inside this window.
    :ok = :sys.suspend(agent.payload.session)

    frame =
      try do
        held = HeadlessPort.prepare_await(ctx.port)

        send(
          ctx.editor,
          {:minga_input, {:gui_action, {:execute_command, "workspace_goto_id:#{agent.group_id}"}}}
        )

        # The click must not commit any Agent frame while the Session is held, even past the production budget.
        held_until =
          System.monotonic_time(:millisecond) + 2 * AgentConnection.default_arrival_budget_ms()

        assert_no_agent_frame(ctx, held, held_until)
        refute match?(%{visible?: true}, agent_chat(ctx))

        HeadlessPort.prepare_await(ctx.port)
      after
        :ok = :sys.resume(agent.payload.session)
      end

    assert %{lifecycle: :conversation, prompt: "late draft"} =
             first_agent_tab_frame(ctx, frame, System.monotonic_time(:millisecond) + 5_000)
  end

  test "quitting returns to the draft only from the file opened beside its conversation", %{
    tmp_dir: dir
  } do
    ctx = open_editor(dir)
    send_keys_async(ctx, "<SPC>aSnwork in progress<Esc>")
    agent = Runtime.active_tab(editor_state(ctx).shell_runtime)
    beside = Path.join(dir, "beside.txt")
    later = Path.join(dir, "later.txt")
    File.write!(beside, "beside")
    File.write!(later, "later")

    beside_state = ex(ctx, "e #{beside}")
    editor = Runtime.active_tab(beside_state.shell_runtime)
    assert editor.id != agent.id
    assert editor.group_id == 0
    assert Buffer.file_path(beside_state.workspace.buffers.active) == beside
    assert {:ok, agent.id} == MingaEditor.Commands.Agent.origin_conversation(beside_state)
    refute match?(%{visible?: true}, agent_chat(ctx))

    later_state = ex(ctx, "e #{later}")
    assert Buffer.file_path(later_state.workspace.buffers.active) == later
    assert :none == MingaEditor.Commands.Agent.origin_conversation(later_state)

    revisited = ex(ctx, "e #{beside}")
    assert {:ok, agent.id} == MingaEditor.Commands.Agent.origin_conversation(revisited)

    ex(ctx, "q")

    assert %{visible?: true, lifecycle: :conversation, prompt: "work in progress"} =
             await_conversation(ctx, prompt: "work in progress")
  end

  test "selecting a background sub-agent opens its conversation", %{tmp_dir: dir} do
    ctx = open_editor(dir)
    handle = announce_background_session(ctx)
    tabs = editor_state(ctx).shell_runtime.state.tab_bar
    child = TabBar.find_by_session(tabs, handle.pid)
    refute match?(%{visible?: true}, agent_chat(ctx))

    send_gui_action(ctx, {:execute_command, "workspace_goto_id:#{child.group_id}"})

    assert %{visible?: true, lifecycle: :conversation, prompt: ""} =
             await_conversation(ctx, prompt: "")
  end

  test "an authenticated remote arrival does not revive from queued events after disconnect", %{
    tmp_dir: dir
  } do
    ctx = open_editor(dir)

    assert {:ok, %{session_id: record, pid: session, token: token}} =
             MingaAgent.RemoteAPI.start_session(
               provider: Minga.Test.StubProvider,
               session_store_dir: dir
             )

    on_exit(fn -> MingaAgent.SessionManager.stop_session(record) end)

    connect =
      {:connect_remote_session,
       %{server_name: "Journey host", session_id: record, pid: session, token: token}}

    assert :ok = GenServer.call(ctx.editor, {:api_execute_command, connect})
    send_keys_async(ctx, "iRemote draft<Esc>")
    assert %{visible?: true, lifecycle: :conversation, prompt: "Remote draft"} = agent_chat(ctx)

    send_keys_sync(ctx, "<SPC>aqq")
    state = editor_state(ctx)
    assert FocusOwner.derive(state).surface == :queue
    assert QueueSurface.visible?(state.workspace.agent_ui.queue)

    target = Target.new(record, "request-1", "approval-1")
    approval = Public.new(target, "shell", %{}, Preview.new(:command, "Check", ["pwd"]))
    send(ctx.editor, {:agent_event, session, {:approval_pending, approval}})
    agent = Traditional.State.agent(editor_state(ctx).shell_runtime.state)
    refute is_nil(agent.pending_approval)

    disconnect = %NodeDisconnectedEvent{
      server_name: "Journey host",
      node: node(),
      reason: :connection_lost,
      disconnected_at: DateTime.utc_now()
    }

    %{connection: connection} = Session.editor_snapshot(session)
    send(ctx.editor, {:minga_event, :node_disconnected, disconnect})
    send(ctx.editor, {:agent_event, session, {:connection_changed, connection}})
    send(ctx.editor, {:agent_event, session, {:approval_pending, approval}})
    send_keys_async(ctx, "i<Esc>A stays<Esc>")

    assert %{visible?: true, lifecycle: :unavailable, prompt: "Remote draft stays"} =
             agent_chat(ctx)

    state = editor_state(ctx)
    refute FocusOwner.derive(state).surface == :queue
    refute QueueSurface.visible?(state.workspace.agent_ui.queue)

    assert is_nil(Traditional.State.agent(state.shell_runtime.state).pending_approval)
  end

  test "promoting an answered Inline Ask opens its Agent composer", %{tmp_dir: dir} do
    ctx = open_editor(dir)
    send_gui_action(ctx, {:execute_command, "inline_ask"})

    :sys.replace_state(ctx.editor, fn state ->
      ask =
        Traditional.State.inline_asks(state.shell_runtime.state)
        |> Map.fetch!(ctx.buffer)
        |> InlineAsk.append_input("What is this file?")
        |> InlineAsk.thinking(self())
        |> InlineAsk.append_response("A journey fixture.")
        |> InlineAsk.answered()

      Traditional.Workflow.install_inline_ask(state, ask)
    end)

    send_keys_async(ctx, "\t")

    assert %{visible?: true, lifecycle: :conversation, prompt: ""} =
             await_conversation(ctx, prompt: "")

    send_keys_async(ctx, "iFollow-up draft<Esc>")
    assert %{visible?: true, prompt: "Follow-up draft"} = agent_chat(ctx)
  end

  test "revealing a persisted pending Review opens its unavailable Agent composer", %{
    tmp_dir: root
  } do
    {:ok, file} = FileRef.from_path(root, "journey.txt")

    assert :ok =
             Workspace.new_agent(41, "Journey review", nil, root)
             |> Workspace.set_review(%WorkspaceReview{
               state: :needs_review,
               changed_files: [file]
             })
             |> Persistence.write(root)

    ctx = open_editor(root)
    send_gui_action(ctx, {:execute_command, "workspace_pending_reviews"})
    offer = modal_picker!(ctx).picker_ui.activation_offer
    assert [{id, _, %{id: 41}}] = offer.items

    send_gui_action(ctx, %MingaEditor.Target{
      surface: :picker,
      intent: :activate_item,
      generation: offer.generation,
      item_id: <<id::32>>
    })

    refute picker_open?(ctx)
    assert %{visible?: true, lifecycle: :unavailable, prompt: ""} = agent_chat(ctx)
  end

  defp ex(ctx, command) do
    send_key_sync(ctx, ?:)
    send_keys_async(ctx, command)
    send_key_sync(ctx, 13)
  end

  # Returns the first committed frame correlated to the final key, not an unrelated redraw.
  defp frame_after_open(ctx, prefix, <<final_key>>) do
    send_keys_async(ctx, prefix)
    seq = System.unique_integer([:positive, :monotonic])
    frame = HeadlessPort.prepare_await(ctx.port, seq)
    send(ctx.editor, {:minga_input, {:key_press, final_key, 0, seq}})

    try do
      assert {:ok, %{agent_chat: chat}} = HeadlessPort.collect_frame(frame)
      chat
    after
      HeadlessPort.cancel_await(ctx.port, frame)
    end
  end

  # Waits for a committed frame showing a live conversation with `expected`
  # fields. A tab or workspace switch holds the previous committed frame until
  # the destination Session's ordered arrival capture crosses Ingest
  # (`MingaEditor.Agent.Arrival`), so the latest frame right after the switch
  # can still be the departed conversation; matching the expected draft waits
  # for the destination's own frame.
  defp await_conversation(ctx, expected),
    do: await_conversation(ctx, expected, System.monotonic_time(:millisecond) + 5_000)

  defp await_conversation(ctx, expected, deadline) do
    ref = HeadlessPort.prepare_await(ctx.port)
    model = agent_chat(ctx)

    if conversation?(model, expected) do
      HeadlessPort.cancel_await(ctx.port, ref)
      model
    else
      timeout = max(deadline - System.monotonic_time(:millisecond), 0)

      case HeadlessPort.collect_frame(ref, timeout) do
        {:ok, _snapshot} ->
          await_conversation(ctx, expected, deadline)

        {:error, :timeout} ->
          HeadlessPort.cancel_await(ctx.port, ref)

          flunk(
            "No committed Agent conversation matching #{inspect(expected)}; last model: #{inspect(model)}"
          )
      end
    end
  end

  defp assert_no_agent_frame(ctx, ref, deadline) do
    timeout = max(deadline - System.monotonic_time(:millisecond), 0)

    case HeadlessPort.collect_frame(ref, timeout) do
      {:ok, %{agent_chat: %{visible?: true} = chat}} ->
        flunk("The held Agent workspace committed a frame: #{inspect(chat)}")

      {:ok, _manual_tab} ->
        assert_no_agent_frame(ctx, HeadlessPort.prepare_await(ctx.port), deadline)

      {:error, :timeout} ->
        HeadlessPort.cancel_await(ctx.port, ref)
    end
  end

  # The Agent chat of the first frame, from the waiter `ref` on, that shows the Agent tab. Frames of another tab are
  # passed over.
  defp first_agent_tab_frame(ctx, ref, deadline) do
    timeout = max(deadline - System.monotonic_time(:millisecond), 0)

    case HeadlessPort.collect_frame(ref, timeout) do
      {:ok, %{agent_chat: %{visible?: true} = chat}} ->
        chat

      {:ok, _manual_tab} ->
        first_agent_tab_frame(ctx, HeadlessPort.prepare_await(ctx.port), deadline)

      {:error, :timeout} ->
        HeadlessPort.cancel_await(ctx.port, ref)
        flunk("No frame of the Agent tab was committed")
    end
  end

  defp conversation?(%{visible?: true, lifecycle: :conversation} = model, expected),
    do: Enum.all?(expected, fn {key, value} -> Map.get(model, key) == value end)

  defp conversation?(_model, _expected), do: false

  defp announce_background_session(ctx) do
    child =
      start_supervised!(
        {StubServer, messages: [{:user, "Inspect the file"}, {:assistant, "Child completed"}]}
      )

    handle = Handle.new(session_id: "journey-child", pid: child, task: "Inspect the file")
    send(ctx.editor, {:minga_event, :background_subagent_started, handle})
    _ = editor_state(ctx)
    handle
  end

  test "a restored workspace without a live session shows Unavailable and accepts a draft", %{
    tmp_dir: restored_dir
  } do
    assert :ok =
             Workspace.new_agent(41, "Saved journey", nil, restored_dir)
             |> Persistence.write(restored_dir)

    ctx = open_editor(restored_dir)
    send_gui_action(ctx, {:execute_command, "workspace_next"})

    assert %{visible?: true, lifecycle: :unavailable, prompt: ""} = agent_chat(ctx)

    send_keys_async(ctx, "iunfinished draft<Esc>")

    assert %{visible?: true, lifecycle: :unavailable, prompt: "unfinished draft"} =
             agent_chat(ctx)
  end
end
