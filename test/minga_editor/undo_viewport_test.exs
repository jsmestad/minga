defmodule MingaEditor.UndoViewportTest do
  use Minga.Test.EditorCase, async: true

  alias Minga.Buffer

  @tag :tmp_dir
  test "H targets the displayed top row before deleting, with or without saved edit history", %{
    tmp_dir: directory
  } do
    lines = for n <- 1..96, do: "ROW#{String.pad_leading(Integer.to_string(n), 3, "0")} unique"
    content = Enum.join(lines, "\n")

    displayed_tops =
      for history <- [:fresh, :saved_undo] do
        path = Path.join(directory, "#{history}.txt")
        File.write!(path, content)
        ctx = start_editor(content, file_path: path, width: 86, height: 22)
        Buffer.set_option(ctx.buffer, :wrap, false)
        Buffer.set_option(ctx.buffer, :scroll_margin, 3)

        if history == :saved_undo do
          send_keys_sync(ctx, "dd:w<CR>")
          assert File.read!(path) == Enum.join(tl(lines), "\n")
          send_keys_sync(ctx, "u")
          assert buffer_content(ctx) == content
        end

        send_keys_sync(ctx, "gg42Gzt10jL")
        [row] = Enum.find_value(screen_text(ctx), &Regex.run(~r/ROW\d{3}/, &1))
        index = Enum.find_index(lines, &String.starts_with?(&1, row))

        send_keys_sync(ctx, "H")
        assert {^index, 0} = buffer_cursor(ctx)
        {screen_line, _column} = screen_cursor(ctx)
        assert screen_row(ctx, screen_line) =~ row

        send_keys_sync(ctx, "dd:w<CR>")
        assert String.split(File.read!(path), "\n") == List.delete_at(lines, index)
        row
      end

    assert [first, first] = displayed_tops
  end
end
