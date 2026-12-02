defmodule MingaEditor.Journeys.AgentOpenTest do
  @moduledoc """
  Exercises real key dispatch through the committed semantic Agent chat frame.

  The test provider and shared warm model catalog do not exercise the first-open freeze in #3610. The shipping-app journey in #3644 owns that check.

  These journeys assert the first frame a timely Agent tab arrival commits. The production arrival budget (250 ms) is wall-clock time that a loaded CI runner can spend before the destination Session answers; the Editor then correctly commits an Unavailable frame first. `MingaEditor.Agent.ConcurrentSessionsTest` covers that timeout path. The Editors here use a generous budget so "timely" does not depend on runner load.
  """

  use Minga.Test.EditorCase, async: true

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

  setup %{tmp_dir: dir}, do: %{editor_ctx: open_editor(dir)}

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

  test "SPC a v opens an empty composer focused in Insert from an editor with only a file", %{
    editor_ctx: ctx
  } do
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

  test "SPC a S n opens a focused Insert composer", %{editor_ctx: ctx} do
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

  test "the frame for the final open key shows the starting composer before the session exists",
       %{editor_ctx: ctx} do
    assert %{visible?: true, lifecycle: :starting, prompt: "", input_focused?: true} =
             frame_after_open(ctx, "<SPC>aS", "n")

    assert %{visible?: true, lifecycle: :conversation} = await_conversation(ctx)
  end

  test "keys typed before the open edit the file and keys after it fill the starting draft",
       %{editor_ctx: ctx} do
    send_keys_async(ctx, "x<SPC>aSnearly draft")

    assert %{visible?: true, prompt: "early draft"} =
             await_conversation(ctx, prompt: "early draft")

    send_keys_async(ctx, "<Esc><SPC>av")

    assert Minga.Buffer.content(editor_state(ctx).workspace.buffers.active) ==
             " file open before Agent starts"
  end

  test "Ctrl+C and Escape both leave Replace mode in the composer", %{editor_ctx: ctx} do
    send_keys_async(ctx, "<SPC>aSnxyz<Esc>0Rab")
    assert %{prompt: "abz", prompt_vim_mode: 6, input_focused?: true} = agent_chat(ctx)

    send_keys_async(ctx, "<C-c>")
    assert %{prompt: "abz", prompt_vim_mode: 0, input_focused?: true} = agent_chat(ctx)

    send_keys_async(ctx, "Rc<Esc>")
    assert %{prompt: "abc", prompt_vim_mode: 0, input_focused?: true} = agent_chat(ctx)
  end

  test "keys immediately following SPC a S n appear in the new composer", %{editor_ctx: ctx} do
    send_keys_async(ctx, "<SPC>aSnmy draft")

    assert %{visible?: true, prompt: "my draft"} = agent_chat(ctx)
  end

  test "toggling to the file and back keeps the same draft", %{editor_ctx: ctx} do
    send_keys_async(ctx, "<SPC>avunfinished<Esc>")
    assert %{visible?: true, prompt: "unfinished"} = agent_chat(ctx)

    send_keys_async(ctx, "<SPC>av")
    refute match?(%{visible?: true}, agent_chat(ctx))

    send_keys_async(ctx, "<SPC>av")
    assert %{visible?: true, prompt: "unfinished"} = await_conversation(ctx, prompt: "unfinished")
  end

  # SPC TAB a retired with tabs (docs/design/keys.md); the command stays reachable by name.
  test "the next agent tab command from the file reopens the existing draft", %{editor_ctx: ctx} do
    send_keys_async(ctx, "<SPC>aSnexisting<Esc>")
    assert %{visible?: true, prompt: "existing"} = agent_chat(ctx)

    send_keys_async(ctx, "<SPC>av")
    refute match?(%{visible?: true}, agent_chat(ctx))

    send_gui_action(ctx, {:execute_command, "cycle_agent_tabs"})
    assert %{visible?: true, prompt: "existing"} = await_conversation(ctx, prompt: "existing")
  end

  test "workspace clicks, workspace navigation and Sessions restore the intended Agent draft", %{
    editor_ctx: ctx
  } do
    manual = Runtime.active_tab(editor_state(ctx).shell_runtime)
    send_keys_async(ctx, "<SPC>aSnarrival draft<Esc>")
    assert %{prompt: "arrival draft"} = await_conversation(ctx, prompt: "arrival draft")
    agent = Runtime.active_tab(editor_state(ctx).shell_runtime)
    assert agent.id != manual.id

    send_gui_action(ctx, {:execute_command, "workspace_goto_id:#{manual.group_id}"})
    refute match?(%{visible?: true}, agent_chat(ctx))

    # Any Editor render between a waiter and the click commits a frame of the old tab, so this waits for the
    # conversation instead of reading the first frame. The slow-Session test below owns the first-frame promise.
    send_gui_action(ctx, {:execute_command, "workspace_goto_id:#{agent.group_id}"})

    assert %{visible?: true, lifecycle: :conversation, prompt: "arrival draft"} =
             await_conversation(ctx, prompt: "arrival draft")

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
       %{editor_ctx: ctx} do
    manual = Runtime.active_tab(editor_state(ctx).shell_runtime)
    send_keys_async(ctx, "<SPC>aSnlate draft<Esc>")
    assert %{prompt: "late draft"} = await_conversation(ctx, prompt: "late draft")
    agent = Runtime.active_tab(editor_state(ctx).shell_runtime)

    send_gui_action(ctx, {:execute_command, "workspace_goto_id:#{manual.group_id}"})
    refute match?(%{visible?: true}, agent_chat(ctx))

    # The suspended Session stands in for a loaded runner. The production budget
    # would commit an Unavailable frame inside this window.
    :ok = :sys.suspend(agent.payload.session)

    send(
      ctx.editor,
      {:minga_input, {:gui_action, {:execute_command, "workspace_goto_id:#{agent.group_id}"}}}
    )

    # A render that beats the click commits a frame of the manual tab, and that is allowed. What must not appear
    # while the Session is held is any frame of the Agent tab: not Unavailable, and not a conversation.
    held_until =
      System.monotonic_time(:millisecond) + 2 * AgentConnection.default_arrival_budget_ms()

    assert [] = agent_tab_frames(ctx, held_until)
    refute match?(%{visible?: true}, agent_chat(ctx))

    frame = HeadlessPort.prepare_await(ctx.port)
    :ok = :sys.resume(agent.payload.session)

    assert %{lifecycle: :conversation, prompt: "late draft"} =
             first_agent_tab_frame(ctx, frame, System.monotonic_time(:millisecond) + 5_000)
  end

  test "quitting a file opened beside a conversation restores the Agent composer", %{
    editor_ctx: ctx,
    tmp_dir: dir
  } do
    send_keys_async(ctx, "<SPC>aSnwork in progress<Esc>")
    agent = Runtime.active_tab(editor_state(ctx).shell_runtime)
    path = Path.join(dir, "beside.txt")
    File.write!(path, "beside")
    send_keys_sync(ctx, ":e #{path}<CR>")

    # The file opens in the project's editor, outside the conversation's workspace, and remembers the conversation.
    editor = Runtime.active_tab(editor_state(ctx).shell_runtime)
    assert editor.id != agent.id
    assert editor.group_id == 0
    refute agent.group_id == 0
    refute match?(%{visible?: true}, agent_chat(ctx))

    # `:q` on the editor's only window goes back to the conversation instead of quitting Minga.
    send_keys_sync(ctx, ":q<CR>")

    assert %{visible?: true, lifecycle: :conversation, prompt: "work in progress"} =
             await_conversation(ctx, prompt: "work in progress")
  end

  test "only the file a conversation opened goes back to it; a file opened after it does not", %{
    editor_ctx: ctx,
    tmp_dir: dir
  } do
    send_keys_async(ctx, "<SPC>aSnwork in progress<Esc>")
    agent = Runtime.active_tab(editor_state(ctx).shell_runtime)
    beside = Path.join(dir, "beside.txt")
    later = Path.join(dir, "later.txt")
    File.write!(beside, "beside")
    File.write!(later, "later")

    send_keys_sync(ctx, ":e #{beside}<CR>")
    assert {:ok, agent.id} == MingaEditor.Commands.Agent.origin_conversation(editor_state(ctx))

    # `:e` from the editor shows another file in the same window, so `:q` there would quit, not go back.
    send_keys_sync(ctx, ":e #{later}<CR>")
    assert Minga.Buffer.file_path(editor_state(ctx).workspace.buffers.active) == later
    assert :none == MingaEditor.Commands.Agent.origin_conversation(editor_state(ctx))

    # Bringing back the file the conversation opened brings back the way back to it.
    send_keys_sync(ctx, ":e #{beside}<CR>")
    assert {:ok, agent.id} == MingaEditor.Commands.Agent.origin_conversation(editor_state(ctx))
  end

  test "selecting a background sub-agent opens its editable conversation", %{editor_ctx: ctx} do
    handle = announce_background_session(ctx)
    tabs = editor_state(ctx).shell_runtime.state.tab_bar
    child = TabBar.find_by_session(tabs, handle.pid)
    refute match?(%{visible?: true}, agent_chat(ctx))

    send_gui_action(ctx, {:execute_command, "workspace_goto_id:#{child.group_id}"})

    assert %{visible?: true, lifecycle: :conversation, prompt: ""} =
             await_conversation(ctx, prompt: "")
  end

  test "an authenticated remote arrival does not revive from queued events after disconnect", %{
    editor_ctx: ctx,
    tmp_dir: dir
  } do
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

    assert is_nil(Traditional.State.agent(editor_state(ctx).shell_runtime.state).pending_approval)
  end

  test "promoting an answered Inline Ask opens its Agent composer", %{editor_ctx: ctx} do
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
    tmp_dir: dir
  } do
    root = Path.join(dir, "pending-review")
    File.mkdir_p!(root)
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

  # Returns the first frame committed for `final_key`, after `prefix` has been handled.
  defp frame_after_open(ctx, prefix, final_key) do
    send_keys_async(ctx, prefix)
    frame = HeadlessPort.prepare_await(ctx.port)
    send_keys_async(ctx, final_key)
    assert {:ok, %{agent_chat: chat}} = HeadlessPort.collect_frame(frame)
    chat
  end

  # Waits for a committed frame showing a live conversation with `expected`
  # fields. A tab or workspace switch holds the previous committed frame until
  # the destination Session's ordered arrival capture crosses Ingest
  # (`MingaEditor.Agent.Arrival`), so the latest frame right after the switch
  # can still be the departed conversation; matching the expected draft waits
  # for the destination's own frame.
  defp await_conversation(ctx, expected \\ []),
    do: await_conversation(ctx, expected, System.monotonic_time(:millisecond) + 5_000)

  defp await_conversation(ctx, expected, deadline) do
    ref = HeadlessPort.prepare_await(ctx.port)
    model = agent_chat(ctx)

    if conversation?(model, expected) do
      model
    else
      timeout = max(deadline - System.monotonic_time(:millisecond), 0)

      case HeadlessPort.collect_frame(ref, timeout) do
        {:ok, _snapshot} ->
          await_conversation(ctx, expected, deadline)

        {:error, :timeout} ->
          flunk(
            "No committed Agent conversation matching #{inspect(expected)}; last model: #{inspect(model)}"
          )
      end
    end
  end

  # The Agent chat of every frame committed before `deadline` that shows the Agent tab. A waiter takes one frame, so
  # a frame can commit between two waiters; the caller reads the latest model afterwards to cover that gap.
  defp agent_tab_frames(ctx, deadline, seen \\ []) do
    ref = HeadlessPort.prepare_await(ctx.port)
    timeout = max(deadline - System.monotonic_time(:millisecond), 0)

    case HeadlessPort.collect_frame(ref, timeout) do
      {:ok, %{agent_chat: %{visible?: true} = chat}} ->
        agent_tab_frames(ctx, deadline, [chat | seen])

      {:ok, _manual_tab} ->
        agent_tab_frames(ctx, deadline, seen)

      {:error, :timeout} ->
        HeadlessPort.cancel_await(ctx.port, ref)
        Enum.reverse(seen)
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

  defp conversation?(%{lifecycle: :conversation} = model, expected),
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
    tmp_dir: dir
  } do
    restored_dir = Path.join(dir, "restored")
    File.mkdir_p!(restored_dir)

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
