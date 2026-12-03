defmodule MingaEditor.MingaOnlyBufferTest do
  @moduledoc """
  A buffer Minga opened only for its own edits stays out of your buffer list, and once you open the file it is yours and no task's end closes it (ADR-0012, decision 8).
  """
  use Minga.Test.EditorCase, async: true

  alias Minga.Buffer

  @moduletag :tmp_dir

  test "a Minga-only buffer is not listed, and opening its file makes it yours", %{tmp_dir: dir} do
    path = Path.join(dir, "minga.ex")
    File.write!(path, "one\n")
    ctx = start_editor("", empty: true, rendering: :disabled)
    task = holder()

    {:ok, buffer, :started} =
      Buffer.acquire_file(path, ctx.events_registry, lease: task, swap_dir: nil)

    on_exit(fn -> DynamicSupervisor.terminate_child(Minga.Buffer.Supervisor, buffer) end)

    # Reading the editor's state waits until it handled the open announcement.
    assert editor_state(ctx).workspace.buffers.list == []

    send_keys_sync(ctx, ":e #{path}<CR>")
    assert active_buffer(ctx) == buffer
    refute Buffer.minga_only?(buffer)

    end_holder(task)
    await_lease_count(buffer, 0)
    assert {:ok, ^buffer} = Buffer.pid_for_path(path)
  end

  test "opening a file whose Minga-only buffer is closing opens a fresh buffer that stays", %{
    tmp_dir: dir
  } do
    path = Path.join(dir, "closing.ex")
    File.write!(path, "one\n")
    ctx = start_editor("", empty: true, rendering: :disabled)
    task = holder()

    {:ok, closing, :started} =
      Buffer.acquire_file(path, ctx.events_registry, lease: task, swap_dir: nil)

    on_exit(fn -> DynamicSupervisor.terminate_child(Minga.Buffer.Supervisor, closing) end)
    monitor = Process.monitor(closing)
    send_keys_sync(ctx, ":e #{path}")

    # The lease's end is already queued when the editor asks for the buffer, so it closes before it hears the editor.
    :ok = :sys.suspend(closing)
    end_holder(task)
    await_queued(closing, &match?({:DOWN, _ref, :process, _pid, _reason}, &1))
    opening = Task.async(fn -> send_keys_sync(ctx, "<CR>") end)
    await_queued(closing, &match?({:"$gen_call", _from, _request}, &1))
    :ok = :sys.resume(closing)
    Task.await(opening)

    assert_receive {:DOWN, ^monitor, :process, ^closing, {:shutdown, :lease_ended}}
    opened = active_buffer(ctx)
    on_exit(fn -> DynamicSupervisor.terminate_child(Minga.Buffer.Supervisor, opened) end)
    refute opened == closing
    assert Process.alive?(opened)
    assert Buffer.content(opened) == "one\n"
    assert editor_state(ctx).workspace.buffers.list == [opened]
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

  # The buffer hears a holder's end from the runtime, so no call to it is a barrier for that message.
  defp await_lease_count(buffer, count) do
    case map_size(:sys.get_state(buffer).leases.holders) do
      ^count -> :ok
      _other -> await_lease_count(buffer, count)
    end
  end

  # A suspended buffer holds its mailbox, so this waits until a matching message is queued.
  defp await_queued(buffer, match?) do
    {:messages, messages} = Process.info(buffer, :messages)
    if Enum.any?(messages, match?), do: :ok, else: await_queued(buffer, match?)
  end
end
