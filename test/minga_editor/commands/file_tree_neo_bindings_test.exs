defmodule MingaEditor.Commands.FileTreeNeoBindingsTest do
  @moduledoc """
  Regression tests for neo-tree-style file tree commands.
  """
  use ExUnit.Case, async: true

  import Hammox

  alias Minga.Buffer.Process, as: BufferProcess
  alias Minga.Project.FileRef
  alias Minga.Project.FileTree
  alias Minga.Test.FileTreeCopyFixture, as: CopyFixture
  alias MingaEditor.Commands.FileTree, as: FileTreeCommands
  alias MingaEditor.Effect.Outcome
  alias MingaEditor.EffectScheduler
  alias MingaEditor.FileTree.Copy
  alias MingaEditor.State, as: EditorState
  alias MingaEditor.State.Buffers
  alias MingaEditor.State.FileTree, as: FileTreeState
  alias MingaEditor.State.Tab
  alias MingaEditor.State.TabBar
  alias MingaEditor.Session.State, as: SessionState
  alias MingaEditor.Shell.Traditional.NoticeWorkflow

  setup :verify_on_exit!

  setup do
    Minga.Test.ClipboardFixture.start!()
    test_pid = self()

    stub(Minga.Clipboard.Mock, :write, fn text ->
      send(test_pid, {:clipboard_written, text})
      :ok
    end)

    stub(Minga.Clipboard.Mock, :read, fn -> nil end)

    :ok
  end

  describe "copy path" do
    @tag :tmp_dir
    test "copies selected entry absolute path to the system clipboard", %{tmp_dir: tmp_dir} do
      path = Path.join(tmp_dir, "alpha.txt")
      File.write!(path, "alpha")

      state = build_state(tmp_dir)

      FileTreeCommands.copy_path(state)

      assert_receive {:clipboard_written, ^path}, 200
    end
  end

  describe "copy, move, and paste" do
    @tag :tmp_dir
    test "copies marked file with later in-place edits into selected directory", %{
      tmp_dir: tmp_dir
    } do
      source = Path.join(tmp_dir, "alpha.txt")
      target_dir = Path.join(tmp_dir, "dest")
      File.write!(source, "alpha")
      File.mkdir_p!(target_dir)

      state =
        tmp_dir |> build_state() |> select_entry("alpha.txt") |> FileTreeCommands.mark_copy()

      File.write!(source, "new contents")

      state =
        state
        |> CopyFixture.install_scheduler()
        |> select_entry("dest")
        |> FileTreeCommands.paste()
        |> CopyFixture.complete_copy()

      assert File.read!(Path.join(target_dir, "alpha.txt")) == "new contents"
      assert ft(state).clipboard_mark.operation == :copy
    end

    @tag :tmp_dir
    test "moves marked file with later in-place edits and clears move mark", %{tmp_dir: tmp_dir} do
      source = Path.join(tmp_dir, "alpha.txt")
      target_dir = Path.join(tmp_dir, "dest")
      File.write!(source, "alpha")
      File.mkdir_p!(target_dir)

      state =
        tmp_dir |> build_state() |> select_entry("alpha.txt") |> FileTreeCommands.mark_move()

      File.write!(source, "new contents")

      state = state |> select_entry("dest") |> FileTreeCommands.paste()

      refute File.exists?(source)
      assert File.read!(Path.join(target_dir, "alpha.txt")) == "new contents"
      assert ft(state).clipboard_mark == nil
    end

    @tag :tmp_dir
    test "copy validates the marked entry after scheduling and before worker execution", %{
      tmp_dir: root
    } do
      source = Path.join(root, "alpha.txt")
      kept = source <> ".kept"
      target = Path.join(root, "dest/alpha.txt")
      File.mkdir!(Path.dirname(target))
      File.write!(source, "original")

      state =
        root
        |> build_state()
        |> CopyFixture.install_scheduler()
        |> select_entry("alpha.txt")
        |> FileTreeCommands.mark_copy()
        |> select_entry("dest")

      supervisor = EffectScheduler.task_supervisor(state.effect_scheduler)
      # The scheduler announces admission before starting the task. Suspend only
      # its private task supervisor so the worker cannot read the source yet.
      :ok = :sys.suspend(supervisor)

      task =
        try do
          task = Task.async(fn -> FileTreeCommands.paste(state) end)
          assert_receive {:effect_lifecycle, %Outcome{request: %{handler: Copy}, value: :running}}
          File.rename!(source, kept)
          File.write!(source, "replacement")
          task
        after
          :ok = :sys.resume(supervisor)
        end

      result = task |> Task.await() |> CopyFixture.complete_copy(:failed)

      assert NoticeWorkflow.message(result) =~ "Mark again to retry"
      assert File.read!(source) == "replacement"
      assert File.read!(kept) == "original"
      assert File.lstat(target) == {:error, :enoent}
    end

    for operation <- [:copy, :move] do
      @tag :tmp_dir
      test "#{operation} refuses a replacement until explicitly marked again", %{tmp_dir: root} do
        source = Path.join(root, "alpha.txt")
        kept = source <> ".kept"
        target = Path.join(root, "dest/alpha.txt")
        File.mkdir!(Path.dirname(target))
        File.write!(source, "original")

        state =
          root
          |> build_state()
          |> CopyFixture.install_scheduler()
          |> select_entry("alpha.txt")
          |> mark(unquote(operation))

        File.rename!(source, kept)
        File.write!(source, "replacement")

        state = state |> select_entry("dest") |> paste(unquote(operation), :failed)

        assert NoticeWorkflow.message(state) =~ "Mark again to retry"
        assert File.read!(kept) == "original"
        assert File.read!(source) == "replacement"
        assert File.lstat(target) == {:error, :enoent}

        state =
          state
          |> select_entry("alpha.txt")
          |> mark(unquote(operation))
          |> select_entry("dest")
          |> paste(unquote(operation), :completed)

        assert File.read!(target) == "replacement"
        assert File.read!(kept) == "original"

        case unquote(operation) do
          :copy ->
            assert File.read!(source) == "replacement"
            assert ft(state).clipboard_mark.operation == :copy

          :move ->
            assert File.lstat(source) == {:error, :enoent}
            assert ft(state).clipboard_mark == nil
        end
      end

      @tag :tmp_dir
      test "#{operation} refuses a missing marked source", %{tmp_dir: root} do
        source = Path.join(root, "alpha.txt")
        File.write!(source, "original")
        File.mkdir!(Path.join(root, "dest"))

        state =
          root
          |> build_state()
          |> CopyFixture.install_scheduler()
          |> select_entry("alpha.txt")
          |> mark(unquote(operation))

        File.rm!(source)
        state = state |> select_entry("dest") |> paste(unquote(operation), :failed)

        assert NoticeWorkflow.message(state) =~ "Mark again to retry"
        assert File.lstat(Path.join(root, "dest/alpha.txt")) == {:error, :enoent}
      end

      @tag :tmp_dir
      test "#{operation} refuses a replaced directory", %{tmp_dir: root} do
        source = Path.join(root, "alpha")
        kept = source <> ".kept"
        File.mkdir!(source)
        File.write!(Path.join(source, "original.txt"), "original")
        File.mkdir!(Path.join(root, "dest"))

        state =
          root
          |> build_state()
          |> CopyFixture.install_scheduler()
          |> select_entry("alpha")
          |> mark(unquote(operation))

        File.rename!(source, kept)
        File.mkdir!(source)
        File.write!(Path.join(source, "replacement.txt"), "replacement")

        state = state |> select_entry("dest") |> paste(unquote(operation), :failed)

        assert NoticeWorkflow.message(state) =~ "Mark again to retry"
        assert File.read!(Path.join(kept, "original.txt")) == "original"
        assert File.read!(Path.join(source, "replacement.txt")) == "replacement"
        assert File.lstat(Path.join(root, "dest/alpha")) == {:error, :enoent}
      end

      @tag :tmp_dir
      test "#{operation} refuses a replaced symlink even to the same target", %{tmp_dir: root} do
        source = Path.join(root, "alpha")
        kept = source <> ".kept"
        target = Path.join(root, "target.txt")
        File.write!(target, "target")
        File.ln_s!(target, source)
        File.mkdir!(Path.join(root, "dest"))

        state =
          root
          |> build_state()
          |> CopyFixture.install_scheduler()
          |> select_entry("alpha")
          |> mark(unquote(operation))

        File.rename!(source, kept)
        File.ln_s!(target, source)

        state = state |> select_entry("dest") |> paste(unquote(operation), :failed)

        assert NoticeWorkflow.message(state) =~ "Mark again to retry"
        assert File.read_link!(source) == target
        assert File.read_link!(kept) == target
        assert File.lstat(Path.join(root, "dest/alpha")) == {:error, :enoent}
      end
    end

    @tag :tmp_dir
    test "refusing a replaced move source does not retarget a dirty open buffer", %{tmp_dir: root} do
      source = Path.join(root, "alpha.txt")
      kept = source <> ".kept"
      target = Path.join(root, "dest/alpha.txt")
      File.mkdir!(Path.dirname(target))
      File.write!(source, "original")
      buffer = start_supervised!({BufferProcess, file_path: source})
      BufferProcess.replace_content(buffer, "unsaved", :user)
      {:ok, old_ref} = FileRef.from_path(root, source)

      state =
        root
        |> build_state(Buffers.add(%Buffers{}, buffer))
        |> set_buffer_file_tab(old_ref)
        |> select_entry("alpha.txt")
        |> FileTreeCommands.mark_move()

      File.rename!(source, kept)
      File.write!(source, "replacement")
      state = state |> select_entry("dest") |> FileTreeCommands.paste()

      assert NoticeWorkflow.message(state) =~ "Mark again to retry"
      assert BufferProcess.file_path(buffer) == source
      assert BufferProcess.dirty?(buffer)
      assert TabBar.active(state.shell_runtime.state.tab_bar).payload.file_ref == old_ref
      assert File.read!(source) == "replacement"
      assert File.read!(kept) == "original"
      assert File.lstat(target) == {:error, :enoent}
    end

    @tag :tmp_dir
    test "moves a dirty open file buffer without saving it during retarget", %{tmp_dir: tmp_dir} do
      source = Path.join(tmp_dir, "alpha.txt")
      target_dir = Path.join(tmp_dir, "dest")
      target = Path.join(target_dir, "alpha.txt")
      File.write!(source, "alpha")
      File.mkdir_p!(target_dir)

      buffer = start_supervised!({BufferProcess, file_path: source})
      BufferProcess.replace_content(buffer, "dirty", :user)
      assert BufferProcess.dirty?(buffer)

      state =
        tmp_dir
        |> build_state(Buffers.add(%Buffers{}, buffer))
        |> select_entry("alpha.txt")
        |> FileTreeCommands.mark_move()

      state = state |> select_entry("dest") |> FileTreeCommands.paste()

      assert BufferProcess.file_path(buffer) == target
      assert BufferProcess.dirty?(buffer)
      assert :not_found = BufferProcess.pid_for_path(source)
      assert {:ok, ^buffer} = BufferProcess.pid_for_path(target)
      assert File.read!(target) == "alpha"
      refute File.exists?(source)

      assert :ok = BufferProcess.save(buffer)
      assert File.read!(target) == "dirty"
      assert ft(state).clipboard_mark == nil
    end

    @tag :tmp_dir
    test "moves a buffer tracked only in an inactive tab snapshot", %{tmp_dir: tmp_dir} do
      source = Path.join(tmp_dir, "alpha.txt")
      target_dir = Path.join(tmp_dir, "dest")
      target = Path.join(target_dir, "alpha.txt")
      File.write!(source, "source")
      File.mkdir_p!(target_dir)

      target_buffer = start_supervised!({BufferProcess, file_path: source})

      active_buffer =
        start_supervised!(%{
          id: {:active_buffer, System.unique_integer([:positive])},
          start:
            {BufferProcess, :start_link,
             [[content: "active", buffer_name: "active-#{System.unique_integer([:positive])}"]]},
          restart: :temporary
        })

      {:ok, old_ref} = FileRef.from_path(tmp_dir, source)
      {:ok, new_ref} = FileRef.from_path(tmp_dir, target)
      {:ok, active_ref} = FileRef.from_path(tmp_dir, "active.txt")

      inactive_workspace = %SessionState{
        buffers: %Buffers{active: target_buffer, list: [target_buffer], active_index: 0}
      }

      active_workspace = %SessionState{
        buffers: %Buffers{active: active_buffer, list: [active_buffer], active_index: 0}
      }

      inactive_tab =
        Tab.new_file(1, "alpha.txt")
        |> Tab.set_file_ref(old_ref)
        |> Tab.set_context(SessionState.to_tab_context(inactive_workspace))

      {tab_bar, active_tab} = TabBar.add(TabBar.new(inactive_tab), :file, "active.txt")

      active_tab =
        active_tab
        |> Tab.set_file_ref(active_ref)
        |> Tab.set_context(SessionState.to_tab_context(active_workspace))

      tab_bar =
        tab_bar
        |> TabBar.accept_tab(active_tab)

      state =
        tmp_dir
        |> build_state(Buffers.add(%Buffers{}, active_buffer))
        |> then(fn root ->
          shell_state =
            MingaEditor.Shell.Traditional.State.install_tab_bar(
              MingaEditor.Shell.Runtime.state(root.shell_runtime),
              tab_bar
            )

          %{
            root
            | shell_runtime:
                MingaEditor.Shell.Runtime.install_traditional_state(
                  root.shell_runtime,
                  shell_state
                )
          }
        end)
        |> select_entry("alpha.txt")
        |> FileTreeCommands.mark_move()

      state = state |> select_entry("dest") |> FileTreeCommands.paste()

      assert BufferProcess.file_path(target_buffer) == target
      assert File.read!(target) == "source"
      assert {:ok, ^target_buffer} = BufferProcess.pid_for_path(target)
      assert TabBar.active(state.shell_runtime.state.tab_bar).id == active_tab.id

      assert TabBar.get(state.shell_runtime.state.tab_bar, inactive_tab.id).payload.file_ref ==
               new_ref
    end

    @tag :tmp_dir
    test "move failure on existing destination leaves source, target, and mark intact", %{
      tmp_dir: tmp_dir
    } do
      source = Path.join(tmp_dir, "alpha.txt")
      target_dir = Path.join(tmp_dir, "dest")
      target = Path.join(target_dir, "alpha.txt")
      File.write!(source, "source")
      File.mkdir_p!(target_dir)
      File.write!(target, "existing")

      state =
        tmp_dir |> build_state() |> select_entry("alpha.txt") |> FileTreeCommands.mark_move()

      state = state |> select_entry("dest") |> FileTreeCommands.paste()

      assert File.read!(source) == "source"
      assert File.read!(target) == "existing"
      assert ft(state).clipboard_mark.operation == :move
    end

    @tag :tmp_dir
    test "move failure into a descendant keeps the directory and mark intact", %{tmp_dir: tmp_dir} do
      source_dir = Path.join(tmp_dir, "src")
      child_dir = Path.join(source_dir, "child")
      File.mkdir_p!(child_dir)
      File.write!(Path.join(source_dir, "file.txt"), "content")

      state =
        tmp_dir
        |> build_state()
        |> expand_path(source_dir)
        |> select_entry("src")
        |> FileTreeCommands.mark_move()

      state = state |> select_entry("child") |> FileTreeCommands.paste()

      refute File.exists?(Path.join(child_dir, "src"))
      assert File.exists?(source_dir)
      assert ft(state).clipboard_mark.operation == :move
    end

    @tag :tmp_dir
    test "successful move retargets an open buffer path and saves to the new path", %{
      tmp_dir: tmp_dir
    } do
      source = Path.join(tmp_dir, "alpha.txt")
      target_dir = Path.join(tmp_dir, "dest")
      target = Path.join(target_dir, "alpha.txt")
      File.write!(source, "source")
      File.mkdir_p!(target_dir)

      buffer = start_supervised!({BufferProcess, file_path: source})
      {:ok, old_ref} = FileRef.from_path(tmp_dir, source)
      {:ok, new_ref} = FileRef.from_path(tmp_dir, target)

      state =
        tmp_dir
        |> build_state(Buffers.add(%Buffers{}, buffer))
        |> set_buffer_file_tab(old_ref)
        |> select_entry("alpha.txt")
        |> FileTreeCommands.mark_move()

      state = state |> select_entry("dest") |> FileTreeCommands.paste()

      assert BufferProcess.file_path(buffer) == target
      assert File.read!(target) == "source"
      assert TabBar.active(state.shell_runtime.state.tab_bar).payload.file_ref == new_ref

      BufferProcess.replace_content(buffer, "updated", :user)
      assert :ok = BufferProcess.save(buffer)

      assert File.read!(target) == "updated"
      refute File.exists?(source)
    end

    @tag :tmp_dir
    test "failed move keeps the clipboard mark for retry", %{tmp_dir: tmp_dir} do
      source = Path.join(tmp_dir, "retry.txt")
      target_dir = Path.join(tmp_dir, "dest")
      File.write!(source, "retry")
      File.mkdir_p!(target_dir)
      File.write!(Path.join(target_dir, "retry.txt"), "existing")

      state =
        tmp_dir |> build_state() |> select_entry("retry.txt") |> FileTreeCommands.mark_move()

      state = state |> select_entry("dest") |> FileTreeCommands.paste()

      assert ft(state).clipboard_mark.operation == :move
    end

    @tag :tmp_dir
    test "copy paste rejects directory destinations inside the source", %{tmp_dir: tmp_dir} do
      source_dir = Path.join(tmp_dir, "src")
      child_dir = Path.join(source_dir, "child")
      File.mkdir_p!(child_dir)
      File.write!(Path.join(source_dir, "file.txt"), "content")

      state =
        tmp_dir
        |> build_state()
        |> expand_path(source_dir)
        |> select_entry("src")
        |> FileTreeCommands.mark_copy()

      state =
        state
        |> CopyFixture.install_scheduler()
        |> select_entry("child")
        |> FileTreeCommands.paste()
        |> CopyFixture.complete_copy(:failed)

      refute File.exists?(Path.join(child_dir, "src"))
      assert ft(state).clipboard_mark.operation == :copy
    end

    @tag :tmp_dir
    test "copy paste rejects a symlinked destination inside the source", %{tmp_dir: tmp_dir} do
      source = Path.join(tmp_dir, "src")
      child = Path.join(source, "child")
      File.mkdir_p!(child)
      File.ln_s!(child, Path.join(tmp_dir, "alias"))

      state =
        tmp_dir
        |> build_state()
        |> CopyFixture.install_scheduler()
        |> select_entry("src")
        |> FileTreeCommands.mark_copy()
        |> select_entry("alias")
        |> FileTreeCommands.paste()
        |> CopyFixture.complete_copy(:failed)

      refute File.exists?(Path.join(child, "src"))
      assert ft(state).clipboard_mark.path == source
    end

    @tag :tmp_dir
    test "copy paste into selected file uses the file parent directory", %{tmp_dir: tmp_dir} do
      source_dir = Path.join(tmp_dir, "src")
      source = Path.join(source_dir, "alpha.txt")
      File.mkdir_p!(source_dir)
      File.write!(source, "alpha")
      File.write!(Path.join(tmp_dir, "target.txt"), "target")

      state =
        tmp_dir
        |> build_state()
        |> expand_path(source_dir)
        |> select_entry("alpha.txt")
        |> FileTreeCommands.mark_copy()

      state
      |> CopyFixture.install_scheduler()
      |> select_entry("target.txt")
      |> FileTreeCommands.paste()
      |> CopyFixture.complete_copy()

      assert File.read!(Path.join(tmp_dir, "alpha.txt")) == "alpha"
    end

    @tag :tmp_dir
    test "moves a dirty open descendant buffer when renaming a directory", %{tmp_dir: tmp_dir} do
      source_dir = Path.join(tmp_dir, "src")
      source_file = Path.join([source_dir, "nested", "alpha.txt"])
      target_dir = Path.join(tmp_dir, "dest")
      target_file = Path.join([target_dir, "src", "nested", "alpha.txt"])
      File.mkdir_p!(Path.dirname(source_file))
      File.write!(source_file, "alpha")
      File.mkdir_p!(target_dir)

      buffer = start_supervised!({BufferProcess, file_path: source_file})
      BufferProcess.replace_content(buffer, "dirty", :user)
      assert BufferProcess.dirty?(buffer)

      state =
        tmp_dir
        |> build_state(Buffers.add(%Buffers{}, buffer))
        |> expand_path(source_dir)
        |> select_entry("src")
        |> FileTreeCommands.mark_move()

      state = state |> select_entry("dest") |> FileTreeCommands.paste()

      assert BufferProcess.file_path(buffer) == target_file
      assert BufferProcess.dirty?(buffer)
      assert File.read!(target_file) == "alpha"
      refute File.exists?(source_file)
      refute File.exists?(source_dir)
      assert {:ok, ^buffer} = BufferProcess.pid_for_path(target_file)
      assert :not_found = BufferProcess.pid_for_path(source_file)

      assert :ok = BufferProcess.save(buffer)
      assert File.read!(target_file) == "dirty"
      assert ft(state).clipboard_mark == nil
    end

    @tag :tmp_dir
    test "copy paste does not overwrite an existing destination", %{tmp_dir: tmp_dir} do
      File.write!(Path.join(tmp_dir, "alpha.txt"), "source")
      target_dir = Path.join(tmp_dir, "dest")
      File.mkdir_p!(target_dir)
      File.write!(Path.join(target_dir, "alpha.txt"), "existing")

      state =
        tmp_dir |> build_state() |> select_entry("alpha.txt") |> FileTreeCommands.mark_copy()

      state
      |> CopyFixture.install_scheduler()
      |> select_entry("dest")
      |> FileTreeCommands.paste()
      |> CopyFixture.complete_copy(:failed)

      assert File.read!(Path.join(target_dir, "alpha.txt")) == "existing"
    end

    @tag :tmp_dir
    test "copy paste onto its original path leaves the source bytes and mark alone", %{
      tmp_dir: tmp_dir
    } do
      source = Path.join(tmp_dir, "alpha.txt")
      File.write!(source, "original")
      File.write!(Path.join(tmp_dir, "peer.txt"), "peer")

      state =
        tmp_dir
        |> build_state()
        |> CopyFixture.install_scheduler()
        |> select_entry("alpha.txt")
        |> FileTreeCommands.mark_copy()
        |> select_entry("peer.txt")
        |> FileTreeCommands.paste()
        |> CopyFixture.complete_copy(:failed)

      assert File.read!(source) == "original"
      assert ft(state).clipboard_mark.path == source
    end

    @tag :tmp_dir
    test "copy paste recursively copies directories", %{tmp_dir: tmp_dir} do
      source_dir = Path.join(tmp_dir, "src")
      File.mkdir_p!(Path.join(source_dir, "nested"))
      File.write!(Path.join([source_dir, "nested", "file.txt"]), "content")
      target_dir = Path.join(tmp_dir, "dest")
      File.mkdir_p!(target_dir)

      state = tmp_dir |> build_state() |> select_entry("src") |> FileTreeCommands.mark_copy()

      state
      |> CopyFixture.install_scheduler()
      |> select_entry("dest")
      |> FileTreeCommands.paste()
      |> CopyFixture.complete_copy()

      assert File.read!(Path.join([target_dir, "src", "nested", "file.txt"])) == "content"
    end
  end

  describe "re-rooting" do
    @tag :tmp_dir
    test "root_parent changes root to parent directory", %{tmp_dir: tmp_dir} do
      child = Path.join(tmp_dir, "child")
      File.mkdir_p!(child)
      state = build_state(child)

      state = FileTreeCommands.root_parent(state)

      assert tree(state).root == Path.expand(tmp_dir)
      assert ft(state).original_root == Path.expand(child)
    end

    @tag :tmp_dir
    test "root_selected changes root to selected directory and root_original resets it", %{
      tmp_dir: tmp_dir
    } do
      child = Path.join(tmp_dir, "child")
      File.mkdir_p!(child)
      File.write!(Path.join(tmp_dir, "alpha.txt"), "alpha")

      state =
        tmp_dir |> build_state() |> select_entry("child") |> FileTreeCommands.root_selected()

      assert tree(state).root == Path.expand(child)

      state = FileTreeCommands.root_original(state)
      assert tree(state).root == Path.expand(tmp_dir)
    end
  end

  describe "filter and help state" do
    @tag :tmp_dir
    test "toggle_help flips help overlay visibility", %{tmp_dir: tmp_dir} do
      state = build_state(tmp_dir)

      state = FileTreeCommands.toggle_help(state)
      assert ft(state).interaction == :help

      state = FileTreeCommands.toggle_help(state)
      assert ft(state).interaction == :browse
    end
  end

  defp set_buffer_file_tab(%EditorState{} = state, file_ref) do
    tab =
      Tab.new_file(1, Path.basename(file_ref.display_name))
      |> Tab.set_file_ref(file_ref)
      |> Tab.set_context(SessionState.to_tab_context(state.workspace))

    tab_bar =
      TabBar.new(tab)

    then(state, fn root ->
      shell_state =
        MingaEditor.Shell.Traditional.State.install_tab_bar(
          MingaEditor.Shell.Runtime.state(root.shell_runtime),
          tab_bar
        )

      %{
        root
        | shell_runtime:
            MingaEditor.Shell.Runtime.install_traditional_state(root.shell_runtime, shell_state)
      }
    end)
  end

  defp build_state(root, buffers \\ %Buffers{}) do
    tree = root |> FileTree.new() |> FileTree.refresh()

    %EditorState{
      frontend: %MingaEditor.State.Frontend{port_manager: nil},
      interaction: Minga.Test.ClipboardFixture.interaction(),
      workspace:
        %SessionState{buffers: buffers}
        |> SessionState.set_file_tree(FileTreeState.open(%FileTreeState{}, tree, nil))
    }
  end

  defp mark(state, :copy), do: FileTreeCommands.mark_copy(state)
  defp mark(state, :move), do: FileTreeCommands.mark_move(state)

  defp paste(state, :copy, status),
    do: state |> FileTreeCommands.paste() |> CopyFixture.complete_copy(status)

  defp paste(state, :move, _status), do: FileTreeCommands.paste(state)

  defp ft(state), do: state.workspace.file_tree
  defp tree(state), do: state |> ft() |> FileTreeState.tree()

  defp expand_path(state, path) do
    tree = state |> tree() |> FileTree.expand_path(path) |> FileTree.load_listings()
    file_tree = FileTreeState.replace_tree(ft(state), tree)

    then(state, fn state ->
      %{
        state
        | workspace:
            then(state.workspace, fn workspace ->
              MingaEditor.Session.State.set_file_tree(workspace, file_tree)
            end)
      }
    end)
  end

  defp select_entry(state, name) do
    entries = FileTree.visible_entries(tree(state))
    index = Enum.find_index(entries, &(&1.name == name))
    refute index == nil

    tree = FileTree.select(tree(state), index)
    file_tree = FileTreeState.replace_tree(ft(state), tree)

    then(state, fn state ->
      %{
        state
        | workspace:
            then(state.workspace, fn workspace ->
              MingaEditor.Session.State.set_file_tree(workspace, file_tree)
            end)
      }
    end)
  end
end
