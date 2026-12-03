defmodule Minga.Buffer.MingaLeaseTest do
  @moduledoc """
  A buffer opened only for Minga's edits is leased by the tasks that use it and closes when the last one ends; a buffer you have open never closes that way (ADR-0012, decision 8).
  """
  use ExUnit.Case, async: true

  alias Minga.Buffer
  alias Minga.Buffer.EditSource
  alias Minga.Buffer.FileMutation
  alias Minga.Buffer.Process, as: BufferProcess
  alias Minga.Buffer.State.Swap, as: SwapState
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
    File.write!(path, "one\ntwo\n")
    %{path: path, swap_dir: Path.join(dir, "swap"), events: registry}
  end

  describe "a buffer a Minga edit started" do
    test "announces a Minga-only open and stays open while any task holds a lease", ctx do
      :ok = Events.subscribe(:buffer_opened, ctx.events)
      first = holder()
      second = holder()

      assert {:ok, buffer, :started} = acquire(ctx, first, author: @source)
      assert {:ok, ^buffer, :existing} = acquire(ctx, second)

      path = ctx.path
      assert_received {:minga_event, :buffer_opened, %Events.BufferEvent{path: ^path} = opened}
      assert opened.author == @source
      assert Buffer.minga_only?(buffer)

      end_holder(first)
      await_lease_count(buffer, 1)

      # The close decision runs in the same message as the release, so the buffer answering proves it stayed.
      assert Buffer.minga_only?(buffer)
    end

    test "closes when its last lease ends, after its review record is on disk", ctx do
      :ok = Events.subscribe(:buffer_closed, ctx.events)
      task = holder()
      {:ok, buffer, :started} = acquire(ctx, task)
      assert {:ok, _receipt} = mutate(buffer, ctx.path, {:edit, [{"two", "TWO"}]})
      monitor = Process.monitor(buffer)

      end_holder(task)

      assert_receive {:DOWN, ^monitor, :process, ^buffer, {:shutdown, :lease_ended}}
      path = ctx.path
      assert_received {:minga_event, :buffer_closed, %Events.BufferClosedEvent{path: ^path}}
      assert Buffer.pid_for_path(path) == :not_found
      assert File.read!(path) == "one\nTWO\n"

      swap = Swap.swap_path(path, swap_dir: ctx.swap_dir)
      assert {:ok, %{kind: :clean, review: %{unreviewed: true}}, ""} = Swap.read(swap)

      # Opening the file again shows who wrote the line.
      {:ok, reopened, :started} = acquire(ctx, holder())
      assert Buffer.author_at(reopened, {1, 0}) == @task
    end

    test "is replaced by a new buffer when a task acquires the file after it closed", ctx do
      task = holder()
      {:ok, buffer, :started} = acquire(ctx, task)
      monitor = Process.monitor(buffer)
      end_holder(task)
      assert_receive {:DOWN, ^monitor, :process, ^buffer, {:shutdown, :lease_ended}}

      assert {:ok, replacement, :started} = acquire(ctx, holder())
      refute replacement == buffer
    end

    test "stays open when its review record cannot be written, because only it knows the author",
         ctx do
      task = holder()
      {:ok, buffer, :started} = acquire(ctx, task)
      assert {:ok, _receipt} = mutate(buffer, ctx.path, {:edit, [{"two", "TWO"}]})

      # The session store is gone: its directory is now a file.
      File.rm_rf!(ctx.swap_dir)
      File.write!(ctx.swap_dir, "")

      end_holder(task)
      await_lease_count(buffer, 0)

      assert Buffer.author_at(buffer, {1, 0}) == @task
    end

    test "without a session store, closes with its authorship when the last task ends", ctx do
      task = holder()
      {:ok, buffer, :started} = acquire(ctx, task, swap_dir: nil)
      assert {:ok, _receipt} = mutate(buffer, ctx.path, {:edit, [{"two", "TWO"}]})
      assert Buffer.author_at(buffer, {1, 0}) == @task
      monitor = Process.monitor(buffer)

      end_holder(task)

      assert_receive {:DOWN, ^monitor, :process, ^buffer, {:shutdown, :lease_ended}}
      assert File.read!(ctx.path) == "one\nTWO\n"
      {:ok, reopened, :started} = acquire(ctx, holder(), swap_dir: nil)
      assert :empty = Buffer.prepare_review(reopened, :latest)
    end
  end

  describe "a buffer a Minga edit started, when its file changes on disk" do
    test "reads what the file holds now while it is clean", ctx do
      {:ok, buffer, :started} = acquire(ctx, holder())
      assert {:ok, _receipt} = mutate(buffer, ctx.path, {:edit, [{"two", "TWO"}]})

      File.write!(ctx.path, "formatted\n")

      assert Buffer.content(buffer) == "formatted\n"
      assert {"formatted\n", _version} = Buffer.content_with_version(buffer)
      refute Buffer.dirty?(buffer)
    end

    test "is handed to you with what the file holds now", ctx do
      {:ok, buffer, :started} = acquire(ctx, holder())
      File.write!(ctx.path, "checked out\n")

      assert {:ok, ^buffer, :existing} =
               Buffer.acquire_file(ctx.path, ctx.events, swap_dir: ctx.swap_dir)

      refute Buffer.minga_only?(buffer)
      assert Buffer.content(buffer) == "checked out\n"
    end
  end

  describe "a buffer a Minga edit started, that could not close when its last lease ended" do
    test "closes once its swap writer goes idle", ctx do
      task = holder()
      {:ok, buffer, :started} = acquire(ctx, task)

      # Every public path that cleans a buffer also cancels its swap write, so the test arms the writer's timer
      # directly to hold the buffer open past its last lease.
      token = make_ref()

      :sys.replace_state(buffer, fn state ->
        %{state | swap: SwapState.schedule(state.swap, make_ref(), token)}
      end)

      monitor = Process.monitor(buffer)
      end_holder(task)
      await_lease_count(buffer, 0)
      assert Buffer.minga_only?(buffer)

      send(buffer, {:write_swap, token})
      assert_receive {:DOWN, ^monitor, :process, ^buffer, {:shutdown, :lease_ended}}
    end

    test "closes once its parked edit is made", ctx do
      task = holder()
      {:ok, buffer, :started} = acquire(ctx, task)
      user_edit(buffer, "ONE\ntwo\n")
      waiting = park_mutation(buffer, ctx.path, {:edit, [{"two", "TWO"}]})
      monitor = Process.monitor(buffer)

      end_holder(task)
      await_lease_count(buffer, 0)
      assert Buffer.minga_only?(buffer)

      assert :ok = Buffer.save(buffer)
      assert {:ok, _receipt} = Task.await(waiting)
      assert_receive {:DOWN, ^monitor, :process, ^buffer, {:shutdown, :lease_ended}}
      assert File.read!(ctx.path) == "ONE\nTWO\n"
    end

    test "closes after a later save writes its review record", ctx do
      task = holder()
      {:ok, buffer, :started} = acquire(ctx, task)
      assert {:ok, _receipt} = mutate(buffer, ctx.path, {:edit, [{"two", "TWO"}]})
      File.rm_rf!(ctx.swap_dir)
      File.write!(ctx.swap_dir, "")

      end_holder(task)
      await_lease_count(buffer, 0)
      assert Buffer.minga_only?(buffer)

      # The session store is back, and the next save writes the record.
      File.rm!(ctx.swap_dir)
      monitor = Process.monitor(buffer)
      user_edit(buffer, "one\nTWO\nthree\n")
      assert :ok = Buffer.save(buffer)

      assert_receive {:DOWN, ^monitor, :process, ^buffer, {:shutdown, :lease_ended}}
      swap = Swap.swap_path(ctx.path, swap_dir: ctx.swap_dir)
      assert {:ok, %{kind: :clean, review: %{unreviewed: true}}, ""} = Swap.read(swap)
    end
  end

  describe "opening a file for you" do
    test "finds the buffer Minga opened under the file's real path, through a symlink", ctx do
      {:ok, buffer, :started} = acquire(ctx, holder())
      link = Path.join(Path.dirname(ctx.path), "link.txt")
      File.ln_s!(ctx.path, link)

      assert {:ok, ^buffer, :existing} =
               Buffer.acquire_file(link, ctx.events, swap_dir: ctx.swap_dir)

      refute Buffer.minga_only?(buffer)
    end

    test "starts a fresh buffer when the one it found is closing as its last lease ends", ctx do
      task = holder()
      {:ok, closing, :started} = acquire(ctx, task)
      monitor = Process.monitor(closing)

      # The lease's end is already queued when you open the file, so the found buffer closes before it hears you.
      :ok = :sys.suspend(closing)
      end_holder(task)
      await_queued_down(closing)

      opening =
        Task.async(fn -> Buffer.acquire_file(ctx.path, ctx.events, swap_dir: ctx.swap_dir) end)

      await_queued_call(closing)
      :ok = :sys.resume(closing)

      assert_receive {:DOWN, ^monitor, :process, ^closing, {:shutdown, :lease_ended}}
      assert {:ok, opened, :started} = opening |> Task.await() |> stop_on_exit()
      refute opened == closing
      assert Process.alive?(opened)
      refute Buffer.minga_only?(opened)
    end
  end

  describe "telling a buffer you have it open" do
    test "says it stopped only when the buffer is gone", ctx do
      {:ok, buffer, :started} = acquire(ctx, holder())
      :ok = GenServer.stop(buffer, {:shutdown, :closed})

      assert Buffer.opened_by_you(buffer) == :stopped
    end

    test "reports a buffer that fails on the request as an error, not a stop" do
      failing =
        spawn(fn ->
          receive do
            {:"$gen_call", _from, :opened_by_you} -> exit(:boom)
          end
        end)

      assert {:error, {:boom, {GenServer, :call, _call}}} = Buffer.opened_by_you(failing)
    end
  end

  describe "a buffer you have open" do
    test "is never closed by a lease", ctx do
      {:ok, buffer, :started} =
        ctx.path |> Buffer.acquire_file(ctx.events, swap_dir: ctx.swap_dir) |> stop_on_exit()

      task = holder()
      assert {:ok, ^buffer, :existing} = acquire(ctx, task)
      refute Buffer.minga_only?(buffer)

      end_holder(task)
      await_lease_count(buffer, 0)

      assert {:ok, ^buffer} = Buffer.pid_for_path(ctx.path)
    end

    test "becomes yours when the editor shows it, and announces the open again", ctx do
      task = holder()
      {:ok, buffer, :started} = acquire(ctx, task)
      :ok = Events.subscribe(:buffer_opened, ctx.events)

      :ok = Buffer.opened_by_you(buffer)
      refute Buffer.minga_only?(buffer)

      path = ctx.path
      assert_received {:minga_event, :buffer_opened, %Events.BufferEvent{path: ^path} = opened}
      assert opened.author == :you

      # Your open is a recent file, whoever opens it, because no caller records a buffer it found already open.
      assert opened.history_attribution == :active_workspace

      end_holder(task)
      await_lease_count(buffer, 0)
      assert {:ok, ^buffer} = Buffer.pid_for_path(path)

      # Showing it again announces nothing new.
      :ok = Buffer.opened_by_you(buffer)
      refute Buffer.minga_only?(buffer)
      refute_received {:minga_event, :buffer_opened, _event}
    end
  end

  defp acquire(ctx, holder, opts \\ []) do
    opts = Keyword.merge([lease: holder, swap_dir: ctx.swap_dir], opts)
    ctx.path |> Buffer.acquire_file(ctx.events, opts) |> stop_on_exit()
  end

  # `acquire_file/3` starts buffers under the application's buffer supervisor, so the test stops what it left open.
  defp stop_on_exit({:ok, buffer, _origin} = acquired) do
    on_exit(fn -> DynamicSupervisor.terminate_child(Minga.Buffer.Supervisor, buffer) end)
    acquired
  end

  defp user_edit(buffer, text) do
    assert {:ok, _version} =
             BufferProcess.replace_content_if_version(
               buffer,
               Buffer.version(buffer),
               text,
               EditSource.user()
             )
  end

  # A Minga edit in its own process, parked behind your unsaved edits.
  defp park_mutation(buffer, path, operation) do
    {content, version} = Buffer.content_with_version(buffer)
    expected = FileMutation.revision(content, version, {:buffer, path})
    test = self()

    waiting =
      Task.async(fn ->
        BufferProcess.conditional_mutate(buffer, expected, operation, {:buffer, path}, @source,
          on_wait: fn _buffer -> send(test, :waiting) end
        )
      end)

    assert_receive :waiting
    waiting
  end

  # A suspended buffer holds its mailbox, so these wait until a message is queued.
  defp await_queued_down(buffer) do
    {:messages, messages} = Process.info(buffer, :messages)

    if Enum.any?(messages, &match?({:DOWN, _, :process, _, _}, &1)),
      do: :ok,
      else: await_queued_down(buffer)
  end

  defp await_queued_call(buffer) do
    {:messages, messages} = Process.info(buffer, :messages)

    if Enum.any?(messages, &match?({:"$gen_call", _from, _request}, &1)),
      do: :ok,
      else: await_queued_call(buffer)
  end

  defp mutate(buffer, path, operation) do
    {content, version} = Buffer.content_with_version(buffer)
    expected = FileMutation.revision(content, version, {:buffer, path})
    BufferProcess.conditional_mutate(buffer, expected, operation, {:buffer, path}, @source)
  end

  # A task's turn: a process that lives until the test ends it.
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

  # The buffer hears a holder's end from the runtime, not from the test, so no call to it is a barrier for that
  # message. Its lease count is the observable state the release changes.
  defp await_lease_count(buffer, count) do
    case map_size(:sys.get_state(buffer).leases.holders) do
      ^count -> :ok
      _other -> await_lease_count(buffer, count)
    end
  end
end
