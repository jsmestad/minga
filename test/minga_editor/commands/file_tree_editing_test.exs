defmodule MingaEditor.Commands.FileTreeEditingTest do
  @moduledoc """
  Command-state tests for file tree inline editing commands: new file, new folder, rename, confirm, and cancel.

  Classification: these tests call file-tree command and input-handler seams directly on constructed editor state. They verify deterministic editing mode transitions, filesystem-visible mutations, overwrite protection, and open-buffer retargeting without booting the full EditorCase input/render stack.
  """

  use ExUnit.Case, async: true

  alias Minga.Buffer
  alias Minga.Events
  alias Minga.Project.FileRef
  alias Minga.Project.FileTree
  alias Minga.Test.FileTreeCopyFixture, as: CopyFixture
  alias MingaEditor.Commands
  alias MingaEditor.Effect.Outcome
  alias MingaEditor.EffectScheduler
  alias MingaEditor.FileTree.Copy
  alias MingaEditor.Input.FileTreeHandler
  alias MingaEditor.Handlers.GuiActionHandler
  alias MingaEditor.Shell.Runtime
  alias MingaEditor.Shell.Traditional.State, as: ShellState
  alias MingaEditor.State, as: EditorState
  alias MingaEditor.State.Buffers
  alias MingaEditor.State.FileTree, as: FileTreeState
  alias MingaEditor.State.Interaction
  alias MingaEditor.State.Tab
  alias MingaEditor.State.TabBar
  alias MingaEditor.State.Workspace, as: WorkspaceModel
  alias MingaEditor.Session.State, as: SessionState

  @backspace 127

  defmodule ControlledDuplicateBackend do
    @moduledoc false

    @behaviour MingaEditor.Commands.FileTree.DuplicateBackend

    alias MingaEditor.Commands.FileTree.SystemDuplicateBackend

    @type option ::
            {:claim, :normal | :collision}
            | {:copy,
               :success
               | :fail_before_entry
               | :fail_after_child
               | :child_collision
               | {:wait, pid()}}
            | {:cleanup, :success | :failure}

    @impl true
    @spec claim_destination(String.t(), :directory | :file, [option()]) ::
            {:ok, MingaEditor.Commands.FileTree.DuplicateBackend.claim()} | {:error, term()}
    def claim_destination(path, entry_type, options) do
      case Keyword.get(options, :claim, :normal) do
        :normal -> SystemDuplicateBackend.claim_destination(path, entry_type, nil)
        :collision -> create_collision(path, entry_type)
      end
    end

    @impl true
    @spec copy(String.t(), MingaEditor.Commands.FileTree.DuplicateBackend.claim(), [option()]) ::
            MingaEditor.Commands.FileTree.DuplicateBackend.copy_result()
    def copy(source, {entry, _device} = claim, options) do
      case Keyword.get(options, :copy, :success) do
        :success -> SystemDuplicateBackend.copy(source, claim, nil)
        :fail_before_entry -> {:error, :eacces, source, [entry]}
        :fail_after_child -> copy_one_child_then_fail(source, entry)
        :child_collision -> collide_then_copy(source, claim)
        {:wait, owner} -> wait_then_copy(owner, source, claim)
      end
    end

    @impl true
    @spec cleanup([MingaEditor.Commands.FileTree.DuplicateBackend.owned_entry()], [option()]) ::
            MingaEditor.Commands.FileTree.DuplicateBackend.cleanup_result()
    def cleanup(owned, options) do
      case Keyword.get(options, :cleanup, :success) do
        :success -> SystemDuplicateBackend.cleanup(owned, nil)
        :failure -> {:error, :eacces, elem(hd(owned), 0)}
      end
    end

    @spec wait_then_copy(
            pid(),
            String.t(),
            MingaEditor.Commands.FileTree.DuplicateBackend.claim()
          ) ::
            MingaEditor.Commands.FileTree.DuplicateBackend.copy_result()
    defp wait_then_copy(owner, source, claim) do
      send(owner, {:copy_started, self()})

      receive do
        :finish_copy -> SystemDuplicateBackend.copy(source, claim, nil)
      end
    end

    @spec create_collision(
            String.t(),
            MingaEditor.Commands.FileTree.DuplicateBackend.entry_type()
          ) ::
            {:error, :eexist}
    defp create_collision(path, :directory) do
      File.mkdir!(path)
      File.write!(Path.join(path, "existing.txt"), "collision bytes")
      {:error, :eexist}
    end

    defp create_collision(path, :file) do
      File.write!(path, "collision bytes")
      {:error, :eexist}
    end

    @spec copy_one_child_then_fail(
            String.t(),
            MingaEditor.Commands.FileTree.DuplicateBackend.owned_entry()
          ) :: MingaEditor.Commands.FileTree.DuplicateBackend.copy_result()
    defp copy_one_child_then_fail(source, {destination, :directory, _} = root) do
      copied_source = Path.join(source, "alpha.txt")
      target = Path.join(destination, "alpha.txt")

      {:ok, {child, _device} = claim} =
        SystemDuplicateBackend.claim_destination(target, :file, nil)

      :ok = SystemDuplicateBackend.copy(copied_source, claim, nil)
      {:error, :eacces, Path.join(source, "blocked.txt"), [child, root]}
    end

    @spec collide_then_copy(String.t(), MingaEditor.Commands.FileTree.DuplicateBackend.claim()) ::
            MingaEditor.Commands.FileTree.DuplicateBackend.copy_result()
    defp collide_then_copy(source, {{destination, :directory, _}, nil} = claim) do
      File.write!(Path.join(destination, "alpha.txt"), "collision bytes")
      SystemDuplicateBackend.copy(source, claim, nil)
    end
  end

  @moduletag :tmp_dir

  setup context do
    events_registry = private_events_registry(context)
    start_supervised!({Events, name: events_registry})
    {:ok, events_registry: events_registry}
  end

  describe "[command-state] new file (a)" do
    test "enters new-file editing mode", %{tmp_dir: dir, events_registry: events_registry} do
      state = make_state(dir, events_registry)

      state = Commands.FileTree.new_file(state)

      assert editing(state) != nil
      assert editing(state).type == :new_file
      assert editing(state).text == ""
    end

    test "creates file on disk after confirming a typed name", %{
      tmp_dir: dir,
      events_registry: events_registry
    } do
      expected = Path.join(dir, "newfile.txt")
      _buffer = start_supervised!({Buffer, file_path: expected, events_registry: events_registry})

      state =
        dir
        |> make_state(events_registry)
        |> Commands.FileTree.new_file()
        |> replace_editing_text("newfile.txt")

      state = Commands.FileTree.confirm_editing(state)

      assert editing(state) == nil

      assert File.exists?(expected), "Expected newfile.txt to exist at #{expected}"
    end

    test "invalid parent keeps the admitted name and preserves existing data", %{
      tmp_dir: dir,
      events_registry: events_registry
    } do
      blocker = Path.join(dir, "regular-file.txt")
      active_path = Path.join(dir, "active.txt")
      attempted = Path.join(blocker, "child.txt")
      File.write!(blocker, "original bytes")
      File.write!(active_path, "saved bytes")

      buffer =
        start_supervised!({Buffer, file_path: active_path, events_registry: events_registry})

      :ok = Buffer.insert_char(buffer, "!")

      state =
        dir
        |> make_state(events_registry, buffer)
        |> select_entry("regular-file.txt")
        |> Commands.FileTree.new_file()
        |> replace_editing_text("regular-file.txt/child.txt")

      original_buffers = state.workspace.buffers.list
      state = Commands.FileTree.confirm_editing(state)

      assert editing(state).text == "regular-file.txt/child.txt"
      assert editing(state).parent_path == Path.expand(dir)
      assert state.workspace.buffers.list == original_buffers

      assert state.shell_runtime.state.notice.message =~
               "New file failed to create parent directory #{blocker}"

      assert state.shell_runtime.state.notice.message =~ "not a directory"
      assert File.read!(blocker) == "original bytes"
      assert File.read!(active_path) == "saved bytes"
      assert Buffer.dirty?(buffer)
      refute File.exists?(attempted)
    end

    test "retry uses the parent admitted before tree selection changes", %{
      tmp_dir: dir,
      events_registry: events_registry
    } do
      admitted_parent = Path.join(dir, "a-parent")
      later_selection = Path.join(dir, "b-parent")
      created = Path.join(admitted_parent, "kept-target.txt")
      File.mkdir_p!(admitted_parent)
      File.mkdir_p!(later_selection)
      _buffer = start_supervised!({Buffer, file_path: created, events_registry: events_registry})

      state =
        dir
        |> make_state(events_registry)
        |> then(fn state ->
          expanded =
            state |> tree() |> FileTree.expand_path(admitted_parent) |> FileTree.refresh()

          replace_tree(state, expanded)
        end)
        |> select_entry("a-parent")
        |> Commands.FileTree.new_file()
        |> replace_editing_text("kept-target.txt")
        |> select_entry("b-parent")
        |> Commands.FileTree.confirm_editing()

      assert editing(state) == nil
      assert File.exists?(created)
      refute File.exists?(Path.join(later_selection, "kept-target.txt"))
    end
  end

  describe "[command-state] new folder (A)" do
    test "enters new-folder editing mode", %{tmp_dir: dir, events_registry: events_registry} do
      state = make_state(dir, events_registry)

      state = Commands.FileTree.new_folder(state)

      assert editing(state) != nil
      assert editing(state).type == :new_folder
    end

    test "creates directory on disk after confirming a typed name", %{
      tmp_dir: dir,
      events_registry: events_registry
    } do
      state =
        dir
        |> make_state(events_registry)
        |> Commands.FileTree.new_folder()
        |> replace_editing_text("newfolder")

      state = Commands.FileTree.confirm_editing(state)

      assert editing(state) == nil

      expected = Path.join(dir, "newfolder")
      assert File.dir?(expected), "Expected newfolder to exist at #{expected}"
    end
  end

  describe "[command-state] rename (R)" do
    test "enters rename editing mode with current name pre-filled", %{
      tmp_dir: dir,
      events_registry: events_registry
    } do
      file = Path.join(dir, "target.txt")
      File.write!(file, "content")

      state = dir |> make_state(events_registry) |> select_entry("target.txt")

      state = Commands.FileTree.rename(state)

      assert editing(state) != nil
      assert editing(state).type == :rename
      assert editing(state).text == "target.txt"
      assert editing(state).original_name == "target.txt"
    end

    test "renames file on disk after changing name", %{
      tmp_dir: dir,
      events_registry: events_registry
    } do
      file = Path.join(dir, "target.txt")
      File.write!(file, "content")

      state =
        dir
        |> make_state(events_registry)
        |> select_entry("target.txt")
        |> Commands.FileTree.rename()
        |> replace_editing_text("renamed.txt")

      state = Commands.FileTree.confirm_editing(state)

      assert editing(state) == nil

      new_path = Path.join(dir, "renamed.txt")
      assert File.exists?(new_path), "Expected renamed.txt to exist"
      refute File.exists?(file), "Expected target.txt to no longer exist"
    end

    test "rename does not overwrite an existing sibling", %{
      tmp_dir: dir,
      events_registry: events_registry
    } do
      file = Path.join(dir, "target.txt")
      existing = Path.join(dir, "existing.txt")
      File.write!(file, "content")
      File.write!(existing, "existing")

      state =
        dir
        |> make_state(events_registry)
        |> select_entry("target.txt")
        |> start_gui_rename()

      token = editing(state).token
      state = GuiActionHandler.dispatch(state, {:file_tree_edit_confirm, token, "existing.txt"})

      assert editing(state) == nil
      assert File.read!(file) == "content"
      assert File.read!(existing) == "existing"
      assert state.shell_runtime.state.notice.message =~ "Rename failed"
    end

    test "GUI rename confirmation keeps the admitted path after refresh reorders rows", %{
      tmp_dir: dir,
      events_registry: events_registry
    } do
      original = Path.join(dir, "b.txt")
      untouched = Path.join(dir, "c.txt")
      renamed = Path.join(dir, "renamed.txt")
      File.write!(original, "b")
      File.write!(untouched, "c")

      admitted = dir |> make_state(events_registry) |> select_entry("b.txt") |> start_gui_rename()
      token = editing(admitted).token

      File.write!(Path.join(dir, "a.txt"), "a")
      refreshed = FileTree.new(dir) |> FileTree.refresh()
      reordered = admitted |> replace_tree(refreshed) |> select_entry("c.txt")

      assert editing(reordered).source_path == original
      assert FileTree.selected_entry(tree(reordered)).path == untouched

      result =
        GuiActionHandler.dispatch(
          reordered,
          {:file_tree_edit_confirm, token, "renamed.txt"}
        )

      assert editing(result) == nil
      assert File.read!(renamed) == "b"
      assert File.read!(untouched) == "c"
      refute File.exists?(original)
    end

    test "GUI rename confirmation rejects a removed admitted target instead of the selected row",
         %{
           tmp_dir: dir,
           events_registry: events_registry
         } do
      original = Path.join(dir, "b.txt")
      untouched = Path.join(dir, "c.txt")
      File.write!(original, "b")
      File.write!(untouched, "c")

      admitted =
        dir
        |> make_state(events_registry)
        |> select_entry("b.txt")
        |> start_gui_rename()

      token = editing(admitted).token
      File.rm!(original)

      refreshed = FileTree.new(dir) |> FileTree.refresh()
      selected_other = replace_tree(admitted, FileTree.select(refreshed, 0))

      result =
        GuiActionHandler.dispatch(
          selected_other,
          {:file_tree_edit_confirm, token, "renamed.txt"}
        )

      assert editing(result) == nil
      assert File.read!(untouched) == "c"
      refute File.exists?(Path.join(dir, "renamed.txt"))
      assert result.shell_runtime.state.notice.message == "Rename target no longer exists"
    end

    test "old GUI confirmation cannot submit an edit admitted after cancellation", %{
      tmp_dir: dir,
      events_registry: events_registry
    } do
      first = Path.join(dir, "first.txt")
      second = Path.join(dir, "second.txt")
      File.write!(first, "first")
      File.write!(second, "second")

      first_edit =
        dir
        |> make_state(events_registry)
        |> select_entry("first.txt")
        |> start_gui_rename()

      stale_token = editing(first_edit).token

      current_edit =
        first_edit
        |> GuiActionHandler.dispatch(:file_tree_edit_cancel)
        |> select_entry("second.txt")
        |> start_gui_rename()

      current_token = editing(current_edit).token

      result =
        GuiActionHandler.dispatch(
          current_edit,
          {:file_tree_edit_confirm, stale_token, "wrong.txt"}
        )

      assert editing(result).token == current_token
      assert editing(result).text == "second.txt"
      assert File.read!(first) == "first"
      assert File.read!(second) == "second"
      refute File.exists?(Path.join(dir, "wrong.txt"))
      assert result.shell_runtime.state.notice.message == "File tree edit is stale; try again"
    end
  end

  describe "[command-state] duplicate" do
    test "removes owned partial directory output and a retry creates one complete duplicate", %{
      tmp_dir: dir,
      events_registry: events_registry
    } do
      source = duplicate_source_directory(dir)
      destination = Path.join(dir, "original copy")

      failed =
        dir
        |> make_state(events_registry)
        |> CopyFixture.install_scheduler()
        |> use_duplicate_backend(copy: :fail_after_child)
        |> select_entry("original")
        |> Commands.FileTree.duplicate()
        |> CopyFixture.complete_copy(:failed)

      assert File.read!(Path.join(source, "alpha.txt")) == "alpha bytes"
      assert File.read!(Path.join(source, "blocked.txt")) == "blocked bytes"
      refute File.exists?(destination)
      assert failed.shell_runtime.state.notice.message =~ "Duplicate failed while copying"
      assert failed.shell_runtime.state.notice.message =~ "Partial output was removed"
      assert_refresh_requested(failed)

      succeeded =
        failed
        |> use_duplicate_backend([])
        |> Commands.FileTree.duplicate()
        |> CopyFixture.complete_copy()

      assert File.read!(Path.join(destination, "alpha.txt")) == "alpha bytes"
      assert File.read!(Path.join(destination, "blocked.txt")) == "blocked bytes"
      refute File.exists?(Path.join(dir, "original copy 2"))

      assert succeeded.shell_runtime.state.notice.message ==
               "Duplicated original to original copy"
    end

    test "reports both failures and refreshes when owned partial cleanup fails", %{
      tmp_dir: dir,
      events_registry: events_registry
    } do
      source = duplicate_source_directory(dir)
      destination = Path.join(dir, "original copy")

      result =
        dir
        |> make_state(events_registry)
        |> CopyFixture.install_scheduler()
        |> use_duplicate_backend(copy: :fail_after_child, cleanup: :failure)
        |> select_entry("original")
        |> Commands.FileTree.duplicate()
        |> CopyFixture.complete_copy(:failed)

      assert File.read!(Path.join(source, "alpha.txt")) == "alpha bytes"
      assert File.read!(Path.join(source, "blocked.txt")) == "blocked bytes"
      assert File.read!(Path.join(destination, "alpha.txt")) == "alpha bytes"
      refute File.exists?(Path.join(destination, "blocked.txt"))
      assert result.shell_runtime.state.notice.message =~ "Duplicate failed while copying"
      assert result.shell_runtime.state.notice.message =~ "Cleanup failed"
      assert result.shell_runtime.state.notice.message =~ destination
      assert result.shell_runtime.state.notice.message =~ "partial destination remains"
      assert_refresh_requested(result)
    end

    test "cleans an owned destination when copying fails before the first child", %{
      tmp_dir: dir,
      events_registry: events_registry
    } do
      _source = duplicate_source_directory(dir)
      destination = Path.join(dir, "original copy")

      result =
        dir
        |> make_state(events_registry)
        |> CopyFixture.install_scheduler()
        |> use_duplicate_backend(copy: :fail_before_entry)
        |> select_entry("original")
        |> Commands.FileTree.duplicate()
        |> CopyFixture.complete_copy(:failed)

      refute File.exists?(destination)
      assert result.shell_runtime.state.notice.message =~ "Partial output was removed"
      assert_refresh_requested(result)
    end

    test "does not overwrite or clean a destination won by a collision", %{
      tmp_dir: dir,
      events_registry: events_registry
    } do
      source = duplicate_source_directory(dir)
      destination = Path.join(dir, "original copy")

      result =
        dir
        |> make_state(events_registry)
        |> CopyFixture.install_scheduler()
        |> use_duplicate_backend(claim: :collision)
        |> select_entry("original")
        |> Commands.FileTree.duplicate()
        |> CopyFixture.complete_copy(:failed)

      assert File.read!(Path.join(source, "alpha.txt")) == "alpha bytes"
      assert File.read!(Path.join(source, "blocked.txt")) == "blocked bytes"
      assert File.read!(Path.join(destination, "existing.txt")) == "collision bytes"

      assert result.shell_runtime.state.notice.message ==
               "Duplicate destination already exists: #{destination}"

      assert_refresh_requested(result)
    end

    test "preserves an unclaimed child when copying and cleaning up a directory fail", %{
      tmp_dir: dir,
      events_registry: events_registry
    } do
      source = duplicate_source_directory(dir)
      destination = Path.join(dir, "original copy")

      result =
        dir
        |> make_state(events_registry)
        |> CopyFixture.install_scheduler()
        |> use_duplicate_backend(copy: :child_collision)
        |> select_entry("original")
        |> Commands.FileTree.duplicate()
        |> CopyFixture.complete_copy(:failed)

      assert File.read!(Path.join(source, "alpha.txt")) == "alpha bytes"
      assert File.read!(Path.join(destination, "alpha.txt")) == "collision bytes"
      refute File.exists?(Path.join(destination, "blocked.txt"))
      assert result.shell_runtime.state.notice.message =~ "Cleanup failed"
      assert result.shell_runtime.state.notice.message =~ "partial destination remains"
    end

    test "normal file duplication preserves exact bytes and advances occupied suffixes", %{
      tmp_dir: dir,
      events_registry: events_registry
    } do
      source = Path.join(dir, "data.bin")
      first = Path.join(dir, "data copy.bin")
      second = Path.join(dir, "data copy 2.bin")
      destination = Path.join(dir, "data copy 3.bin")
      bytes = <<0, 1, 2, 255, 10, 0>>
      File.write!(source, bytes)
      File.chmod!(source, 0o751)
      File.write!(first, "existing")
      File.ln_s!("missing.bin", second)

      result =
        dir
        |> make_state(events_registry)
        |> CopyFixture.install_scheduler()
        |> select_entry("data.bin")
        |> Commands.FileTree.duplicate()
        |> CopyFixture.complete_copy()

      assert File.read!(source) == bytes
      assert File.read!(destination) == bytes
      assert File.stat!(destination).mode == File.stat!(source).mode
      assert File.read!(first) == "existing"
      assert File.read_link!(second) == "missing.bin"
      assert result.shell_runtime.state.notice.message == "Duplicated data.bin to data copy 3.bin"
      assert_refresh_requested(result)
    end

    test "leaves the current tree untouched when a copy finishes after rerooting", %{
      tmp_dir: dir,
      events_registry: events_registry
    } do
      duplicate_source_directory(dir)
      destination = Path.join(dir, "original copy")
      other_root = Path.join(dir, "other")
      File.mkdir!(other_root)
      File.write!(Path.join(other_root, "separate.txt"), "separate")

      state =
        dir
        |> make_state(events_registry)
        |> CopyFixture.install_scheduler()
        |> use_duplicate_backend(copy: {:wait, self()})
        |> select_entry("original")

      pending = Commands.FileTree.duplicate(state)
      assert_receive {:copy_started, worker}, 2_000
      refute File.exists?(Path.join(destination, "alpha.txt"))

      busy = Commands.FileTree.duplicate(pending)
      assert busy.shell_runtime.state.notice.message =~ "mutation is already running"

      current = replace_tree(busy, other_root |> FileTree.new() |> FileTree.ensure_entries())
      send(worker, :finish_copy)
      outcome = CopyFixture.take_copy(state.effect_scheduler, :completed)

      assert {^current, %Outcome{value: {:stale, :file_tree_changed}} = stale} =
               Copy.apply(current, outcome)

      EffectScheduler.finalize(state.effect_scheduler, stale)
      assert File.read!(Path.join(destination, "alpha.txt")) == "alpha bytes"
      refute File.exists?(Path.join(dir, "original copy 2"))
    end
  end

  describe "[command-state] rename retargets open buffers" do
    test "rename retargets the dirty local buffer but not its remote namesake", %{
      tmp_dir: dir,
      events_registry: events_registry
    } do
      file = Path.join(dir, "target.txt")
      renamed = Path.join(dir, "renamed.txt")
      File.write!(file, "content")
      buffer = start_supervised!({Buffer, file_path: file, events_registry: events_registry})

      remote =
        start_supervised!(
          {Buffer, file_path: file, storage: {:remote, node(), file}},
          id: :remote
        )

      assert :ok = Buffer.insert_char(remote, "?")
      {:ok, old_ref} = FileRef.from_path(dir, file)
      {:ok, new_ref} = FileRef.from_path(dir, renamed)

      :ok = Buffer.insert_char(buffer, "!")
      assert Buffer.dirty?(buffer)

      state =
        dir
        |> make_state(events_registry, buffer)
        |> then(fn state ->
          buffers = Buffers.add_background(state.workspace.buffers, remote)
          %{state | workspace: SessionState.set_buffers(state.workspace, buffers)}
        end)
        |> select_entry("target.txt")
        |> Commands.FileTree.rename()
        |> replace_editing_text("renamed.txt")

      state = Commands.FileTree.confirm_editing(state)

      assert editing(state) == nil
      assert Buffer.file_path(buffer) == renamed
      assert Buffer.dirty?(buffer)
      assert File.read!(renamed) == "content"
      refute File.exists?(file)
      assert TabBar.active(state.shell_runtime.state.tab_bar).payload.file_ref == new_ref

      assert WorkspaceModel.has_file?(
               TabBar.get_workspace(state.shell_runtime.state.tab_bar, 0),
               new_ref
             )

      refute WorkspaceModel.has_file?(
               TabBar.get_workspace(state.shell_runtime.state.tab_bar, 0),
               old_ref
             )

      assert :ok = Buffer.save(buffer)
      assert File.read!(renamed) == "!content"

      assert Buffer.file_path(remote) == file
      assert Buffer.storage(remote) == {:remote, node(), file}
      assert :ok = Buffer.force_save(remote)
      assert File.read!(file) == "?content"
      assert File.read!(renamed) == "!content"
    end

    test "rename retargets an inactive tab without stealing its workspace active file", %{
      tmp_dir: dir,
      events_registry: events_registry
    } do
      source = Path.join(dir, "target.txt")
      renamed = Path.join(dir, "renamed.txt")
      File.write!(source, "content")

      target_buffer =
        start_supervised!({Buffer, file_path: source, events_registry: events_registry})

      active_buffer =
        start_supervised!(%{
          id: {:active_buffer, System.unique_integer([:positive])},
          start:
            {Buffer, :start_link,
             [[content: "active", buffer_name: "active-#{System.unique_integer([:positive])}"]]},
          restart: :temporary
        })

      {:ok, old_ref} = FileRef.from_path(dir, source)
      {:ok, new_ref} = FileRef.from_path(dir, renamed)
      {:ok, active_ref} = FileRef.from_path(dir, "active.txt")

      inactive_workspace = %SessionState{
        buffers: %Buffers{active: target_buffer, list: [target_buffer], active_index: 0}
      }

      active_workspace = %SessionState{
        buffers: %Buffers{active: active_buffer, list: [active_buffer], active_index: 0}
      }

      inactive_tab =
        Tab.new_file(1, "target.txt")
        |> Tab.set_file_ref(old_ref)
        |> Tab.set_context(SessionState.to_tab_context(inactive_workspace))

      {tab_bar, active_tab} = TabBar.add(TabBar.new(inactive_tab, dir), :file, "active.txt")

      active_tab =
        active_tab
        |> Tab.set_file_ref(active_ref)
        |> Tab.set_context(SessionState.to_tab_context(active_workspace))

      tab_bar =
        tab_bar
        |> TabBar.accept_tab(active_tab)
        |> TabBar.add_workspace_file(0, active_ref)

      state = %EditorState{
        frontend: %MingaEditor.State.Frontend{port_manager: self()},
        extension_surfaces: %MingaEditor.State.ExtensionSurfaces{events_registry: events_registry},
        workspace:
          %SessionState{
            buffers: %Buffers{active: active_buffer, list: [active_buffer], active_index: 0}
          }
          |> SessionState.set_file_tree(
            FileTreeState.open(%FileTreeState{}, FileTree.new(dir) |> FileTree.refresh(), nil)
          ),
        shell_runtime: Runtime.new(Runtime.default_entry(), %ShellState{tab_bar: tab_bar}),
        interaction: %MingaEditor.State.Interaction{}
      }

      state =
        state
        |> select_entry("target.txt")
        |> Commands.FileTree.rename()
        |> replace_editing_text("renamed.txt")

      state = Commands.FileTree.confirm_editing(state)

      assert editing(state) == nil
      assert Buffer.file_path(target_buffer) == renamed
      assert TabBar.active(state.shell_runtime.state.tab_bar).id == active_tab.id

      assert TabBar.get(state.shell_runtime.state.tab_bar, inactive_tab.id).payload.file_ref ==
               new_ref

      assert WorkspaceModel.has_file?(
               TabBar.get_workspace(state.shell_runtime.state.tab_bar, 0),
               new_ref
             )

      refute WorkspaceModel.has_file?(
               TabBar.get_workspace(state.shell_runtime.state.tab_bar, 0),
               old_ref
             )
    end

    test "rename reports a dead buffer retarget as an error instead of crashing", %{
      tmp_dir: dir,
      events_registry: events_registry
    } do
      file = Path.join(dir, "target.txt")
      renamed = Path.join(dir, "renamed.txt")
      File.write!(file, "content")
      buffer = one_shot_buffer(file)

      state =
        dir
        |> make_state(events_registry)
        |> then(fn state ->
          %{
            state
            | workspace:
                then(
                  state.workspace,
                  &MingaEditor.Session.State.set_buffers(&1, %Buffers{
                    active: buffer,
                    list: [buffer],
                    active_index: 0
                  })
                )
          }
        end)
        |> select_entry("target.txt")
        |> Commands.FileTree.rename()
        |> replace_editing_text("renamed.txt")

      state = Commands.FileTree.confirm_editing(state)

      assert editing(state) == nil
      assert File.exists?(renamed)
      refute File.exists?(file)
    end

    test "rename leaves a dirty open buffer on the original path when destination exists", %{
      tmp_dir: dir,
      events_registry: events_registry
    } do
      file = Path.join(dir, "target.txt")
      existing = Path.join(dir, "existing.txt")
      File.write!(file, "content")
      File.write!(existing, "existing")
      buffer = start_supervised!({Buffer, file_path: file, events_registry: events_registry})

      :ok = Buffer.insert_char(buffer, "!")
      assert Buffer.dirty?(buffer)

      state =
        dir
        |> make_state(events_registry, buffer)
        |> select_entry("target.txt")
        |> Commands.FileTree.rename()
        |> replace_editing_text("existing.txt")

      state = Commands.FileTree.confirm_editing(state)

      assert editing(state) == nil
      assert Buffer.file_path(buffer) == file
      assert Buffer.dirty?(buffer)
      assert File.read!(file) == "content"
      assert File.read!(existing) == "existing"
    end
  end

  describe "[command-state] cancel editing" do
    test "Escape-equivalent command cancels without filesystem changes", %{
      tmp_dir: dir,
      events_registry: events_registry
    } do
      state =
        dir
        |> make_state(events_registry)
        |> Commands.FileTree.new_file()
        |> replace_editing_text("partial")

      state = Commands.FileTree.cancel_editing(state)

      assert editing(state) == nil

      refute File.exists?(Path.join(dir, "partial")),
             "No file should be created when editing is cancelled"
    end

    test "confirm with empty text cancels", %{tmp_dir: dir, events_registry: events_registry} do
      state = dir |> make_state(events_registry) |> Commands.FileTree.new_file()

      state = Commands.FileTree.confirm_editing(state)

      assert editing(state) == nil
    end

    test "Backspace on empty text cancels editing through the file-tree input handler", %{
      tmp_dir: dir,
      events_registry: events_registry
    } do
      state = dir |> make_state(events_registry) |> Commands.FileTree.new_file()

      {:handled, state} = FileTreeHandler.handle_key(state, @backspace, 0)

      assert editing(state) == nil
    end
  end

  describe "[command-state] delete confirmation scope restoration" do
    test "cancel does not restore file-tree scope for a hidden resident tree", %{
      tmp_dir: dir,
      events_registry: events_registry
    } do
      state = make_state(dir, events_registry)
      hidden = state |> ft() |> FileTreeState.hide()

      workspace =
        state.workspace
        |> SessionState.set_file_tree(hidden)
        |> SessionState.set_keymap_scope(:editor)

      restored = Commands.execute(%{state | workspace: workspace}, :delete_confirm_cancel)

      assert restored.workspace.file_tree == hidden
      refute FileTreeState.focused?(restored.workspace.file_tree)
      assert restored.workspace.keymap_scope == :editor
    end
  end

  describe "[command-state] rename to same name cancels" do
    test "no filesystem operation when name unchanged", %{
      tmp_dir: dir,
      events_registry: events_registry
    } do
      file = Path.join(dir, "same.txt")
      File.write!(file, "content")

      state =
        dir
        |> make_state(events_registry)
        |> select_entry("same.txt")
        |> Commands.FileTree.rename()

      state = Commands.FileTree.confirm_editing(state)

      assert editing(state) == nil
      assert File.exists?(file), "File should still exist unchanged"
    end
  end

  defp make_state(dir, events_registry, active_buffer \\ nil) do
    tree = dir |> FileTree.new() |> FileTree.refresh()

    workspace =
      %SessionState{buffers: buffers_for_active_buffer(active_buffer), keymap_scope: :file_tree}
      |> SessionState.set_file_tree(FileTreeState.open(%FileTreeState{}, tree, nil))

    {workspace, shell_state} =
      case active_buffer do
        nil ->
          {workspace, %ShellState{}}

        buffer when is_pid(buffer) ->
          file_ref = file_ref_for_buffer(dir, buffer)

          tab =
            Tab.new_file(1, Path.basename(file_ref.display_name))
            |> Tab.set_file_ref(file_ref)
            |> Tab.set_context(SessionState.to_tab_context(workspace))

          tab_bar =
            TabBar.new(tab, dir)

          {workspace, %ShellState{tab_bar: tab_bar}}
      end

    %EditorState{
      frontend: %MingaEditor.State.Frontend{port_manager: self()},
      extension_surfaces: %MingaEditor.State.ExtensionSurfaces{events_registry: events_registry},
      workspace: workspace,
      shell_runtime: Runtime.new(Runtime.default_entry(), shell_state),
      interaction: %MingaEditor.State.Interaction{}
    }
  end

  defp duplicate_source_directory(dir) do
    source = Path.join(dir, "original")
    File.mkdir!(source)
    File.write!(Path.join(source, "alpha.txt"), "alpha bytes")
    File.write!(Path.join(source, "blocked.txt"), "blocked bytes")
    source
  end

  defp use_duplicate_backend(%EditorState{} = state, options) do
    backend = {ControlledDuplicateBackend, options}
    %{state | interaction: Interaction.new(file_tree_duplicate_backend: backend)}
  end

  defp assert_refresh_requested(%EditorState{} = state) do
    assert {:debounced, token, 0} = state.workspace.file_tree.refresh.phase
    assert is_reference(token)
  end

  defp file_ref_for_buffer(root, buffer) when is_pid(buffer) do
    case Buffer.file_path(buffer) do
      nil ->
        FileRef.from_buffer(buffer)

      path ->
        case FileRef.from_path(root, path) do
          {:ok, file_ref} -> file_ref
          {:error, :outside_project} -> FileRef.from_buffer(buffer)
        end
    end
  end

  defp one_shot_buffer(file_path) do
    spawn_link(fn ->
      receive do
        {:"$gen_call", from, :file_path} ->
          GenServer.reply(from, file_path)
      end
    end)
  end

  defp private_events_registry(%{module: module, test: test}) do
    Module.concat([module, test, Events])
  end

  defp buffers_for_active_buffer(nil), do: %Buffers{}
  defp buffers_for_active_buffer(buffer) when is_pid(buffer), do: Buffers.add(%Buffers{}, buffer)

  defp ft(state), do: state.workspace.file_tree
  defp tree(state), do: state |> ft() |> FileTreeState.tree()
  defp editing(state), do: FileTreeState.editing(ft(state))

  defp replace_editing_text(%EditorState{} = state, text) when is_binary(text) do
    ft = FileTreeState.update_editing_text(ft(state), text)

    then(state, fn state ->
      %{
        state
        | workspace:
            then(state.workspace, fn workspace ->
              MingaEditor.Session.State.set_file_tree(workspace, ft)
            end)
      }
    end)
  end

  defp select_entry(%EditorState{} = state, name) when is_binary(name) do
    tree = tree(state)
    entries = FileTree.visible_entries(tree)
    index = Enum.find_index(entries, &(&1.name == name))
    assert index != nil, "Expected #{name} to be visible in the file tree"

    replace_tree(state, FileTree.select(tree, index))
  end

  defp start_gui_rename(%EditorState{} = state) do
    entry = FileTree.selected_entry(tree(state))

    GuiActionHandler.dispatch(
      state,
      %MingaEditor.Target{
        surface: :file_tree,
        intent: :rename,
        generation: FileTreeState.presentation_generation(ft(state)),
        item_id: MingaEditor.FileTree.Row.id_for(entry)
      }
    )
  end

  defp replace_tree(%EditorState{} = state, %FileTree{} = tree) do
    ft = FileTreeState.replace_tree(ft(state), tree)

    then(state, fn state ->
      %{
        state
        | workspace:
            then(state.workspace, fn workspace ->
              MingaEditor.Session.State.set_file_tree(workspace, ft)
            end)
      }
    end)
  end
end
