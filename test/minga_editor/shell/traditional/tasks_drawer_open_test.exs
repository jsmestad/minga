defmodule MingaEditor.Shell.Traditional.TasksDrawerOpenTest do
  @moduledoc """
  Where the drawer's ↩ and i take you: the exact conversation comes to the front and the drawer lets go of the keyboard.
  """

  use ExUnit.Case, async: true

  alias Minga.Frontend.Adapter.GUI.TasksDrawerEncoder
  alias Minga.Protocol.Opcodes
  alias MingaAgent.Event.ToolStart
  alias MingaAgent.Session.{ConnectionSnapshot, ConnectionTarget}
  alias MingaAgent.ToolApproval.{Preview, Public, Target}
  alias MingaEditor.Agent.ConversationWorkflow
  alias MingaEditor.Agent.TaskWorkflow
  alias MingaEditor.Agent.UIState
  alias MingaEditor.Frontend.Protocol.GUI
  alias MingaEditor.RenderModel.UI.TasksDrawerBuilder
  alias MingaEditor.Shell.Traditional.Drawers
  alias MingaEditor.Shell.Traditional.NoticeWorkflow
  alias MingaEditor.Shell.Traditional.State, as: TraditionalState
  alias MingaEditor.Shell.Traditional.TasksDrawerWorkflow
  alias MingaEditor.State.{Conversation, Conversations, Windows}
  alias Minga.Test.ScopedInputHelpers

  defp state_with_task(events) do
    {state, session, _file} = ScopedInputHelpers.activated_agent_state()
    id = Conversations.focused_id(state)
    state = ConversationWorkflow.close_visible(state)

    state =
      Enum.reduce(
        [{:title_changed, "Add tests"} | events],
        TaskWorkflow.follow(state, session, session_id: id),
        &TaskWorkflow.observe(&2, session, &1)
      )

    {TasksDrawerWorkflow.open(state), id}
  end

  defp drawers(state), do: TraditionalState.drawers(state.shell_runtime.state)

  test "↩ on a working task brings its conversation to the front and closes the drawer" do
    {state, id} = state_with_task([{:status_changed, :thinking}])
    source = Windows.active_struct(state.workspace.windows)
    refute Windows.find_conversation(state.workspace.windows, id)

    state = TasksDrawerWorkflow.run(state, :tasks_open)

    assert Conversations.focused_id(state) == id
    assert {:ok, %{content: content}} = Windows.fetch(state.workspace.windows, source.id)
    assert content == source.content
    refute Drawers.showing?(drawers(state), :tasks)
    refute TasksDrawerWorkflow.focused?(state)
  end

  test "the only action for an oversized approval opens its actual conversation" do
    path = String.duplicate("tool argument ", 7_000)

    approval =
      Public.new(
        Target.new("session", "request", "call"),
        "write_file",
        %{"path" => path},
        Preview.new(:target, path, [])
      )

    {state, id} = state_with_task([{:approval_pending, approval}])
    [row] = TasksDrawerBuilder.row_ids(state.agent_connection.tasks)
    selected = TasksDrawerWorkflow.select(state, row)

    model =
      TasksDrawerBuilder.build(selected.agent_connection.tasks, drawers(selected), 0, true, nil)

    assert [%{id: ^row, actions: [{action, "Open conversation"}], approval_offer: 0}] = model.rows

    opened = TasksDrawerWorkflow.click(selected, row, action)

    assert Conversations.focused_id(opened) == id
    assert Windows.find_conversation(opened.workspace.windows, id)
    refute Drawers.showing?(drawers(opened), :tasks)
  end

  test "i inspects a task by opening its conversation" do
    {state, id} = state_with_task([{:status_changed, :thinking}])

    state = TasksDrawerWorkflow.run(state, :tasks_inspect)

    assert Conversations.focused_id(state) == id
    refute Drawers.showing?(drawers(state), :tasks)
  end

  test "Inspect reports a missing parent conversation without leaving the drawer" do
    state = unplaced_child()
    row = child_row(state, "Audit the previous draft")
    next = TasksDrawerWorkflow.click(state, row, "i")

    assert TasksDrawerWorkflow.focused?(next)
    assert next.workspace.windows == state.workspace.windows
    assert NoticeWorkflow.message(next) =~ "parent conversation in this window"
  end

  test "a delayed Inspect click cannot act on a new child after the old row disappears" do
    state = unplaced_child()
    vanished = child_row(state, "Audit the previous draft")

    state =
      state
      |> connect("new-record")
      |> observe_child("Audit the previous draft")

    replacement = child_row(state, "Audit the previous draft")
    assert replacement != vanished
    state = TasksDrawerWorkflow.select(state, replacement)

    next = TasksDrawerWorkflow.click(state, vanished, "i")
    assert TasksDrawerWorkflow.focused?(next)
    assert NoticeWorkflow.message(next) == NoticeWorkflow.message(state)
    assert drawers(next).selected == replacement
  end

  test "the drawer and click wire preserve a child whose provider call id is too long for a row id" do
    call = String.duplicate("x", 512)
    state = unplaced_child(call)

    model =
      TasksDrawerBuilder.build(
        state.agent_connection.tasks,
        drawers(state),
        System.os_time(:millisecond),
        true,
        TraditionalState.tasks_cover_title(state.shell_runtime.state)
      )

    [%{depth: 0}, %{depth: 1, id: row, actions: [{"i", "Inspect"}]}] = model.rows
    size = byte_size(row)
    assert size <= 255

    assert :binary.match(TasksDrawerEncoder.encode_command(model), <<size, row::binary>>) !=
             :nomatch

    assert {:ok, {:tasks_drawer_action, {:click, ^row, "i"}, {0, false}}} =
             GUI.decode_gui_action(
               Opcodes.gui_action_tasks_drawer_action(),
               <<0, 0::64, size, row::binary, 1, "i">>
             )

    assert {pid, {"old-record", {"request", "checkpoint", ^call}}} =
             TasksDrawerBuilder.inspect_target(state.agent_connection.tasks, row)

    assert pid == self()
  end

  defp unplaced_child(call \\ "Audit the previous draft") do
    ScopedInputHelpers.base_state(keymap_scope: :editor, agentic_active: false)
    |> TaskWorkflow.follow(self(), title: "Review the draft")
    |> connect("old-record")
    |> observe_child(call)
    |> TasksDrawerWorkflow.open()
  end

  defp connect(state, record, session \\ self()) do
    facts = %ConnectionSnapshot{
      target: ConnectionTarget.new(session, record, nil, make_ref()),
      credential_readiness: :configured,
      provider_phase: :running,
      model_selection: nil,
      operation: :idle,
      problem: nil
    }

    TaskWorkflow.observe(state, session, {:connection_changed, facts})
  end

  defp observe_child(state, title) do
    event = %ToolStart{
      name: "subagent",
      tool_call_id: title,
      invocation_key: {"request", "checkpoint", title},
      args: %{"task" => title}
    }

    TaskWorkflow.observe(state, self(), {:tool_started, event})
  end

  defp child_row(state, title) do
    model =
      TasksDrawerBuilder.build(
        state.agent_connection.tasks,
        drawers(state),
        System.os_time(:millisecond),
        false,
        TraditionalState.tasks_cover_title(state.shell_runtime.state)
      )

    Enum.find(model.rows, &(&1.title == title)).id
  end

  test "↩ on a done task with no live connection does not review another task" do
    {state, id} = state_with_task([{:status_changed, :thinking}, {:status_changed, :idle}])

    state = TasksDrawerWorkflow.run(state, :tasks_open)

    assert Conversations.focused_id(state) == id

    assert NoticeWorkflow.message(state) == "That task's review is not connected"
  end

  test "stale Review activation leaves the drawer open after its session loads another conversation" do
    {state, old_id} = state_with_task([{:status_changed, :thinking}, {:status_changed, :idle}])
    [displayed] = TasksDrawerBuilder.row_ids(state.agent_connection.tasks)
    %{pid: session} = TasksDrawerBuilder.entry_for(state.agent_connection.tasks, displayed)
    new_id = "second-record"
    replacement = Conversation.new(new_id, UIState.new()) |> Conversation.attach(session)

    after_rebind =
      state
      |> TasksDrawerWorkflow.select(displayed)
      |> Conversations.close(old_id)
      |> Conversations.open(replacement)
      |> connect(new_id, session)

    for ignored <- [
          TasksDrawerWorkflow.click(after_rebind, displayed, "↩"),
          TasksDrawerWorkflow.run(after_rebind, :tasks_open)
        ] do
      assert TasksDrawerWorkflow.focused?(ignored)
      assert ignored.workspace.windows.active == state.workspace.windows.active
      refute Windows.find_conversation(ignored.workspace.windows, new_id)
    end

    [current] = TasksDrawerBuilder.row_ids(after_rebind.agent_connection.tasks)

    opened =
      after_rebind
      |> TasksDrawerWorkflow.select(current)
      |> TasksDrawerWorkflow.run(:tasks_open)

    assert Conversations.focused_id(opened) == new_id
    refute TasksDrawerWorkflow.focused?(opened)
  end
end
