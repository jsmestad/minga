defmodule MingaEditor.UI.Picker.RemoteFileConflictSourceTest do
  use Minga.Test.EditorCase, async: true, rendering: :disabled

  alias Minga.Buffer

  setup do
    path = Path.join(Minga.Test.TempDir.create!(), "remote.txt")
    File.write!(path, "original\n")
    buffer = start_supervised!({Buffer, file_path: path, storage: {:remote, node(), path}})
    Buffer.set_option(buffer, :auto_save_delay_ms, 0)
    ctx = start_editor_with_buffer(buffer)
    :ok = Buffer.insert_text(buffer, "draft ")
    File.write!(path, "remote A\n")
    send_keys_sync(ctx, ":w<CR>")
    assert picker_open?(ctx)
    %{ctx: ctx, buffer: buffer, path: path}
  end

  test "reload accepts the offered remote bytes as the saved baseline", %{
    ctx: ctx,
    buffer: buffer,
    path: path
  } do
    send_keys_sync(ctx, "<CR>")
    assert Buffer.content(buffer) == "remote A\n"
    refute Buffer.dirty?(buffer)
    :ok = Buffer.move_to(buffer, {0, 0})
    :ok = Buffer.insert_text(buffer, "my next edit ")
    assert :ok = Buffer.save(buffer)
    assert File.read!(path) == "my next edit remote A\n"
  end

  test "an edit made after the picker opened survives Reload", %{
    ctx: ctx,
    buffer: buffer,
    path: path
  } do
    :ok = Buffer.insert_text(buffer, "later ")
    send_keys_sync(ctx, "<CR>")
    assert Buffer.content(buffer) == "draft later original\n"
    assert Buffer.dirty?(buffer)
    assert Buffer.save(buffer) == {:error, :file_changed}
    assert File.read!(path) == "remote A\n"
    assert notice_message(ctx) =~ "Save again"
  end

  test "a second server edit invalidates the offer even at the same size and timestamp", %{
    ctx: ctx,
    buffer: buffer,
    path: path
  } do
    stamp = File.stat!(path, time: :posix).mtime
    File.write!(path, "remote B\n")
    File.touch!(path, stamp)
    send_keys_sync(ctx, "<CR>")
    assert Buffer.content(buffer) == "draft original\n"
    assert Buffer.dirty?(buffer)
    assert Buffer.save(buffer) == {:error, :file_changed}
    assert File.read!(path) == "remote B\n"
  end

  test "an undo back to the offered bytes does not revive a stale discard decision", %{
    ctx: ctx,
    buffer: buffer
  } do
    :ok = Buffer.break_undo_coalescing(buffer)
    :ok = Buffer.insert_text(buffer, "transient")
    Buffer.undo(buffer)
    assert Buffer.content(buffer) == "draft original\n"
    send_keys_sync(ctx, "<CR>")
    assert Buffer.content(buffer) == "draft original\n"
    assert Buffer.dirty?(buffer)
  end

  test "a newly read-only buffer refuses discard", %{ctx: ctx, buffer: buffer} do
    :ok = Buffer.set_read_only(buffer, true)
    send_keys_sync(ctx, "<CR>")
    assert Buffer.content(buffer) == "draft original\n"
    assert Buffer.dirty?(buffer)
  end

  test "retargeting the same buffer does not carry discard permission to the new file", %{
    ctx: ctx,
    buffer: buffer,
    path: path
  } do
    new_path = path <> ".renamed"
    File.rename!(path, new_path)
    assert :ok = Buffer.retarget_path(buffer, new_path)
    send_keys_sync(ctx, "<CR>")
    assert Buffer.file_path(buffer) == new_path
    assert Buffer.content(buffer) == "draft original\n"
    assert Buffer.dirty?(buffer)
    assert File.read!(new_path) == "remote A\n"
  end

  test "losing the remote file does not accept the cached bytes", %{
    ctx: ctx,
    buffer: buffer,
    path: path
  } do
    File.rm!(path)
    send_keys_sync(ctx, "<CR>")
    assert Buffer.content(buffer) == "draft original\n"
    assert Buffer.dirty?(buffer)
    refute File.exists?(path)
    assert notice_message(ctx) =~ "enoent"
  end
end
