defmodule MingaEditor.FileChangeTest do
  @moduledoc """
  Editor-level file-change behavior.

  These tests assert observable buffer outcomes and the conflict prompt contract. Lower-level save-state and mtime conflict rules live in buffer tests.
  """

  use Minga.Test.EditorCase, async: true, rendering: :disabled
  alias Minga.FileWatcher
  alias Minga.FileWatcher.ReadyEvent
  alias Minga.Project.FileTree
  alias Minga.Test.HeadlessPort
  alias MingaEditor.FileWatcherHelpers
  alias MingaEditor.Handlers.EventDispatcher
  alias MingaEditor.State, as: EditorState
  alias MingaEditor.State.Buffers
  alias MingaEditor.State.FileTree, as: FileTreeState

  @tag :tmp_dir
  test "unmodified buffer silently reloads on file change", %{tmp_dir: tmp_dir} do
    path = Path.join(tmp_dir, "auto.txt")
    File.write!(path, "original")
    ctx = start_editor("original", file_path: path)

    File.write!(path, "updated externally")
    notify_file_changed(ctx, path)

    assert buffer_content(ctx) == "updated externally"
    assert notice_message(ctx) =~ "reloaded"
  end

  @tag :tmp_dir
  test "clean buffer reloads an atomic same-size replacement with unchanged metadata", %{
    tmp_dir: tmp_dir
  } do
    path = Path.join(tmp_dir, "same-metadata.txt")
    File.write!(path, "aaaa")
    %{mtime: mtime} = File.stat!(path, time: :posix)
    ctx = start_editor("aaaa", file_path: path)

    atomic_replace(path, "bbbb")
    File.touch!(path, mtime)
    assert %{mtime: ^mtime, size: 4} = File.stat!(path, time: :posix)
    notify_file_changed(ctx, path)

    assert buffer_content(ctx) == "bbbb"
    assert notice_message(ctx) =~ "reloaded"
  end

  @tag :tmp_dir
  test "clean buffer acknowledges metadata-only drift when content is unchanged", %{
    tmp_dir: tmp_dir
  } do
    path = Path.join(tmp_dir, "same-content.txt")
    File.write!(path, "aaaa")
    %{mtime: mtime} = File.stat!(path, time: :posix)
    ctx = start_editor("aaaa", file_path: path)

    File.touch!(path, mtime + 1)
    notify_file_changed(ctx, path)

    assert buffer_content(ctx) == "aaaa"
    assert notice_message(ctx) == nil
    assert Minga.Buffer.State.mtime(:sys.get_state(ctx.buffer)) == mtime + 1
  end

  @tag :tmp_dir
  test "dirty buffer prompts after a metadata-only event when content later changes", %{
    tmp_dir: tmp_dir
  } do
    path = Path.join(tmp_dir, "dirty-after-metadata.txt")
    File.write!(path, "aaaa")
    %{mtime: mtime} = File.stat!(path, time: :posix)
    ctx = start_editor("aaaa", file_path: path)

    File.touch!(path, mtime + 1)
    notify_file_changed(ctx, path)
    send_keys_sync(ctx, "ix<Esc>")

    File.write!(path, "bbbb")
    notify_file_changed(ctx, path)

    assert conflict_open?(ctx)
    assert String.contains?(buffer_content(ctx), "x")
  end

  @tag :tmp_dir
  test "dirty buffer prompts for an atomic same-size replacement with unchanged metadata", %{
    tmp_dir: tmp_dir
  } do
    path = Path.join(tmp_dir, "dirty-same-metadata.txt")
    File.write!(path, "aaaa")
    %{mtime: mtime} = File.stat!(path, time: :posix)
    ctx = start_editor("aaaa", file_path: path)
    send_keys_sync(ctx, "ix<Esc>")

    atomic_replace(path, "bbbb")
    File.touch!(path, mtime)
    assert %{mtime: ^mtime, size: 4} = File.stat!(path, time: :posix)
    notify_file_changed(ctx, path)

    assert conflict_open?(ctx)
    assert String.contains?(buffer_content(ctx), "x")
  end

  # Regression for #3886: a reload that changed the line count left the
  # renderer without line identity, and every later frame was dropped.
  @tag :tmp_dir
  test "a silent reload that changes the line count renders the new lines and undo keeps rendering",
       %{tmp_dir: tmp_dir} do
    path = Path.join(tmp_dir, "notes.md")
    File.write!(path, "alpha\nbeta\n")
    ctx = start_editor("alpha\nbeta\n", file_path: path, rendering: :enabled)
    assert_row_contains(ctx, 0, "alpha")

    File.write!(path, "gamma\ndelta\nepsilon\nzeta\n")
    notify_file_changed(ctx, path)

    send_keys_sync(ctx, "u")
    assert_row_contains(ctx, 0, "gamma")
    assert_row_contains(ctx, 3, "zeta")

    send_keys_sync(ctx, "Oinserted<Esc>u")
    assert_row_contains(ctx, 0, "gamma")
  end

  @tag :tmp_dir
  test "a watcher notification renders the conflict with the tree closed and no further input",
       %{tmp_dir: tmp_dir} do
    path = Path.join(tmp_dir, "conflict.txt")
    File.write!(path, "original")
    ctx = start_editor("original", file_path: path, rendering: :enabled)
    send_keys(ctx, "ix<Esc>")
    refute file_tree_open?(ctx)

    File.write!(path, "external change that is longer")
    frame = HeadlessPort.prepare_await(ctx.port)
    send(ctx.editor, {:file_changed_on_disk, path})

    assert {:ok, %{grid: grid}} = HeadlessPort.collect_frame(frame)
    assert Enum.any?(grid, &(Enum.map_join(&1, fn cell -> cell.char end) =~ "[r]eload / [k]eep"))

    assert [%{text: "External change detected: conflict.txt", has_source: true}] =
             Enum.filter(
               message_store_entries(ctx),
               &String.starts_with?(&1.text, "External change detected: ")
             )
  end

  @tag :tmp_dir
  test "pressing r during conflict prompt reloads the buffer", %{tmp_dir: tmp_dir} do
    path = Path.join(tmp_dir, "resolve_r.txt")
    File.write!(path, "original")
    ctx = start_editor("original", file_path: path)
    send_keys_sync(ctx, "ix<Esc>")

    File.write!(path, "reloaded content")
    notify_file_changed(ctx, path)
    send_key_sync(ctx, ?r)

    assert buffer_content(ctx) == "reloaded content"
    assert notice_message(ctx) =~ "reloaded"
    refute conflict_open?(ctx)
  end

  @tag :tmp_dir
  test "pressing k during conflict prompt keeps local edits", %{tmp_dir: tmp_dir} do
    path = Path.join(tmp_dir, "resolve_k.txt")
    File.write!(path, "original")
    ctx = start_editor("original", file_path: path)
    send_keys_sync(ctx, "ilocal<Esc>")

    File.write!(path, "external modification")
    notify_file_changed(ctx, path)
    send_key_sync(ctx, ?k)

    assert String.contains?(buffer_content(ctx), "local")
    refute conflict_open?(ctx)
    assert BufferProcess.save(ctx.buffer) == {:error, :file_changed}
  end

  @tag :tmp_dir
  test "missing baseline ignores external create and keeps ordinary save safe", %{
    tmp_dir: tmp_dir
  } do
    path = Path.join(tmp_dir, "created-later.txt")
    ctx = start_editor("", file_path: path)
    send_keys_sync(ctx, "ilocal<Esc>")

    File.write!(path, "external")
    notify_file_changed(ctx, path)

    refute conflict_open?(ctx)
    assert String.contains?(buffer_content(ctx), "local")
    assert BufferProcess.save(ctx.buffer) == {:error, :file_changed}
    assert File.read!(path) == "external"
  end

  @tag :tmp_dir
  test "failed conflict reload keeps prompt active", %{tmp_dir: tmp_dir} do
    path = Path.join(tmp_dir, "vanished.txt")
    File.write!(path, "original")
    ctx = start_editor("original", file_path: path)
    send_keys_sync(ctx, "ix<Esc>")

    File.write!(path, "external")
    notify_file_changed(ctx, path)
    File.rm!(path)
    send_key_sync(ctx, ?r)

    assert conflict_open?(ctx)
    assert String.contains?(buffer_content(ctx), "x")
    assert notice_message(ctx) =~ "reload failed"
  end

  @tag :tmp_dir
  test "bulk metadata drift verifies unchanged bytes for clean and dirty buffers", %{
    tmp_dir: tmp_dir
  } do
    clean_path = Path.join(tmp_dir, "bulk-clean.txt")
    File.write!(clean_path, "same")
    %{mtime: clean_mtime} = File.stat!(clean_path, time: :posix)
    clean = start_editor("same", file_path: clean_path)

    File.touch!(clean_path, clean_mtime + 1)
    send(clean.editor, {:file_changed_on_disk, Path.expand(clean_path), :bulk})
    _ = editor_state(clean)

    assert buffer_content(clean) == "same"
    assert notice_message(clean) == nil

    dirty_path = Path.join(tmp_dir, "bulk-dirty.txt")
    File.write!(dirty_path, "same")
    %{mtime: dirty_mtime} = File.stat!(dirty_path, time: :posix)
    dirty = start_editor("same", file_path: dirty_path)
    send_keys_sync(dirty, "ix<Esc>")

    File.touch!(dirty_path, dirty_mtime + 1)
    send(dirty.editor, {:file_changed_on_disk, Path.expand(dirty_path), :bulk})
    _ = editor_state(dirty)

    refute conflict_open?(dirty)
    assert String.contains?(buffer_content(dirty), "x")
  end

  @tag :tmp_dir
  test "observed reload is fenced against intervening local edits", %{tmp_dir: tmp_dir} do
    path = Path.join(tmp_dir, "stale-reload.txt")
    File.write!(path, "original")
    ctx = start_editor("original", file_path: path)
    state = :sys.get_state(ctx.buffer)
    hash = Minga.Buffer.State.file_hash(state)
    metadata = {Minga.Buffer.State.mtime(state), Minga.Buffer.State.file_size(state)}

    send_keys_sync(ctx, "ix<Esc>")

    assert {:error, :stale} =
             Minga.Buffer.reload_with_content(
               ctx.buffer,
               path,
               "external",
               metadata,
               hash
             )

    assert String.contains?(buffer_content(ctx), "x")
  end

  @tag :tmp_dir
  test "other keys during conflict prompt leave the prompt active", %{tmp_dir: tmp_dir} do
    path = Path.join(tmp_dir, "ignore.txt")
    File.write!(path, "original")
    ctx = start_editor("original", file_path: path)
    send_keys_sync(ctx, "ix<Esc>")

    File.write!(path, "external modification")
    notify_file_changed(ctx, path)
    send_key_sync(ctx, ?j)

    assert conflict_open?(ctx)
  end

  @tag :tmp_dir
  test "stale buffer that exits after path lookup leaves state unchanged", %{tmp_dir: tmp_dir} do
    path = Path.expand(Path.join(tmp_dir, "stale.txt"))
    File.write!(path, "external")

    buf =
      spawn_link(fn ->
        receive do
          {:"$gen_call", from, :file_path} ->
            GenServer.reply(from, path)
        end
      end)

    state = %EditorState{
      workspace: %MingaEditor.Session.State{
        buffers: %Buffers{active: buf, list: [buf], active_index: 0}
      }
    }

    assert ^state = FileWatcherHelpers.handle_file_change(state, path)
  end

  @tag :tmp_dir
  test "authority restore derives open files and expanded project directories", %{tmp_dir: dir} do
    file = Path.join(dir, "open.txt")
    project = Path.join(dir, "project")
    project_file = Path.join(project, "new.ex")
    File.write!(file, "open")
    File.mkdir_p!(project)

    buffer = start_supervised!({BufferProcess, file_path: file}, id: make_ref())
    file_tree = FileTreeState.open(%FileTreeState{}, FileTree.new(project), nil)

    state = %EditorState{
      workspace: %MingaEditor.Session.State{
        buffers: %Buffers{active: buffer, list: [buffer]},
        file_tree: file_tree
      }
    }

    name = :"helper_watcher_#{:erlang.unique_integer([:positive])}"

    watcher =
      start_supervised!(
        {FileWatcher,
         name: name,
         debounce_ms: 10,
         events_registry: :"missing_helper_events_#{:erlang.unique_integer([:positive])}"},
        id: name
      )

    assert ^state =
             EventDispatcher.dispatch(
               state,
               :file_watcher_ready,
               %ReadyEvent{watcher: watcher},
               :message
             )

    watcher_state = :sys.get_state(watcher)
    assert watcher_state.subscriber == self()
    assert watcher_state.intent.files == MapSet.new([file])
    assert watcher_state.intent.project_dirs == MapSet.new([project])

    send(watcher, {:file_event, nil, {project_file, [:created]}})
    :sys.get_state(watcher)
    assert_receive {:file_changed_on_disk, ^project_file}, 500
  end

  defp atomic_replace(path, content) do
    replacement = path <> ".replacement"
    File.write!(replacement, content)
    File.rename!(replacement, path)
  end

  defp notify_file_changed(ctx, path) do
    send(ctx.editor, {:file_changed_on_disk, Path.expand(path)})
    _ = editor_state(ctx)
    :ok
  end
end
