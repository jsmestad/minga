defmodule MingaEditor.Commands.LinewiseRegisterTest do
  @moduledoc """
  Regression coverage for linewise p/P preserving meaningful trailing empty rows.

  These tests drive the real yank and put key commands through a headless editor.
  """

  use Minga.Test.EditorCase, async: true, rendering: :disabled

  for {keys, source, expected} <- [
        {"yyp", "alpha\r\nbeta\r\ngamma\r\n", "alpha\r\nalpha\r\nbeta\r\ngamma\r\n"},
        {"yyP", "alpha\r\nbeta\r\ngamma\r\n", "alpha\r\nalpha\r\nbeta\r\ngamma\r\n"},
        {"2yy2p", "a\r\nb\r\nc\r\n", "a\r\na\r\nb\r\na\r\nb\r\nb\r\nc\r\n"},
        {"2yy2P", "a\r\nb\r\nc\r\n", "a\r\nb\r\na\r\nb\r\na\r\nb\r\nc\r\n"},
        {~S["ayyj"Ayyj"a2p], "a\r\nb\r\nc\r\n", "a\r\nb\r\nc\r\na\r\nb\r\na\r\nb\r\n"},
        {
          ~S[2G0"ay2$gg"Ayy"ap],
          "alpha\r\nbeta\r\ngamma",
          "alpha\r\nbeta\r\ngamma\r\nalpha\r\nbeta\r\ngamma"
        },
        {
          ~S["ayy2G0"Ay2$gg"ap],
          "alpha\r\nbeta\r\ngamma",
          "alpha\r\nalpha\r\nbeta\r\ngamma\r\nbeta\r\ngamma"
        },
        {~S[G"ayygg"Ayy"ap], "a\r\nb\r", "a\r\nb\r\r\na\r\nb\r"},
        {"2yy2P", "界🙂\r\ncafé\r\n終\r\n", "界🙂\r\ncafé\r\n界🙂\r\ncafé\r\n界🙂\r\ncafé\r\n終\r\n"},
        {"2yyjp", "a\r\n\r\nc\r\n", "a\r\n\r\na\r\n\r\nc\r\n"},
        {"2yyjP", "a\r\n\r\nc\r\n", "a\r\na\r\n\r\n\r\nc\r\n"},
        {"Vjyp", "a\r\nb\r\nc\r\n", "a\r\nb\r\na\r\nb\r\nc\r\n"},
        {"ddP", "a\r\nb\r\nc\r\n", "a\r\nb\r\nc\r\n"},
        {"jyyP", "a\r\nb\r\n", "a\r\nb\r\nb\r\n"},
        {"jyyp", "a\r\nb\r\n", "a\r\nb\r\nb\r\n"},
        {"Gyyp", "a\r\nb", "a\r\nb\r\nb"},
        {"GyyP", "a\r\nb", "a\r\nb\r\nb"},
        {"yyp", "a\rb\r\nc\nlast\r\n", "a\rb\r\na\rb\r\nc\nlast\r\n"},
        {"2yyjp", "a\r\nb\nc\r\n", "a\r\nb\na\nb\nc\r\n"},
        {"Gyyp", "a\r\nb\r", "a\r\nb\r\r\nb\r"},
        {"vlyjp", "AB\r\nTARGET\r\n", "AB\r\nTAABRGET\r\n"}
      ] do
    @tag :tmp_dir
    test "#{inspect(keys)} writes correct bytes for #{inspect(source)}", %{tmp_dir: root} do
      path = Path.join(root, "document.txt")
      File.write!(path, unquote(source))
      ctx = start_editor(unquote(source), file_path: path, project_root: root)
      send_keys_sync(ctx, unquote(keys))
      send_keys_sync(ctx, ":w<CR>")

      assert File.read!(path) == unquote(expected)
    end
  end

  for {source_separator, destination_separator} <- [{"\r\n", "\n"}, {"\n", "\r\n"}] do
    @tag :tmp_dir
    test "linewise registers transfer from #{inspect(source_separator)} to #{inspect(destination_separator)}",
         %{tmp_dir: root} do
      source = Enum.join(["a", "", "b"], unquote(source_separator))
      destination = Enum.join(["target", "anchor", ""], unquote(destination_separator))
      source_path = Path.join(root, "source.txt")
      destination_path = Path.join(root, "destination.txt")
      File.write!(source_path, source)
      File.write!(destination_path, destination)
      ctx = start_editor(source, file_path: source_path, project_root: root)

      send_keys_sync(ctx, "2yy")
      :ok = MingaEditor.open_file(ctx.editor, destination_path)
      send_keys_sync(ctx, "p:w<CR>")

      assert File.read!(destination_path) ==
               Enum.join(["target", "a", "", "anchor", ""], unquote(destination_separator))
    end
  end

  test "p preserves a trailing empty row from a linewise yank" do
    ctx = start_editor("FIRST\n\nTARGET\nANCHOR")

    send_keys_sync(ctx, "Vjy")
    send_keys_sync(ctx, "jp")

    assert buffer_content(ctx) == "FIRST\n\nTARGET\nFIRST\n\nANCHOR"
  end

  test "P preserves a trailing empty row from a linewise yank" do
    ctx = start_editor("FIRST\n\nTARGET\nANCHOR")

    send_keys_sync(ctx, "Vjy")
    send_keys_sync(ctx, "jP")

    assert buffer_content(ctx) == "FIRST\n\nFIRST\n\nTARGET\nANCHOR"
  end

  test "p preserves a trailing empty row when the target is at EOF" do
    ctx = start_editor("FIRST\n\nTARGET")

    send_keys_sync(ctx, "Vjy")
    send_keys_sync(ctx, "jGp")

    assert buffer_content(ctx) == "FIRST\n\nTARGET\nFIRST\n"
  end

  test "P preserves a trailing empty row when the target is at EOF" do
    ctx = start_editor("FIRST\n\nTARGET")

    send_keys_sync(ctx, "Vjy")
    send_keys_sync(ctx, "jGP")

    assert buffer_content(ctx) == "FIRST\n\nFIRST\n\nTARGET"
  end

  test "p keeps an all-empty linewise yank" do
    ctx = start_editor("\nTARGET")

    send_keys_sync(ctx, "yyjGp")

    assert buffer_content(ctx) == "\nTARGET\n"
  end

  test "p keeps multiple all-empty linewise yanked rows" do
    ctx = start_editor("\n\nTARGET")

    send_keys_sync(ctx, "Vjy")
    send_keys_sync(ctx, "jp")

    assert buffer_content(ctx) == "\n\nTARGET\n\n"
  end

  test "p keeps nonblank linewise yanks unchanged" do
    ctx = start_editor("FIRST\nSECOND\nTARGET")

    send_keys_sync(ctx, "Vjy")
    send_keys_sync(ctx, "jp")

    assert buffer_content(ctx) == "FIRST\nSECOND\nTARGET\nFIRST\nSECOND"
  end

  test "p keeps characterwise yanks unchanged" do
    ctx = start_editor("AB\nTARGET")

    send_keys_sync(ctx, "vly")
    send_keys_sync(ctx, "jp")

    assert buffer_content(ctx) == "AB\nTAABRGET"
  end
end
