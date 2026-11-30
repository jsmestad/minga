defmodule MingaEditor.Quickfix do
  @moduledoc "A shared editor list of file locations, separate from the producer's review or search view."

  alias Minga.Buffer.Document
  alias Minga.Buffer.UndoHistory
  alias MingaAgent.Session.ConnectionTarget
  alias MingaEditor.UI.Picker.{FilesystemCandidate, ProjectFileCandidate}

  @type observation :: {binary(), {pid(), non_neg_integer()} | nil}
  @type destination ::
          {:review_unit, pid(), UndoHistory.review_location()}
          | {:captured_file, observation()}
          | {:picker_file, FilesystemCandidate.t() | ProjectFileCandidate.t()}
          | :file
  @type entry :: {Path.t(), Document.position(), destination()}
  @type source ::
          {:task_review, String.t(), non_neg_integer(), ConnectionTarget.t()}
          | {:result_list, pid()}
          | :search
          | :diagnostics
  @type t :: %__MODULE__{
          source: source() | nil,
          entries: tuple(),
          current: non_neg_integer() | nil
        }
  defstruct source: nil, entries: {}, current: nil

  @spec replace(source(), [entry()]) :: t()
  def replace(source, entries), do: %__MODULE__{source: source, entries: List.to_tuple(entries)}

  @spec entries(t()) :: [entry()]
  def entries(%__MODULE__{entries: entries}), do: Tuple.to_list(entries)

  @doc "Moves the current position only when the requested row belongs to the owner of this list."
  @spec visit(t(), source(), non_neg_integer()) :: t()
  def visit(%__MODULE__{source: source, entries: entries} = list, source, row)
      when row >= 0 and row < tuple_size(entries),
      do: %{list | current: row}

  def visit(%__MODULE__{} = list, _source, _row), do: list

  @spec move(t(), :next | :previous) :: :empty | {entry(), t()}
  def move(%__MODULE__{entries: {}}, _), do: :empty

  def move(%__MODULE__{entries: entries, current: current} = list, direction) do
    size = tuple_size(entries)

    index =
      case {current, direction} do
        {nil, :next} -> 0
        {nil, :previous} -> size - 1
        {current, :next} -> rem(current + 1, size)
        {current, :previous} -> Integer.mod(current - 1, size)
      end

    {elem(entries, index), %{list | current: index}}
  end
end
