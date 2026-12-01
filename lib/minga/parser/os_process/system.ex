defmodule Minga.Parser.OsProcess.System do
  @moduledoc """
  Kills a parser OS process with the system `kill` program.

  The BEAM has no primitive that signals an OS process by pid, so this runs `kill -KILL`. It is called only when the parser has stopped answering or is shut down with work in flight, never per command.
  """

  @behaviour Minga.Parser.OsProcess

  @impl true
  @spec kill(pos_integer(), term()) :: :ok
  def kill(os_pid, _context) do
    case System.cmd("kill", ["-KILL", Integer.to_string(os_pid)], stderr_to_stdout: true) do
      {_output, 0} ->
        :ok

      {output, status} ->
        Minga.Log.debug(:port, "Parser: kill #{os_pid} exited #{status}: #{String.trim(output)}")
        :ok
    end
  end
end
