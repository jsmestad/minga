defmodule Minga.Parser.PortState do
  @moduledoc """
  Owned state for the parser Port and its restart policy.

  `Minga.Parser.Manager` owns the process and installs this aggregate, while this
  module is the only constructor and updater of `%PortState{}` values.

  ## Restart policy

  A parser that fails is restarted after `backoff_ms`, which doubles after every scheduled restart up to 5 seconds. Only a successful parse resets it (`parsed/1`), so failures in a row back off even when each restart itself succeeds. There is no limit on restarts.

  A parser binary that is missing marks the Port `missing?`. Nothing restarts it until a manual restart finds the binary again.
  """

  @initial_backoff_ms 100

  defstruct handle: nil,
            os_pid: nil,
            parser_path: "",
            ready?: false,
            backoff_ms: @initial_backoff_ms,
            missing?: false

  @type t :: %__MODULE__{
          handle: port() | nil,
          os_pid: pos_integer() | nil,
          parser_path: String.t(),
          ready?: boolean(),
          backoff_ms: pos_integer(),
          missing?: boolean()
        }

  @doc "Constructs parser Port state for an executable path."
  @spec new(String.t()) :: t()
  def new(parser_path) when is_binary(parser_path), do: %__MODULE__{parser_path: parser_path}

  @doc "Records a successfully opened parser Port and the OS pid of its process."
  @spec opened(t(), port(), pos_integer() | nil) :: t()
  def opened(%__MODULE__{} = state, handle, os_pid \\ nil) when is_port(handle),
    do: %{state | handle: handle, os_pid: os_pid, ready?: true, missing?: false}

  @doc "Records that the parser Port is closed."
  @spec closed(t()) :: t()
  def closed(%__MODULE__{} = state), do: %{state | handle: nil, os_pid: nil, ready?: false}

  @doc "Records that the parser binary is missing: the Port is closed and no restart is scheduled."
  @spec missing(t()) :: t()
  def missing(%__MODULE__{} = state), do: %{closed(state) | missing?: true}

  @doc "Records a successful restart. The backoff is kept until a parse succeeds."
  @spec restarted(t(), port(), pos_integer() | nil) :: t()
  def restarted(%__MODULE__{} = state, handle, os_pid) when is_port(handle),
    do: opened(state, handle, os_pid)

  @doc "Records a successful buffer parse, which resets the restart backoff."
  @spec parsed(t()) :: t()
  def parsed(%__MODULE__{backoff_ms: @initial_backoff_ms} = state), do: state
  def parsed(%__MODULE__{} = state), do: %{state | backoff_ms: @initial_backoff_ms}

  @doc "Records a scheduled restart and the backoff of the next one."
  @spec scheduled(t(), pos_integer()) :: t()
  def scheduled(%__MODULE__{} = state, next_backoff_ms)
      when is_integer(next_backoff_ms) and next_backoff_ms > 0,
      do: %{state | backoff_ms: next_backoff_ms}
end
