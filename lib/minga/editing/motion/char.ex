defmodule Minga.Editing.Motion.Char do
  @moduledoc """
  Character find motions (`f`/`F`/`t`/`T`) and bracket matching (`%`).

  All positions use byte-indexed columns. Character search functions
  track byte offsets while scanning graphemes.
  """

  alias Minga.Core.Unicode
  alias Minga.Editing.Text.Readable

  @typedoc "A zero-indexed {line, byte_col} cursor position."
  @type position :: {non_neg_integer(), non_neg_integer()}

  @type direction :: :f | :F | :t | :T
  @type search_kind :: :initial | :repeat

  @doc """
  Search for the `count`th occurrence on the current line, then place the
  cursor on (`f`/`F`) or beside (`t`/`T`) that occurrence.

  A single repeated till motion skips an adjacent target that would leave
  the cursor unchanged. Counted repeats count all occurrences beyond the
  cursor, including an adjacent one. If there are too few targets, the
  original position is returned.
  """
  @spec find_char(Readable.t(), position(), direction(), String.t(), pos_integer(), search_kind()) ::
          position()
  def find_char(buf, {line, col} = pos, direction, char, count, kind) do
    case Readable.line_at(buf, line) do
      nil ->
        pos

      text ->
        case search_target(text, col, direction, char, count, kind) do
          nil -> pos
          byte_col -> {line, byte_col}
        end
    end
  end

  @typedoc "A missed search, a successful empty backward range, or an inclusive range."
  @type operator_range :: :no_motion | :empty | {:charwise, position(), position()}

  @doc """
  Resolves a complete character search before an operator edits the document.

  Forward searches include their stopping character; backward searches exclude
  the origin. A valid adjacent till search can stop at the origin, unlike a
  missed search which has no range at all.

  Searches match a grapheme's first codepoint as well as a full grapheme.
  Stopping positions are always grapheme boundaries, including backward till.
  """
  @spec operator_range(
          Readable.t(),
          position(),
          direction(),
          String.t(),
          pos_integer(),
          search_kind()
        ) ::
          operator_range()
  def operator_range(buf, {line, col} = pos, direction, char, count, kind) do
    with text when is_binary(text) <- Readable.line_at(buf, line),
         target when is_integer(target) <- search_target(text, col, direction, char, count, kind) do
      case direction do
        dir when dir in [:f, :t] ->
          {:charwise, pos, {line, target}}

        _dir when target == col ->
          :empty

        _dir ->
          last = Unicode.prev_grapheme_byte_offset(text, col)
          {:charwise, {line, target}, {line, last}}
      end
    else
      nil -> :no_motion
    end
  end

  @doc """
  Move forward to the next occurrence of `char` on the current line (Vim's `f`).
  Returns the original position if `char` is not found.

  ## Examples

      iex> buf = Minga.Buffer.Document.new("hello world")
      iex> Minga.Editing.Motion.Char.find_char_forward(buf, {0, 0}, "o")
      {0, 4}
  """
  @spec find_char_forward(Readable.t(), position(), String.t()) :: position()
  def find_char_forward(buf, pos, char), do: find_char(buf, pos, :f, char, 1, :initial)

  @doc """
  Move backward to the previous occurrence of `char` on the current line (Vim's `F`).
  Returns the original position if `char` is not found.

  ## Examples

      iex> buf = Minga.Buffer.Document.new("hello world")
      iex> Minga.Editing.Motion.Char.find_char_backward(buf, {0, 7}, "o")
      {0, 4}
  """
  @spec find_char_backward(Readable.t(), position(), String.t()) :: position()
  def find_char_backward(buf, pos, char), do: find_char(buf, pos, :F, char, 1, :initial)

  @doc """
  Move to one before the next occurrence of `char` on the current line (Vim's `t`).
  Returns the original position if `char` is not found.

  ## Examples

      iex> buf = Minga.Buffer.Document.new("hello world")
      iex> Minga.Editing.Motion.Char.till_char_forward(buf, {0, 0}, "o")
      {0, 3}
  """
  @spec till_char_forward(Readable.t(), position(), String.t()) :: position()
  def till_char_forward(buf, pos, char), do: find_char(buf, pos, :t, char, 1, :initial)

  @doc """
  Move to one after the previous occurrence of `char` on the current line (Vim's `T`).
  Returns the original position if `char` is not found.

  ## Examples

      iex> buf = Minga.Buffer.Document.new("hello world")
      iex> Minga.Editing.Motion.Char.till_char_backward(buf, {0, 7}, "o")
      {0, 5}
  """
  @spec till_char_backward(Readable.t(), position(), String.t()) :: position()
  def till_char_backward(buf, pos, char), do: find_char(buf, pos, :T, char, 1, :initial)

  @doc """
  Tree-sitter-backed `%` matching is resolved by the editor command layer, which has the active parser buffer id.

  Pure motion callers keep the old arity as a no-op because there is no text-scanning fallback for grammar-less buffers.
  """
  @spec match_bracket(Readable.t(), position()) :: position()
  def match_bracket(_buf, pos), do: pos

  # ── Private helpers ──────────────────────────────────────────────────────────

  @spec search_target(
          String.t(),
          non_neg_integer(),
          direction(),
          String.t(),
          pos_integer(),
          search_kind()
        ) ::
          non_neg_integer() | nil
  defp search_target(text, col, direction, char, count, kind) do
    origin = search_origin(text, col, direction, count, kind)

    target =
      case direction do
        dir when dir in [:f, :t] -> find_forward_byte(text, char, origin, count, 0)
        dir when dir in [:F, :T] -> find_backward_byte(text, char, origin, count)
      end

    case target do
      nil -> nil
      byte_col -> stop_at(text, byte_col, direction)
    end
  end

  @spec search_origin(String.t(), non_neg_integer(), direction(), pos_integer(), search_kind()) ::
          non_neg_integer()
  defp search_origin(text, col, :t, 1, :repeat),
    do: Unicode.next_grapheme_byte_offset(text, col)

  defp search_origin(text, col, :T, 1, :repeat),
    do: Unicode.prev_grapheme_byte_offset(text, col)

  defp search_origin(_text, col, _direction, _count, _kind), do: col

  @spec stop_at(String.t(), non_neg_integer(), direction()) :: non_neg_integer()
  defp stop_at(text, target, :t), do: Unicode.prev_grapheme_byte_offset(text, target)
  defp stop_at(text, target, :T), do: Unicode.next_grapheme_byte_offset(text, target)
  defp stop_at(_text, target, _direction), do: target

  @spec find_forward_byte(String.t(), String.t(), integer(), pos_integer(), non_neg_integer()) ::
          non_neg_integer() | nil
  defp find_forward_byte(text, char, after_byte, count, current_byte) do
    case String.next_grapheme(text) do
      {g, rest} ->
        matched? = current_byte > after_byte and matches_target?(g, char)

        cond do
          matched? and count == 1 ->
            current_byte

          matched? ->
            find_forward_byte(rest, char, after_byte, count - 1, current_byte + byte_size(g))

          true ->
            find_forward_byte(rest, char, after_byte, count, current_byte + byte_size(g))
        end

      nil ->
        nil
    end
  end

  @spec find_backward_byte(String.t(), String.t(), non_neg_integer(), pos_integer()) ::
          non_neg_integer() | nil
  defp find_backward_byte(text, char, before_byte, count) do
    {matches, last_match} = count_before(text, char, before_byte, 0, 0, nil)

    cond do
      matches < count -> nil
      count == 1 -> last_match
      # Graphemes are scanned in text order. Convert the backward ordinal
      # into a forward ordinal without allocating a list of all matches.
      true -> find_forward_byte(text, char, -1, matches - count + 1, 0)
    end
  end

  @spec count_before(
          String.t(),
          String.t(),
          non_neg_integer(),
          non_neg_integer(),
          non_neg_integer(),
          non_neg_integer() | nil
        ) :: {non_neg_integer(), non_neg_integer() | nil}
  defp count_before(_text, _char, before_byte, current_byte, count, last_match)
       when current_byte >= before_byte,
       do: {count, last_match}

  defp count_before(text, char, before_byte, current_byte, count, last_match) do
    case String.next_grapheme(text) do
      {g, rest} ->
        next_byte = current_byte + byte_size(g)

        if matches_target?(g, char),
          do: count_before(rest, char, before_byte, next_byte, count + 1, current_byte),
          else: count_before(rest, char, before_byte, next_byte, count, last_match)

      nil ->
        {count, last_match}
    end
  end

  @spec matches_target?(String.t(), String.t()) :: boolean()
  defp matches_target?(grapheme, grapheme), do: true
  defp matches_target?(<<first::utf8, _::binary>>, <<first::utf8>>), do: true
  defp matches_target?(_grapheme, _char), do: false
end
