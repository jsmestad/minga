defmodule MingaEditor.State.WindowsTest do
  use ExUnit.Case, async: true

  alias MingaEditor.State.Windows
  alias MingaEditor.Window
  alias MingaEditor.WindowTree
  alias MingaEditor.UI.Popup.Active, as: PopupActive
  alias Minga.Popup.Rule

  # ── Helpers ──────────────────────────────────────────────────────────────────

  defp new_windows do
    tree = WindowTree.new(1)
    window = Window.new(1, self(), 24, 80)
    %Windows{tree: tree, map: %{1 => window}, active: 1, next_id: 2}
  end

  defp split_windows do
    {:ok, tree} = WindowTree.split(WindowTree.new(1), 1, :vertical, 2)
    win1 = Window.new(1, self(), 24, 40)
    win2 = Window.new(2, self(), 24, 40)

    %Windows{
      tree: tree,
      map: %{1 => win1, 2 => win2},
      active: 1,
      next_id: 3
    }
  end

  # ── split?/1 ─────────────────────────────────────────────────────────────────

  describe "split?/1" do
    test "false for nil tree" do
      refute Windows.split?(%Windows{})
    end

    test "false for single leaf" do
      refute Windows.split?(new_windows())
    end

    test "true after split" do
      assert Windows.split?(split_windows())
    end
  end

  # ── active_struct/1 ──────────────────────────────────────────────────────────

  describe "active_struct/1" do
    test "returns the active window" do
      ws = new_windows()
      window = Windows.active_struct(ws)
      assert %Window{} = window
      assert window == Map.fetch!(ws.map, 1)
    end

    test "returns nil when no windows" do
      assert Windows.active_struct(%Windows{}) == nil
    end

    test "returns the correct window after focus change" do
      ws = %{split_windows() | active: 2}
      window = Windows.active_struct(ws)
      assert window.id == 2
    end
  end

  # ── container API ─────────────────────────────────────────────────────────────

  describe "allocate_id/1" do
    test "returns the next id and bumps the allocator" do
      ws = new_windows()

      assert {2, updated} = Windows.allocate_id(ws)
      assert updated.next_id == 3
    end
  end

  describe "add_window/2" do
    test "inserts the window by id" do
      ws = new_windows()
      window = Window.new(2, self(), 24, 80)

      updated = Windows.add_window(ws, window)

      assert Windows.fetch(updated, 2) == {:ok, window}
    end
  end

  describe "remove_window/2" do
    test "removes the window from the map and tree" do
      ws = split_windows()

      assert {:ok, updated} = Windows.remove_window(ws, 2)
      assert Windows.fetch(updated, 2) == :error
      assert updated.tree == {:leaf, 1}
    end

    test "returns error when closing the last window" do
      assert Windows.remove_window(new_windows(), 1) == :error
    end
  end

  describe "delete_window/2" do
    test "removes a window from the map without changing the tree" do
      ws = split_windows()

      updated = Windows.delete_window(ws, 2)

      assert Windows.fetch(updated, 2) == :error
      assert updated.tree == ws.tree
    end
  end

  describe "concrete window transitions" do
    test "replaces a matching window" do
      ws = new_windows()
      window = Window.set_cursor(Map.fetch!(ws.map, 1), {5, 10})
      ws = Windows.replace_window(ws, 1, window)
      assert Map.fetch!(ws.map, 1).cursor == {5, 10}
    end

    test "no-op for unknown id" do
      ws = new_windows()
      assert Windows.replace_window(ws, 999, Map.fetch!(ws.map, 1)) == ws
    end

    test "updates only the targeted window in a split" do
      ws = split_windows()
      window = Window.set_cursor(Map.fetch!(ws.map, 2), {10, 5})
      ws = Windows.replace_window(ws, 2, window)
      assert Map.fetch!(ws.map, 2).cursor == {10, 5}
      assert Map.fetch!(ws.map, 1).cursor == {0, 0}
    end
  end

  # ── popup_windows/1 ─────────────────────────────────────────────────────────

  describe "popup_windows/1" do
    test "returns empty list when no popups" do
      ws = new_windows()
      assert Windows.popup_windows(ws) == []
    end

    test "returns empty list for split with no popups" do
      ws = split_windows()
      assert Windows.popup_windows(ws) == []
    end

    test "returns windows with popup_meta" do
      rule = Rule.new("*Warnings*")
      popup_meta = PopupActive.new(rule, 1)
      popup_win = %{Window.new(3, self(), 10, 80) | popup_meta: popup_meta}

      ws = %{new_windows() | map: Map.put(new_windows().map, 3, popup_win)}
      popups = Windows.popup_windows(ws)

      assert Enum.count(popups) == 1
      assert [{3, %Window{popup_meta: %PopupActive{}}}] = popups
    end

    test "filters only popup windows among mixed windows" do
      rule = Rule.new("*Messages*")
      popup_meta = PopupActive.new(rule, 1)
      popup_win = %{Window.new(3, self(), 10, 80) | popup_meta: popup_meta}

      ws = split_windows()
      ws = %{ws | map: Map.put(ws.map, 3, popup_win)}

      popups = Windows.popup_windows(ws)
      assert Enum.count(popups) == 1
      assert [{3, _}] = popups
    end
  end

  # ── Focus switching lifecycle ───────────────────────────────────────────────

  describe "focus switching" do
    test "switching active updates active_struct result" do
      ws = split_windows()
      assert Windows.active_struct(ws).id == 1

      ws = %{ws | active: 2}
      assert Windows.active_struct(ws).id == 2
    end

    test "update on new active window works after focus switch" do
      ws = %{split_windows() | active: 2}
      ws = Windows.set_cursor(ws, 2, {7, 3})
      assert Windows.active_struct(ws).cursor == {7, 3}
    end
  end

  # ── Split and close lifecycle ───────────────────────────────────────────────

  describe "split and close lifecycle" do
    test "close active returns the promoted sibling, even with an unrelated first pane" do
      ws = split_windows()
      {:ok, tree} = WindowTree.split(ws.tree, 2, :horizontal, 3)
      win3 = Window.new(3, self(), 12, 40) |> Window.set_cursor({4, 2})

      ws =
        ws
        |> Windows.add_window(win3)
        |> Windows.set_tree(tree)
        |> Windows.set_active(2)

      assert {:ok, remaining, 3} = Windows.remove_active_window(ws)
      assert remaining.tree == {:split, :vertical, {:leaf, 1}, {:leaf, 3}, 0}
      assert Windows.fetch(remaining, 2) == :error
      assert Windows.fetch(remaining, 3) == {:ok, win3}
      assert Windows.fetch(remaining, 1) == Windows.fetch(ws, 1)

      assert {:ok, remaining, 2} = ws |> Windows.set_active(3) |> Windows.remove_active_window()
      assert remaining.tree == {:split, :vertical, {:leaf, 1}, {:leaf, 2}, 0}
    end

    test "close active selects the first leaf of a promoted sibling subtree" do
      ws = split_windows()
      {:ok, tree} = WindowTree.split(ws.tree, 1, :horizontal, 3)

      ws =
        ws
        |> Windows.add_window(Window.new(3, self(), 12, 40))
        |> Windows.set_tree(tree)
        |> Windows.set_active(2)

      assert {:ok, remaining, 1} = Windows.remove_active_window(ws)
      assert remaining.tree == {:split, :horizontal, {:leaf, 1}, {:leaf, 3}, 0}
    end

    test "close active refuses the last window" do
      assert :error = Windows.remove_active_window(new_windows())
    end
  end
end
