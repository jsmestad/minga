defmodule MingaEditor.Integration.LineEndOperatorSaveTest do
  use Minga.Test.EditorCase, async: true, rendering: :disabled

  alias Minga.Buffer

  @moduletag :tmp_dir

  for separator <- ["\r\n", "\n"],
      {keys, lines} <- [
        {"lD", ["a", "beta", "gamma", ""]},
        {"ld$", ["a", "beta", "gamma", ""]},
        {"Cz<Esc>", ["z", "beta", "gamma", ""]},
        {"lc$z<Esc>", ["az", "beta", "gamma", ""]},
        {"ld2$", ["a", "gamma", ""]},
        {"lc2$z<Esc>", ["az", "gamma", ""]},
        {"J", ["alpha beta", "gamma", ""]},
        {"dd", ["beta", "gamma", ""]}
      ] do
    source = Enum.join(["alpha", "beta", "gamma", ""], separator)
    expected = Enum.join(lines, separator)

    test "#{keys} saves with #{inspect(separator)} intact", %{tmp_dir: root} do
      assert_saved(root, unquote(source), unquote(keys), unquote(expected))
    end
  end

  for wrap <- [true, false],
      separator <- ["\r\n", "\n"],
      {keys, lines} <- [
        {"D", ["", "beta", "gamma", ""]},
        {"$D", ["alph", "beta", "gamma", ""]},
        {"A!<Esc>", ["alpha!", "beta", "gamma", ""]},
        {"$x", ["alph", "beta", "gamma", ""]}
      ] do
    source = Enum.join(["alpha", "beta", "gamma", ""], separator)
    expected = Enum.join(lines, separator)

    test "#{keys} saves #{inspect(separator)} with wrap=#{wrap}", %{tmp_dir: root} do
      assert_saved(root, unquote(source), unquote(keys), unquote(expected), unquote(wrap))
    end
  end

  for separator <- ["\r\n", "\n"],
      {keys, lines} <- [
        {"jD", ["alpha", "", "gamma", ""]},
        {"jd$", ["alpha", "", "gamma", ""]},
        {"jCz<Esc>", ["alpha", "z", "gamma", ""]},
        {"jc$z<Esc>", ["alpha", "z", "gamma", ""]},
        {"ld2$", ["a", "gamma", ""]},
        {"lc2$z<Esc>", ["az", "gamma", ""]}
      ] do
    source = Enum.join(["alpha", "", "gamma", ""], separator)
    expected = Enum.join(lines, separator)

    test "#{keys} preserves the blank target's #{inspect(separator)} terminator", %{tmp_dir: root} do
      assert_saved(root, unquote(source), unquote(keys), unquote(expected))
    end
  end

  test "counted change retains a mixed target line's actual separator", %{tmp_dir: root} do
    assert_saved(root, "alpha\r\nbeta\ngamma\r\n", "lc2$z<Esc>", "az\ngamma\r\n")
  end

  test "counted change crosses a CRLF before a blank LF line without leaving CR", %{tmp_dir: root} do
    assert_saved(root, "alpha\r\n\ngamma\r\n", "lc2$z<Esc>", "az\ngamma\r\n")
  end

  test "a bare CR on an unterminated final line is content", %{tmp_dir: root} do
    assert_saved(root, "alpha\r\nbeta\r", "jllllD", "alpha\r\nbeta")
  end

  defp assert_saved(root, source, keys, expected, wrap \\ true) do
    path = Path.join(root, "document.txt")
    File.write!(path, source)
    ctx = start_editor(source, file_path: path, project_root: root)
    assert {:ok, _previous} = Buffer.set_option(active_buffer(ctx), :wrap, wrap)
    send_keys_sync(ctx, keys)
    send_keys_sync(ctx, ":w<CR>")
    assert File.read!(path) == expected
    assert buffer_content(ctx) == expected
  end
end
