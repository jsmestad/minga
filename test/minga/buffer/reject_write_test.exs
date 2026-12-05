defmodule Minga.Buffer.RejectWriteTest do
  @moduledoc """
  Rejecting Minga's change restores the file on disk, and a task is rejected in every file it edited (ADR-0012, decision 6).
  """
  use ExUnit.Case, async: true

  alias Minga.Buffer
  alias Minga.Buffer.EditSource
  alias Minga.Buffer.FileMutation
  alias Minga.Buffer.Process, as: BufferProcess
  alias Minga.Buffer.TaskReject
  alias Minga.Events
  alias Minga.Session.Swap

  @moduletag :tmp_dir
  @moduletag capture_log: true
  @task {:minga, "task"}
  @source EditSource.minga("task", "step")

  setup %{tmp_dir: dir} do
    registry = Module.concat(__MODULE__, "Events#{System.unique_integer([:positive])}")
    start_supervised!({Registry, keys: :duplicate, name: registry})
    path = Path.join(dir, "file.txt")
    File.write!(path, "one\ntwo\nthree\n")
    %{dir: dir, path: path, swap_dir: Path.join(dir, "swap"), events: registry}
  end

  describe "SPC a d and SPC a u" do
    test "a reject writes the file, and a keep writes nothing", ctx do
      buffer = start_buffer(ctx)
      assert {:ok, _receipt} = mutate(buffer, ctx.path, {:edit, [{"two", "TWO"}]})
      assert {:ok, _receipt} = mutate(buffer, ctx.path, {:edit, [{"three", "THREE"}]}, step("s2"))

      {:ok, target, _scope, 1} = Buffer.prepare_review(buffer, {:step, step_key("s2")})
      # The atomic write replaces the file, so an unchanged inode proves Keep wrote nothing.
      %File.Stat{inode: inode} = File.stat!(ctx.path)
      assert :ok = Buffer.decide_review(buffer, target, :keep)
      assert File.read!(ctx.path) == "one\nTWO\nTHREE\n"
      assert %File.Stat{inode: ^inode} = File.stat!(ctx.path)

      {:ok, target, @task, 1} = Buffer.prepare_review(buffer, :latest)
      assert {:ok, [_]} = Buffer.decide_review(buffer, target, :reject)
      assert Buffer.content(buffer) == "one\ntwo\nTHREE\n"
      assert File.read!(ctx.path) == "one\ntwo\nTHREE\n"
      refute Buffer.dirty?(buffer)

      # The record no longer lists anything unreviewed.
      assert {:ok, %{kind: :clean, review: %{unreviewed: false}}, ""} = Swap.read(swap_path(ctx))
    end

    test "SPC a u reverts the task and writes the file", ctx do
      buffer = start_buffer(ctx)
      assert {:ok, _receipt} = mutate(buffer, ctx.path, {:edit, [{"two", "TWO"}]})
      user_edit(buffer, {0, 0}, 0, "> ")
      assert :ok = Buffer.save(buffer)

      assert {:ok, 1} = Buffer.undo_agent_session(buffer, @task)
      assert File.read!(ctx.path) == "> one\ntwo\nthree\n"
      refute Buffer.dirty?(buffer)
      assert :empty = Buffer.undo_agent_session(buffer, @task)
    end

    test "a buffer with your unsaved edits rejects in the buffer only, so your text never reaches disk",
         ctx do
      buffer = start_buffer(ctx)
      assert {:ok, _receipt} = mutate(buffer, ctx.path, {:edit, [{"two", "TWO"}]})
      user_edit(buffer, {0, 0}, 0, "> ")

      {:ok, target, @task, 1} = Buffer.prepare_review(buffer, :latest)
      assert {:ok, [_]} = Buffer.decide_review(buffer, target, :reject)
      assert Buffer.content(buffer) == "> one\ntwo\nthree\n"
      assert File.read!(ctx.path) == "one\nTWO\nthree\n"
      assert Buffer.dirty?(buffer)
    end

    test "a file changed outside Minga is reloaded as a history edit before the reject writes",
         ctx do
      buffer = start_buffer(ctx)
      assert {:ok, _receipt} = mutate(buffer, ctx.path, {:edit, [{"two", "TWO"}]})
      File.write!(ctx.path, "zero\none\nTWO\nthree\n")

      assert {:ok, 1} = Buffer.undo_agent_session(buffer, @task)
      assert Buffer.content(buffer) == "zero\none\ntwo\nthree\n"
      assert File.read!(ctx.path) == "zero\none\ntwo\nthree\n"
    end

    test "a refused write leaves the buffer and its review as they were", ctx do
      buffer =
        start_buffer(ctx,
          persistence_file_system: Minga.Buffer.ControllableFileSystem,
          persistence_file_system_options: []
        )

      assert {:ok, _receipt} = mutate(buffer, ctx.path, {:edit, [{"two", "TWO"}]})

      :sys.replace_state(buffer, fn state ->
        put_in(state.local_persistence.file_system_options, fail_at: :rename)
      end)

      assert {:error, {:injected, :rename}} = Buffer.undo_agent_session(buffer, @task)
      assert Buffer.content(buffer) == "one\nTWO\nthree\n"
      assert File.read!(ctx.path) == "one\nTWO\nthree\n"
      assert {:ok, _target, @task, 1} = Buffer.prepare_review(buffer, :latest)
    end

    test "a refusal by a later task names both tasks and the line in *Messages*", ctx do
      :ok = Events.subscribe(:log_message, ctx.events)
      buffer = start_buffer(ctx)
      assert {:ok, _receipt} = mutate(buffer, ctx.path, {:edit, [{"two", "TWO"}]})

      assert {:ok, _receipt} =
               mutate(buffer, ctx.path, {:edit, [{"TWO", "2"}]}, EditSource.minga("later", "s1"))

      {:ok, target, @task, 1} = Buffer.prepare_review(buffer, {:step, step_key("step")})
      assert {:blocked, {:overlaps, _later}} = Buffer.decide_review(buffer, target, :reject)
      assert File.read!(ctx.path) == "one\n2\nthree\n"

      assert_received {:minga_event, :log_message, %{text: text}}

      assert text ==
               "Cannot reject Minga task task in file.txt: Minga task later rewrote its text at line 2. " <>
                 "Reject Minga task later first."
    end
  end

  describe "files Minga created or deleted" do
    test "a rejected deletion writes the file back from the record's text", ctx do
      buffer = start_buffer(ctx)
      assert {:ok, _receipt} = mutate(buffer, ctx.path, :delete)
      refute File.exists?(ctx.path)
      :ok = GenServer.stop(buffer)

      # After the buffer closed, the record still has the text.
      reopened = start_buffer(ctx, allow_missing: true)
      assert {:ok, 1} = Buffer.undo_agent_session(reopened, @task)
      assert File.read!(ctx.path) == "one\ntwo\nthree\n"
    end

    test "a rejected creation deletes the file when nothing is left in it", ctx do
      path = Path.join(ctx.dir, "new.txt")
      buffer = start_buffer(%{ctx | path: path}, allow_missing: true)
      assert {:ok, _receipt} = create(buffer, path, "made\n")

      assert {[{_, _, _, {true, {1, 1, 0}, _}}], _, _} =
               Buffer.task_review_entries(buffer, "task")

      assert File.read!(path) == "made\n"
      :ok = GenServer.stop(buffer)

      # The creation is in the record, so it still counts after the buffer reopens.
      reopened = start_buffer(%{ctx | path: path})

      assert {[{_, _, _, {true, {1, 1, 0}, _}}], _, _} =
               Buffer.task_review_entries(reopened, "task")

      assert {:ok, 1} = Buffer.undo_agent_session(reopened, @task)
      refute File.exists?(path)
    end

    test "writing an existing empty file is not a file creation, even after reopen", ctx do
      File.write!(ctx.path, "")
      buffer = start_buffer(ctx)
      assert {:ok, _receipt} = mutate(buffer, ctx.path, {:replace, "made"})
      assert :ok = GenServer.stop(buffer)
      reopened = start_buffer(ctx)

      assert {[{_, _, _, {false, {1, 1, 0}, _}}], _, _} =
               Buffer.task_review_entries(reopened, "task")
    end

    test "adding or removing a last line after a newline counts no phantom line", ctx do
      for {before, after_text, counts} <- [
            {"a\n", "a\nb", {1, 1, 0}},
            {"a\nb", "a\n", {1, 0, 1}},
            {"a\n", "a\n\n", {1, 1, 0}},
            {"a\n\n", "a\n", {1, 0, 1}}
          ] do
        path = Path.join(ctx.dir, "eof-#{System.unique_integer([:positive])}.txt")
        File.write!(path, before)
        buffer = start_buffer(%{ctx | path: path})
        assert {:ok, _receipt} = mutate(buffer, path, {:replace, after_text})

        assert {[{_, _, _, {false, ^counts, _}}], _, _} =
                 Buffer.task_review_entries(buffer, "task")
      end
    end

    test "a rejected creation keeps the file when your text is left in it", ctx do
      path = Path.join(ctx.dir, "new.txt")
      buffer = start_buffer(%{ctx | path: path}, allow_missing: true)
      assert {:ok, _receipt} = create(buffer, path, "made\n")
      user_edit(buffer, {1, 0}, 0, "mine\n")
      assert :ok = Buffer.save(buffer)

      assert {:ok, 1} = Buffer.undo_agent_session(buffer, @task)
      assert File.read!(path) == "mine\n"
    end

    test "without a record, the windowless buffer holding a deletion stays open until it is decided",
         ctx do
      task = holder()

      {:ok, buffer, :started} =
        ctx.path
        |> Buffer.acquire_file(ctx.events, lease: task, swap_dir: nil)
        |> stop_on_exit()

      assert {:ok, _receipt} = mutate(buffer, ctx.path, :delete)
      end_holder(task)
      await_lease_count(buffer, 0)
      assert Process.alive?(buffer)

      # Rejecting it writes the file back. With the deletion decided, the buffer closes when a lease ends.
      assert [{_path, {:rejected, 1}}] = decide_task([buffer])
      assert File.read!(ctx.path) == "one\ntwo\nthree\n"
      monitor = Process.monitor(buffer)
      last = holder()
      :ok = Buffer.lease(buffer, last)
      end_holder(last)
      assert_receive {:DOWN, ^monitor, :process, ^buffer, {:shutdown, :lease_ended}}
    end
  end

  describe "rejecting a task in every file it edited" do
    test "covers open buffers and files nobody has open, and lets buffers opened for it close",
         ctx do
      open = start_buffer(ctx)
      assert {:ok, _receipt} = mutate(open, ctx.path, {:edit, [{"two", "TWO"}]})

      other = Path.join(ctx.dir, "other.txt")
      File.write!(other, "alpha\n")
      closed = start_buffer(%{ctx | path: other})
      assert {:ok, _receipt} = mutate(closed, other, {:edit, [{"alpha", "ALPHA"}]})
      :ok = GenServer.stop(closed)

      untouched =
        start_buffer(%{ctx | path: Path.join(ctx.dir, "untouched.txt")}, allow_missing: true)

      results =
        decide_task([untouched, other, open],
          last: open,
          events_registry: ctx.events,
          acquire_opts: [swap_dir: ctx.swap_dir]
        )

      assert [{^other, {:rejected, 1}}, {path, {:rejected, 1}}] = results
      assert path == ctx.path
      assert File.read!(other) == "alpha\n"
      assert File.read!(ctx.path) == "one\ntwo\nthree\n"
      await_closed(other)
    end

    test "a file that fails leaves the others rejected and keeps the file you pressed it in",
         ctx do
      open = start_buffer(ctx)
      assert {:ok, _receipt} = mutate(open, ctx.path, {:edit, [{"two", "TWO"}]})

      held_path = Path.join(ctx.dir, "held.txt")
      File.write!(held_path, "alpha beta\n")
      held = start_buffer(%{ctx | path: held_path})
      assert {:ok, _receipt} = mutate(held, held_path, {:edit, [{"alpha beta", "ALPHA BETA"}]})
      user_edit(held, {0, 2}, 1, "x")
      assert :ok = Buffer.save(held)

      done_path = Path.join(ctx.dir, "done.txt")
      File.write!(done_path, "gamma\n")
      done = start_buffer(%{ctx | path: done_path})
      assert {:ok, _receipt} = mutate(done, done_path, {:edit, [{"gamma", "GAMMA"}]})

      results = decide_task([held, done, open], last: open)

      assert [{^held_path, {:blocked, :you}}, {^done_path, {:rejected, 1}}, {path, :held}] =
               results

      assert path == ctx.path
      assert File.read!(done_path) == "gamma\n"
      assert File.read!(ctx.path) == "one\nTWO\nthree\n"

      # Once your edit is out of the way, running it again finishes the task.
      assert :ok = Buffer.undo(held)
      assert :ok = Buffer.save(held)

      assert [{^held_path, {:rejected, 1}}, {^path, {:rejected, 1}}] =
               decide_task([held, done, open], last: open)

      assert File.read!(held_path) == "alpha beta\n"
      assert File.read!(ctx.path) == "one\ntwo\nthree\n"
    end

    test "an indexed offer refuses a newer durable checkpoint after reopen", ctx do
      original = start_buffer(ctx)
      assert {:ok, _} = mutate(original, ctx.path, {:edit, [{"two", "TWO"}]})
      :ok = GenServer.stop(original)
      opts = [events_registry: ctx.events, acquire_opts: [swap_dir: ctx.swap_dir]]

      observed =
        Task.async(fn -> TaskReject.scope(@task, [ctx.path], opts) end)
        |> Task.await()

      assert observed.changes == 1
      await_closed(ctx.path)
      current = start_buffer(ctx)
      assert {:ok, _} = mutate(current, ctx.path, {:edit, [{"three", "THREE"}]}, step("later"))
      :ok = GenServer.stop(current)

      path = ctx.path
      assert [{^path, {:error, :stale_review}}] = TaskReject.decide(observed.entries, nil, opts)
      assert File.read!(path) == "one\nTWO\nTHREE\n"
      await_closed(path)
    end

    test "refuses a buffer with unsaved edits instead of leaving its file behind", ctx do
      buffer = start_buffer(ctx)
      assert {:ok, _receipt} = mutate(buffer, ctx.path, {:edit, [{"two", "TWO"}]})
      user_edit(buffer, {0, 0}, 0, "> ")

      assert [{_path, {:error, :unsaved_edits}}] = decide_task([buffer])
      assert Buffer.content(buffer) == "> one\nTWO\nthree\n"
    end
  end

  defp decide_task(buffers, opts \\ []) do
    {origin, opts} = Keyword.pop(opts, :last)

    offer =
      if origin do
        assert {:ok, offer, @task, _count} =
                 BufferProcess.prepare_task_reject(origin, {:task, @task})

        offer
      end

    scope =
      Task.async(fn ->
        TaskReject.scope(@task, buffers, Keyword.put(opts, :skip, List.wrap(origin)))
      end)
      |> Task.await()

    TaskReject.decide(scope.entries, offer, opts)
  end

  defp step(id), do: EditSource.minga("task", id)
  defp step_key(id), do: {:minga, "task", id}

  defp mutate(buffer, path, operation, source \\ @source) do
    {content, version} = Buffer.content_with_version(buffer)
    expected = FileMutation.revision(content, version, {:buffer, path})
    BufferProcess.conditional_mutate(buffer, expected, operation, {:buffer, path}, source)
  end

  defp create(buffer, path, text),
    do:
      BufferProcess.conditional_mutate(buffer, :absent, {:create, text}, {:buffer, path}, @source)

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

  defp stop_on_exit({:ok, buffer, _origin} = acquired) do
    on_exit(fn -> DynamicSupervisor.terminate_child(Minga.Buffer.Supervisor, buffer) end)
    acquired
  end

  defp holder do
    pid = spawn(fn -> receive do: (:stop -> :ok) end)
    on_exit(fn -> send(pid, :stop) end)
    pid
  end

  defp end_holder(pid) do
    monitor = Process.monitor(pid)
    send(pid, :stop)
    assert_receive {:DOWN, ^monitor, :process, ^pid, :normal}
  end

  defp await_lease_count(buffer, count) do
    case map_size(:sys.get_state(buffer).leases.holders) do
      ^count -> :ok
      _other -> await_lease_count(buffer, count)
    end
  end

  # The buffer TaskReject started is leased by the run's own process, so it closes once that process is gone.
  defp await_closed(path) do
    case Buffer.pid_for_path(path) do
      :not_found ->
        :ok

      {:ok, buffer} ->
        monitor = Process.monitor(buffer)
        assert_receive {:DOWN, ^monitor, :process, ^buffer, _reason}
    end
  end

  defp swap_path(ctx), do: Swap.swap_path(ctx.path, swap_dir: ctx.swap_dir)
end
