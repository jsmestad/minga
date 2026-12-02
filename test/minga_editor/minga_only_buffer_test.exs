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
end
