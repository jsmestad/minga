defmodule Minga.Editing.Motion.Line do
  @moduledoc """
  Line-level cursor motion functions: start, end, and first-non-blank.

  Accepts any text container that implements `Minga.Editing.Text.Readable`.
  """

  alias Minga.Core.Unicode
  alias Minga.Editing.Text.Readable

  @typedoc "A zero-indexed {line, col} cursor position."
  @type position :: {non_neg_integer(), non_neg_integer()}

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
        {line, col}
    end
  end

  # Walk the binary to find first non-blank, tracking byte offset.
  @spec find_first_non_blank(String.t(), non_neg_integer()) :: non_neg_integer()
  defp find_first_non_blank(text, byte_col) do
    case String.next_grapheme(text) do
      {g, rest} when g in [" ", "\t"] -> find_first_non_blank(rest, byte_col + byte_size(g))
      {_g, _rest} -> byte_col
      nil -> 0
    end
  end
end
