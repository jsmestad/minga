defmodule Minga.Buffer.State.MingaWaits do
  @moduledoc """
  Minga's edits a buffer holds until you save it (ADR-0012, decisions 4 and 5).

  Minga never edits a buffer that has unsaved edits from you. The buffer keeps each such request here, in arrival order, with the text the request's revision was checked against, and retries them after the next save. Each wait names the caller's monitor, so a caller that dies is dropped, and its author key, so a task's stop can drop its own waits.

  Pure: the buffer process owns the monitors and the replies.
  """

  alias Minga.Buffer.Author
  alias Minga.Buffer.EditSource
  alias Minga.Buffer.FileMutation

  @typedoc """
  One parked request.

  `reply_to` is the caller's reply alias, `monitor` the buffer's monitor of the caller, `read` the text the request's revision was checked against, `source` who makes the edit, and `path` the file the buffer held when the request arrived.
  """
  @type wait :: %{
          reply_to: reference(),
          monitor: reference(),
          read: FileMutation.source(),
          operation: FileMutation.operation(),
          source: EditSource.undo_source(),
          path: String.t(),
          checked: {FileMutation.target() | nil, FileMutation.Admission.t() | nil}
        }

  @typedoc "The parked requests, newest first."
  @type t :: %__MODULE__{waits: [wait()]}

  defstruct waits: []

  @doc "No parked requests."
  @spec new() :: t()
  def new, do: %__MODULE__{}

  @doc "True when nothing is parked."
  @spec empty?(t()) :: boolean()
  def empty?(%__MODULE__{waits: waits}), do: waits == []

  @doc "Parks one more request, after the ones already parked."
  @spec park(t(), wait()) :: t()
  def park(%__MODULE__{waits: waits} = parked, %{reply_to: _, monitor: _} = wait),
    do: %{parked | waits: [wait | waits]}

  @doc "Takes every parked request, oldest first, and leaves none."
  @spec take_all(t()) :: {[wait()], t()}
  def take_all(%__MODULE__{waits: waits}), do: {Enum.reverse(waits), new()}

  @doc "Removes the request whose caller monitor is `monitor`, if one is parked."
  @spec drop_monitor(t(), reference()) :: {wait() | nil, t()}
  def drop_monitor(%__MODULE__{waits: waits} = parked, monitor) when is_reference(monitor) do
    case Enum.split_with(waits, &(&1.monitor == monitor)) do
      {[wait], kept} -> {wait, %{parked | waits: kept}}
      {[], _kept} -> {nil, parked}
    end
  end

  @doc "Removes every request Minga's task `task_id` made, oldest first."
  @spec drop_task(t(), Author.id()) :: {[wait()], t()}
  def drop_task(%__MODULE__{waits: waits} = parked, task_id) when is_binary(task_id) do
    {dropped, kept} = Enum.split_with(waits, &task?(&1.source, task_id))
    {Enum.reverse(dropped), %{parked | waits: kept}}
  end

  @spec task?(EditSource.undo_source(), Author.id()) :: boolean()
  defp task?({:minga, task_id, _step}, task_id), do: true
  defp task?(_source, _task_id), do: false
end
