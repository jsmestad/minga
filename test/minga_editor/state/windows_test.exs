defmodule MingaEditor.State.WindowsTest do
  use ExUnit.Case, async: true

  alias Minga.Language.Symbol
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

    test "sets document symbols in every pane showing the target buffer only" do
      other_buffer = start_supervised!({Agent, fn -> nil end})
      other_symbols = [%Symbol{kind: :function, name: "other", range: {0, 0, 0, 4}}]

      other_window =
        3
        |> Window.new(other_buffer, 24, 40)
        |> Window.set_document_symbols(other_symbols)

      ws = split_windows() |> Windows.add_window(other_window)
      symbols = [%Symbol{kind: :function, name: "run", range: {2, 4, 3, 8}}]

      ws = Windows.set_document_symbols_for_buffer(ws, self(), symbols)

      assert {:ok, %Window{document_symbols: ^symbols}} = Windows.fetch(ws, 1)
      assert {:ok, %Window{document_symbols: ^symbols}} = Windows.fetch(ws, 2)
      assert {:ok, ^other_window} = Windows.fetch(ws, 3)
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
    test "split -> verify split? -> close -> back to single" do
      ws = new_windows()
      refute Windows.split?(ws)

      # Split
      {:ok, tree} = WindowTree.split(ws.tree, 1, :vertical, 2)
      win2 = Window.new(2, self(), 24, 40)
      ws = %{ws | tree: tree, map: Map.put(ws.map, 2, win2), next_id: 3}
      assert Windows.split?(ws)

      # Close window 2
      {:ok, tree} = WindowTree.close(ws.tree, 2)
      ws = %{ws | tree: tree, map: Map.delete(ws.map, 2)}
      refute Windows.split?(ws)
    end

    test "close active returns to sibling" do
      ws = split_windows()

      # Close active window (1), sibling (2) remains
      {:ok, tree} = WindowTree.close(ws.tree, 1)
      ws = %{ws | tree: tree, map: Map.delete(ws.map, 1), active: 2}

      refute Windows.split?(ws)
      assert Windows.active_struct(ws).id == 2
    end
  end
end
