defmodule MingaEditor.ResultList do
  @moduledoc "An exported picker result list. Rows display text, but actions use the captured file or location."

  alias MingaEditor.Quickfix
  alias MingaEditor.UI.Picker.FilesystemCandidate
  alias MingaEditor.UI.Picker.ProjectFileCandidate

  @type kind :: :files | :locations
  @type file_candidate :: ProjectFileCandidate.t() | FilesystemCandidate.t()
  @type entry :: {Quickfix.entry(), String.t(), file_candidate() | nil}
  @opaque t :: %__MODULE__{
            kind: kind(),
            origin: String.t(),
            rows: tuple()
          }

  @enforce_keys [:kind, :origin, :rows]
  defstruct @enforce_keys

  @spec new(kind(), String.t(), [entry()]) :: t()
  def new(kind, origin, entries) when kind in [:files, :locations] do
    %__MODULE__{kind: kind, origin: origin, rows: List.to_tuple(entries)}
  end

  @spec kind(t()) :: kind()
  def kind(%__MODULE__{kind: kind}), do: kind

  @spec name(t()) :: String.t()
  def name(%__MODULE__{kind: :files}), do: "*file-list*"
  def name(%__MODULE__{kind: :locations}), do: "*quickfix*"

  @spec size(t()) :: non_neg_integer()
  def size(%__MODULE__{rows: rows}), do: tuple_size(rows)
  @spec origin(t()) :: String.t()
  def origin(%__MODULE__{origin: origin}), do: origin

  @spec content(t()) :: String.t()
  def content(%__MODULE__{rows: rows}) do
    rows
    |> Tuple.to_list()
    |> Enum.map_join("\n", fn {_target, text, _candidate} -> one_line(text) end)
  end

  @doc "Returns exact inclusive document rows, in display order."
  @spec entries(t(), integer(), integer()) :: [entry()]
  def entries(%__MODULE__{rows: rows}, first, last)
      when first >= 0 and first <= last and last < tuple_size(rows) do
    for row <- first..last, do: elem(rows, row)
  end

  def entries(%__MODULE__{}, _first, _last), do: []

  @spec entries(t()) :: [entry()]
  def entries(%__MODULE__{rows: rows}), do: Tuple.to_list(rows)

  @spec targets(t()) :: [Quickfix.entry()]
  def targets(%__MODULE__{} = list), do: Enum.map(entries(list), &elem(&1, 0))

  @spec one_line(String.t()) :: String.t()
  defp one_line(text) do
    text
    |> String.replace("\\", "\\\\")
    |> String.replace("\n", "\\n")
    |> String.replace("\r", "\\r")
    |> String.replace("\t", "\\t")
  end
end
