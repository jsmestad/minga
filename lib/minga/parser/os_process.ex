defmodule Minga.Parser.OsProcess do
  @moduledoc """
  Kills the parser's OS process when it has stopped answering.

  Closing a Port only closes the parser's stdin. A parser that is stuck in grammar code (an external scanner or a grammar initializer) never reads stdin again, so it keeps running after the Port is gone. `Minga.Parser.Manager` kills it through this behaviour before it closes the Port. The implementation is selected per manager so tests never spawn the `kill` program concurrently: the `:os_process` start option, or the `:parser_os_process` application setting, chooses it.
  """

  @typedoc "A selected implementation and the context it is called with."
  @type t :: {module(), term()}

  @doc "Sends SIGKILL to the process. Returns `:ok` whether or not the process still existed."
  @callback kill(os_pid :: pos_integer(), context :: term()) :: :ok

  @doc "Returns the implementation configured for this application."
  @spec configured() :: t()
  def configured do
    {Application.get_env(:minga, :parser_os_process, Minga.Parser.OsProcess.System), nil}
  end

  @doc "Kills `os_pid` with the selected implementation."
  @spec kill(t(), pos_integer()) :: :ok
  def kill({module, context}, os_pid) when is_atom(module) and is_integer(os_pid) and os_pid > 0,
    do: module.kill(os_pid, context)
end
