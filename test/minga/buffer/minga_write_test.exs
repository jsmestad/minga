defmodule Minga.Buffer.MingaWriteTest do
  @moduledoc """
  A Minga edit through `conditional_mutate/5` on a file buffer is on disk when the call returns (ADR-0012, decision 7).
  """
  use ExUnit.Case, async: true

  alias Minga.Buffer
  alias Minga.Buffer.ControllableFileSystem
  alias Minga.Buffer.EditSource
  alias Minga.Buffer.FileMutation
  alias Minga.Buffer.FileMutation.Receipt
  alias Minga.Buffer.Process, as: BufferProcess
  alias Minga.Buffer.State.Swap, as: SwapState
  alias Minga.Events
  alias Minga.Session.ControllableSwapBackend
  alias Minga.Session.Swap
  alias MingaAgent.{ProjectView, WorkingFolder}

  @moduletag :tmp_dir
  @moduletag capture_log: true
  @task {:minga, "task"}
  @source EditSource.minga("task", "step")

  setup %{tmp_dir: dir} do
    registry = Module.concat(__MODULE__, "Events#{System.unique_integer([:positive])}")
    start_supervised!({Registry, keys: :duplicate, name: registry})
    path = Path.join(dir, "file.txt")
    File.write!(path, "one\ntwo\nthree\n")
    %{path: path, swap_dir: Path.join(dir, "swap"), events: registry}
  end

  describe "an edit" do
    test "is on disk when the call returns, as one undo entry attributed to Minga", ctx do
      :ok = Events.subscribe(:buffer_saved, ctx.events)
      buffer = start_buffer(ctx)

      assert {:ok, %Receipt{before: "one\ntwo\nthree\n", after: "one\nTWO\nTHREE\n"}} =
               mutate(buffer, ctx.path, {:edit, [{"two", "TWO"}, {"three", "THREE"}]})

      assert File.read!(ctx.path) == "one\nTWO\nTHREE\n"
      assert Buffer.content(buffer) == "one\nTWO\nTHREE\n"
      refute Buffer.dirty?(buffer)
      assert Buffer.author_at(buffer, {1, 0}) == @task
      assert Buffer.author_at(buffer, {2, 0}) == @task
      refute Buffer.author_at(buffer, {0, 0}) == @task

      # One undo entry: one Reject of the latest step takes the whole edit out.
      assert {:ok, target, @task, 1} = Buffer.prepare_review(buffer, :latest)
      assert {:ok, [_]} = Buffer.decide_review(buffer, target, :reject)
      assert Buffer.content(buffer) == "one\ntwo\nthree\n"

      path = ctx.path
      assert_received {:minga_event, :buffer_saved, %Events.BufferEvent{path: ^path}}
    end

    test "writes the text as it is, with no format on save and no whitespace transforms", ctx do
      buffer = start_buffer(ctx)

      for {option, value} <- [
            trim_trailing_whitespace: true,
            insert_final_newline: true,
            format_on_save: true
          ] do
        assert {:ok, ^value} = BufferProcess.set_option(buffer, option, value)
      end

      text = "kept   \ntrailing\t\nno final newline"
      assert {:ok, _receipt} = mutate(buffer, ctx.path, {:replace, text})
      assert File.read!(ctx.path) == text
      assert Buffer.content(buffer) == text
    end

    test "a file write that fails leaves the file and the buffer as they were", ctx do
      :ok = Events.subscribe(:buffer_changed, ctx.events)
      :ok = Events.subscribe(:buffer_saved, ctx.events)

      buffer =
        start_buffer(ctx,
          persistence_file_system: ControllableFileSystem,
          persistence_file_system_options: [fail_at: :rename]
        )

      version = Buffer.version(buffer)

      assert {:error, {:injected, :rename}} =
               mutate(buffer, ctx.path, {:edit, [{"two", "TWO"}]})

      assert File.read!(ctx.path) == "one\ntwo\nthree\n"
      assert Buffer.content(buffer) == "one\ntwo\nthree\n"
      assert Buffer.version(buffer) == version
      refute Buffer.dirty?(buffer)
      assert :empty = Buffer.prepare_review(buffer, :latest)

      # The edit's change events were never sent, so nothing downstream saw a change the buffer does not hold.
      _barrier = :sys.get_state(buffer)
      refute_received {:minga_event, :buffer_changed, _}
      refute_received {:minga_event, :buffer_saved, _}
    end

    test "refuses while the buffer holds recovered text nobody restored or discarded", ctx do
      buffer = start_buffer(ctx)

      # A buffer gets here when it cannot move an unadoptable swap aside. Producing that needs a directory the
      # test cannot write to, which a root CI user can, so the swap owner's own transition stands in for it.
      :sys.replace_state(buffer, fn state ->
        %{state | swap: SwapState.hold_for_recovery(state.swap)}
      end)

      assert {:error, :recovered_unsaved_text} =
               mutate(buffer, ctx.path, {:edit, [{"two", "TWO"}]})

      assert File.read!(ctx.path) == "one\ntwo\nthree\n"
      assert Buffer.content(buffer) == "one\ntwo\nthree\n"
    end

    test "a stale revision writes nothing", ctx do
      buffer = start_buffer(ctx)
      stale = revision(buffer, ctx.path)
      assert {:ok, _receipt} = mutate(buffer, ctx.path, {:edit, [{"one", "ONE"}]})

      assert {:error, :stale_revision} =
               BufferProcess.conditional_mutate(
                 buffer,
                 stale,
                 {:replace, "lost"},
                 {:buffer, ctx.path},
                 @source
               )

      assert File.read!(ctx.path) == "ONE\ntwo\nthree\n"
    end
  end

  describe "the review record" do
    test "writes the pending checkpoint before the file and promotes it after", ctx do
      buffer =
        start_buffer(ctx,
          swap_backend: ControllableSwapBackend,
          swap_backend_options: [controller: self()],
          persistence_file_system: ControllableFileSystem,
          persistence_file_system_options: [controller: self()]
        )

      expected = revision(buffer, ctx.path)

      call =
        Task.async(fn -> mutate_with(buffer, ctx.path, expected, {:edit, [{"two", "TWO"}]}) end)

      # The pending checkpoint is published first, and the file write stops just before its rename.
      release_prepare(buffer, ctx.path, "", :ok)
      assert_receive {:swap_published, ^buffer, ^buffer, _generation, _path, "", :ok}
      assert_receive {:local_save_before_commit, ^buffer, _temporary, _target}
      assert File.read!(ctx.path) == "one\ntwo\nthree\n"

      assert {:ok,
              %{kind: :clean, review: %{pending: %{unreviewed: true, text: "one\nTWO\nthree\n"}}},
              ""} = Swap.read(swap_path(ctx))

      # Then the file, then the promotion.
      send(buffer, :continue_local_save_commit)
      release_prepare(buffer, ctx.path, "", :ok)
      assert {:ok, _receipt} = Task.await(call)
      assert File.read!(ctx.path) == "one\nTWO\nthree\n"

      assert {:ok,
              %{
                kind: :clean,
                review: %{text: "one\nTWO\nthree\n", unreviewed: true, pending: nil}
              }, ""} = Swap.read(swap_path(ctx))
    end

    test "a failed pending checkpoint write refuses and leaves the file alone", ctx do
      buffer = controlled_buffer(ctx)
      version = Buffer.version(buffer)
      expected = revision(buffer, ctx.path)

      call =
        Task.async(fn -> mutate_with(buffer, ctx.path, expected, {:edit, [{"two", "TWO"}]}) end)

      release_prepare(buffer, ctx.path, "", {:error, :disk_full})

      assert {:error, {:pending_checkpoint_failed, :disk_full}} = Task.await(call)
      assert File.read!(ctx.path) == "one\ntwo\nthree\n"
      assert Buffer.content(buffer) == "one\ntwo\nthree\n"
      assert Buffer.version(buffer) == version
      assert :empty = Buffer.prepare_review(buffer, :latest)
    end

    test "a failed file write drops the pending checkpoint", ctx do
      buffer =
        start_buffer(ctx,
          swap_backend: ControllableSwapBackend,
          swap_backend_options: [controller: self()],
          persistence_file_system: ControllableFileSystem,
          persistence_file_system_options: [fail_at: :rename]
        )

      expected = revision(buffer, ctx.path)

      call =
        Task.async(fn -> mutate_with(buffer, ctx.path, expected, {:edit, [{"two", "TWO"}]}) end)

      release_prepare(buffer, ctx.path, "", :ok)

      assert {:error, {:injected, :rename}} = Task.await(call)
      assert File.read!(ctx.path) == "one\ntwo\nthree\n"
      assert Buffer.content(buffer) == "one\ntwo\nthree\n"

      # The buffer had no committed checkpoint before, so the record goes away with the pending one.
      assert_receive {:swap_deleted, ^buffer, _path, :ok}
      assert {:error, :enoent} = Swap.read(swap_path(ctx))
    end

    test "a run that stopped after the file write and before the promotion keeps Minga's authorship",
         ctx do
      buffer = controlled_buffer(ctx)
      expected = revision(buffer, ctx.path)

      call =
        Task.async(fn -> mutate_with(buffer, ctx.path, expected, {:edit, [{"two", "TWO"}]}) end)

      release_prepare(buffer, ctx.path, "", :ok)
      release_prepare(buffer, ctx.path, "", {:ok, [publish: {:error, :disk_full}]})
      assert {:ok, _receipt} = Task.await(call)

      monitor = Process.monitor(buffer)
      Process.exit(buffer, :kill)
      assert_receive {:DOWN, ^monitor, :process, ^buffer, :killed}

      reopened = start_buffer(ctx)
      assert Buffer.content(reopened) == "one\nTWO\nthree\n"
      assert Buffer.author_at(reopened, {1, 0}) == @task
      assert {:ok, _target, @task, 1} = Buffer.prepare_review(reopened, :latest)
    end
  end

  describe "creating and deleting" do
    test "creates a file that does not exist, and refuses to create one that does", ctx do
      path = Path.join(Path.dirname(ctx.path), "new.txt")
      buffer = start_buffer(ctx, file_path: path)

      assert {:ok, %Receipt{before: :absent, after: "created\n"}} =
               BufferProcess.conditional_mutate(
                 buffer,
                 :absent,
                 {:create, "created\n"},
                 {:buffer, path},
                 @source
               )

      assert File.read!(path) == "created\n"
      refute Buffer.dirty?(buffer)
      assert Buffer.author_at(buffer, {0, 0}) == @task

      assert {:error, :already_exists} =
               BufferProcess.conditional_mutate(
                 buffer,
                 :absent,
                 {:create, "again\n"},
                 {:buffer, path},
                 @source
               )

      assert File.read!(path) == "created\n"
    end

    test "a create that finds the file already made outside Minga refuses and loads it", ctx do
      path = Path.join(Path.dirname(ctx.path), "raced.txt")
      buffer = start_buffer(ctx, file_path: path)
      File.write!(path, "made outside\n")

      assert {:error, :already_exists} =
               BufferProcess.conditional_mutate(
                 buffer,
                 :absent,
                 {:create, "mine\n"},
                 {:buffer, path},
                 @source
               )

      assert File.read!(path) == "made outside\n"
      assert Buffer.content(buffer) == "made outside\n"
    end

    test "a file made outside Minga between the check and the write is not replaced", ctx do
      path = Path.join(Path.dirname(ctx.path), "late.txt")

      buffer =
        start_buffer(ctx,
          file_path: path,
          persistence_file_system: ControllableFileSystem,
          persistence_file_system_options: [controller: self()]
        )

      call =
        Task.async(fn ->
          BufferProcess.conditional_mutate(
            buffer,
            :absent,
            {:create, "mine\n"},
            {:buffer, path},
            @source
          )
        end)

      # The write stops just before its commit; another program creates the file then.
      assert_receive {:local_save_before_commit, ^buffer, _temporary, _target}
      File.write!(path, "made outside\n")
      send(buffer, :continue_local_save_commit)

      assert {:error, :already_exists} = Task.await(call)
      assert File.read!(path) == "made outside\n"
      assert Buffer.content(buffer) == ""
      assert :empty = Buffer.prepare_review(buffer, :latest)
    end

    test "deletes the file and keeps its text in the record until the deletion is decided", ctx do
      buffer = start_buffer(ctx)

      assert {:ok, %Receipt{before: "one\ntwo\nthree\n", after: :absent}} =
               mutate(buffer, ctx.path, :delete)

      refute File.exists?(ctx.path)
      assert Buffer.content(buffer) == ""
      refute Buffer.dirty?(buffer)
      assert {:ok, %{kind: :clean, review: %{unreviewed: true}}, ""} = Swap.read(swap_path(ctx))

      # A restart still has the deleted text, so rejecting the deletion brings it back.
      assert :ok = GenServer.stop(buffer)
      reopened = start_buffer(ctx)
      assert Buffer.content(reopened) == ""
      assert {:ok, target, @task, 1} = Buffer.prepare_review(reopened, :latest)
      assert {:ok, [_]} = Buffer.decide_review(reopened, target, :reject)
      assert Buffer.content(reopened) == "one\ntwo\nthree\n"
    end

    test "a deleted file can be created again by the next call", ctx do
      buffer = start_buffer(ctx)
      assert {:ok, _receipt} = mutate(buffer, ctx.path, :delete)

      assert {:ok, %Receipt{before: :absent}} =
               BufferProcess.conditional_mutate(
                 buffer,
                 :absent,
                 {:create, "back\n"},
                 {:buffer, ctx.path},
                 @source
               )

      assert File.read!(ctx.path) == "back\n"
    end

    test "an empty create is still one Minga step, reviewable after a restart", ctx do
      path = Path.join(Path.dirname(ctx.path), "__init__.py")
      buffer = start_buffer(ctx, file_path: path)
      version = Buffer.version(buffer)

      assert {:ok, %Receipt{before: :absent, after: ""}} =
               BufferProcess.conditional_mutate(
                 buffer,
                 :absent,
                 {:create, ""},
                 {:buffer, path},
                 @source
               )

      assert File.read!(path) == ""
      assert Buffer.version(buffer) == version + 1
      refute Buffer.dirty?(buffer)
      assert {:ok, _target, @task, 1} = Buffer.prepare_review(buffer, :latest)

      path_swap = Swap.swap_path(path, swap_dir: ctx.swap_dir)
      assert {:ok, %{kind: :clean, review: %{unreviewed: true}}, ""} = Swap.read(path_swap)

      assert :ok = GenServer.stop(buffer)
      reopened = start_buffer(ctx, file_path: path)
      assert {:ok, target, @task, 1} = Buffer.prepare_review(reopened, :latest)
      assert {:ok, [_]} = Buffer.decide_review(reopened, target, :reject)
      assert :empty = Buffer.prepare_review(reopened, :latest)
    end

    test "deleting an empty file is still one Minga step", ctx do
      File.write!(ctx.path, "")
      buffer = start_buffer(ctx)

      assert {:ok, %Receipt{before: "", after: :absent}} = mutate(buffer, ctx.path, :delete)
      refute File.exists?(ctx.path)
      assert {:ok, target, @task, 1} = Buffer.prepare_review(buffer, :latest)
      assert {:ok, [_]} = Buffer.decide_review(buffer, target, :reject)
      assert :empty = Buffer.prepare_review(buffer, :latest)
    end

    test "a deletion that fails leaves the file and the buffer as they were", ctx do
      buffer =
        start_buffer(ctx,
          persistence_file_system: ControllableFileSystem,
          persistence_file_system_options: [fail_at: :cleanup]
        )

      assert {:error, {:injected, :cleanup}} = mutate(buffer, ctx.path, :delete)
      assert File.read!(ctx.path) == "one\ntwo\nthree\n"
      assert Buffer.content(buffer) == "one\ntwo\nthree\n"
      assert :empty = Buffer.prepare_review(buffer, :latest)
    end
  end

  describe "a file changed outside Minga" do
    test "is reloaded as a history edit and the edit applies to the reloaded text", ctx do
      buffer = start_buffer(ctx)
      expected = revision(buffer, ctx.path)
      File.write!(ctx.path, "one\ntwo\nthree\nadded outside\n")

      assert {:ok, %Receipt{before: "one\ntwo\nthree\nadded outside\n"}} =
               mutate_with(buffer, ctx.path, expected, {:edit, [{"two", "TWO"}]})

      assert File.read!(ctx.path) == "one\nTWO\nthree\nadded outside\n"
      assert Buffer.content(buffer) == "one\nTWO\nthree\nadded outside\n"
      assert Buffer.author_at(buffer, {1, 0}) == @task
      refute Buffer.author_at(buffer, {3, 0}) == @task

      # Rejecting Minga's edit keeps the outside change.
      assert {:ok, target, @task, 1} = Buffer.prepare_review(buffer, :latest)
      assert {:ok, [_]} = Buffer.decide_review(buffer, target, :reject)
      assert Buffer.content(buffer) == "one\ntwo\nthree\nadded outside\n"
    end

    test "refuses a whole-file write whose text changed, and keeps the reload", ctx do
      buffer = start_buffer(ctx)
      expected = revision(buffer, ctx.path)
      File.write!(ctx.path, "changed outside\n")

      assert {:error, :stale_revision} =
               mutate_with(buffer, ctx.path, expected, {:replace, "mine\n"})

      assert File.read!(ctx.path) == "changed outside\n"
      assert Buffer.content(buffer) == "changed outside\n"
      refute Buffer.dirty?(buffer)
    end

    test "refuses when the file changes again while the buffer reloads it", ctx do
      buffer = controlled_buffer(ctx)
      expected = revision(buffer, ctx.path)

      call =
        Task.async(fn -> mutate_with(buffer, ctx.path, expected, {:edit, [{"one", "ONE"}]}) end)

      release_prepare(buffer, ctx.path, "", :ok)
      release_prepare(buffer, ctx.path, "", :ok)
      assert {:ok, _receipt} = Task.await(call)

      File.write!(ctx.path, "ONE\ntwo\nthree\nfirst outside\n")
      expected = revision(buffer, ctx.path)

      call =
        Task.async(fn -> mutate_with(buffer, ctx.path, expected, {:edit, [{"two", "TWO"}]}) end)

      # The reload writes its checkpoint; while it does, the file changes a second time.
      assert_receive {:swap_prepare, ^buffer, generation, _path, ""}
      File.write!(ctx.path, "ONE\ntwo\nthree\nsecond outside\n")
      send(buffer, {:swap_prepare_result, generation, :ok})

      assert {:error, :file_changed} = Task.await(call)
      assert File.read!(ctx.path) == "ONE\ntwo\nthree\nsecond outside\n"
      assert Buffer.content(buffer) == "ONE\ntwo\nthree\nfirst outside\n"
      refute Buffer.dirty?(buffer)
    end

    test "refuses only when the reload fails, leaving the buffer as it was", ctx do
      buffer = start_buffer(ctx)
      expected = revision(buffer, ctx.path)
      File.write!(ctx.path, <<0xFF, 0xFE, "binary">>)

      assert {:error, :binary_file} =
               mutate_with(buffer, ctx.path, expected, {:edit, [{"two", "TWO"}]})

      assert Buffer.content(buffer) == "one\ntwo\nthree\n"

      File.rm!(ctx.path)

      assert {:error, :enoent} =
               mutate_with(buffer, ctx.path, expected, {:edit, [{"two", "TWO"}]})

      refute File.exists?(ctx.path)
      assert Buffer.content(buffer) == "one\ntwo\nthree\n"
    end
  end

  test "a pinned view refuses access and final publication after its root moves", ctx do
    {:ok, parent} = Minga.Project.Root.canonical_path(ctx.tmp_dir)
    root = Path.join(parent, "project")
    moved = Path.join(parent, "moved")
    path = Path.join(root, "note.txt")
    File.mkdir!(root)
    File.write!(Path.join(root, "mix.exs"), "")
    File.write!(path, "original\n")
    launch = root |> WorkingFolder.at() |> WorkingFolder.pin_launch()
    {:ok, view} = ProjectView.direct(root, launch_folder: launch)

    buffer =
      start_buffer(ctx,
        file_path: path,
        persistence_file_system: ControllableFileSystem,
        persistence_file_system_options: [open_controller: self()]
      )

    expected = FileMutation.revision("original\n", nil, {:project_view, path})

    writer =
      Task.async(fn ->
        ProjectView.conditional_mutate(view, "note.txt", expected, {:replace, "wrong\n"})
      end)

    assert_receive {:local_save_temp_opened, ^buffer, _temp}, 2_000
    File.rename!(root, moved)
    File.ln_s!(moved, root)
    send(buffer, :continue_local_save_write)

    assert {:error, :write_target_changed} = Task.await(writer)
    assert File.read!(Path.join(moved, "note.txt")) == "original\n"
    assert Buffer.content(buffer) == "original\n"

    File.rm!(root)
    File.mkdir!(root)
    File.write!(path, "not the requested checkout\n")
    assert {:error, :launch_folder_changed} = ProjectView.read_file(view, "note.txt")
    assert {:error, :launch_folder_changed} = ProjectView.list_directory(view, "")
    assert {:error, :launch_folder_changed} = ProjectView.prepare_working_dir(view)
    assert {:error, :launch_folder_changed} = ProjectView.delete_file(view, "note.txt")
    assert File.read!(path) == "not the requested checkout\n"
  end

  test ":e! drops your unsaved edits and keeps Minga's authorship", ctx do
    buffer = start_buffer(ctx)
    assert {:ok, _receipt} = mutate(buffer, ctx.path, {:edit, [{"two", "TWO"}]})
    user_edit(buffer, {0, 0}, 3, "ONE")
    assert Buffer.dirty?(buffer)

    assert :ok = Buffer.reload(buffer)
    assert Buffer.content(buffer) == "one\nTWO\nthree\n"
    refute Buffer.dirty?(buffer)
    assert Buffer.author_at(buffer, {1, 0}) == @task
    assert {:ok, target, @task, 1} = Buffer.prepare_review(buffer, :latest)
    assert {:ok, [_]} = Buffer.decide_review(buffer, target, :reject)
    assert Buffer.content(buffer) == "one\ntwo\nthree\n"
  end

  test "without a session store, a write still lands and :e! keeps Minga's authorship", ctx do
    buffer = start_buffer(ctx, swap_dir: nil)
    assert {:ok, _receipt} = mutate(buffer, ctx.path, {:edit, [{"two", "TWO"}]})
    assert File.read!(ctx.path) == "one\nTWO\nthree\n"
    refute File.exists?(swap_path(ctx))

    user_edit(buffer, {0, 0}, 3, "ONE")
    assert :ok = Buffer.reload(buffer)
    assert Buffer.content(buffer) == "one\nTWO\nthree\n"
    refute Buffer.dirty?(buffer)
    assert Buffer.author_at(buffer, {1, 0}) == @task
    assert {:ok, _target, @task, 1} = Buffer.prepare_review(buffer, :latest)
  end

  test ":e! after an outside change records the difference and keeps Minga's line", ctx do
    buffer = start_buffer(ctx)
    assert {:ok, _receipt} = mutate(buffer, ctx.path, {:edit, [{"two", "TWO"}]})
    user_edit(buffer, {0, 0}, 3, "ONE")
    File.write!(ctx.path, "one\nTWO\nthree\nlast\n")

    assert :ok = Buffer.reload(buffer)
    assert Buffer.content(buffer) == "one\nTWO\nthree\nlast\n"
    assert Buffer.author_at(buffer, {1, 0}) == @task
    refute Buffer.author_at(buffer, {3, 0}) == @task
  end

  test "a buffer without a file still edits its text only", _ctx do
    buffer = start_supervised!({BufferProcess, content: "scratch"}, id: make_ref())

    assert {:ok, _receipt} =
             BufferProcess.conditional_mutate(
               buffer,
               FileMutation.revision("scratch", Buffer.version(buffer), {:buffer, "/scratch"}),
               {:replace, "edited"},
               {:buffer, "/scratch"},
               @source
             )

    assert Buffer.content(buffer) == "edited"

    assert {:error, :unsupported_operation} =
             BufferProcess.conditional_mutate(
               buffer,
               :absent,
               {:create, "x"},
               {:buffer, "/scratch"},
               @source
             )
  end

  defp mutate(buffer, path, operation),
    do: mutate_with(buffer, path, revision(buffer, path), operation)

  defp mutate_with(buffer, path, expected, operation),
    do: BufferProcess.conditional_mutate(buffer, expected, operation, {:buffer, path}, @source)

  defp revision(buffer, path) do
    {content, version} = Buffer.content_with_version(buffer)
    FileMutation.revision(content, version, {:buffer, path})
  end

  defp user_edit(buffer, position, length, text) do
    assert {:ok, _version} =
             BufferProcess.replace_byte_range_if_version(
               buffer,
               Buffer.version(buffer),
               position,
               length,
               text,
               EditSource.user()
             )
  end

  defp controlled_buffer(ctx) do
    start_buffer(ctx,
      swap_backend: ControllableSwapBackend,
      swap_backend_options: [controller: self()]
    )
  end

  defp release_prepare(buffer, path, content, result) do
    assert_receive {:swap_prepare, ^buffer, generation, ^path, ^content}
    send(buffer, {:swap_prepare_result, generation, result})
  end

  defp start_buffer(ctx, opts \\ []) do
    opts =
      Keyword.merge(
        [file_path: ctx.path, swap_dir: ctx.swap_dir, events_registry: ctx.events],
        opts
      )

    buffer = start_supervised!({BufferProcess, opts}, id: make_ref(), restart: :temporary)
    {:ok, 0} = BufferProcess.set_option(buffer, :auto_save_delay_ms, 0)
    buffer
  end

  defp swap_path(ctx), do: Swap.swap_path(ctx.path, swap_dir: ctx.swap_dir)
end
