defmodule Minga.Buffer.MingaWaitTest do
  @moduledoc """
  A Minga edit to a buffer with your unsaved edits waits for your save (ADR-0012, decisions 4 and 5).
  """
  use ExUnit.Case, async: true

  alias Minga.Buffer
  alias Minga.Buffer.EditSource
  alias Minga.Buffer.FileMutation
  alias Minga.Buffer.FileMutation.Receipt
  alias Minga.Buffer.Process, as: BufferProcess
  alias Minga.Buffer.State.MingaWaits

  @moduletag :tmp_dir
  @moduletag capture_log: true
  @source EditSource.minga("task", "step")

  setup %{tmp_dir: dir} do
    registry = Module.concat(__MODULE__, "Events#{System.unique_integer([:positive])}")
    start_supervised!({Registry, keys: :duplicate, name: registry})
    path = Path.join(dir, "file.txt")
    File.write!(path, "one\ntwo\nthree\n")
    %{path: path, swap_dir: Path.join(dir, "swap"), events: registry}
  end

  describe "an edit to a buffer with your unsaved edits" do
    test "waits, says so once, and is made when you save", ctx do
      buffer = start_buffer(ctx)
      user_edit(buffer, {0, 0}, 3, "ONE")

      call = start_mutation(buffer, ctx.path, {:edit, [{"two", "TWO"}]})
      assert_waiting(call, buffer)

      # Nothing is written while it waits.
      assert File.read!(ctx.path) == "one\ntwo\nthree\n"
      assert Buffer.content(buffer) == "ONE\ntwo\nthree\n"

      assert :ok = Buffer.save(buffer)

      assert {:ok,
              %Receipt{waited?: true, before: "ONE\ntwo\nthree\n", after: "ONE\nTWO\nthree\n"}} =
               await_mutation(call)

      assert File.read!(ctx.path) == "ONE\nTWO\nthree\n"
      assert Buffer.content(buffer) == "ONE\nTWO\nthree\n"
      refute Buffer.dirty?(buffer)
      refute_received {:waiting, _pid, _buffer}
    end

    test "is made after an auto-save", ctx do
      buffer = start_buffer(ctx)
      user_edit(buffer, {0, 0}, 3, "ONE")
      call = start_mutation(buffer, ctx.path, {:edit, [{"two", "TWO"}]})
      assert_waiting(call, buffer)

      # A new delay applies to the unsaved edit, so the auto-save runs without another keystroke.
      {:ok, 1} = BufferProcess.set_option(buffer, :auto_save_delay_ms, 1)

      assert {:ok, %Receipt{waited?: true}} = await_mutation(call)
      assert File.read!(ctx.path) == "ONE\nTWO\nthree\n"
    end

    test "waiting edits run in the order they arrived, each against the text the one before left",
         ctx do
      buffer = start_buffer(ctx)
      user_edit(buffer, {0, 0}, 3, "ONE")

      first = start_mutation(buffer, ctx.path, {:edit, [{"two", "TWO"}]})
      assert_waiting(first, buffer)

      # The second edit was written against the first one's result, so it only applies after it.
      second = start_mutation(buffer, ctx.path, {:edit, [{"three", "3"}]})
      assert_waiting(second, buffer)

      assert :ok = Buffer.save(buffer)
      assert {:ok, %Receipt{after: "ONE\nTWO\nthree\n"}} = await_mutation(first)

      assert {:ok, %Receipt{before: "ONE\nTWO\nthree\n", after: "ONE\nTWO\n3\n"}} =
               await_mutation(second)

      assert File.read!(ctx.path) == "ONE\nTWO\n3\n"
    end

    test "an edit applies after you keep typing, while its old text still matches once", ctx do
      buffer = start_buffer(ctx)
      user_edit(buffer, {0, 0}, 3, "ONE")
      call = start_mutation(buffer, ctx.path, {:edit, [{"two", "TWO"}]})
      assert_waiting(call, buffer)

      user_edit(buffer, {2, 0}, 5, "THREE")
      assert :ok = Buffer.save(buffer)

      assert {:ok, %Receipt{waited?: true}} = await_mutation(call)
      assert File.read!(ctx.path) == "ONE\nTWO\nTHREE\n"
    end

    test "an edit whose old text you changed while it waited is not made", ctx do
      buffer = start_buffer(ctx)
      user_edit(buffer, {0, 0}, 3, "ONE")
      call = start_mutation(buffer, ctx.path, {:edit, [{"two", "TWO"}]})
      assert_waiting(call, buffer)

      user_edit(buffer, {1, 0}, 3, "deux")
      assert :ok = Buffer.save(buffer)

      assert {:error, :changed_while_waiting} = await_mutation(call)
      assert File.read!(ctx.path) == "ONE\ndeux\nthree\n"
      refute Buffer.dirty?(buffer)
    end

    test "a whole-file write applies only while the text is the text Minga read", ctx do
      buffer = start_buffer(ctx)
      user_edit(buffer, {0, 0}, 3, "ONE")

      unchanged = start_mutation(buffer, ctx.path, {:replace, "replaced\n"})
      assert_waiting(unchanged, buffer)
      assert :ok = Buffer.save(buffer)
      assert {:ok, %Receipt{waited?: true}} = await_mutation(unchanged)
      assert File.read!(ctx.path) == "replaced\n"

      user_edit(buffer, {0, 0}, 8, "mine")
      changed = start_mutation(buffer, ctx.path, {:replace, "theirs\n"})
      assert_waiting(changed, buffer)
      user_edit(buffer, {0, 0}, 4, "still mine")
      assert :ok = Buffer.save(buffer)

      assert {:error, :changed_while_waiting} = await_mutation(changed)
      assert File.read!(ctx.path) == "still mine\n"
    end

    test "a delete waits too, and deletes the file you saved", ctx do
      buffer = start_buffer(ctx)
      user_edit(buffer, {0, 0}, 3, "ONE")
      call = start_mutation(buffer, ctx.path, :delete)
      assert_waiting(call, buffer)
      assert File.exists?(ctx.path)

      assert :ok = Buffer.save(buffer)
      assert {:ok, %Receipt{waited?: true, after: :absent}} = await_mutation(call)
      refute File.exists?(ctx.path)
    end

    test "an edit to a buffer that now holds another file is not made", ctx do
      buffer = start_buffer(ctx)
      user_edit(buffer, {0, 0}, 3, "ONE")
      call = start_mutation(buffer, ctx.path, {:edit, [{"two", "TWO"}]})
      assert_waiting(call, buffer)

      other = Path.join(Path.dirname(ctx.path), "other.txt")
      assert :ok = Buffer.save_as(buffer, other)

      assert {:error, :changed_while_waiting} = await_mutation(call)
      assert File.read!(other) == "ONE\ntwo\nthree\n"
      assert File.read!(ctx.path) == "one\ntwo\nthree\n"
    end

    test "a stale revision is refused at once instead of waiting", ctx do
      buffer = start_buffer(ctx)
      user_edit(buffer, {0, 0}, 3, "ONE")
      stale = revision(buffer, ctx.path)
      user_edit(buffer, {1, 0}, 3, "TWO")

      assert {:error, :stale_revision} =
               BufferProcess.conditional_mutate(
                 buffer,
                 stale,
                 {:edit, [{"three", "3"}]},
                 {:buffer, ctx.path},
                 @source,
                 on_wait: fn _buffer -> flunk("a stale edit must not wait") end
               )
    end

    test "a request that arrives once you undid back to the saved text waits behind the earlier one",
         ctx do
      buffer = start_buffer(ctx)
      saved = revision(buffer, ctx.path)
      user_edit(buffer, {0, 0}, 3, "ONE")
      first = start_mutation(buffer, ctx.path, {:edit, [{"two", "TWO"}]})
      assert_waiting(first, buffer)

      # The undo leaves the buffer clean, and the later request arrives before the parked one runs.
      :ok = :sys.suspend(buffer)
      undo = Task.async(fn -> Buffer.undo(buffer) end)
      await_queued(buffer, undo.pid)
      second = start_mutation_at(buffer, ctx.path, saved, {:edit, [{"three", "3"}]})
      await_queued(buffer, second.pid)
      :ok = :sys.resume(buffer)

      assert :ok = Task.await(undo)
      assert {:ok, %Receipt{after: "one\nTWO\nthree\n"}} = await_mutation(first)
      assert {:ok, %Receipt{before: "one\nTWO\nthree\n"}} = await_mutation(second)
      assert File.read!(ctx.path) == "one\nTWO\n3\n"
    end

    test "is made when you undo back to the saved text with auto-save off", ctx do
      buffer = start_buffer(ctx)
      user_edit(buffer, {0, 0}, 3, "ONE")
      call = start_mutation(buffer, ctx.path, {:edit, [{"two", "TWO"}]})
      assert_waiting(call, buffer)

      assert :ok = Buffer.undo(buffer)

      assert {:ok, %Receipt{waited?: true}} = await_mutation(call)
      assert File.read!(ctx.path) == "one\nTWO\nthree\n"
    end
  end

  describe "a waiting edit ends without a write" do
    test "when the task's stop drops it, and the task's other waits go with it", ctx do
      buffer = start_buffer(ctx)
      user_edit(buffer, {0, 0}, 3, "ONE")

      stopped = start_mutation(buffer, ctx.path, {:edit, [{"two", "TWO"}]})
      assert_waiting(stopped, buffer)

      other_source = EditSource.minga("other task", "its step")
      kept = start_mutation(buffer, ctx.path, {:edit, [{"three", "3"}]}, other_source)
      assert_waiting(kept, buffer)

      assert ["step"] = Buffer.drop_minga_waits(buffer, "task")
      assert {:error, :stopped_while_waiting} = await_mutation(stopped)

      assert :ok = Buffer.save(buffer)
      assert {:ok, %Receipt{waited?: true}} = await_mutation(kept)
      assert File.read!(ctx.path) == "ONE\ntwo\n3\n"
    end

    test "when its caller dies", ctx do
      buffer = start_buffer(ctx)
      user_edit(buffer, {0, 0}, 3, "ONE")
      call = start_mutation(buffer, ctx.path, {:edit, [{"two", "TWO"}]})
      assert_waiting(call, buffer)

      Process.unlink(call.pid)
      ref = Process.monitor(call.pid)
      Process.exit(call.pid, :kill)
      assert_receive {:DOWN, ^ref, :process, _pid, :killed}

      # The runtime sends the buffer its own DOWN for the caller, with no order against this test's messages.
      await_no_waits(buffer)

      assert :ok = Buffer.save(buffer)
      assert File.read!(ctx.path) == "ONE\ntwo\nthree\n"
    end

    test "when its caller stopped before the save that would have made it", ctx do
      buffer = start_buffer(ctx)
      user_edit(buffer, {0, 0}, 3, "ONE")
      call = start_mutation(buffer, ctx.path, {:edit, [{"two", "TWO"}]})
      assert_waiting(call, buffer)

      # The save is handled first, and the caller's DOWN is already queued behind it.
      :ok = :sys.suspend(buffer)
      save = Task.async(fn -> Buffer.save(buffer) end)
      await_queued(buffer, save.pid)
      Process.unlink(call.pid)
      Process.exit(call.pid, :kill)
      await_queued_down(buffer, call.pid)
      :ok = :sys.resume(buffer)

      assert :ok = Task.await(save)
      assert File.read!(ctx.path) == "ONE\ntwo\nthree\n"
      assert Buffer.content(buffer) == "ONE\ntwo\nthree\n"
    end

    test "when the buffer stops", ctx do
      buffer = start_buffer(ctx)
      user_edit(buffer, {0, 0}, 3, "ONE")
      call = start_mutation(buffer, ctx.path, {:edit, [{"two", "TWO"}]})
      assert_waiting(call, buffer)

      :ok = GenServer.stop(buffer)

      assert {:error, :buffer_stopped} = await_mutation(call)
      assert File.read!(ctx.path) == "one\ntwo\nthree\n"
    end

    test "when the buffer is killed, through its monitor", ctx do
      buffer = start_buffer(ctx)
      user_edit(buffer, {0, 0}, 3, "ONE")
      call = start_mutation(buffer, ctx.path, {:edit, [{"two", "TWO"}]})
      assert_waiting(call, buffer)

      Process.exit(buffer, :kill)

      assert {:error, :buffer_stopped} = await_mutation(call)
      assert File.read!(ctx.path) == "one\ntwo\nthree\n"
    end
  end

  # Starts the edit in its own process, which reports `{:waiting, pid, buffer}` when the buffer parks it.
  defp start_mutation(buffer, path, operation, source \\ @source),
    do: start_mutation_at(buffer, path, revision(buffer, path), operation, source)

  defp start_mutation_at(buffer, path, expected, operation, source \\ @source) do
    test = self()

    Task.async(fn ->
      caller = self()

      BufferProcess.conditional_mutate(buffer, expected, operation, {:buffer, path}, source,
        on_wait: fn waiting_on -> send(test, {:waiting, caller, waiting_on}) end
      )
    end)
  end

  defp assert_waiting(%Task{pid: pid}, buffer), do: assert_receive({:waiting, ^pid, ^buffer})

  defp await_mutation(task), do: Task.await(task, :infinity)

  # A suspended buffer holds its mailbox, so these wait until a message is queued in a known order.
  defp await_queued(buffer, caller) do
    {:messages, messages} = Process.info(buffer, :messages)

    if Enum.any?(messages, &match?({:"$gen_call", {^caller, _tag}, _request}, &1)),
      do: :ok,
      else: await_queued(buffer, caller)
  end

  defp await_queued_down(buffer, caller) do
    {:messages, messages} = Process.info(buffer, :messages)

    if Enum.any?(messages, &match?({:DOWN, _ref, :process, ^caller, _reason}, &1)),
      do: :ok,
      else: await_queued_down(buffer, caller)
  end

  defp await_no_waits(buffer) do
    if MingaWaits.empty?(:sys.get_state(buffer).minga_waits),
      do: :ok,
      else: await_no_waits(buffer)
  end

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

  defp start_buffer(ctx) do
    opts = [file_path: ctx.path, swap_dir: ctx.swap_dir, events_registry: ctx.events]
    buffer = start_supervised!({BufferProcess, opts}, id: make_ref(), restart: :temporary)
    {:ok, 0} = BufferProcess.set_option(buffer, :auto_save_delay_ms, 0)
    buffer
  end
end
