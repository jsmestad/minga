defmodule Minga.Diagnostics.Diagnostic do
  @moduledoc """
  A single diagnostic — an error, warning, info, or hint tied to a location.

  Source-agnostic: LSP servers, external linters, compilers, and test runners
  all produce the same struct. The `source` field identifies the producer
  (e.g., `"expert"`, `"mix_compile"`).

  `advisory: true` marks a low-trust finding (e.g. an LLM/extension hint).
  Advisory diagnostics render with a distinct gutter sign and never outrank
  a real diagnostic on the same line.
  """

  alias Minga.Core.PositionEncoding

  @enforce_keys [:range, :severity, :message]
  defstruct [:range, :severity, :message, :source, :code, encoding: :utf8, advisory: false]

  @typedoc "Severity level, ordered from most to least severe."
  @type severity :: :error | :warning | :info | :hint

  @typedoc "The LSP position encoding used by range columns."
  @type encoding :: :utf8 | :utf16 | :utf32

  @typedoc "A zero-indexed source location range. Columns are raw offsets in the diagnostic's encoding."
  @type range :: %{
          start_line: non_neg_integer(),
          start_col: non_neg_integer(),
          end_line: non_neg_integer(),
          end_col: non_neg_integer()
        }

  @type position :: {line :: non_neg_integer(), col :: non_neg_integer()}

  @typedoc "A diagnostic entry."
  @type t :: %__MODULE__{
          range: range(),
          severity: severity(),
          message: String.t(),
          source: String.t() | nil,
          code: String.t() | integer() | nil,
          encoding: encoding(),
          advisory: boolean()
        }

  @severity_rank %{error: 0, warning: 1, info: 2, hint: 3}

  @doc """
  Compares two severities. Returns `:lt`, `:eq`, or `:gt`.

  `:error` is the most severe (lowest rank).

  ## Examples

      iex> Minga.Diagnostics.Diagnostic.compare_severity(:error, :warning)
      :lt

      iex> Minga.Diagnostics.Diagnostic.compare_severity(:hint, :error)
      :gt
  """
  @spec compare_severity(severity(), severity()) :: :lt | :eq | :gt
  def compare_severity(a, b) when is_atom(a) and is_atom(b) do
    rank_a = Map.fetch!(@severity_rank, a)
    rank_b = Map.fetch!(@severity_rank, b)

    compare_rank(rank_a, rank_b)
  end

  @doc "Returns the diagnostic start position as a byte-column position for the given line text."
  @spec start_position(t(), String.t()) :: position()
  def start_position(%__MODULE__{} = diagnostic, line_text) when is_binary(line_text) do
    position_to_byte(
      diagnostic.range.start_line,
      diagnostic.range.start_col,
      line_text,
      diagnostic.encoding
    )
  end

  @doc "Returns the diagnostic end position as a byte-column position for the given line text."
  @spec end_position(t(), String.t()) :: position()
  def end_position(%__MODULE__{} = diagnostic, line_text) when is_binary(line_text) do
    position_to_byte(
      diagnostic.range.end_line,
      diagnostic.range.end_col,
      line_text,
      diagnostic.encoding
    )
  end

  @doc """
  Returns whether the diagnostic's range covers a byte position.

  `line_text` is the text of the position's line; it converts range columns on that line from the diagnostic's encoding.
  The end is exclusive, except that an empty range covers its own position.
  """
  @spec covers?(t(), position(), String.t()) :: boolean()
  def covers?(%__MODULE__{range: %{start_line: first, end_line: last}}, {line, _col}, _line_text)
      when line < first or line > last,
      do: false

  def covers?(%__MODULE__{range: range} = diagnostic, {line, _col} = position, line_text)
      when is_binary(line_text) do
    start =
      if range.start_line == line, do: start_position(diagnostic, line_text), else: {line, 0}

    cond do
      position < start -> false
      range.end_line > line -> true
      true -> covers_before_end?(position, start, end_position(diagnostic, line_text))
    end
  end

  @spec covers_before_end?(position(), position(), position()) :: boolean()
  defp covers_before_end?(position, start, start), do: position == start
  defp covers_before_end?(position, _start, stop), do: position < stop

  @doc """
  Returns the more severe of two severities.

  ## Examples

      iex> Minga.Diagnostics.Diagnostic.more_severe(:warning, :error)
      :error

      iex> Minga.Diagnostics.Diagnostic.more_severe(:info, :hint)
      :info
  """
  @spec more_severe(severity(), severity()) :: severity()
  def more_severe(a, b) when is_atom(a) and is_atom(b) do
    case compare_severity(a, b) do
      :lt -> a
      :eq -> a
      :gt -> b
    end
  end

  @doc """
  Sorts diagnostics by line, then column, then severity (most severe first).
  """
  @spec sort([t()]) :: [t()]
  def sort(diagnostics) when is_list(diagnostics) do
    Enum.sort(diagnostics, fn a, b ->
      a_line = a.range.start_line
      b_line = b.range.start_line
      a_col = a.range.start_col
      b_col = b.range.start_col

      a_line < b_line or
        (a_line == b_line and a_col < b_col) or
        (a_line == b_line and a_col == b_col and
           compare_severity(a.severity, b.severity) == :lt)
    end)
  end

  @spec compare_rank(non_neg_integer(), non_neg_integer()) :: :lt | :eq | :gt
  defp compare_rank(a, b) when a < b, do: :lt
  defp compare_rank(a, b) when a > b, do: :gt
  defp compare_rank(_a, _b), do: :eq

  @spec position_to_byte(non_neg_integer(), non_neg_integer(), String.t(), encoding()) ::
          position()
  defp position_to_byte(line, col, _line_text, :utf8), do: {line, col}

  defp position_to_byte(line, col, line_text, encoding) do
    PositionEncoding.from_lsp(%{"line" => line, "character" => col}, line_text, encoding)
  end
end
