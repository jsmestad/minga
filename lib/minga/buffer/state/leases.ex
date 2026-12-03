defmodule Minga.Buffer.State.Leases do
  @moduledoc """
  Who keeps a buffer open for Minga's edits, and whether you have it open (ADR-0012, decision 8).

  Every task that acquires a buffer for a Minga edit takes a lease on it. A lease is held by a process, the task's turn, and ends when that process ends. A buffer that a Minga edit started is Minga's (`opened_for: :minga`): it has no window, and it closes when its last lease ends. Once the editor shows it, it is yours (`opened_for: :you`) for the rest of its life, and no lease ever closes it.

  Pure: the buffer process owns the monitors and the close.
  """

  @typedoc "Whom the buffer was opened for. `:minga` changes to `:you` when the editor shows the buffer, never back."
  @type opened_for :: :you | :minga

  @typedoc "The open leases: each holder process with the buffer's monitor of it."
  @type t :: %__MODULE__{opened_for: opened_for(), holders: %{pid() => reference()}}

  defstruct opened_for: :you, holders: %{}

  @doc "A buffer you opened, with no leases."
  @spec new() :: t()
  def new, do: %__MODULE__{}

  @doc "A buffer a Minga edit started, with no leases yet."
  @spec for_minga() :: t()
  def for_minga, do: %__MODULE__{opened_for: :minga}

  @doc "True when `holder` already holds a lease."
  @spec held_by?(t(), pid()) :: boolean()
  def held_by?(%__MODULE__{holders: holders}, holder) when is_pid(holder),
    do: Map.has_key?(holders, holder)

  @doc "Adds the lease `holder` holds, with the buffer's monitor of it."
  @spec take(t(), pid(), reference()) :: t()
  def take(%__MODULE__{holders: holders} = leases, holder, monitor)
      when is_pid(holder) and is_reference(monitor),
      do: %{leases | holders: Map.put(holders, holder, monitor)}

  @doc "Ends the lease whose monitor is `monitor`. Returns `:unknown` when no lease has that monitor."
  @spec release(t(), reference()) :: {:ok, t()} | :unknown
  def release(%__MODULE__{holders: holders} = leases, monitor) when is_reference(monitor) do
    case Enum.find(holders, fn {_holder, ref} -> ref == monitor end) do
      {holder, ^monitor} -> {:ok, %{leases | holders: Map.delete(holders, holder)}}
      nil -> :unknown
    end
  end

  @doc "You have the buffer open now, so no lease closes it. Returns `:unchanged` when it was already yours."
  @spec opened_by_you(t()) :: {:changed, t()} | :unchanged
  def opened_by_you(%__MODULE__{opened_for: :minga} = leases),
    do: {:changed, %{leases | opened_for: :you}}

  def opened_by_you(%__MODULE__{opened_for: :you}), do: :unchanged

  @doc "True while the buffer is Minga's alone: started for a Minga edit, and never shown by the editor."
  @spec minga_only?(t()) :: boolean()
  def minga_only?(%__MODULE__{opened_for: opened_for}), do: opened_for == :minga

  @doc "True when the buffer is Minga's alone and no lease keeps it open."
  @spec unheld_minga_buffer?(t()) :: boolean()
  def unheld_minga_buffer?(%__MODULE__{opened_for: :minga, holders: holders}),
    do: map_size(holders) == 0

  def unheld_minga_buffer?(%__MODULE__{}), do: false
end
