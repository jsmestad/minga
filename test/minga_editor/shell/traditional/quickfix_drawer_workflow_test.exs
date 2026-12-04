defmodule MingaEditor.Shell.Traditional.QuickfixDrawerWorkflowTest do
  use ExUnit.Case, async: true

  alias Minga.Buffer
  alias MingaEditor.FocusOwner
  alias MingaEditor.Input.QuickfixDrawer, as: DrawerInput
  alias MingaEditor.Quickfix
  alias MingaEditor.QuickfixWorkflow
  alias MingaEditor.RenderPipeline.FrameIntent
  alias MingaEditor.RenderPipeline.TestHelpers
  alias MingaEditor.Shell.Runtime
  alias MingaEditor.Shell.Traditional.QuickfixDrawerWorkflow
  alias MingaEditor.Shell.Traditional.State, as: TraditionalState

  @moduletag :tmp_dir

  setup %{tmp_dir: dir} do
    paths =
      for {name, text} <- [{"first.ex", "one\ntwo\nthree\n"}, {"second.ex", "alpha\nbeta\n"}] do
        path = Path.join(dir, name)
        File.write!(path, text)
        path
      end

    [first, second] = paths

    list =
      Quickfix.replace(
        :captured,
        "Search project: two",
        [
          {{first, {1, 1}, :file}, "two"},
          {{second, {1, 0}, :file}, "beta"},
          {{first, {2, 0}, :file}, "three"}
        ],
        dir
      )

    state = TestHelpers.base_state(content: "scratch")
    shown = QuickfixDrawerWorkflow.show(state, list)
    %{shown: shown, list: list, first: first, second: second}
  end

  test "sending a list shows it in the focused drawer with its count, source and relative paths",
       ctx do
    assert QuickfixDrawerWorkflow.focused?(ctx.shown)
    assert FocusOwner.derive(ctx.shown).surface == :quickfix

    drawer = FrameIntent.from_editor_state(ctx.shown).quickfix_drawer
    assert drawer.offer == ctx.list.id
    assert drawer.title == "Quickfix 3 · from Search project: two"

    assert drawer.rows ==
             {{"first.ex:2", "two"}, {"second.ex:2", "beta"}, {"first.ex:3", "three"}}

    assert drawer.selected == 1
    assert drawer.current == nil
    assert drawer.focused?
  end

  test "Enter jumps to the highlighted item and keeps the drawer on screen without the keyboard",
       ctx do
    {:handled, moved} = DrawerInput.handle_key(ctx.shown, ?j, 0)
    {:handled, jumped} = DrawerInput.handle_key(moved, 13, 0)

    buffer = jumped.workspace.buffers.active
    assert Buffer.file_path(buffer) == ctx.second
    assert Buffer.cursor(buffer) == {1, 0}
    assert jumped.interaction.quickfix.current == 1
    refute QuickfixDrawerWorkflow.focused?(jumped)

    drawer = FrameIntent.from_editor_state(jumped).quickfix_drawer
    assert drawer.offer == ctx.list.id
    assert drawer.current == 2
    refute drawer.focused?
  end

  test "]q in the drawer steps the list, and the highlight follows the current entry", ctx do
    {:handled, waiting} = DrawerInput.handle_key(ctx.shown, ?], 0)
    {:handled, stepped} = DrawerInput.handle_key(waiting, ?q, 0)

    assert Buffer.file_path(stepped.workspace.buffers.active) == ctx.first
    assert Buffer.cursor(stepped.workspace.buffers.active) == {1, 1}
    assert stepped.interaction.quickfix.current == 0

    stepped = QuickfixWorkflow.step(stepped, :next)
    drawer = FrameIntent.from_editor_state(stepped).quickfix_drawer
    assert drawer.selected == 2
    assert drawer.current == 2
  end

  test "q closes Tasks when a notification interrupts a quickfix chord", ctx do
    alias MingaEditor.Handlers.GuiActionHandler
    alias MingaEditor.Input.Router

    waiting = Router.route_key(ctx.shown, ?], 0)
    tasks = GuiActionHandler.dispatch(waiting, {:agent_notification_open, <<7::128>>})
    assert FocusOwner.derive(tasks).surface == :tasks

    closed = Router.route_key(tasks, ?q, 0)
    assert QuickfixDrawerWorkflow.focused?(closed)
    assert closed.interaction.quickfix == ctx.list
    assert closed.workspace.buffers.active == ctx.shown.workspace.buffers.active
  end

  test "a list round trip clears a stale manual highlight before refocusing", ctx do
    {:handled, entered} = DrawerInput.handle_key(ctx.shown, 13, 0)
    assert Buffer.file_path(entered.workspace.buffers.active) == ctx.first

    refocused = MingaEditor.Commands.Movement.execute(entered, :window_down)
    {:handled, moved_once} = DrawerInput.handle_key(refocused, ?j, 0)
    {:handled, manually_selected} = DrawerInput.handle_key(moved_once, ?j, 0)

    {:handled, waiting} = DrawerInput.handle_key(manually_selected, ?], 0)
    {:handled, stepped} = DrawerInput.handle_key(waiting, ?q, 0)
    assert Buffer.file_path(stepped.workspace.buffers.active) == ctx.second

    drawer = FrameIntent.from_editor_state(stepped).quickfix_drawer
    assert drawer.current == 2
    assert drawer.selected == 2

    refocused = MingaEditor.Commands.Movement.execute(stepped, :window_down)
    {:handled, waiting} = DrawerInput.handle_key(refocused, ?[, 0)
    {:handled, returned} = DrawerInput.handle_key(waiting, ?q, 0)
    assert Buffer.file_path(returned.workspace.buffers.active) == ctx.first

    drawer = FrameIntent.from_editor_state(returned).quickfix_drawer
    assert drawer.current == 1
    assert drawer.selected == 1

    refocused = MingaEditor.Commands.Movement.execute(returned, :window_down)
    {:handled, reopened} = DrawerInput.handle_key(refocused, 13, 0)
    assert Buffer.file_path(reopened.workspace.buffers.active) == ctx.first
  end

  test "editor quickfix steps clear a stale manual drawer highlight", ctx do
    {:handled, entered} = DrawerInput.handle_key(ctx.shown, 13, 0)
    assert Buffer.cursor(entered.workspace.buffers.active) == {1, 1}

    refocused = MingaEditor.Commands.Movement.execute(entered, :window_down)
    {:handled, moved_once} = DrawerInput.handle_key(refocused, ?j, 0)
    {:handled, manually_selected} = DrawerInput.handle_key(moved_once, ?j, 0)

    drawer = FrameIntent.from_editor_state(manually_selected).quickfix_drawer
    assert drawer.current == 1
    assert drawer.selected == 3

    blurred = %{
      manually_selected
      | shell_runtime: Runtime.blur_drawer(manually_selected.shell_runtime)
    }

    stepped = QuickfixWorkflow.step(blurred, :next)
    assert Buffer.file_path(stepped.workspace.buffers.active) == ctx.second
    assert Buffer.cursor(stepped.workspace.buffers.active) == {1, 0}

    stepped = QuickfixWorkflow.step(stepped, :previous)
    assert Buffer.file_path(stepped.workspace.buffers.active) == ctx.first
    assert Buffer.cursor(stepped.workspace.buffers.active) == {1, 1}

    drawer = FrameIntent.from_editor_state(stepped).quickfix_drawer
    assert drawer.current == 1
    assert drawer.selected == 1

    refocused = MingaEditor.Commands.Movement.execute(stepped, :window_down)
    {:handled, reopened} = DrawerInput.handle_key(refocused, 13, 0)
    assert Buffer.cursor(reopened.workspace.buffers.active) == {1, 1}
  end

  test "q closes the drawer and the list stays for ]q", ctx do
    {:handled, closed} = DrawerInput.handle_key(ctx.shown, ?q, 0)

    refute QuickfixDrawerWorkflow.focused?(closed)
    assert TraditionalState.quickfix_drawer(closed.shell_runtime.state) == nil
    assert FrameIntent.from_editor_state(closed).quickfix_drawer.offer == 0
    assert closed.interaction.quickfix == ctx.list

    stepped = QuickfixWorkflow.step(closed, :next)
    assert Buffer.file_path(stepped.workspace.buffers.active) == ctx.first
  end

  test "a click visits the row of the list it was shown, and a replaced list ignores it", ctx do
    clicked = QuickfixDrawerWorkflow.click(ctx.shown, ctx.list.id, {:visit, 2})
    assert Buffer.cursor(clicked.workspace.buffers.active) == {2, 0}
    assert clicked.interaction.quickfix.current == 2

    replaced = Quickfix.replace(:captured, "Other", [{{ctx.second, {0, 0}, :file}, ""}], nil)
    shown = QuickfixDrawerWorkflow.show(ctx.shown, replaced)
    stale = QuickfixDrawerWorkflow.click(shown, ctx.list.id, {:visit, 0})

    assert stale == shown

    closed = QuickfixDrawerWorkflow.click(shown, replaced.id, :close)
    assert FrameIntent.from_editor_state(closed).quickfix_drawer.offer == 0
  end

  test "successful direct visits clear a stale manual highlight", ctx do
    clicked = QuickfixDrawerWorkflow.click(ctx.shown, ctx.list.id, {:visit, 0})
    refocused = MingaEditor.Commands.Movement.execute(clicked, :window_down)
    {:handled, moved_once} = DrawerInput.handle_key(refocused, ?j, 0)
    {:handled, manually_selected} = DrawerInput.handle_key(moved_once, ?j, 0)

    clicked = QuickfixDrawerWorkflow.click(manually_selected, ctx.list.id, {:visit, 1})
    assert Buffer.file_path(clicked.workspace.buffers.active) == ctx.second
    clicked = QuickfixDrawerWorkflow.click(clicked, ctx.list.id, {:visit, 0})
    assert Buffer.file_path(clicked.workspace.buffers.active) == ctx.first

    drawer = FrameIntent.from_editor_state(clicked).quickfix_drawer
    assert drawer.current == 1
    assert drawer.selected == 1

    refocused = MingaEditor.Commands.Movement.execute(clicked, :window_down)
    {:handled, reopened} = DrawerInput.handle_key(refocused, 13, 0)
    assert Buffer.cursor(reopened.workspace.buffers.active) == {1, 1}
  end

  test "after Enter, C-w j returns the keyboard to the drawer, so q closes it", ctx do
    {:handled, jumped} = DrawerInput.handle_key(ctx.shown, 13, 0)
    refute QuickfixDrawerWorkflow.focused?(jumped)

    back = MingaEditor.Commands.Movement.execute(jumped, :window_down)
    assert QuickfixDrawerWorkflow.focused?(back)
    assert FocusOwner.derive(back).surface == :quickfix

    {:handled, closed} = DrawerInput.handle_key(back, ?q, 0)
    assert FrameIntent.from_editor_state(closed).quickfix_drawer.offer == 0
  end

  test "an empty list closes a drawer that is showing, rather than showing no rows", ctx do
    empty = Quickfix.replace(:captured, "Nothing", [], nil)
    state = QuickfixDrawerWorkflow.show(ctx.shown, empty)

    assert FrameIntent.from_editor_state(state).quickfix_drawer.offer == 0
    refute QuickfixDrawerWorkflow.focused?(state)
    assert state.interaction.quickfix == empty
  end

  test "a step or visit that cannot reach its location keeps the keyboard in the drawer", ctx do
    clicked = QuickfixDrawerWorkflow.click(ctx.shown, ctx.list.id, {:visit, 0})
    refocused = MingaEditor.Commands.Movement.execute(clicked, :window_down)
    {:handled, moved_once} = DrawerInput.handle_key(refocused, ?j, 0)
    {:handled, manually_selected} = DrawerInput.handle_key(moved_once, ?j, 0)
    drawer = FrameIntent.from_editor_state(manually_selected).quickfix_drawer
    assert drawer.current == 1
    assert drawer.selected == 3

    File.rm!(ctx.second)
    unavailable = QuickfixDrawerWorkflow.click(manually_selected, ctx.list.id, {:visit, 1})
    assert QuickfixDrawerWorkflow.focused?(unavailable)

    restored_list = %{unavailable.interaction.quickfix | current: 0}
    restored = MingaEditor.State.put_quickfix(unavailable, restored_list)
    assert FrameIntent.from_editor_state(restored).quickfix_drawer.selected == 3

    clicked = QuickfixDrawerWorkflow.click(ctx.shown, ctx.list.id, {:visit, 1})
    assert QuickfixDrawerWorkflow.focused?(clicked)

    at_first =
      ctx.shown
      |> QuickfixDrawerWorkflow.click(ctx.list.id, {:visit, 0})
      |> MingaEditor.Commands.Movement.execute(:window_down)

    {:handled, waiting} = DrawerInput.handle_key(at_first, ?], 0)
    {:handled, stepped} = DrawerInput.handle_key(waiting, ?q, 0)
    assert stepped.interaction.quickfix.current == 1
    assert QuickfixDrawerWorkflow.focused?(stepped)
  end

  test "an empty list does not open the drawer", ctx do
    empty = Quickfix.replace(:captured, "Nothing", [], nil)
    state = QuickfixDrawerWorkflow.close(ctx.shown) |> QuickfixDrawerWorkflow.show(empty)

    assert FrameIntent.from_editor_state(state).quickfix_drawer.offer == 0
    assert state.interaction.quickfix == empty
  end
end
