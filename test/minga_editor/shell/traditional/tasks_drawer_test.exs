defmodule MingaEditor.Shell.Traditional.TasksDrawerTest do
  @moduledoc """
  The tasks drawer through the real Editor: `SPC a a` opens it, keys move and answer the selected task, `q` and `esc` close it, and one drawer shows at a time.
  """

  use Minga.Test.EditorCase, async: true

  alias Minga.RenderModel.UI.EmptyList
  alias Minga.RenderModel.UI.TasksDrawer
  alias Minga.Test.FakeTaskSession
  alias Minga.Test.Storyboard.Session, as: StoryboardSession
  alias Minga.Test.ScriptedProvider
  alias MingaAgent.{Event, Session, SessionManager, WorkingFolder}
  alias MingaEditor.Agent.{ConversationWorkflow, PromptBuffer, TaskReceipts, UIState}
  alias MingaEditor.Commands.AgentSession
  alias MingaEditor.State.Conversations

  defp drawer(ctx) do
    StoryboardSession.model(session(ctx)).ui.tasks_drawer
  end

  defp titles(%TasksDrawer{rows: rows}), do: Enum.map(rows, & &1.title)
  defp selected_title(model), do: TasksDrawer.selected(model).title

  setup do
    ctx = start_editor("hello world")
    {:ok, ctx: ctx}
  end

  test "SPC a a opens the drawer with the keyboard, needs-you first, and closes it again", %{
    ctx: ctx
  } do
    FakeTaskSession.start(ctx.editor, "Update the docs", :done)
    FakeTaskSession.start(ctx.editor, "Add tests for the classifier", :needs_you)
    FakeTaskSession.start(ctx.editor, "Show the plan limit", :working)

    refute drawer(ctx).visible?
    send_keys_sync(ctx, "<Space>aa")

    model = drawer(ctx)
    assert model.visible? and model.focused?

    assert titles(model) == [
             "Add tests for the classifier",
             "Show the plan limit",
             "Update the docs"
           ]

    assert %{state: :needs_you, detail: ["Create test/minga_agent/usage_limit_test.exs +86"]} =
             TasksDrawer.selected(model)

    assert model.counts == [needs_you: 1, working: 1, done: 1]

    send_keys_sync(ctx, "<Space>aa")
    refute drawer(ctx).visible?
  end

  for selection <- [:implicit, :remembered] do
    @tag :tmp_dir
    test "a background task that sorts first preserves the #{selection} row", %{tmp_dir: dir} do
      %{ctx: ctx, launch: launch, manager: manager} = task_editor(dir)
      FakeTaskSession.start(ctx.editor, "First finished task", :done)
      FakeTaskSession.start(ctx.editor, "Second finished task", :done)
      send_keys_sync(ctx, "<Space>aa")
      if unquote(selection) == :remembered, do: send_keys_sync(ctx, "j")

      goal = "Work on note.txt in the background"
      selected = TasksDrawer.selected(drawer(ctx)).id
      windows = editor_state(ctx).workspace.windows

      with_manager_paused(manager, fn ->
        assert {:ok, %{state: :starting}} = submit(ctx, launch, goal, 1)
        model = drawer(ctx)
        assert model.focused?
        assert [%{title: ^goal, state: :working} | _] = model.rows
        assert TasksDrawer.selected(model).id == selected
        assert editor_state(ctx).workspace.windows == windows
      end)

      assert_receive {:scripted_provider_prompt, provider, ^goal}, 5_000
      ScriptedProvider.continue(provider)
    end
  end

  @tag :tmp_dir
  test "a queued submit past its deadline creates no row or provider request", %{tmp_dir: dir} do
    %{ctx: ctx, launch: launch} = task_editor(dir)
    :ok = :sys.suspend(ctx.editor)

    request =
      try do
        deadline = System.monotonic_time(:millisecond) - 1

        :gen_server.send_request(
          ctx.editor,
          {:task_mcp_submit, launch, "Expired note.txt", submission_id(1), deadline}
        )
      after
        :ok = :sys.resume(ctx.editor)
      end

    assert {:reply, {:error, :submission_expired}} = :gen_server.receive_response(request, 5_000)
    send_keys_sync(ctx, "<Space>aa")
    assert drawer(ctx).rows == []

    assert {:ok, %{state: :starting}} = submit(ctx, launch, "Fresh note.txt", 1)
    assert_receive {:scripted_provider_prompt, provider, "Fresh note.txt"}, 5_000
    ScriptedProvider.continue(provider)
  end

  @tag :tmp_dir
  test "settling does not release capacity, but removing the live conversation does",
       %{tmp_dir: dir} do
    %{ctx: ctx, launch: launch, manager: manager} = task_editor(dir)
    fill_task_slots(ctx.editor)
    assert {:ok, %{handle: handle}} = submit(ctx, launch, "External note.txt", 1)
    assert_receive {:scripted_provider_prompt, provider, "External note.txt"}, 5_000

    state = editor_state(ctx)

    {session_id, _token} =
      Enum.find(state.agent_connection.task_receipts.live, fn {id, _} ->
        String.starts_with?(id, "session-")
      end)

    assert {:ok, %{session: session}} = Conversations.fetch(state, session_id)
    view = :sys.get_state(session).provider.opts[:project_view]
    :ok = Session.subscribe(session)
    ScriptedProvider.continue(provider)
    assert_receive {:agent_event, ^session, {:status_changed, :idle}}, 5_000

    assert {:ok, %{state: :done, handle: ^handle}} = submit(ctx, launch, "External note.txt", 1)
    assert {:error, :live_capacity} = submit(ctx, launch, "Second note.txt", 2)

    send_keys_sync(ctx, "<Space>aacordinary<CR>")
    assert_receive {:scripted_provider_prompt, ordinary, "ordinary"}, 5_000
    ScriptedProvider.continue(ordinary)

    view_down = Process.monitor(view.ref)
    assert :ok = SessionManager.stop_session_by_pid(manager, session)
    assert_receive {:DOWN, ^view_down, :process, _, :normal}, 5_000
    :sys.get_state(manager)
    assert {:ok, %{state: :starting}} = submit(ctx, launch, "Second note.txt", 2)
    assert_receive {:scripted_provider_prompt, after_release, "Second note.txt"}, 5_000
    ScriptedProvider.continue(after_release)
  end

  @tag :tmp_dir
  @tag capture_log: true
  test "repeated real startup refusals retire untouched conversations before reusing capacity",
       %{tmp_dir: dir} do
    %{ctx: ctx, launch: launch, manager: manager, children: children} = task_editor(dir, 1)
    {:ok, blocker} = DynamicSupervisor.start_child(children, {Agent, fn -> nil end})
    fill_task_slots(ctx.editor)
    original = editor_state(ctx).conversations

    for n <- 1..3 do
      {handle, down} =
        with_manager_paused(manager, fn ->
          assert {:ok, %{handle: handle, state: :starting}} =
                   submit(ctx, launch, "Read note.txt", n)

          start = pending_start(ctx)
          {handle, Process.monitor(start.project_view.ref)}
        end)

      assert_receive {:DOWN, ^down, :process, _, :normal}, 5_000
      assert {:ok, %{state: :failed}} = GenServer.call(ctx.editor, {:task_mcp_read, handle})
      assert editor_state(ctx).conversations == original
    end

    :ok = DynamicSupervisor.terminate_child(children, blocker)
    assert {:ok, %{state: :starting}} = submit(ctx, launch, "Read note.txt", 4)
    assert_receive {:scripted_provider_prompt, provider, "Read note.txt"}, 5_000
    ScriptedProvider.continue(provider)
  end

  @tag :tmp_dir
  @tag capture_log: true
  test "a real startup refusal keeps the user's draft charged and its retry available",
       %{tmp_dir: dir} do
    %{ctx: ctx, launch: launch, manager: manager, children: children} = task_editor(dir, 1)
    {:ok, _blocker} = DynamicSupervisor.start_child(children, {Agent, fn -> nil end})
    fill_task_slots(ctx.editor)

    {handle, id, down} =
      with_manager_paused(manager, fn ->
        assert {:ok, %{handle: handle, state: :starting}} =
                 submit(ctx, launch, "Read note.txt", 1)

        start = pending_start(ctx)
        id = start.workspace
        :sys.replace_state(ctx.editor, &ConversationWorkflow.open(&1, id))
        prompt = editor_state(ctx).workspace.agent_ui.panel.prompt_buffer
        :ok = Minga.Buffer.replace_content(prompt, "My unsent note.txt draft", :user)
        :sys.replace_state(ctx.editor, &ConversationWorkflow.close_visible/1)
        {handle, id, Process.monitor(start.project_view.ref)}
      end)

    assert_receive {:DOWN, ^down, :process, _, :normal}, 5_000
    assert {:ok, %{state: :failed}} = GenServer.call(ctx.editor, {:task_mcp_read, handle})
    assert {:error, :live_capacity} = submit(ctx, launch, "Another note.txt task", 2)
    assert {:ok, %{ui: ui}} = Conversations.fetch(editor_state(ctx), id)
    assert PromptBuffer.prompt_text(ui) == "My unsent note.txt draft"
    assert UIState.start_remedy(ui) == :retry

    retry_down =
      with_manager_paused(manager, fn ->
        :sys.replace_state(ctx.editor, fn state ->
          state |> ConversationWorkflow.open(id) |> AgentSession.retry_start()
        end)

        retry = pending_start(ctx)
        assert retry.workspace == id
        Process.monitor(retry.project_view.ref)
      end)

    assert_receive {:DOWN, ^retry_down, :process, _, :normal}, 5_000

    assert PromptBuffer.prompt_text(editor_state(ctx).workspace.agent_ui) ==
             "My unsent note.txt draft"

    assert {:error, :live_capacity} = submit(ctx, launch, "Another note.txt task", 2)
  end

  @tag :tmp_dir
  @tag capture_log: true
  test "an untouched timed-out start only reuses capacity after its late session is removed",
       %{tmp_dir: dir} do
    %{ctx: ctx, launch: launch, manager: manager} = task_editor(dir)
    fill_task_slots(ctx.editor)

    {id, down} =
      with_manager_paused(manager, fn ->
        assert {:ok, %{handle: handle}} = submit(ctx, launch, "Late note.txt", 1)
        start = pending_start(ctx)
        send(ctx.editor, {:agent_session_start_timeout, start.token})
        assert {:ok, %{state: :failed}} = GenServer.call(ctx.editor, {:task_mcp_read, handle})
        assert {:error, :live_capacity} = submit(ctx, launch, "Fresh note.txt", 2)
        {start.workspace, Process.monitor(start.project_view.ref)}
      end)

    assert_receive {:DOWN, ^down, :process, _, :normal}, 5_000
    :sys.get_state(manager)
    assert :error = Conversations.fetch(editor_state(ctx), id)
    assert {:ok, %{state: :starting}} = submit(ctx, launch, "Fresh note.txt", 2)
    assert_receive {:scripted_provider_prompt, provider, "Fresh note.txt"}, 5_000
    ScriptedProvider.continue(provider)
  end

  defp with_manager_paused(manager, operation) do
    :ok = :sys.suspend(manager)

    try do
      operation.()
    after
      :ok = :sys.resume(manager)
    end
  end

  defp pending_start(ctx) do
    [start] = Map.values(editor_state(ctx).agent_connection.session_starts)
    start
  end

  defp fill_task_slots(editor) do
    :sys.replace_state(editor, fn state ->
      receipts =
        Enum.reduce(1..159, state.agent_connection.task_receipts, fn n, receipts ->
          {:ok, receipts} = TaskReceipts.reserve_live(receipts, "held-#{n}")
          receipts
        end)

      MingaEditor.State.put_task_receipts(state, receipts)
    end)
  end

  defp task_editor(dir, max_children \\ :infinity) do
    children =
      start_supervised!({DynamicSupervisor, strategy: :one_for_one, max_children: max_children})

    manager = start_supervised!({SessionManager, name: nil, session_supervisor: children})
    {:ok, root} = Minga.Project.Root.canonical_path(dir)
    File.write!(Path.join(root, "mix.exs"), "")
    path = Path.join(root, "note.txt")
    File.write!(path, "a disposable note\n")
    launch = root |> WorkingFolder.at() |> WorkingFolder.pin_launch()
    script = [{:event, %Event.AgentStart{}}, :wait_for_continue, {:event, %Event.AgentEnd{}}]

    ctx =
      start_editor("a disposable note\n",
        file_path: path,
        project_root: root,
        session_dir: Path.join(root, "records"),
        agent_session_manager: manager,
        agent_provider_module: ScriptedProvider,
        agent_provider_opts: ScriptedProvider.script(script)
      )

    %{ctx: ctx, launch: launch, manager: manager, children: children}
  end

  defp submit(ctx, launch, goal, id) do
    GenServer.call(
      ctx.editor,
      {:task_mcp_submit, launch, goal, submission_id(id),
       System.monotonic_time(:millisecond) + 5_000}
    )
  end

  defp submission_id(n),
    do: "aabbccdd-0000-4000-8000-" <> String.pad_leading(Integer.to_string(n), 12, "0")

  test "y answers the selected task's approval through its session; keys never reach the file", %{
    ctx: ctx
  } do
    FakeTaskSession.start(ctx.editor, "Show the plan limit", :working)
    asking = FakeTaskSession.start(ctx.editor, "Add tests", :needs_you, observer: self())

    send_keys_sync(ctx, "<Space>aa")
    send_keys_sync(ctx, "j")
    assert selected_title(drawer(ctx)) == "Show the plan limit"
    send_keys_sync(ctx, "k")
    send_keys_sync(ctx, "x")
    send_keys_sync(ctx, "y")

    assert_receive {:fake_task_answered, ^asking, :approve}
    assert buffer_content(ctx) == "hello world"
    refute Enum.any?(drawer(ctx).rows, &(&1.state == :needs_you))
  end

  for {key, decision} <- [{"a", :approve_session}, {"t", :approve_turn}, {"n", :reject}] do
    test "#{key} answers with #{decision}", %{ctx: ctx} do
      asking = FakeTaskSession.start(ctx.editor, "Add tests", :needs_you, observer: self())
      send_keys_sync(ctx, "<Space>aa")
      send_keys_sync(ctx, unquote(key))
      assert_receive {:fake_task_answered, ^asking, unquote(decision)}
    end
  end

  test "an answer key held with Control or Alt answers nothing", %{ctx: ctx} do
    FakeTaskSession.start(ctx.editor, "Add tests", :needs_you, observer: self())
    send_keys_sync(ctx, "<Space>aa")
    send_keys_sync(ctx, "<C-y>")
    # Alt (0x04) held with n, as the frontends send it.
    send(ctx.editor, {:minga_input, {:key_press, ?n, 0x04}})
    _ = drawer(ctx)

    refute_received {:fake_task_answered, _pid, _decision}
    assert TasksDrawer.selected(drawer(ctx)).state == :needs_you
  end

  test "a first message still admitting shows as a working task, named by its session's first goal",
       %{ctx: ctx} do
    opened = FakeTaskSession.start(ctx.editor, "An opened conversation", :opened)

    # Admission (#4347): the session reports a working turn before the provider has counted its prefix,
    # and announces the first goal when the turn starts; the send's answer names nothing.
    send(ctx.editor, {:agent_event, opened, {:status_changed, :thinking}})
    send(ctx.editor, {:agent_event, opened, {:title_changed, "Add tests"}})
    send_keys_sync(ctx, "<Space>aa")

    assert %{title: "Add tests", state: :working} = TasksDrawer.selected(drawer(ctx))
  end

  test "esc closes the drawer and leaves the request pending", %{ctx: ctx} do
    FakeTaskSession.start(ctx.editor, "Add tests", :needs_you, observer: self())
    send_keys_sync(ctx, "<Space>aa")
    send_keys_sync(ctx, "<Esc>")

    refute drawer(ctx).visible?
    refute_received {:fake_task_answered, _pid, _decision}

    send_keys_sync(ctx, "<Space>aa")
    assert TasksDrawer.selected(drawer(ctx)).state == :needs_you
  end

  test "a click on a row's action answers that row's task, wherever the selection is", %{ctx: ctx} do
    asking = FakeTaskSession.start(ctx.editor, "Add tests", :needs_you, observer: self())
    FakeTaskSession.start(ctx.editor, "Docs", :done)
    send_keys_sync(ctx, "<Space>aa")
    send_keys_sync(ctx, "j")

    row = Enum.find(drawer(ctx).rows, &(&1.state == :needs_you))
    send_gui_action(ctx, {:tasks_drawer_action, row.id, "y"})

    assert_receive {:fake_task_answered, ^asking, :approve}
  end

  for {keys, title} <- [{"<Space>bm", "Messages"}, {"<Space>bW", "Warnings"}] do
    test "Tasks covers #{title} by name and q reoffers it with focus", %{ctx: ctx} do
      title = unquote(title)

      for text <- ["Older output to keep reading", "Newer output to keep selected"] do
        Minga.Events.broadcast(
          :log_message,
          %Minga.Events.LogMessageEvent{text: text, level: :warning},
          ctx.events_registry
        )
      end

      entries = message_store_entries(ctx)
      anchor = Enum.find(entries, &(&1.text == "Older output to keep reading")).id
      selected = Enum.find(entries, &(&1.text == "Newer output to keep selected")).id
      send_keys_sync(ctx, unquote(keys))

      assert %{title: ^title, focused: true, offer: old_offer, stream_instance: stream} =
               output_drawer(ctx)

      send_gui_action(ctx, {:output_drawer_action, old_offer, stream, {:viewport, anchor, 0}})
      send_keys_sync(ctx, "H")

      assert %{anchor_id: ^anchor, follow: false} = output_drawer(ctx)

      send_gui_action(ctx, {:output_drawer_action, old_offer, stream, {:select, selected}})

      assert %{anchor_id: ^anchor, selected_id: ^selected, follow: false} = output_drawer(ctx)

      send_keys_sync(ctx, "<Space>aa")
      assert %{visible?: true, focused?: true, note: note} = drawer(ctx)
      assert note == "#{title} hidden · q returns"
      assert output_drawer(ctx) == nil

      send_keys_sync(ctx, "q")
      refute drawer(ctx).visible?

      assert %{
               title: ^title,
               focused: true,
               offer: new_offer,
               anchor_id: ^anchor,
               selected_id: ^selected,
               follow: false
             } = output_drawer(ctx)

      refute new_offer == old_offer

      send_gui_action(ctx, {:output_drawer_action, old_offer, stream, :close})
      assert %{offer: ^new_offer, focused: true} = output_drawer(ctx)
    end
  end

  test "Tasks names covered Diagnostics and restores the same offer with focus", %{ctx: ctx} do
    send_keys_sync(ctx, "<Space>cx")
    assert %{offer: offer, focused?: true} = diagnostics_drawer(ctx)
    assert offer > 0

    send_keys_sync(ctx, "<Space>aa")
    assert %{visible?: true, focused?: true, note: "Diagnostics hidden · q returns"} = drawer(ctx)
    assert diagnostics_drawer(ctx).offer == 0

    send_keys_sync(ctx, "q")
    refute drawer(ctx).visible?
    assert %{offer: ^offer, focused?: true} = diagnostics_drawer(ctx)
  end

  test "an empty drawer says no one's at the table yet, offers New task first, and closes", %{
    ctx: ctx
  } do
    send_keys_sync(ctx, "<Space>aa")

    assert %TasksDrawer{
             visible?: true,
             rows: [],
             empty: %EmptyList{
               title: "No one's at the table yet.",
               selected: 0,
               actions: [
                 %EmptyList.Action{id: "agent_new_task", key: "c", label: "New task"},
                 %EmptyList.Action{id: "agent_session_history", key: "SPC a S h"}
               ]
             }
           } = drawer(ctx)

    send_keys_sync(ctx, "q")
    refute drawer(ctx).visible?
  end

  test "a drawer with tasks has no empty state", %{ctx: ctx} do
    FakeTaskSession.start(ctx.editor, "Docs", :done)
    send_keys_sync(ctx, "<Space>aa")
    assert %TasksDrawer{empty: nil, rows: [_row]} = drawer(ctx)
  end

  test "in the empty drawer j and k move between next steps and enter runs the selected one", %{
    ctx: ctx
  } do
    send_keys_sync(ctx, "<Space>aa")
    send_keys_sync(ctx, "j")
    assert drawer(ctx).empty.selected == 1
    send_keys_sync(ctx, "j")
    assert drawer(ctx).empty.selected == 1
    send_keys_sync(ctx, "k")
    assert drawer(ctx).empty.selected == 0

    send_keys_sync(ctx, "<CR>")
    assert StoryboardSession.model(session(ctx)).minibuffer_prompt =~ "New task ›"
  end

  test "Return runs New task after the last selected task disappears", %{ctx: ctx} do
    task = FakeTaskSession.start(ctx.editor, "Review docs", :done)
    send_keys_sync(ctx, "<Space>aa")
    assert [%{id: row}] = drawer(ctx).rows
    send_gui_action(ctx, {:tasks_drawer_action, row, "select"})

    :sys.replace_state(ctx.editor, &MingaEditor.State.forget_agent_task(&1, task))
    assert %TasksDrawer{visible?: true, rows: [], empty: %EmptyList{selected: 0}} = drawer(ctx)

    send_keys_sync(ctx, "<CR>")
    assert StoryboardSession.model(session(ctx)).minibuffer_prompt =~ "New task ›"
  end

  test "an open conversation that was never prompted is not a task, so the drawer stays empty", %{
    ctx: ctx
  } do
    FakeTaskSession.start(ctx.editor, "unused", :opened)
    send_keys_sync(ctx, "<Space>aa")
    assert %TasksDrawer{visible?: true, rows: [], counts: [], empty: %EmptyList{}} = drawer(ctx)
  end

  defp diagnostics_drawer(ctx), do: StoryboardSession.model(session(ctx)).ui.diagnostics_drawer

  describe "row actions" do
    test "= shows the request's diff, which still answers it; esc steps back to the list", %{
      ctx: ctx
    } do
      asking = FakeTaskSession.start(ctx.editor, "Add tests", :needs_you, observer: self())
      send_keys_sync(ctx, "<Space>aa")
      send_keys_sync(ctx, "=")

      model = drawer(ctx)
      assert model.view == :diff
      assert model.view_title =~ "Create test/minga_agent/usage_limit_test.exs +86"
      assert model.view_lines == ["+ defmodule MingaAgent.UsageLimitTest do"]

      send_keys_sync(ctx, "<Esc>")
      assert drawer(ctx).view == :list and drawer(ctx).visible?

      send_keys_sync(ctx, "=")
      send_keys_sync(ctx, "t")
      assert_receive {:fake_task_answered, ^asking, :approve_turn}
      assert drawer(ctx).view == :list
    end

    test "o shows a failed task's output and r retries it from there", %{ctx: ctx} do
      failed =
        FakeTaskSession.start(ctx.editor, "Run the session tests", :failed, observer: self())

      send_keys_sync(ctx, "<Space>aa")
      send_keys_sync(ctx, "o")

      model = drawer(ctx)
      assert model.view == :output
      assert "$ shell" in model.view_lines
      assert "Test run crashed" in model.view_lines

      send_keys_sync(ctx, "r")
      assert_receive {:fake_task_continued, ^failed}
      assert drawer(ctx).view == :list
    end

    test "x asks before stopping; n keeps the task running and y stops that exact turn", %{
      ctx: ctx
    } do
      working = FakeTaskSession.start(ctx.editor, "Plan limit", :working, observer: self())
      send_keys_sync(ctx, "<Space>aa")
      send_keys_sync(ctx, "x")
      assert drawer(ctx).prompt =~ "Stop “Plan limit”?"

      send_keys_sync(ctx, "n")
      assert drawer(ctx).prompt == ""
      refute_received {:fake_task_stopped, _pid, _target}

      send_keys_sync(ctx, "x")
      send_keys_sync(ctx, "y")
      assert_receive {:fake_task_stopped, ^working, {"fake", "request-1"}}
      assert TasksDrawer.selected(drawer(ctx)).state == :stopped
    end

    test "r on a waiting task retries now", %{ctx: ctx} do
      waiting = FakeTaskSession.start(ctx.editor, "Picker sources", :waiting, observer: self())
      send_keys_sync(ctx, "<Space>aa")
      send_keys_sync(ctx, "r")
      assert_receive {:fake_task_continued, ^waiting}
    end

    test "a stopped task offers Continue, and r continues it", %{ctx: ctx} do
      stopped = FakeTaskSession.start(ctx.editor, "Queue buffer", :stopped, observer: self())
      send_keys_sync(ctx, "<Space>aa")

      assert %{state: :stopped, words: "Stopped", actions: [{"r", "Continue"}, {"o", "Output"}]} =
               TasksDrawer.selected(drawer(ctx))

      send_keys_sync(ctx, "r")
      assert_receive {:fake_task_continued, ^stopped}
    end

    test "New task gets the keyboard and cancel restores the selected task and hints", %{ctx: ctx} do
      FakeTaskSession.start(ctx.editor, "Add tests", :needs_you)
      FakeTaskSession.start(ctx.editor, "Update the docs", :needs_you)
      send_keys_sync(ctx, "<Space>aa")
      initial_id = TasksDrawer.selected(drawer(ctx)).id
      send_keys_sync(ctx, "j")

      assert %TasksDrawer{focused?: true, hints: [_ | _] = hints} = before = drawer(ctx)
      assert %{id: id, state: :needs_you} = TasksDrawer.selected(before)
      refute id == initial_id

      send_keys_sync(ctx, "cy")

      assert minibuffer(ctx) =~ "New task › y"
      assert %TasksDrawer{visible?: true, focused?: false, hints: []} = pending = drawer(ctx)
      assert %{id: ^id, state: :needs_you} = TasksDrawer.selected(pending)

      send_keys_sync(ctx, "<Esc>")

      refute minibuffer(ctx) =~ "New task ›"
      assert %TasksDrawer{visible?: true, focused?: true, hints: ^hints} = restored = drawer(ctx)
      assert %{id: ^id, state: :needs_you} = TasksDrawer.selected(restored)
    end

    test "letters are ignored while a drawer that opened on its own is arming", %{ctx: ctx} do
      asking = FakeTaskSession.start(ctx.editor, "Add tests", :needs_you, observer: self())

      :sys.replace_state(
        ctx.editor,
        &MingaEditor.Shell.Traditional.TasksDrawerWorkflow.open_on(&1, asking)
      )

      send_keys_sync(ctx, "y")
      refute_received {:fake_task_answered, _pid, _decision}
    end
  end

  describe "acting on the task you saw" do
    test "a key on a selected row that went away answers nothing", %{ctx: ctx} do
      first = FakeTaskSession.start(ctx.editor, "First", :needs_you, observer: self())
      second = FakeTaskSession.start(ctx.editor, "Second", :needs_you, observer: self())
      send_keys_sync(ctx, "<Space>aa")
      send_keys_sync(ctx, "j")
      gone = TasksDrawer.selected(drawer(ctx))

      [vanishing, _other] = if gone.title == "Second", do: [second, first], else: [first, second]

      send(
        ctx.editor,
        {:minga_event, :agent_session_stopped,
         %MingaAgent.SessionManager.SessionStoppedEvent{
           session_id: "s",
           pid: vanishing,
           reason: :normal
         }}
      )

      send_keys_sync(ctx, "y")
      refute_received {:fake_task_answered, _pid, _decision}
    end

    test "a click on a row that went away does nothing", %{ctx: ctx} do
      FakeTaskSession.start(ctx.editor, "Asking", :needs_you, observer: self())
      send_keys_sync(ctx, "<Space>aa")
      send_gui_action(ctx, {:tasks_drawer_action, "t999", "y"})
      refute_received {:fake_task_answered, _pid, _decision}
    end

    test "a click on another row leaves a pending stop unanswered", %{ctx: ctx} do
      FakeTaskSession.start(ctx.editor, "Working", :working, observer: self())
      asking = FakeTaskSession.start(ctx.editor, "Asking", :needs_you, observer: self())
      send_keys_sync(ctx, "<Space>aa")
      send_keys_sync(ctx, "j")
      send_keys_sync(ctx, "x")
      assert drawer(ctx).prompt =~ "Stop “Working”?"

      row = Enum.find(drawer(ctx).rows, &(&1.state == :needs_you))
      send_gui_action(ctx, {:tasks_drawer_action, row.id, "y"})

      assert_receive {:fake_task_answered, ^asking, :approve}
      refute_received {:fake_task_stopped, _pid, _target}
      assert drawer(ctx).prompt == ""
    end

    test "y stops the turn the task showed when you pressed x", %{ctx: ctx} do
      working = FakeTaskSession.start(ctx.editor, "Working", :working, observer: self())
      send_keys_sync(ctx, "<Space>aa")
      send_keys_sync(ctx, "x")
      send(ctx.editor, {:agent_event, working, {:stop_target_changed, {"fake", "request-2"}}})
      send_keys_sync(ctx, "y")
      assert_receive {:fake_task_stopped, ^working, {"fake", "request-1"}}
    end
  end

  describe "a click on a needs-you alert" do
    # The suite turns agent alerts off globally; this editor reads its own options, with the terminal bell on.
    defp alerting_editor do
      options = start_supervised!({Minga.Config.Options, name: nil}, id: make_ref())
      {:ok, _} = Minga.Config.Options.set(options, :agent_notify_terminal, :bell)
      ctx = start_editor("hello world", options_server: options)
      Minga.Events.subscribe(:agent_desktop_notification, registry: ctx.events_registry)
      send(ctx.editor, {:minga_input, {:frontend_foreground, :background}})
      ctx
    end

    test "opens the drawer with the keyboard on that alert's task, and answers nothing" do
      ctx = alerting_editor()
      first = FakeTaskSession.start(ctx.editor, "First", :needs_you, observer: self())

      assert_receive {:minga_event, :agent_desktop_notification,
                      %{kind: :needs_you, id: id, owner: ^first}}

      # The newer task sorts first, so landing on "First" is the alert's identity, not the drawer's default.
      FakeTaskSession.start(ctx.editor, "Second", :needs_you, observer: self())
      assert_receive {:minga_event, :agent_desktop_notification, %{kind: :needs_you}}
      send_keys_sync(ctx, "<Space>aa")
      assert selected_title(drawer(ctx)) == "Second"
      send_keys_sync(ctx, "<Space>aa")

      send_gui_action(ctx, {:agent_notification_open, id})

      model = drawer(ctx)
      assert model.visible? and model.focused?
      assert selected_title(model) == "First"
      refute_received {:fake_task_answered, _pid, _decision}

      # The drawer opened on its own, so a letter typed right after the click answers nothing.
      send_keys_sync(ctx, "y")
      refute_received {:fake_task_answered, _pid, _decision}
    end

    test "an alert answered elsewhere lands on its task as it is now" do
      ctx = alerting_editor()
      asking = FakeTaskSession.start(ctx.editor, "Asking", :needs_you, observer: self())
      FakeTaskSession.start(ctx.editor, "Other", :needs_you)

      assert_receive {:minga_event, :agent_desktop_notification,
                      %{kind: :needs_you, id: id, owner: ^asking}}

      approval = FakeTaskSession.approval(asking)
      send(ctx.editor, {:agent_event, asking, {:approval_resolved, approval.target, :approve}})
      assert_receive {:minga_event, :agent_desktop_notification, %{kind: :withdrawn, id: ^id}}

      send_gui_action(ctx, {:agent_notification_open, id})

      model = drawer(ctx)
      assert model.visible?
      assert %{title: "Asking"} = selected = TasksDrawer.selected(model)
      refute selected.state == :needs_you
      refute_received {:fake_task_answered, _pid, _decision}
    end

    test "an alert Minga no longer knows opens the drawer on the first task that needs you" do
      ctx = alerting_editor()
      FakeTaskSession.start(ctx.editor, "Done", :done)
      FakeTaskSession.start(ctx.editor, "Asking", :needs_you)

      send_gui_action(ctx, {:agent_notification_open, <<7::128>>})

      model = drawer(ctx)
      assert model.visible? and model.focused?
      assert selected_title(model) == "Asking"
    end
  end

  describe "the keyboard comes back" do
    test "ctrl-g gives the keyboard back to the window and the drawer stays on screen", %{
      ctx: ctx
    } do
      send_keys_sync(ctx, "<Space>aa")
      send_key_sync(ctx, 7, 0)
      model = drawer(ctx)
      assert model.visible?
      refute model.focused?
      send_keys_sync(ctx, "x")
      assert buffer_content(ctx) == "ello world"
    end

    test "clicking a row from Insert leaves Insert first, so letters act on the drawer", %{
      ctx: ctx
    } do
      FakeTaskSession.start(ctx.editor, "Asking", :needs_you)
      send_keys_sync(ctx, "<Space>aa")
      row = TasksDrawer.selected(drawer(ctx))
      send_key_sync(ctx, 7, 0)
      send_keys_sync(ctx, "i")
      assert editor_mode(ctx) == :insert

      send_gui_action(ctx, {:tasks_drawer_action, row.id, "select"})

      assert editor_mode(ctx) == :normal
      assert drawer(ctx).focused?
      send_keys_sync(ctx, "x")
      assert buffer_content(ctx) == "hello world"
    end

    test "clicking the drawer's empty space from Insert gives it the keyboard and keeps the selection",
         %{
           ctx: ctx
         } do
      FakeTaskSession.start(ctx.editor, "Asking", :needs_you)
      FakeTaskSession.start(ctx.editor, "Docs", :done)
      send_keys_sync(ctx, "<Space>aa")
      send_keys_sync(ctx, "j")
      send_key_sync(ctx, 7, 0)
      send_keys_sync(ctx, "i")
      assert editor_mode(ctx) == :insert

      send_gui_action(ctx, {:tasks_drawer_action, "", "focus"})

      assert editor_mode(ctx) == :normal
      assert drawer(ctx).focused?
      assert selected_title(drawer(ctx)) == "Docs"
      send_keys_sync(ctx, "k")
      assert selected_title(drawer(ctx)) == "Asking"
      assert buffer_content(ctx) == "hello world"
    end

    test "a focus click with no drawer on screen does nothing", %{ctx: ctx} do
      send_keys_sync(ctx, "i")
      send_gui_action(ctx, {:tasks_drawer_action, "", "focus"})
      assert editor_mode(ctx) == :insert
      refute drawer(ctx).visible?
    end
  end

  describe "opening lands on the task that needs you" do
    test "a drawer opened again starts on the first needs-you row, not the row left selected", %{
      ctx: ctx
    } do
      FakeTaskSession.start(ctx.editor, "Docs", :done)
      send_keys_sync(ctx, "<Space>aa")
      assert selected_title(drawer(ctx)) == "Docs"
      send_keys_sync(ctx, "q")

      FakeTaskSession.start(ctx.editor, "Asking", :needs_you)
      send_keys_sync(ctx, "<Space>aa")
      assert selected_title(drawer(ctx)) == "Asking"
    end

    test "a drawer on screen that takes the keyboard back keeps its selection", %{ctx: ctx} do
      FakeTaskSession.start(ctx.editor, "Asking", :needs_you)
      FakeTaskSession.start(ctx.editor, "Docs", :done)
      send_keys_sync(ctx, "<Space>aa")
      send_keys_sync(ctx, "j")
      send_key_sync(ctx, 7, 0)
      refute drawer(ctx).focused?

      send_keys_sync(ctx, "<Space>aa")
      assert drawer(ctx).focused?
      assert selected_title(drawer(ctx)) == "Docs"
    end
  end

  test "]h and [h step between runs of changed lines" do
    lines = [" keep", "+ one", "+ two", " keep", "- three", " keep"]
    assert MingaEditor.Shell.Traditional.TasksDrawerWorkflow.change_starts(lines) == [1, 4]
  end

  defp session(ctx),
    do: %StoryboardSession{ctx: ctx, root: "", file: "", home_window: 0, child_id: make_ref()}
end
