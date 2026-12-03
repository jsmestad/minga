defmodule MingaEditor.Quickfix do
  @moduledoc """
  A shared editor list of file locations, separate from the producer's review or search view.

  Each list has an identity that changes whenever a producer replaces it, so a view that captured one list (the quickfix drawer) can tell when its rows no longer describe the current one. Next to its entries the list keeps how each one reads in a list, its location relative to the project and the text found there, built once when the list is published rather than on every frame that shows it. The list also remembers where it came from for its header.
  """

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
  @typedoc "One location to publish and the text found there."
  @type row :: {entry(), String.t()}
  @typedoc "How one entry reads in a list: `path:line` relative to the project, and the text found there."
  @type label :: {String.t(), String.t()}
  @typedoc "Who published the list. `:captured` rows were copied from a picker or a selection and belong to no buffer."
  @type source ::
          {:task_review, String.t(), non_neg_integer(), ConnectionTarget.t()}
          | {:result_list, pid()}
          | :captured
          | :search
          | :diagnostics
  @typedoc "Identifies one published list; 0 is the empty list nobody published."
  @type id :: non_neg_integer()
  @type t :: %__MODULE__{
          id: id(),
          source: source() | nil,
          origin: String.t(),
          entries: tuple(),
          labels: tuple(),
          current: non_neg_integer() | nil
        }
  defstruct id: 0, source: nil, origin: "", entries: {}, labels: {}, current: nil

  @doc """
  Publishes a new list from `source`, described as coming from `origin`, with no current entry.

  Locations inside `root` read relative to it, whether a producer spelled them through the root as given or through its canonical path (`/private/var` for `/var` on macOS).
  """
  @spec replace(source(), String.t(), [row()], Path.t() | nil) :: t()
  def replace(source, origin, rows, root) when is_binary(origin) and is_list(rows) do
    roots = roots(root)

    %__MODULE__{
      id: System.unique_integer([:positive, :monotonic]),
      source: source,
      origin: origin,
      entries: rows |> Enum.map(&elem(&1, 0)) |> List.to_tuple(),
      labels: rows |> Enum.map(&label(&1, roots)) |> List.to_tuple()
    }
  end

  @spec roots(Path.t() | nil) :: [Path.t()]
  defp roots(nil), do: []

  defp roots(root) do
    case Minga.Project.Root.canonical_path(root) do
      {:ok, ^root} -> [root]
      {:ok, canonical} -> [root, canonical]
      {:error, _reason} -> [root]
    end
  end

  @spec label(row(), [Path.t()]) :: label()
  defp label({{path, {line, _col}, _destination}, text}, roots),
    do: {"#{display_path(path, roots)}:#{line + 1}", text}

  @spec display_path(Path.t(), [Path.t()]) :: Path.t()
  defp display_path(path, []), do: path

  defp display_path(path, [root | roots]) do
    case Path.relative_to(path, root) do
      ^path -> display_path(path, roots)
      relative -> relative
    end
  end

  @spec entries(t()) :: [entry()]
  def entries(%__MODULE__{entries: entries}), do: Tuple.to_list(entries)

  @doc "How each entry reads in a list, in order."
  @spec labels(t()) :: tuple()
  def labels(%__MODULE__{labels: labels}), do: labels

  @spec size(t()) :: non_neg_integer()
  def size(%__MODULE__{entries: entries}), do: tuple_size(entries)

  @doc "Moves the current position only when the requested row belongs to the owner of this list."
  @spec visit(t(), source(), non_neg_integer()) :: t()
  def visit(%__MODULE__{source: source, entries: entries} = list, source, row)
      when row >= 0 and row < tuple_size(entries),
      do: %{list | current: row}

  def visit(%__MODULE__{} = list, _source, _row), do: list

  @doc "Makes `index` current in the list `id` names; a replaced list or a missing row is stale."
  @spec select(t(), id(), non_neg_integer()) :: {entry(), t()} | :stale
  def select(%__MODULE__{id: id, entries: entries} = list, id, index)
      when id > 0 and index >= 0 and index < tuple_size(entries),
      do: {elem(entries, index), %{list | current: index}}

  def select(%__MODULE__{}, _id, _index), do: :stale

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
