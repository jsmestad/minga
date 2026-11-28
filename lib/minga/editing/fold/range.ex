defmodule Minga.Editing.Fold.Range do
  @moduledoc """
  A foldable range within a buffer.

  Value object representing a region that *can* be folded (collapsed).
  Produced by syntax/tree queries and consumed by `FoldMap`. Ranges may nest for recursive folds, but partial overlaps are rejected by the fold map on insertion.

  Both `start_line` and `end_line` are inclusive, 0-indexed buffer line
  numbers. A range must span at least two lines (`end_line > start_line`).
  """

  alias Minga.Buffer.EditDelta

  @enforce_keys [:start_line, :end_line]
  defstruct [:start_line, :end_line, summary: nil, kind: :block]

  @typedoc """
  Kind of fold range. Used by the renderer to pick icons and by
  org-mode cycling to distinguish heading levels from generic blocks.

  - `:block` — generic code block (function, class, if/for/while)
  - `:comment` — comment block
  - `:import` — import/use/require group
  - `:heading` — org-mode or markdown heading
  """
  @type kind :: :block | :comment | :import | :heading

  @typedoc """
  A foldable range.

  - `start_line` — first line of the range (the "summary" line shown when folded)
  - `end_line` — last line of the range (inclusive)
  - `summary` — optional text shown after the fold line (e.g., "··· 12 lines")
  - `kind` — the type of fold range
  """
  @type t :: %__MODULE__{
          start_line: non_neg_integer(),
          end_line: non_neg_integer(),
          summary: String.t() | nil,
          kind: kind()
        }

  @doc """
  Creates a new fold range.

  Returns `{:ok, range}` if valid, or `{:error, reason}` if the range
  is degenerate (end <= start).
  """
  @spec new(non_neg_integer(), non_neg_integer(), keyword()) ::
          {:ok, t()} | {:error, String.t()}
  def new(start_line, end_line, opts \\ [])

  def new(start_line, end_line, _opts) when end_line <= start_line do
    {:error, "end_line must be greater than start_line"}
  end

  def new(start_line, end_line, opts) do
    {:ok,
     %__MODULE__{
       start_line: start_line,
       end_line: end_line,
       summary: Keyword.get(opts, :summary),
       kind: Keyword.get(opts, :kind, :block)
     }}
  end

  @doc """
  Creates a new fold range, raising on invalid input.
  """
  @spec new!(non_neg_integer(), non_neg_integer(), keyword()) :: t()
  def new!(start_line, end_line, opts \\ []) do
    case new(start_line, end_line, opts) do
      {:ok, range} -> range
      {:error, reason} -> raise ArgumentError, reason
    end
  end

  @doc "Returns the number of lines hidden when this range is folded (excludes the summary line)."
  @spec hidden_count(t()) :: pos_integer()
  def hidden_count(%__MODULE__{start_line: s, end_line: e}), do: e - s

  @doc "Returns true if the given buffer line falls within this range (inclusive)."
  @spec contains?(t(), non_neg_integer()) :: boolean()
  def contains?(%__MODULE__{start_line: s, end_line: e}, line), do: line >= s and line <= e

  @doc "Returns true if the given buffer line is hidden by this fold (inside but not the start line)."
  @spec hides?(t(), non_neg_integer()) :: boolean()
  def hides?(%__MODULE__{start_line: s, end_line: e}, line), do: line > s and line <= e

  @doc "Returns true if two ranges overlap."
  @spec overlaps?(t(), t()) :: boolean()
  def overlaps?(%__MODULE__{start_line: s1, end_line: e1}, %__MODULE__{
        start_line: s2,
        end_line: e2
      }) do
    s1 <= e2 and s2 <= e1
  end

  @doc """
  Carries the range through one edit, so it still names the same text.

  The range follows its first and its last line. A line the edit starts after stays where it is. Any other line moves by the lines the edit added or removed, unless the edit deleted the whole line. This covers the usual cases:

  - an edit below the range changes nothing;
  - an edit above it, including a line break typed at column 0 of the first line, moves the whole range;
  - an edit inside it, including a line break at the end of the first line, moves only the last line;
  - an edit that stays on the first or the last line, such as a dedent, moves nothing.

  Returns `:removed` when the edit deletes the whole first or last line, or leaves fewer than two lines. The text the range named is no longer intact, and the next parse reports what replaced it.
  """
  @spec apply_edit(t(), EditDelta.t()) :: {:ok, t()} | :removed
  def apply_edit(
        %__MODULE__{start_line: start_line, end_line: end_line} = range,
        %EditDelta{} = delta
      ) do
    with {:ok, new_start} <- line_after_edit(start_line, delta),
         {:ok, new_end} when new_end > new_start <- line_after_edit(end_line, delta) do
      {:ok, %{range | start_line: new_start, end_line: new_end}}
    else
      _removed_or_too_short -> :removed
    end
  end

  @doc """
  Returns whether the edit adds or removes a line among those this range hides when folded: the lines after the first.

  An edit that only moves the whole range, or that leaves every line in place (typing, an indent), does not. This is the case where the writer's cursor can end up on a hidden line, for example after `o` on the first line.
  """
  @spec adds_or_removes_hidden_lines?(t(), EditDelta.t()) :: boolean()
  def adds_or_removes_hidden_lines?(%__MODULE__{start_line: first, end_line: last}, %EditDelta{
        start_position: {start_line, _} = start,
        old_end_position: {old_end_line, _} = old_end,
        new_end_position: {new_end_line, _}
      }) do
    starts_in_range? = start >= {first, 0} and start_line <= last
    range_wholly_after? = {first, 0} >= old_end

    starts_in_range? and not range_wholly_after? and old_end_line != new_end_line
  end

  @doc "Carries a list of ranges through one edit, dropping those the edit removed. See `apply_edit/2`."
  @spec apply_edits([t()], EditDelta.t()) :: [t()]
  def apply_edits(ranges, %EditDelta{} = delta) when is_list(ranges) do
    Enum.flat_map(ranges, fn range ->
      case apply_edit(range, delta) do
        {:ok, moved} -> [moved]
        :removed -> []
      end
    end)
  end

  @spec line_after_edit(non_neg_integer(), EditDelta.t()) :: {:ok, non_neg_integer()} | :removed
  defp line_after_edit(line, %EditDelta{start_position: start}) when {line, 0} < start,
    do: {:ok, line}

  defp line_after_edit(line, %EditDelta{
         old_end_position: {old_end_line, _},
         new_end_position: {new_end_line, _}
       })
       when line >= old_end_line,
       do: {:ok, line + new_end_line - old_end_line}

  defp line_after_edit(_line, %EditDelta{}), do: :removed
end
