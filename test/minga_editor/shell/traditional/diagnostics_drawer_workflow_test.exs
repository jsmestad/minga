defmodule MingaEditor.Shell.Traditional.DiagnosticsDrawerWorkflowTest do
  use ExUnit.Case, async: true

  alias Minga.Buffer
  alias Minga.Diagnostics
  alias Minga.Diagnostics.Diagnostic
  alias Minga.LSP.SyncServer
  alias MingaEditor.Commands
  alias MingaEditor.FocusOwner
  alias MingaEditor.Input.Router
  alias MingaEditor.RenderPipeline.FrameIntent
  alias MingaEditor.RenderPipeline.TestHelpers
  alias MingaEditor.Session.State, as: SessionState
  alias MingaEditor.Shell.Traditional.{DiagnosticsDrawer, DiagnosticsDrawerWorkflow}
  alias MingaEditor.Input.DiagnosticsDrawer, as: DrawerInput
  alias MingaEditor.Shell.Traditional.State, as: TraditionalState
  alias MingaEditor.State.Frontend
  alias MingaEditor.Viewport
  alias MingaEditor.Window

  @moduletag :tmp_dir

  setup %{tmp_dir: tmp_dir} do
    path = Path.join(tmp_dir, "current.ex")
    state = TestHelpers.base_state(content: "alpha\n🙂second\nomega")
    buffer = state.workspace.buffers.active
    :ok = Buffer.save_as(buffer, path)
    uri = SyncServer.path_to_uri(path)

    diagnostic = %Diagnostic{
      range: %{start_line: 1, start_col: 2, end_line: 1, end_col: 3},
      severity: :error,
      encoding: :utf16,
      message: "Start of second"
    }

    Diagnostics.publish(:diagnostics_drawer_test, uri, [diagnostic])
    on_exit(fn -> Diagnostics.clear(:diagnostics_drawer_test, uri) end)

    opened = DiagnosticsDrawerWorkflow.open(state)
    drawer = TraditionalState.diagnostics_drawer(opened.shell_runtime.state)
    {offer, _rows} = DiagnosticsDrawer.publication(drawer)
    row = DiagnosticsDrawer.selected(drawer)
    %{opened: opened, buffer: buffer, offer: offer, row: row, uri: uri, diagnostic: diagnostic}
  end

  test "activating a UTF-16 diagnostic lands at the corresponding byte offset and closes", ctx do
    after_visit = DiagnosticsDrawerWorkflow.activate(ctx.opened, ctx.offer, ctx.row)

    assert Buffer.cursor(ctx.buffer) == {1, 4}
    assert TraditionalState.diagnostics_drawer(after_visit.shell_runtime.state) == nil
  end

  test "a newer publication cannot reinterpret an offered row", ctx do
    Diagnostics.publish(:diagnostics_drawer_test, ctx.uri, [
      %{ctx.diagnostic | message: "A new publication"}
    ])

    DiagnosticsDrawerWorkflow.activate(ctx.opened, ctx.offer, ctx.row)

    assert Buffer.cursor(ctx.buffer) == {0, 0}
  end

  test "both list commands enter the diagnostics drawer and its input can visit the row", ctx do
    for command <- [:diagnostics_list, :diagnostic_list] do
      :ok = Buffer.move_to(ctx.buffer, {0, 0})
      opened = Commands.execute(ctx.opened, command)
      assert DiagnosticsDrawerWorkflow.focused?(opened)
      assert {:handled, visited} = DrawerInput.handle_key(opened, 13, 0)
      assert Buffer.cursor(ctx.buffer) == {1, 4}
      refute DiagnosticsDrawerWorkflow.focused?(visited)
    end
  end

  test "an updated source replaces the visible offer and rejects a late click", ctx do
    Diagnostics.publish(:diagnostics_drawer_test, ctx.uri, [
      %{ctx.diagnostic | message: "Updated report"}
    ])

    assert {:updated, refreshed} = DiagnosticsDrawerWorkflow.refresh(ctx.opened, ctx.uri)
    assert FrameIntent.from_editor_state(refreshed).diagnostics_drawer.offer != ctx.offer
    _unchanged = DiagnosticsDrawerWorkflow.click(refreshed, ctx.offer, {:visit, ctx.row})
    assert Buffer.cursor(ctx.buffer) == {0, 0}
  end

  test "an offer never visits a replacement pane that reuses its window ID and buffer", ctx do
    current = SessionState.active_window_struct(ctx.opened.workspace)
    pane = Window.new(current.id, ctx.buffer, 24, 80)
    workspace = SessionState.replace_window(ctx.opened.workspace, current.id, pane)
    reused = %{ctx.opened | workspace: workspace}

    _unchanged = DiagnosticsDrawerWorkflow.click(reused, ctx.offer, {:visit, ctx.row})
    assert Buffer.cursor(ctx.buffer) == {0, 0}
  end

  test "a queued drawer click cannot visit behind the picker", ctx do
    picker = Commands.execute(ctx.opened, :diagnostic_picker)
    assert FocusOwner.derive(picker).surface == :picker

    after_click = DiagnosticsDrawerWorkflow.click(picker, ctx.offer, {:visit, ctx.row})

    assert Buffer.cursor(ctx.buffer) == {0, 0}
    assert FocusOwner.derive(after_click).surface == :picker
    assert FrameIntent.from_editor_state(after_click).diagnostics_drawer.offer == ctx.offer
  end

  test "a queued row click cannot leave the quit confirmation or move the cursor", ctx do
    prompt = MingaEditor.State.QuitPrompt.at_stake(:editor, 1, [])

    confirming = %{
      ctx.opened
      | session: MingaEditor.State.Session.request_quit(ctx.opened.session, prompt)
    }

    assert FocusOwner.derive(confirming).surface == :prompt

    after_click = DiagnosticsDrawerWorkflow.click(confirming, ctx.offer, {:visit, ctx.row})

    assert Buffer.cursor(ctx.buffer) == {0, 0}
    assert after_click.session.pending_quit == prompt
    assert FrameIntent.from_editor_state(after_click).diagnostics_drawer.offer == ctx.offer

    canceled = Router.route_key(after_click, 27, 0)
    assert FocusOwner.derive(canceled).surface == :diagnostics
  end

  test "publication arriving before buffer recovery clears an unavailable offer", ctx do
    GenServer.stop(ctx.buffer)
    Diagnostics.publish(:diagnostics_drawer_test, ctx.uri, [%{ctx.diagnostic | message: "Later"}])

    assert {:updated, recovered} = DiagnosticsDrawerWorkflow.refresh(ctx.opened, ctx.uri)
    refute DiagnosticsDrawerWorkflow.focused?(recovered)
  end

  test "drawer focus captures keys and paste even when opened from Insert", ctx do
    opened =
      ctx.opened
      |> DiagnosticsDrawerWorkflow.close()
      |> Router.route_key(?i, 0)
      |> Commands.execute(:diagnostics_list)

    assert Minga.Editing.binding_state(opened) == :insert
    before = Buffer.content(ctx.buffer)

    closed =
      opened
      |> Router.route_key(?j, 0)
      |> Router.route_paste("must not edit the file")
      |> Router.route_key(27, 0)

    assert Buffer.content(ctx.buffer) == before
    refute DiagnosticsDrawerWorkflow.focused?(closed)
  end

  test "an unfittable terminal drawer yields keys to the editor until the split fits again",
       ctx do
    frontend = Frontend.resize_terminal(ctx.opened.frontend, Viewport.new(8, 80))
    short = %{ctx.opened | frontend: frontend}
    refute FocusOwner.derive(short).surface == :diagnostics
    assert MingaEditor.Layout.GUI.compute(short).diagnostics_drawer == nil

    _after_key = Router.route_key(short, ?j, 0)
    assert {1, _} = Buffer.cursor(ctx.buffer)

    frontend = Frontend.resize_terminal(frontend, Viewport.new(12, 80))
    fitted = %{short | frontend: frontend}
    assert FocusOwner.derive(fitted).surface == :diagnostics
    assert {_row, _col, 80, 5} = MingaEditor.Layout.GUI.compute(fitted).diagnostics_drawer
  end

  test "an empty drawer gives a reason and offers local selection without global remedy shortcuts",
       ctx do
    Diagnostics.clear(:diagnostics_drawer_test, ctx.uri)
    opened = DiagnosticsDrawerWorkflow.open(ctx.opened)
    frame = FrameIntent.from_editor_state(opened)

    assert frame.focus_owner.surface == :diagnostics
    assert frame.diagnostics_drawer.empty.title == "No problems in this file."
    assert frame.diagnostics_drawer.empty.why == "No language server checks this file."

    assert Enum.map(frame.diagnostics_drawer.empty.actions, &{&1.id, &1.key}) == [
             {"tool_manage", ""},
             {"lsp_info", ""}
           ]

    moved = DiagnosticsDrawerWorkflow.move(opened, :next)
    assert FrameIntent.from_editor_state(moved).diagnostics_drawer.empty.selected == 1
  end

  test "an intervening edit cannot turn the old byte offset into a jump", ctx do
    Buffer.insert_text(ctx.buffer, "edited ")
    :ok = Buffer.move_to(ctx.buffer, {0, 0})

    DiagnosticsDrawerWorkflow.activate(ctx.opened, ctx.offer, ctx.row)

    assert Buffer.cursor(ctx.buffer) == {0, 0}
  end
end
