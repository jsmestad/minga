defmodule MingaEditor.Effects.TodoSearch.PortTest do
  # These tests serialize because real OS Port processes can trigger erl_child_setup EPIPE races.
  use ExUnit.Case, async: false

  alias MingaEditor.Effects.TodoSearch.Port, as: TodoSearchPort

  @moduletag :heavy
  @moduletag :tmp_dir

  test "kills the direct child when the command deadline expires", %{tmp_dir: dir} do
    timeout_ms = 1_000
    started_at = System.monotonic_time(:millisecond)

    {task, os_pid} =
      start_process_probe(dir, "exec sleep 60", &TodoSearchPort.run(&1, &2, timeout_ms))

    assert Task.await(task, 3_000) == {"command timed out", 124}

    elapsed_ms = System.monotonic_time(:millisecond) - started_at
    assert elapsed_ms >= timeout_ms
    assert elapsed_ms < 5_000
    refute process_alive?(os_pid)
  end

  test "kills an infinite producer after crossing the total byte ceiling", %{tmp_dir: dir} do
    {task, os_pid} = start_process_probe(dir, "exec yes x")

    assert Task.await(task, 8_000) ==
             {"command output exceeded 8388608 bytes", 125}

    refute process_alive?(os_pid)
  end

  @spec start_process_probe(
          String.t(),
          String.t(),
          (String.t(), [String.t()] -> TodoSearchPort.result())
        ) ::
          {Task.t(), String.t()}
  defp start_process_probe(dir, mode, run \\ &TodoSearchPort.run/2) do
    pid_file = Path.join(dir, "todo-port-pid")
    command = "printf '%s\\n' \"$$\" > \"$1\"; #{mode}"

    task =
      Task.async(fn ->
        run.("sh", ["-c", command, "todo-search-port-probe", pid_file])
      end)

    {task, await_pid(pid_file, 200)}
  end

  @spec await_pid(String.t(), non_neg_integer()) :: String.t()
  defp await_pid(_path, 0), do: flunk("TODO search child did not publish its PID")

  defp await_pid(path, attempts) do
    case File.read(path) do
      {:ok, <<first, _rest::binary>> = pid} when first in ?0..?9 ->
        String.trim(pid)

      _ ->
        receive do
        after
          10 -> await_pid(path, attempts - 1)
        end
    end
  end

  @spec process_alive?(String.t()) :: boolean()
  defp process_alive?(os_pid) do
    kill = System.find_executable("kill") || raise "kill executable not found"
    {_output, status} = System.cmd(kill, ["-0", os_pid], stderr_to_stdout: true)
    status == 0
  end
end
