defmodule MingaEditor.Commands.BufferManagementSaveTransformTest do
  use ExUnit.Case, async: true

  import MingaEditor.CommandStateHelpers

  alias Minga.Buffer.Process, as: BufferProcess
  alias MingaEditor.Commands.BufferManagement
  alias MingaEditor.Commands.Editing

  @moduletag :tmp_dir

  test "ordinary save uses the active buffer's whitespace options", %{tmp_dir: tmp_dir} do
    path = Path.join(tmp_dir, "editor-save-crlf.txt")
    File.write!(path, "alpha  \r\nbeta")
    buffer = start_file_buffer(path)
    assert {:ok, _previous} = BufferProcess.set_option(buffer, :trim_trailing_whitespace, true)
    assert {:ok, _previous} = BufferProcess.set_option(buffer, :insert_final_newline, true)

    state = command_state(buffer)
    assert %{workspace: %{buffers: %{active: ^buffer}}} = BufferManagement.execute(state, :save)

    assert BufferProcess.content(buffer) == "alpha\r\nbeta\r\n"
    assert File.read!(path) == "alpha\r\nbeta\r\n"
  end

  for separator <- ["\r\n", "\n"],
      {command, position, before, after_, cursor} <- [
        {:insert_newline, {0, 2}, "al", "pha", {1, 0}},
        {:insert_line_below, {0, 0}, "alpha", "", {1, 0}},
        {:insert_line_above, {1, 0}, "alpha", "", {1, 0}}
      ] do
    test "#{command} preserves #{inspect(separator)} in a file", %{tmp_dir: tmp_dir} do
      separator = unquote(separator)
      path = Path.join(tmp_dir, "new-line.txt")
      File.write!(path, "alpha" <> separator <> "beta" <> separator)
      buffer = start_file_buffer(path)
      state = command_state(buffer)
      BufferProcess.move_to(buffer, unquote(position))
      Editing.execute(state, unquote(command))

      assert BufferProcess.cursor(buffer) == unquote(cursor)
      Editing.execute(state, {:insert_char, "new"})
      BufferManagement.execute(state, :save)

      expected =
        unquote(before) <>
          separator <> "new" <> unquote(after_) <> separator <> "beta" <> separator

      assert BufferProcess.content(buffer) == expected
      assert File.read!(path) == expected
    end
  end

  test "new lines follow the local separator, including the unterminated final line", %{
    tmp_dir: tmp_dir
  } do
    path = Path.join(tmp_dir, "mixed.txt")
    File.write!(path, "alpha\r\nbeta\ngamma\r\ndelta")
    buffer = start_file_buffer(path)
    state = command_state(buffer)

    BufferProcess.move_to(buffer, {1, 0})
    Editing.execute(state, :insert_line_below)
    Editing.execute(state, {:insert_char, "new"})
    BufferProcess.move_to(buffer, {4, 5})
    Editing.execute(state, :insert_newline)
    Editing.execute(state, {:insert_char, "last"})
    BufferManagement.execute(state, :save)

    assert File.read!(path) == "alpha\r\nbeta\nnew\ngamma\r\ndelta\r\nlast"
  end

  test "a file with no existing separator defaults to LF", %{tmp_dir: tmp_dir} do
    path = Path.join(tmp_dir, "one-line.txt")
    File.write!(path, "alpha")
    buffer = start_file_buffer(path)
    state = command_state(buffer)

    Editing.execute(state, :insert_line_below)
    Editing.execute(state, {:insert_char, "new"})
    BufferManagement.execute(state, :save)

    assert File.read!(path) == "alpha\nnew"
  end

  for {command, position} <- [
        {:insert_newline, {0, 2}},
        {:insert_line_below, {0, 0}},
        {:insert_line_above, {1, 0}}
      ] do
    test "#{command} does not copy CR into indentation on a blank line", %{tmp_dir: tmp_dir} do
      path = Path.join(tmp_dir, "blank-line.txt")
      File.write!(path, "  \r\nbeta\r\n")
      buffer = start_file_buffer(path)
      state = command_state(buffer)
      BufferProcess.move_to(buffer, unquote(position))

      Editing.execute(state, unquote(command))
      assert BufferProcess.cursor(buffer) == {1, 2}
      Editing.execute(state, {:insert_char, "new"})
      BufferManagement.execute(state, :save)

      assert File.read!(path) == "  \r\n  new\r\nbeta\r\n"
    end
  end

  @spec start_file_buffer(String.t()) :: pid()
  defp start_file_buffer(path) do
    start_supervised!({BufferProcess, file_path: path}, id: {BufferProcess, make_ref()})
  end
end
