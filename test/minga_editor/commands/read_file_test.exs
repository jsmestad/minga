defmodule MingaEditor.Commands.ReadFileTest do
  use Minga.Test.EditorCase, async: true, rendering: :disabled

  alias Minga.Buffer

  @moduletag :tmp_dir

  for {target, keys, command, source, expected, cursor} <- [
        {"alpha\nbeta\n", "ll", "read", "  one\ntwo", "alpha\n  one\ntwo\nbeta\n", {1, 2}},
        {"alpha\r\nbeta", "jl", "r", "one\r\ntwo", "alpha\r\nbeta\r\none\r\ntwo", {2, 0}}
      ] do
    test "#{command}: #{inspect(target)} at #{inspect(keys)} reads #{inspect(source)}", %{
      tmp_dir: root
    } do
      {ctx, target_path, source_path} = open_files(root, unquote(target), unquote(source))
      send_keys_sync(ctx, unquote(keys))
      original_cursor = buffer_cursor(ctx)
      send_keys_sync(ctx, ":#{unquote(command)} #{source_path}<CR>")
      assert buffer_content(ctx) == unquote(expected)
      assert buffer_cursor(ctx) == unquote(cursor)
      send_keys_sync(ctx, ":w<CR>")
      assert File.read!(target_path) == unquote(expected)
      send_keys_sync(ctx, "u")
      assert buffer_content(ctx) == unquote(target)
      assert buffer_cursor(ctx) == original_cursor
      send_keys_sync(ctx, "<C-r>")
      assert buffer_content(ctx) == unquote(expected)
    end
  end

  test "empty input does not dirty the buffer or create an undo step", %{tmp_dir: root} do
    {ctx, _, source_path} = open_files(root, "alpha\nbeta\n", "")
    send_keys_sync(ctx, "ll")
    send_keys_sync(ctx, ":read #{source_path}<CR>")
    assert buffer_content(ctx) == "alpha\nbeta\n"
    refute Buffer.dirty?(active_buffer(ctx))
    assert buffer_cursor(ctx) == {0, 2}
    send_keys_sync(ctx, "ix<Esc>")
    changed = buffer_content(ctx)
    assert changed == "alxpha\nbeta\n"
    send_keys_sync(ctx, ":read #{source_path}<CR>")
    assert buffer_content(ctx) == changed
    send_keys_sync(ctx, "u")
    assert buffer_content(ctx) == "alpha\nbeta\n"
  end

  test "source errors and read-only destinations do not edit the target", %{tmp_dir: root} do
    {ctx, _, source_path} = open_files(root, "alpha\nbeta\n", "one\n")
    send_keys_sync(ctx, "ll")
    send_keys_sync(ctx, ":read #{source_path}.missing<CR>")
    assert notice_message(ctx) =~ "Failed to read"
    assert buffer_content(ctx) == "alpha\nbeta\n"
    assert buffer_cursor(ctx) == {0, 2}

    Buffer.set_read_only(active_buffer(ctx), true)
    send_keys_sync(ctx, ":r #{source_path}<CR>")
    assert notice_message(ctx) =~ "read-only"
    assert buffer_content(ctx) == "alpha\nbeta\n"
    assert buffer_cursor(ctx) == {0, 2}
    refute Buffer.dirty?(active_buffer(ctx))
  end

  test "marks on existing lines survive the splice", %{tmp_dir: root} do
    {ctx, _, source_path} = open_files(root, "alpha\nbeta\ngamma\n", "one\ntwo\n")
    send_keys_sync(ctx, "llmaj0lmbggl")
    send_keys_sync(ctx, ":r #{source_path}<CR>")
    send_keys_sync(ctx, "`a")
    assert buffer_cursor(ctx) == {0, 2}
    send_keys_sync(ctx, "`b")
    assert buffer_cursor(ctx) == {3, 1}
    send_keys_sync(ctx, "u`a")
    assert buffer_cursor(ctx) == {0, 2}
    send_keys_sync(ctx, "`b")
    assert buffer_cursor(ctx) == {1, 1}
    send_keys_sync(ctx, "<C-r>`b")
    assert buffer_cursor(ctx) == {3, 1}
  end

  test "a parked split cursor follows its original line through read and undo", %{tmp_dir: root} do
    {ctx, _, source_path} = open_files(root, "alpha\nbeta\ngamma\n", "one\ntwo\n")
    parked = active_window_id(ctx)
    send_keys_sync(ctx, "j2l<Space>wv<Space>wlgg0l")
    editing = active_window_id(ctx)
    refute editing == parked
    assert buffer_cursor(ctx) == {0, 1}

    send_keys_sync(ctx, ":r #{source_path}<CR>")
    send_keys_sync(ctx, "<Space>wh")
    assert active_window_id(ctx) == parked
    assert buffer_cursor(ctx) == {3, 2}

    send_keys_sync(ctx, "<Space>wlu<Space>wh")
    assert buffer_cursor(ctx) == {1, 2}
    assert buffer_content(ctx) == "alpha\nbeta\ngamma\n"

    send_keys_sync(ctx, "<Space>wl<C-r><Space>wh")
    assert buffer_cursor(ctx) == {3, 2}
    assert buffer_content(ctx) == "alpha\none\ntwo\nbeta\ngamma\n"
  end

  defp open_files(root, target, source) do
    target_path = Path.join(root, "target.txt")
    source_path = Path.join(root, "source.txt")
    File.write!(target_path, target)
    File.write!(source_path, source)
    {start_editor(target, file_path: target_path, project_root: root), target_path, source_path}
  end
end
