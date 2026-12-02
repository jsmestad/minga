defmodule MingaEditor.Shell.Traditional.DiagnosticsDrawerTest do
  use ExUnit.Case, async: true

  alias MingaEditor.Shell.Traditional.DiagnosticsDrawer
  alias MingaEditor.Shell.Traditional.Drawers
  alias MingaEditor.Shell.Traditional.State, as: TraditionalState

  test "a click resolves the offered row, not the keyboard selection or current window" do
    source = {{3, 24}, self(), 7, "file:///workspace/edit.ex", 18}

    drawer =
      DiagnosticsDrawer.new(20, source, [
        {25, {1, 4}, :error, "First diagnostic", "Expert"},
        {28, {3, 9}, :warning, "Second diagnostic", "Credo"}
      ])
      |> DiagnosticsDrawer.move(:next)

    assert DiagnosticsDrawer.selected(drawer) == 28
    assert DiagnosticsDrawer.target(drawer, 20, 25) == {:ok, source, {1, 4}}
    assert DiagnosticsDrawer.target(drawer, 20, 28) == {:ok, source, {3, 9}}
  end

  test "a replaced publication rejects old offers and unknown rows without visiting the selection" do
    source = {{3, 24}, self(), 8, "file:///workspace/edit.ex", 19}
    drawer = DiagnosticsDrawer.new(30, source, [{35, {5, 1}, :info, "Replacement", nil}])

    assert DiagnosticsDrawer.target(drawer, 20, 35) == :stale
    assert DiagnosticsDrawer.target(drawer, 30, 25) == :stale
  end

  test "movement stays within the offered rows, including an empty publication" do
    source = {{3, 24}, self(), 8, nil, 0}
    empty = DiagnosticsDrawer.new(40, source, [])
    one = DiagnosticsDrawer.new(41, source, [{44, {0, 0}, :hint, "First row", nil}])

    for direction <- [:previous, :next] do
      assert empty |> DiagnosticsDrawer.move(direction) |> DiagnosticsDrawer.selected() == nil
      assert one |> DiagnosticsDrawer.move(direction) |> DiagnosticsDrawer.selected() == 44
    end
  end

  test "closing Diagnostics resumes the Tasks detail that it covered" do
    source = {{3, 24}, self(), 2, nil, 0}
    drawer = DiagnosticsDrawer.new(40, source, [])

    state =
      %TraditionalState{}
      |> TraditionalState.open_tasks_drawer()
      |> TraditionalState.show_drawer_view({:output, "task-1"})
      |> TraditionalState.scroll_drawer(5)
      |> TraditionalState.open_diagnostics_drawer(drawer)

    assert state |> TraditionalState.drawers() |> Drawers.focused?(:diagnostics)

    restored =
      state |> TraditionalState.close_diagnostics_drawer(nil) |> TraditionalState.drawers()

    assert Drawers.focused?(restored, :tasks)
    assert restored.view == {:output, "task-1"}
    assert restored.offset == 5
  end
end
