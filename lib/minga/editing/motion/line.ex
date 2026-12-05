defmodule Minga.Editing.Motion.Line do
  @moduledoc """
  Line-level cursor motion functions: start, end, and first-non-blank.

  Accepts any text container that implements `Minga.Editing.Text.Readable`.
  """

  alias Minga.Core.Unicode
  alias Minga.Editing.Text.Readable

  @typedoc "A zero-indexed {line, col} cursor position."
  @type position :: {non_neg_integer(), non_neg_integer()}

  @type origin_motion :: :line_start | :first_non_blank

  @doc """
  Move to the first column of the current line (Vim's `0`).

  ## Examples

      iex> buf = Minga.Buffer.Document.new("  hello")
      iex> Minga.Editing.Motion.Line.line_start(buf, {0, 4})
      {0, 0}
  """
  @spec line_start(Readable.t(), position()) :: position()
  def line_start(_buf, {line, _col}), do: {line, 0}

  @doc """
  Move to the last column of the current line (Vim's `$`).
  Returns `{line, 0}` for an empty line.

  ## Examples

      iex> buf = Minga.Buffer.Document.new("hello\\nworld")
      iex> Minga.Editing.Motion.Line.line_end(buf, {0, 0})
      {0, 4}
  """
  @spec line_end(Readable.t(), position()) :: position()
  def line_end(buf, {line, _col}) do
    last_content_character(buf, line) || {line, 0}
  end

  @doc """
  Returns the inclusive position of a line's final content grapheme, or `nil`
  if the line has none. Unlike the cursor motion, an empty line has no
  selectable content. A CR immediately before LF belongs to the terminator.
  """
  @spec last_content_character(Readable.t(), non_neg_integer()) :: position() | nil
  def last_content_character(buf, line) do
    case Readable.line_at(buf, line) do
      nil ->
        nil

      text ->
        text = content_text(text, line + 1 < Readable.line_count(buf))

        if text == "", do: nil, else: {line, Unicode.last_grapheme_byte_offset(text)}
    end
  end

  # Readable lines exclude LF, but can retain the CR of a CRLF terminator.
  @spec content_text(String.t(), boolean()) :: String.t()
  defp content_text(text, true) when byte_size(text) > 0 do
    if :binary.last(text) == ?\r,
      do: binary_part(text, 0, byte_size(text) - 1),
      else: text
  end

  defp content_text(text, _terminated?), do: text

  @doc """
  Move to the first non-blank character on the current line (Vim's `^`).
  Falls back to `{line, 0}` when the line is entirely blank.

  ## Examples

      iex> buf = Minga.Buffer.Document.new("  hello")
      iex> Minga.Editing.Motion.Line.first_non_blank(buf, {0, 0})
      {0, 2}
  """
  @spec first_non_blank(Readable.t(), position()) :: position()
  def first_non_blank(buf, {line, _col}) do
    case Readable.line_at(buf, line) do
      nil ->
        {line, 0}

      text ->
        col = find_first_non_blank(text, 0)
        {line, if(col == byte_size(text), do: 0, else: col)}
    end
  end

  @doc """
  Resolves the exclusive characterwise range of `0` or `^`.

  A stationary motion is a successful empty range. For an all-whitespace
  line, `^` stops on the last content character rather than the line start.
  """
  @spec origin_operator_range(Readable.t(), position(), origin_motion()) ::
          :empty | {:charwise, position(), position()}
  def origin_operator_range(buf, {line, col}, motion) do
    text = line_content(buf, line)
    target = origin_target(text, motion)

    if target == col do
      :empty
    else
      first = min(col, target)
      last = Unicode.prev_grapheme_byte_offset(text, max(col, target))
      {:charwise, {line, first}, {line, last}}
    end
  end

  @doc "Returns the line origin, stopping on the final content character for an entirely blank line."
  @spec origin_position(Readable.t(), position(), origin_motion()) :: position()
  def origin_position(buf, {line, _col}, motion) do
    {line, origin_target(line_content(buf, line), motion)}
  end

  @spec line_content(Readable.t(), non_neg_integer()) :: String.t()
  defp line_content(buf, line) do
    text = Readable.line_at(buf, line) || ""
    content_text(text, line + 1 < Readable.line_count(buf))
  end

  @spec origin_target(String.t(), origin_motion()) :: non_neg_integer()
  defp origin_target(_text, :line_start), do: 0

  defp origin_target(text, :first_non_blank) do
    col = find_first_non_blank(text, 0)

    if col == byte_size(text),
      do: Unicode.prev_grapheme_byte_offset(text, col),
      else: col
  end

  # Walk the binary to find first non-blank, tracking byte offset.
  @spec find_first_non_blank(String.t(), non_neg_integer()) :: non_neg_integer()
  defp find_first_non_blank(text, byte_col) do
    case String.next_grapheme(text) do
      {g, rest} when g in [" ", "\t"] -> find_first_non_blank(rest, byte_col + byte_size(g))
      {_g, _rest} -> byte_col
      nil -> byte_col
    end
  end
end
