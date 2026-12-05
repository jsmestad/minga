defmodule MingaEditor.UI.Popup.LifecycleTest do
  use ExUnit.Case, async: true

  alias MingaEditor.Layout
  alias MingaEditor.Session.State, as: SessionState
  alias MingaEditor.State.Frontend, as: FrontendState
  alias MingaEditor.State, as: EditorState
  alias MingaEditor.State.Buffers
  alias MingaEditor.State.Windows
  alias MingaEditor.UI.Popup.Active, as: PopupActive
  alias MingaEditor.Viewport
  alias MingaEditor.VimState
  alias MingaEditor.Window
  alias MingaEditor.WindowTree
  alias MingaEditor.UI.Popup.Lifecycle
  alias Minga.Popup.Registry, as: PopupRegistry
  alias Minga.Popup.Rule

  # Lightweight fake buffer pid that responds to GenServer.call(:display_name)
  # so Layout.compute doesn't hang for 5 seconds on a default timeout.
  defp fake_pid do
    spawn(fn -> fake_pid_loop() end)
  end

  defp fake_pid_loop do
    receive do
      {:"$gen_call", from, :display_name} ->
        GenServer.reply(from, "[test]")
        fake_pid_loop()

      {:"$gen_call", from, :cursor} ->
        GenServer.reply(from, {0, 0})
        fake_pid_loop()

      {:"$gen_call", from, :cursor_checkpoint} ->
        GenServer.reply(from, {{0, 0}, 0})
        fake_pid_loop()

      {:"$gen_call", from, {operation, _target}} when operation in [:move_to, :restore_cursor] ->
        GenServer.reply(from, :ok)
        fake_pid_loop()

      _ ->
        fake_pid_loop()
    end
  end

  setup do
    # Each test gets its own popup registry table (async-safe)
    table = :"popup_lifecycle_#{:erlang.unique_integer([:positive])}"
    PopupRegistry.init(table)

    main_buf = fake_pid()
    popup_buf = fake_pid()

    main_window = Window.new(1, main_buf, 24, 80)

    state = %EditorState{
      frontend: %MingaEditor.State.Frontend{port_manager: nil},
      workspace: %MingaEditor.Session.State{
        editing: VimState.new(),
        buffers: %Buffers{active: main_buf, list: [main_buf]},
        windows: %Windows{
          tree: WindowTree.new(1),
          map: %{1 => main_window},
          active: 1,
          next_id: 2
        }
      }
    }

    on_exit(fn ->
      for pid <- [main_buf, popup_buf] do
        Process.exit(pid, :kill)
      end
    end)

    %{state: state, main_buf: main_buf, popup_buf: popup_buf, table: table}
  end

  describe "open_popup/3" do
    test "returns :no_match when no rule matches", %{state: state, popup_buf: popup_buf, table: t} do
      assert :no_match = Lifecycle.open_popup(state, "unknown-buffer", popup_buf, registry: t)
    end

    test "creates a bottom split popup when rule matches", %{
      state: state,
      popup_buf: popup_buf,
      table: t
    } do
      PopupRegistry.register(Rule.new("*Warnings*", side: :bottom, size: {:percent, 30}), t)

      assert {:ok, new_state} = Lifecycle.open_popup(state, "*Warnings*", popup_buf, registry: t)

      # A new window should exist
      assert map_size(new_state.workspace.windows.map) == 2
      assert new_state.workspace.windows.next_id == 3

      # The new window should have popup metadata
      popup_window = Map.get(new_state.workspace.windows.map, 2)
      assert popup_window != nil
      assert Window.popup?(popup_window)
      assert popup_window.popup_meta.rule.side == :bottom
      assert popup_window.popup_meta.previous_active == 1
      refute Map.has_key?(Map.from_struct(popup_window.popup_meta), :window_id)

      # The tree should be a horizontal split
      assert {:split, :horizontal, _, _, _} = new_state.workspace.windows.tree
    end

    test "creates a right split popup", %{state: state, popup_buf: popup_buf, table: t} do
      PopupRegistry.register(Rule.new("*Warnings*", side: :right, size: {:percent, 40}), t)

      assert {:ok, new_state} = Lifecycle.open_popup(state, "*Warnings*", popup_buf, registry: t)

      assert {:split, :vertical, _, _, _} = new_state.workspace.windows.tree
    end

    test "focuses the popup when rule.focus is true", %{
      state: state,
      popup_buf: popup_buf,
      table: t
    } do
      PopupRegistry.register(Rule.new("*Warnings*", focus: true), t)

      assert {:ok, new_state} = Lifecycle.open_popup(state, "*Warnings*", popup_buf, registry: t)
      assert new_state.workspace.windows.active == 2
    end

    test "keeps focus on original window when rule.focus is false", %{
      state: state,
      popup_buf: popup_buf,
      table: t
    } do
      PopupRegistry.register(Rule.new("*Warnings*", focus: false), t)

      assert {:ok, new_state} = Lifecycle.open_popup(state, "*Warnings*", popup_buf, registry: t)
      assert new_state.workspace.windows.active == 1
    end

    test "invalidates layout cache after opening", %{state: state, popup_buf: popup_buf, table: t} do
      PopupRegistry.register(Rule.new("*Warnings*"), t)

      # Pre-compute layout
      state = %{
        state
        | render: MingaEditor.State.Render.stage_layout(state.render, Layout.compute(state))
      }

      assert %Layout{} = state.render.layout

      assert {:ok, new_state} = Lifecycle.open_popup(state, "*Warnings*", popup_buf, registry: t)
      assert is_nil(new_state.render.layout)
    end

    test "uses frontend terminal viewport for split and float popup windows", %{
      state: state,
      popup_buf: popup_buf,
      table: table
    } do
      float_buf = fake_pid()
      on_exit(fn -> Process.exit(float_buf, :kill) end)

      frontend = FrontendState.resize_terminal(state.frontend, Viewport.new(40, 120))
      state = %{state | frontend: frontend}

      assert state.frontend.terminal_viewport.rows == 40
      assert state.frontend.terminal_viewport.cols == 120

      PopupRegistry.register(Rule.new("*Split*", focus: false), table)
      PopupRegistry.register(Rule.new("*Float*", display: :float, focus: false), table)

      assert {:ok, with_split} =
               Lifecycle.open_popup(state, "*Split*", popup_buf, registry: table)

      assert {:ok, with_float} =
               Lifecycle.open_popup(with_split, "*Float*", float_buf, registry: table)

      split_window = Map.fetch!(with_float.workspace.windows.map, 2)
      float_window = Map.fetch!(with_float.workspace.windows.map, 3)

      assert split_window.viewport.rows == 40
      assert split_window.viewport.cols == 120
      assert float_window.viewport.rows == 40
      assert float_window.viewport.cols == 120
    end
  end

  describe "close_popup/2" do
    test "restores the original tree", %{state: state, popup_buf: popup_buf, table: t} do
      PopupRegistry.register(Rule.new("*Warnings*", side: :bottom), t)
      {:ok, with_popup} = Lifecycle.open_popup(state, "*Warnings*", popup_buf, registry: t)

      # Close the popup
      restored = Lifecycle.close_popup(with_popup, 2)

      # Tree should be back to a single leaf
      assert {:leaf, 1} = restored.workspace.windows.tree

      # Popup window should be removed from the map
      assert map_size(restored.workspace.windows.map) == 1
      assert Map.has_key?(restored.workspace.windows.map, 1)
      refute Map.has_key?(restored.workspace.windows.map, 2)
    end

    test "restores focus to the previously active window", %{
      state: state,
      popup_buf: popup_buf,
      table: t
    } do
      PopupRegistry.register(Rule.new("*Warnings*", focus: true), t)
      {:ok, with_popup} = Lifecycle.open_popup(state, "*Warnings*", popup_buf, registry: t)

      # Focus is on the popup
      assert with_popup.workspace.windows.active == 2
      assert with_popup.workspace.buffers.active == popup_buf

      # Close restores focus to window 1
      restored = Lifecycle.close_popup(with_popup, 2)
      assert restored.workspace.windows.active == 1
      assert restored.workspace.buffers.active == state.workspace.buffers.active
    end

    test "focused popup restores launchpad state and scope", %{
      state: state,
      popup_buf: popup_buf,
      table: table
    } do
      workspace = MingaEditor.Session.State.enter_empty_state(state.workspace)
      state = then(state, fn state -> %{state | workspace: workspace} end)
      PopupRegistry.register(Rule.new("*Warnings*", focus: true), table)

      {:ok, with_popup} = Lifecycle.open_popup(state, "*Warnings*", popup_buf, registry: table)
      assert with_popup.workspace.launchpad != nil

      restored = Lifecycle.close_popup(with_popup, 2)

      assert restored.workspace.windows.active == 1
      assert restored.workspace.buffers.active == nil
      assert restored.workspace.keymap_scope == :editor
      assert restored.workspace.launchpad == workspace.launchpad
      assert Map.fetch!(restored.workspace.windows.map, 1).content == {:empty, :semantic}
    end

    test "focused popup closes even when its outgoing buffer process has died", %{
      state: state,
      popup_buf: popup_buf,
      table: table
    } do
      PopupRegistry.register(Rule.new("*Warnings*", focus: true), table)
      {:ok, with_popup} = Lifecycle.open_popup(state, "*Warnings*", popup_buf, registry: table)
      monitor = Process.monitor(popup_buf)
      Process.exit(popup_buf, :kill)
      assert_receive {:DOWN, ^monitor, :process, ^popup_buf, :killed}

      restored = Lifecycle.close_popup(with_popup, 2)

      assert restored.workspace.windows.active == 1
      refute Map.has_key?(restored.workspace.windows.map, 2)
    end

    test "focused popup skips a dead restore target for another viable editor window", %{
      state: state,
      main_buf: main_buf,
      popup_buf: popup_buf,
      table: table
    } do
      other_buf = fake_pid()
      on_exit(fn -> Process.exit(other_buf, :kill) end)
      {:ok, tree} = WindowTree.split(state.workspace.windows.tree, 1, :vertical, 2)

      windows =
        state.workspace.windows
        |> Windows.add_window(Window.new(2, other_buf, 24, 80))
        |> Windows.set_tree(tree)
        |> Windows.set_next_id(3)

      workspace =
        state.workspace
        |> SessionState.set_windows(windows)
        |> SessionState.set_buffers(Buffers.add_background(state.workspace.buffers, other_buf))

      state = then(state, fn state -> %{state | workspace: workspace} end)
      PopupRegistry.register(Rule.new("*Warnings*", focus: true), table)
      {:ok, with_popup} = Lifecycle.open_popup(state, "*Warnings*", popup_buf, registry: table)
      monitor = Process.monitor(main_buf)
      Process.exit(main_buf, :kill)
      assert_receive {:DOWN, ^monitor, :process, ^main_buf, :killed}

      restored = Lifecycle.close_popup(with_popup, 3)

      assert restored.workspace.windows.active == 2
      assert restored.workspace.buffers.active == other_buf
      assert Map.has_key?(restored.workspace.windows.map, 2)
      refute Map.has_key?(restored.workspace.windows.map, 3)
    end

    test "focused popup repairs the remaining editor surface when every buffer target is dead", %{
      state: state,
      main_buf: main_buf,
      popup_buf: popup_buf,
      table: table
    } do
      PopupRegistry.register(Rule.new("*Warnings*", focus: true), table)
      {:ok, with_popup} = Lifecycle.open_popup(state, "*Warnings*", popup_buf, registry: table)
      monitor = Process.monitor(main_buf)
      Process.exit(main_buf, :kill)
      assert_receive {:DOWN, ^monitor, :process, ^main_buf, :killed}

      restored = Lifecycle.close_popup(with_popup, 2)

      assert restored.workspace.windows.active == 1
      assert Map.has_key?(restored.workspace.windows.map, restored.workspace.windows.active)
      refute Map.has_key?(restored.workspace.windows.map, 2)
      assert restored.workspace.buffers.active == nil
      assert restored.workspace.buffers.list == []
      assert Map.fetch!(restored.workspace.windows.map, 1).content == {:empty, :semantic}
    end

    test "falls back to a remaining editor window when previous_active is gone", %{
      state: state,
      popup_buf: popup_buf
    } do
      rule = Rule.new("*Warnings*", focus: true)
      popup_window = Window.new(3, popup_buf, 24, 80)
      popup_window = %{popup_window | popup_meta: PopupActive.new(rule, 2)}

      {:ok, tree} = WindowTree.split(WindowTree.new(1), 1, :vertical, 3)

      state =
        %{
          state
          | workspace:
              SessionState.set_windows(state.workspace, %Windows{
                tree: tree,
                map: %{1 => state.workspace.windows.map[1], 3 => popup_window},
                active: 3,
                next_id: 4
              })
        }

      restored = Lifecycle.close_popup(state, 3)

      assert restored.workspace.windows.active == 1
      assert restored.workspace.buffers.active == state.workspace.buffers.active
      refute Map.has_key?(restored.workspace.windows.map, 3)
    end

    test "is a no-op for non-popup windows", %{state: state, table: _t} do
      result = Lifecycle.close_popup(state, 1)
      assert result.workspace.windows.tree == state.workspace.windows.tree
    end

    test "is a no-op for nonexistent window ids", %{state: state, table: _t} do
      result = Lifecycle.close_popup(state, 999)
      assert result.workspace.windows.tree == state.workspace.windows.tree
    end

    test "invalidates layout cache after closing", %{state: state, popup_buf: popup_buf, table: t} do
      PopupRegistry.register(Rule.new("*Warnings*"), t)
      {:ok, with_popup} = Lifecycle.open_popup(state, "*Warnings*", popup_buf, registry: t)

      with_popup =
        %{
          with_popup
          | render:
              MingaEditor.State.Render.stage_layout(with_popup.render, Layout.compute(with_popup))
        }

      assert %Layout{} = with_popup.render.layout

      restored = Lifecycle.close_popup(with_popup, 2)
      assert is_nil(restored.render.layout)
    end
  end

  describe "close_active_popup/1" do
    test "closes the active popup", %{state: state, popup_buf: popup_buf, table: t} do
      PopupRegistry.register(Rule.new("*Warnings*", focus: true), t)
      {:ok, with_popup} = Lifecycle.open_popup(state, "*Warnings*", popup_buf, registry: t)

      assert with_popup.workspace.windows.active == 2

      restored = Lifecycle.close_active_popup(with_popup)
      assert {:leaf, 1} = restored.workspace.windows.tree
      assert restored.workspace.windows.active == 1
    end

    test "is a no-op when active window is not a popup", %{state: state, table: _t} do
      result = Lifecycle.close_active_popup(state)
      assert result.workspace.windows.tree == state.workspace.windows.tree
    end
  end

  describe "closing one popup preserves other popups" do
    test "closing the first-opened popup does not clobber the second", %{
      state: state,
      popup_buf: popup_buf,
      table: t
    } do
      popup_buf2 = fake_pid()
      on_exit(fn -> Process.exit(popup_buf2, :kill) end)

      PopupRegistry.register(Rule.new("*Messages*", side: :bottom, size: {:percent, 25}), t)
      PopupRegistry.register(Rule.new("*Warnings*", side: :bottom, size: {:percent, 30}), t)

      # Open both popups
      {:ok, with_messages} = Lifecycle.open_popup(state, "*Messages*", popup_buf, registry: t)

      {:ok, with_both} =
        Lifecycle.open_popup(with_messages, "*Warnings*", popup_buf2, registry: t)

      # Should have 3 windows: main + Messages + Warnings
      assert map_size(with_both.workspace.windows.map) == 3

      # Close Messages (the first-opened popup, window 2)
      after_close = Lifecycle.close_popup(with_both, 2)

      # Warnings popup (window 3) should still exist
      assert map_size(after_close.workspace.windows.map) == 2
      assert Map.has_key?(after_close.workspace.windows.map, 1), "main window missing"
      assert Map.has_key?(after_close.workspace.windows.map, 3), "Warnings popup was clobbered"

      # Window 3 should still be in the tree
      leaves = WindowTree.leaves(after_close.workspace.windows.tree)
      assert 3 in leaves, "Warnings popup window not in tree"
    end

    test "closing the second-opened popup does not affect the first", %{
      state: state,
      popup_buf: popup_buf,
      table: t
    } do
      popup_buf2 = fake_pid()
      on_exit(fn -> Process.exit(popup_buf2, :kill) end)

      PopupRegistry.register(Rule.new("*Messages*", side: :bottom, size: {:percent, 25}), t)
      PopupRegistry.register(Rule.new("*Warnings*", side: :bottom, size: {:percent, 30}), t)

      {:ok, with_messages} = Lifecycle.open_popup(state, "*Messages*", popup_buf, registry: t)

      {:ok, with_both} =
        Lifecycle.open_popup(with_messages, "*Warnings*", popup_buf2, registry: t)

      # Close Warnings (the second-opened popup, window 3)
      after_close = Lifecycle.close_popup(with_both, 3)

      # Messages popup (window 2) should still exist
      assert map_size(after_close.workspace.windows.map) == 2
      assert Map.has_key?(after_close.workspace.windows.map, 1), "main window missing"
      assert Map.has_key?(after_close.workspace.windows.map, 2), "Messages popup was clobbered"

      leaves = WindowTree.leaves(after_close.workspace.windows.tree)
      assert 2 in leaves, "Messages popup window not in tree"
    end
  end

  describe "close_all_popups/1" do
    test "closes all popup windows", %{state: state, popup_buf: popup_buf, table: t} do
      PopupRegistry.register(Rule.new("*Warnings*", focus: false), t)
      {:ok, with_popup} = Lifecycle.open_popup(state, "*Warnings*", popup_buf, registry: t)

      # Verify popup exists
      assert map_size(with_popup.workspace.windows.map) == 2

      restored = Lifecycle.close_all_popups(with_popup)
      assert {:leaf, 1} = restored.workspace.windows.tree
      assert map_size(restored.workspace.windows.map) == 1
    end

    test "is a no-op when no popups are open", %{state: state, table: _t} do
      result = Lifecycle.close_all_popups(state)
      assert result.workspace.windows.tree == state.workspace.windows.tree
    end
  end

  describe "active_is_popup?/1" do
    test "returns false when active window is not a popup", %{state: state, table: _t} do
      refute Lifecycle.active_is_popup?(state)
    end

    test "returns true when active window is a popup", %{
      state: state,
      popup_buf: popup_buf,
      table: t
    } do
      PopupRegistry.register(Rule.new("*Warnings*", focus: true), t)
      {:ok, with_popup} = Lifecycle.open_popup(state, "*Warnings*", popup_buf, registry: t)

      assert Lifecycle.active_is_popup?(with_popup)
    end
  end

  describe "float display mode" do
    test "float popup adds window to map but not tree", %{
      state: state,
      popup_buf: popup_buf,
      table: t
    } do
      PopupRegistry.register(Rule.new("*Help*", display: :float, focus: true), t)
      {:ok, with_popup} = Lifecycle.open_popup(state, "*Help*", popup_buf, registry: t)

      # Window map has 2 entries (main + popup)
      assert map_size(with_popup.workspace.windows.map) == 2

      # Tree still only has the original leaf (no split was created)
      assert with_popup.workspace.windows.tree == WindowTree.new(1)
    end

    test "float popup focuses the new window when focus: true", %{
      state: state,
      popup_buf: popup_buf,
      table: t
    } do
      PopupRegistry.register(Rule.new("*Help*", display: :float, focus: true), t)
      {:ok, with_popup} = Lifecycle.open_popup(state, "*Help*", popup_buf, registry: t)

      assert with_popup.workspace.windows.active == 2
    end

    test "float popup does not steal focus when focus: false", %{
      state: state,
      popup_buf: popup_buf,
      table: t
    } do
      PopupRegistry.register(Rule.new("*Help*", display: :float, focus: false), t)
      {:ok, with_popup} = Lifecycle.open_popup(state, "*Help*", popup_buf, registry: t)

      assert with_popup.workspace.windows.active == 1
    end

    test "closing a float popup removes window and restores focus", %{
      state: state,
      popup_buf: popup_buf,
      table: t
    } do
      PopupRegistry.register(Rule.new("*Help*", display: :float, focus: true), t)
      {:ok, with_popup} = Lifecycle.open_popup(state, "*Help*", popup_buf, registry: t)

      restored = Lifecycle.close_popup(with_popup, 2)

      assert map_size(restored.workspace.windows.map) == 1
      assert restored.workspace.windows.active == 1
      assert restored.workspace.windows.tree == WindowTree.new(1)
    end

    test "float popup has popup_meta with the rule", %{
      state: state,
      popup_buf: popup_buf,
      table: t
    } do
      PopupRegistry.register(Rule.new("*Help*", display: :float, border: :double), t)
      {:ok, with_popup} = Lifecycle.open_popup(state, "*Help*", popup_buf, registry: t)

      popup_window = with_popup.workspace.windows.map[2]
      assert Window.popup?(popup_window)
      assert popup_window.popup_meta.rule.display == :float
      assert popup_window.popup_meta.rule.border == :double
    end
  end
end
