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
  alias MingaEditor.MinibufferData
  alias MingaEditor.State, as: EditorState
  alias MingaEditor.State.Buffers
  alias MingaEditor.State.FileTree, as: FileTreeState
  alias MingaEditor.Target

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

    assert Enum.any?(
             grid,
             &(Enum.map_join(&1, fn cell -> cell.char end) =~ "Changed on disk: conflict.txt")
           )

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
  test "failed conflict reload keeps the question visible", %{tmp_dir: tmp_dir} do
    path = Path.join(tmp_dir, "vanished.txt")
    File.write!(path, "original")
    ctx = start_editor("original", file_path: path, rendering: :enabled)
    send_keys_sync(ctx, "ix<Esc>")

    File.write!(path, "external")
    notify_file_changed(ctx, path)
    File.rm!(path)
    send_key_sync(ctx, ?r)

    assert conflict_open?(ctx)
    assert String.contains?(buffer_content(ctx), "x")
    assert notice_message(ctx) =~ "reload failed"
    wait_until_screen(ctx, fn -> screen_contains?(ctx, "Changed on disk: vanished.txt") end)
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
  test "delayed hint after newer reload reconciles current disk state", %{tmp_dir: tmp_dir} do
    path = Path.join(tmp_dir, "stale-reload.txt")
    File.write!(path, "original")
    %{mtime: mtime} = File.stat!(path, time: :posix)
    ctx = start_editor("original", file_path: path)

    atomic_replace(path, "external")
    File.touch!(path, mtime)
    assert File.read!(path) == "external"

    atomic_replace(path, "original")
    File.touch!(path, mtime)
    assert :ok = Minga.Buffer.reload(ctx.buffer)

    send(ctx.editor, {:file_changed_on_disk, Path.expand(path)})
    _ = editor_state(ctx)

    assert buffer_content(ctx) == "original"
    assert notice_message(ctx) == nil
  end

  @tag :tmp_dir
  test "ignored keys leave the conflict question visible until keep, then r edits normally", %{
    tmp_dir: tmp_dir
  } do
    path = Path.join(tmp_dir, "ignore.txt")
    File.write!(path, "original")
    ctx = start_editor("original", file_path: path, rendering: :enabled)
    send_keys_sync(ctx, "ix<Esc>")

    File.write!(path, "external modification")
    notify_file_changed(ctx, path)
    wait_until_screen(ctx, fn -> screen_contains?(ctx, "Changed on disk: ignore.txt") end)
    send_key_sync(ctx, ?j)

    assert conflict_open?(ctx)
    sync_screen(ctx)
    assert screen_contains?(ctx, "Changed on disk: ignore.txt")
    assert buffer_content(ctx) == "xoriginal"

    send_keys_sync(ctx, "k0rX")
    sync_screen(ctx)
    refute conflict_open?(ctx)
    refute screen_contains?(ctx, "Changed on disk: ignore.txt")
    assert buffer_content(ctx) == "Xoriginal"
    assert BufferProcess.dirty?(ctx.buffer)
    assert File.read!(path) == "external modification"
  end

  @tag :tmp_dir
  test "long Unicode filename has a rendered confirmation and only current offered clicks answer it",
       %{tmp_dir: tmp_dir} do
    name = String.duplicate("界", 80) <> ".txt"
    path = Path.join(tmp_dir, name)
    File.write!(path, "original")
    ctx = start_editor("original", file_path: path, rendering: :enabled)
    send_keys_sync(ctx, "ilocal<Esc>")

    File.write!(path, "first external edit")
    notify_file_changed(ctx, path)
    wait_until_screen(ctx, fn -> screen_contains?(ctx, "Changed on disk:") end)

    assert %{visible?: true, prompt: prompt} = HeadlessPort.minibuffer(ctx.port)
    assert String.valid?(prompt)
    assert String.ends_with?(prompt, "…")
    assert byte_size(prompt) <= 255

    first = MinibufferData.from_state(editor_state(ctx))

    assert Enum.map(first.candidates, &{&1.label, &1.annotation}) == [
             {"Reload", "r"},
             {"Keep edits", "k"}
           ]

    File.write!(path, "second external edit")
    notify_file_changed(ctx, path)
    current = MinibufferData.from_state(editor_state(ctx))

    send_gui_action(ctx, conflict_target(first.generation, "Reload"))
    assert conflict_open?(ctx)
    assert buffer_content(ctx) == "localoriginal"

    send_gui_action(ctx, conflict_target(current.generation, "Keep edits"))
    refute conflict_open?(ctx)
    assert buffer_content(ctx) == "localoriginal"
    assert File.read!(path) == "second external edit"

    File.write!(path, "third external edit")
    notify_file_changed(ctx, path)
    current = MinibufferData.from_state(editor_state(ctx))
    send_gui_action(ctx, conflict_target(current.generation, "Reload"))
    refute conflict_open?(ctx)
    assert buffer_content(ctx) == "third external edit"
    refute BufferProcess.dirty?(ctx.buffer)
  end

  defp conflict_target(generation, id) do
    %Target{surface: :command_completion, intent: :accept, generation: generation, item_id: id}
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
