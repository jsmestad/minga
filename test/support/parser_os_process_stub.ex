defmodule Minga.Test.ParserOsProcessStub do
  @moduledoc """
  A `Minga.Parser.OsProcess` that never spawns the `kill` program, so tests that stop a parser manager stay free of OS-process spawns.

  With a pid as its context it reports each kill to that process as `{:parser_os_process_killed, os_pid}`. Tests that must really kill a parser select `Minga.Parser.OsProcess.System` with the manager's `:os_process` option.
  """

  @behaviour Minga.Parser.OsProcess

  @impl true
  @spec kill(pos_integer(), pid() | nil) :: :ok
  def kill(os_pid, test) when is_pid(test) do
    send(test, {:parser_os_process_killed, os_pid})
    :ok
  end

  def kill(_os_pid, nil), do: :ok
end
