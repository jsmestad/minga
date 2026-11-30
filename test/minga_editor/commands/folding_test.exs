defmodule MingaEditor.Commands.FoldingTest do
  use ExUnit.Case, async: true

  alias Minga.Buffer.Process, as: BufferProcess
  alias Minga.Editing.Fold.Range, as: FoldRange
  alias MingaEditor.Commands.Folding
  alias MingaEditor.FoldMap
  alias MingaEditor.State, as: EditorState
  alias MingaEditor.State.Windows
  alias MingaEditor.Window
  alias MingaEditor.WindowTree
  alias MingaEditor.Session.State, as: SessionState

  describe "execute_at_line/2" do
    test "toggles the fold at the given line without using the cursor line" do
      state = editor_state_with_fold_range(FoldRange.new!(5, 9))

      state = Folding.execute_at_line(state, 5)
      window = MingaEditor.Session.State.active_window_struct(state.workspace)

      assert FoldMap.fold_at(window.fold_map, 5) != :none
      assert FoldMap.fold_at(window.fold_map, 0) == :none
    end

    test "toggles an already folded line back open" do
      state = editor_state_with_fold_range(FoldRange.new!(5, 9))

      state = Folding.execute_at_line(state, 5)
      state = Folding.execute_at_line(state, 5)
      window = MingaEditor.Session.State.active_window_struct(state.workspace)

      assert FoldMap.fold_at(window.fold_map, 5) == :none
    end

    test "targets the requested window instead of the active window" do
      state = editor_state_with_two_windows(FoldRange.new!(5, 9))

      state = Folding.execute_at_line(state, 2, 5)

      active_window = state.workspace.windows.map[1]
      clicked_window = state.workspace.windows.map[2]

      assert FoldMap.fold_at(active_window.fold_map, 5) == :none
      assert FoldMap.fold_at(clicked_window.fold_map, 5) != :none
      assert state.workspace.windows.active == 1
    end
  end

  describe "fold commands at the cursor" do
    # The active window's cursor is the buffer's. The window's stored cursor stays at {0, 0} here, as it does in
    # the running editor, so a command that read it would act on line 0.
    for command <- [:fold_toggle, :fold_close, :fold_close_recursive] do
      test "#{command} acts on the buffer's cursor line" do
        state = editor_state_with_fold_range(FoldRange.new!(5, 9))
        BufferProcess.move_to(buffer(state), {5, 0})

        state = Folding.execute(state, unquote(command))

        assert FoldMap.fold_at(active_window(state).fold_map, 5) != :none
      end
    end

    for command <- [:fold_toggle, :fold_open, :fold_open_recursive] do
      test "#{command} opens the closed fold under the buffer's cursor" do
        state = editor_state_with_fold_range(FoldRange.new!(5, 9)) |> Folding.execute_at_line(5)
        BufferProcess.move_to(buffer(state), {5, 0})

        state = Folding.execute(state, unquote(command))

        assert FoldMap.fold_at(active_window(state).fold_map, 5) == :none
      end
    end

    test "a fold that closes over the cursor moves the cursor to the fold's first line" do
      state = editor_state_with_fold_range(FoldRange.new!(5, 9))
      BufferProcess.move_to(buffer(state), {7, 3})

      Folding.execute(state, :fold_close)

      assert BufferProcess.cursor(buffer(state)) == {5, 3}
    end

    test "closing every fold moves a hidden cursor to its fold's first line" do
      state = editor_state_with_fold_range(FoldRange.new!(5, 9))
      BufferProcess.move_to(buffer(state), {9, 0})

      Folding.execute(state, :fold_close_all)

      assert BufferProcess.cursor(buffer(state)) == {5, 0}
    end

    test "a cursor outside the fold stays where it is" do
      state = editor_state_with_fold_range(FoldRange.new!(5, 9))
      BufferProcess.move_to(buffer(state), {12, 2})

      Folding.execute_at_line(state, 5)

      assert BufferProcess.cursor(buffer(state)) == {12, 2}
    end

    test "a fold closed in an inactive window leaves the buffer's cursor alone" do
      state = editor_state_with_two_windows(FoldRange.new!(5, 9))
      BufferProcess.move_to(buffer(state), {7, 0})

      Folding.execute_at_line(state, 2, 5)

      assert BufferProcess.cursor(buffer(state)) == {7, 0}
    end
  end

  defp start_buffer do
    content = Enum.map_join(0..19, "\n", &"line #{&1}")
    start_supervised!({BufferProcess, content: content}, id: make_ref())
  end

  defp active_window(state), do: MingaEditor.Session.State.active_window_struct(state.workspace)

  defp buffer(state) do
    %Window{content: {:buffer, buffer}} = active_window(state)
    buffer
  end

  defp editor_state_with_fold_range(range) do
    buffer = start_buffer()

    window =
      1
      |> Window.new(buffer, 24, 80)
      |> Window.set_extension_fold_ranges([range], [])

    windows =
      %Windows{}
      |> Windows.set_tree(WindowTree.new(1))
      |> Windows.set_map(%{1 => window})
      |> Windows.set_active(1)

    workspace =
      %SessionState{}
      |> SessionState.set_windows(windows)

    %EditorState{frontend: %MingaEditor.State.Frontend{port_manager: nil}, workspace: workspace}
  end

  defp editor_state_with_two_windows(range) do
    buffer = start_buffer()

    active_window =
      1
      |> Window.new(buffer, 24, 80)
      |> Window.set_extension_fold_ranges([range], [])

    clicked_window =
      2
      |> Window.new(buffer, 24, 80)
      |> Window.set_extension_fold_ranges([range], [])

    windows =
      %Windows{}
      |> Windows.set_tree(WindowTree.new(1))
      |> Windows.set_map(%{1 => active_window, 2 => clicked_window})
      |> Windows.set_active(1)

    workspace =
      %SessionState{}
      |> SessionState.set_windows(windows)

    %EditorState{frontend: %MingaEditor.State.Frontend{port_manager: nil}, workspace: workspace}
  end
end
