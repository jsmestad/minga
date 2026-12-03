defmodule Minga.Buffer.Document do
  @moduledoc """
  A gap buffer implementation for text editing.

  The gap buffer stores text as two binaries: `before` contains all text
  before the cursor (in natural order), and `after` contains all text
  after the cursor (in natural order). The "gap" is the conceptual space
  between them where insertions happen in O(1).

  Moving the cursor shifts characters between the two binaries. This gives
  O(1) insertions and deletions at the cursor, and O(n) cursor movement
  (where n is the distance moved). For an interactive editor where the
  cursor moves incrementally, this is ideal.

  ## Byte-indexed positions

  All positions are zero-indexed `{line, byte_col}` tuples, where `byte_col`
  is the byte offset within the line. For ASCII content (the common case),
  byte offset equals grapheme index. For multi-byte UTF-8 characters,
  byte offset is larger (e.g., `é` = 2 bytes, emoji = 4+ bytes).

  This representation enables O(1) `binary_part` slicing throughout the
  editor and aligns with tree-sitter's byte-offset model.

  Use `grapheme_col/2` to convert a byte-indexed position to a display
  column for rendering.

  ## Examples

      iex> buf = Minga.Buffer.Document.new("hello\\nworld")
      iex> Minga.Buffer.Document.cursor(buf)
      {0, 0}
      iex> buf = Minga.Buffer.Document.insert_text(buf, "H")
      iex> Minga.Buffer.Document.content(buf)
      "Hhello\\nworld"
  """

  alias Minga.Buffer.{Cursor, Lines, Position, Selection}
  alias Minga.Core.Unicode

  @enforce_keys [:before, :after, :cursor_line, :cursor_col, :line_count, :line_offsets]
  defstruct [
    :before,
    :after,
    :cursor_line,
    :cursor_col,
    :line_count,
    :line_offsets,
    :append_anchor
  ]

  @typedoc """
  Cached line-start byte offsets.

  Clean: a tuple of line-start positions `{0, 6, 12, ...}`.
  Pending: `{:pending, starts_tuple, adjust_after_line, delta}` for
  deferred shift. Appended: `{:appended, base_tuple, tail_array}` for lines added at the end. `nil` when the cache needs a full rebuild. `Minga.Buffer.Lines` owns these forms; read the index through it.
  """
  @type line_offsets :: tuple() | nil

  @typedoc "A gap buffer instance."
  @type t :: %__MODULE__{
          before: String.t(),
          after: String.t(),
          cursor_line: non_neg_integer(),
          cursor_col: non_neg_integer(),
          line_count: pos_integer(),
          line_offsets: line_offsets(),
          append_anchor: non_neg_integer() | nil
        }

  @type position :: Position.t()

  @typedoc "A direction for cursor movement."
  @type direction :: :left | :right | :up | :down

  # ── Construction ──

  @doc """
  Creates a new gap buffer from a string. Cursor starts at `{0, 0}`.

  ## Examples

      iex> buf = Minga.Buffer.Document.new("hello")
      iex> Minga.Buffer.Document.content(buf)
      "hello"
      iex> Minga.Buffer.Document.cursor(buf)
      {0, 0}
  """
  @spec new(String.t()) :: t()
  def new(text \\ "") do
    line_starts = Lines.build_index(text)
    lc = tuple_size(line_starts)

    %__MODULE__{
      before: "",
      after: text,
      cursor_line: 0,
      cursor_col: 0,
      line_count: lc,
      line_offsets: line_starts
    }
  end

  @doc """
  Creates a gap buffer from a string with the cursor at exactly `position`.

  Unlike `move_to/2`, the cursor is not moved to a grapheme boundary, and the text is not segmented. Use it when an edit already knows where it leaves the cursor, such as the end of text it inserted, as `insert_text/2` does. `position` must name an existing line and a column within that line.

  ## Examples

      iex> buf = Minga.Buffer.Document.new_at("ab\\ncd", {1, 1})
      iex> Minga.Buffer.Document.cursor(buf)
      {1, 1}
      iex> Minga.Buffer.Document.content(buf)
      "ab\\ncd"
  """
  @spec new_at(String.t(), position()) :: t()
  def new_at(text, {line, col}) when is_binary(text) and line >= 0 and col >= 0 do
    line_starts = Lines.build_index(text)
    point = Lines.start(line_starts, line) + col

    %__MODULE__{
      before: binary_part(text, 0, point),
      after: binary_part(text, point, byte_size(text) - point),
      cursor_line: line,
      cursor_col: col,
      line_count: tuple_size(line_starts),
      line_offsets: line_starts
    }
  end

  # ── Queries ──

  @doc "Returns the full text content of the buffer."
  @spec content(t()) :: String.t()
  def content(%__MODULE__{before: before, after: after_}), do: before <> after_

  @doc """
  Returns true if the buffer contains no text.

  ## Examples

      iex> Minga.Buffer.Document.empty?(Minga.Buffer.Document.new(""))
      true
      iex> Minga.Buffer.Document.empty?(Minga.Buffer.Document.new("hi"))
      false
  """
  @spec empty?(t()) :: boolean()
  def empty?(%__MODULE__{before: "", after: ""}), do: true
  def empty?(%__MODULE__{}), do: false

  @doc """
  Returns the total number of lines in the buffer.

  An empty buffer counts as one line.

  ## Examples

      iex> buf = Minga.Buffer.Document.new("one\\ntwo\\nthree")
      iex> Minga.Buffer.Document.line_count(buf)
      3
      iex> Minga.Buffer.Document.line_count(Minga.Buffer.Document.new(""))
      1
  """
  @spec line_count(t()) :: pos_integer()
  def line_count(%__MODULE__{line_count: lc}), do: lc

  @doc "Returns the current cursor position as a `{line, byte_col}` tuple."
  @spec cursor(t()) :: position()
  def cursor(%__MODULE__{cursor_line: line, cursor_col: col}), do: {line, col}

  @doc "Returns the byte offset of the cursor in the full text."
  @spec cursor_offset(t()) :: non_neg_integer()
  def cursor_offset(%__MODULE__{before: before}), do: byte_size(before)

  @doc "Returns the total byte size of the document without materializing full content."
  @spec content_byte_size(t()) :: non_neg_integer()
  def content_byte_size(%__MODULE__{before: before, after: after_}) do
    Kernel.byte_size(before) + Kernel.byte_size(after_)
  end

  @doc "Returns true when the document's text ends with a newline, without materializing full content."
  @spec ends_with_newline?(t()) :: boolean()
  def ends_with_newline?(%__MODULE__{} = doc) do
    case content_byte_size(doc) do
      0 -> false
      size -> byte_at(doc, size - 1) == ?\n
    end
  end

  @doc "Returns one byte from the document without materializing full content."
  @spec byte_at(t(), non_neg_integer()) :: byte()
  def byte_at(%__MODULE__{before: before, after: after_} = doc, offset)
      when offset >= 0 do
    gap = Kernel.byte_size(before)
    do_byte_at(before, after_, offset, gap, content_byte_size(doc))
  end

  @doc "Returns a byte range from the document without materializing full content."
  @spec slice_byte_range(t(), non_neg_integer(), non_neg_integer()) :: binary()
  def slice_byte_range(%__MODULE__{} = doc, start_byte, byte_count)
      when start_byte >= 0 and byte_count >= 0 do
    :ok = validate_byte_range(start_byte, byte_count, content_byte_size(doc))
    do_slice_byte_range(doc, start_byte, byte_count)
  end

  # ── Mutations ──

  @doc """
  Inserts a multi-character string at the cursor position in a single
  binary operation. 

  ## Examples

      iex> buf = Minga.Buffer.Document.new("world")
      iex> buf = Minga.Buffer.Document.insert_text(buf, "hello ")
      iex> Minga.Buffer.Document.content(buf)
      "hello world"

      iex> buf = Minga.Buffer.Document.new("end")
      iex> buf = Minga.Buffer.Document.insert_text(buf, "line1\\nline2\\n")
      iex> Minga.Buffer.Document.content(buf)
      "line1\\nline2\\nend"
      iex> Minga.Buffer.Document.cursor(buf)
      {2, 0}
  """
  @spec insert_text(t(), String.t()) :: t()
  def insert_text(%__MODULE__{} = buf, ""), do: buf

  def insert_text(
        %__MODULE__{
          before: before,
          cursor_line: line,
          cursor_col: col,
          line_count: lc,
          line_offsets: ls
        } = mod,
        text
      ) do
    gap = byte_size(before)
    {new_line, new_col, new_lc} = compute_cursor_after_insert(line, col, lc, text)

    new_ls =
      case ls do
        nil -> nil
        _ -> Lines.update_after_insert(ls, line, gap, text)
      end

    %{
      mod
      | before: before <> text,
        cursor_line: new_line,
        cursor_col: new_col,
        line_count: new_lc,
        line_offsets: new_ls,
        append_anchor: nil
    }
  end

  @doc """
  Appends `text` at the end of the document without moving the gap.

  A cursor before the end keeps its position. A cursor at the end follows the appended text, as `insert_text/2` would place it, so a log reader at the bottom keeps seeing new entries. Either way the existing content is not copied into the other gap half.

  ## Examples

      iex> buf = Minga.Buffer.Document.new("first\\n")
      iex> buf = Minga.Buffer.Document.append_text(buf, "second\\n")
      iex> Minga.Buffer.Document.content(buf)
      "first\\nsecond\\n"
      iex> Minga.Buffer.Document.cursor(buf)
      {0, 0}
  """
  @spec append_text(t(), String.t()) :: t()
  def append_text(%__MODULE__{} = doc, ""), do: doc

  def append_text(
        %__MODULE__{
          before: before,
          after: "",
          cursor_line: line,
          cursor_col: col,
          line_count: lc,
          line_offsets: ls
        } = doc,
        text
      ) do
    {new_line, new_col, new_lc} = compute_cursor_after_insert(line, col, lc, text)

    %{
      doc
      | before: before <> text,
        cursor_line: new_line,
        cursor_col: new_col,
        line_count: new_lc,
        line_offsets: Lines.update_after_append(ls, byte_size(before), text),
        append_anchor: nil
    }
  end

  def append_text(%__MODULE__{after: after_, line_count: lc, line_offsets: ls} = doc, text) do
    end_byte = content_byte_size(doc)

    %{
      doc
      | after: after_ <> text,
        line_count: lc + Lines.break_count(text),
        line_offsets: Lines.update_after_append(ls, end_byte, text),
        append_anchor: nil
    }
  end

  @doc ~S"""
  Appends `text` at the end of the document and moves the cursor onto the last character of the result, wherever the cursor was.

  This is what a stream of command output needs: every chunk lands at the end and the cursor follows it, resting on a character as a Normal-mode cursor does. A result that ends with a line break holds the cursor at column 0 of the empty last line.

  The append anchor is a certified grapheme boundary in the final line, independent of the cursor. Appending segments from that boundary, not from the beginning of a growing line. Other text edits discard the anchor; the next chunk seeds it from the final line.

  ## Examples

      iex> doc = Minga.Buffer.Document.new("one\ntw")
      iex> doc = Minga.Buffer.Document.append_text_and_follow(doc, "o\nthree")
      iex> Minga.Buffer.Document.content(doc)
      "one\ntwo\nthree"
      iex> Minga.Buffer.Document.cursor(doc)
      {2, 4}
      iex> doc = Minga.Buffer.Document.append_text_and_follow(doc, "\n")
      iex> Minga.Buffer.Document.cursor(doc)
      {3, 0}
  """
  @spec append_text_and_follow(t(), String.t()) :: t()
  def append_text_and_follow(%__MODULE__{} = doc, ""), do: doc

  def append_text_and_follow(%__MODULE__{} = doc, text) when is_binary(text) do
    end_byte = content_byte_size(doc)
    {tail, anchor, line_start, line_count} = appended_final_line(doc, text, end_byte)
    {caret_in_tail, character_size, restart} = Unicode.final_append_character(tail)
    caret = anchor + caret_in_tail

    %{
      doc
      | before: append_prefix_at(doc, text, end_byte, caret),
        after: :binary.copy(binary_part(tail, caret_in_tail, character_size)),
        cursor_line: line_count - 1,
        cursor_col: caret - line_start,
        line_count: line_count,
        line_offsets: Lines.update_after_append(doc.line_offsets, end_byte, text),
        append_anchor: anchor + restart
    }
  end

  @spec appended_final_line(t(), binary(), non_neg_integer()) ::
          {binary(), non_neg_integer(), non_neg_integer(), pos_integer()}
  defp appended_final_line(doc, text, end_byte) do
    tail_size = Lines.last_line_width(text)

    if tail_size == byte_size(text) do
      line_start = Lines.start_of(doc, doc.line_count - 1)
      anchor = doc.append_anchor || line_start
      tail = slice_byte_range(doc, anchor, end_byte - anchor)
      {tail <> text, anchor, line_start, doc.line_count}
    else
      start_in_chunk = byte_size(text) - tail_size
      line_start = end_byte + start_in_chunk
      tail = binary_part(text, start_in_chunk, tail_size)
      {tail, line_start, line_start, doc.line_count + Lines.break_count(text)}
    end
  end

  @spec append_prefix_at(t(), binary(), non_neg_integer(), non_neg_integer()) :: binary()
  defp append_prefix_at(%__MODULE__{before: before, after: suffix}, text, end_byte, caret) do
    gap = byte_size(before)

    cond do
      caret == gap ->
        before

      caret > gap ->
        old_bytes = min(caret, end_byte) - gap
        new_bytes = max(0, caret - end_byte)
        before <> binary_part(suffix, 0, old_bytes) <> binary_part(text, 0, new_bytes)

      true ->
        binary_part(before, 0, caret)
    end
  end

  @doc """
  Deletes the character before the cursor (backspace).
  Returns the buffer unchanged if the cursor is at the beginning.

  ## Examples

      iex> buf = Minga.Buffer.Document.new("hello")
      iex> buf = Minga.Buffer.Document.move_to(buf, {0, 5})
      iex> buf = Minga.Buffer.Document.delete_before(buf)
      iex> Minga.Buffer.Document.content(buf)
      "hell"
  """
  @spec delete_before(t()) :: t()
  def delete_before(%__MODULE__{before: ""} = buf), do: buf

  def delete_before(
        %__MODULE__{
          before: before,
          cursor_line: line,
          cursor_col: _col,
          line_count: lc,
          line_offsets: ls
        } = buf
      ) do
    {new_before, removed} = Cursor.previous_character(before)
    newline? = removed in ["\n", "\r\n"]

    {new_line, new_col, new_lc} =
      if newline? do
        {line - 1, Lines.last_line_width(new_before), lc - 1}
      else
        {line, Lines.last_line_width(new_before), lc}
      end

    new_ls =
      case ls do
        nil -> nil
        _ -> Lines.update_after_delete_before(ls, line, byte_size(removed), newline?)
      end

    %{
      buf
      | before: new_before,
        cursor_line: new_line,
        cursor_col: new_col,
        line_count: new_lc,
        line_offsets: new_ls,
        append_anchor: nil
    }
  end

  @doc """
  Deletes the character at the cursor (delete forward).
  Returns the buffer unchanged if the cursor is at the end.
  """
  @spec delete_at(t()) :: t()
  def delete_at(%__MODULE__{after: ""} = buf), do: buf

  def delete_at(
        %__MODULE__{after: after_, cursor_line: line, line_count: lc, line_offsets: ls} =
          buf
      ) do
    case Cursor.next_character(after_) do
      {newline, rest} when newline in ["\n", "\r\n"] ->
        new_ls =
          case ls do
            nil -> nil
            _ -> Lines.update_after_delete_at(ls, line, byte_size(newline), true)
          end

        %{buf | after: rest, line_count: lc - 1, line_offsets: new_ls, append_anchor: nil}

      {grapheme, rest} ->
        new_ls =
          case ls do
            nil -> nil
            _ -> Lines.update_after_delete_at(ls, line, byte_size(grapheme), false)
          end

        %{buf | after: rest, line_offsets: new_ls, append_anchor: nil}

      nil ->
        buf
    end
  end

  @doc """
  Replaces the text of lines `first_line..last_line`, up to but not including the line break that ends `last_line`, with `replacement`.

  `replacement` must contain exactly `last_line - first_line` line breaks, so the line count is unchanged. Only the replaced span is copied when the cursor is at or before `first_line`'s start, and the line index is adjusted rather than rebuilt, so the cost follows the span and the line count rather than the document's size. The cursor ends at the end of the replaced span.
  """
  @spec replace_line_span(t(), non_neg_integer(), non_neg_integer(), String.t()) :: t()
  def replace_line_span(%__MODULE__{line_count: lc} = doc, first_line, last_line, replacement)
      when is_integer(first_line) and first_line >= 0 and is_integer(last_line) and
             last_line >= first_line and last_line < lc and is_binary(replacement) do
    breaks = :binary.matches(replacement, "\n")

    if length(breaks) != last_line - first_line do
      raise ArgumentError, "replacement must keep #{last_line - first_line} line breaks"
    end

    span_start = Lines.start_of(doc, first_line)

    span_end =
      if last_line + 1 < lc,
        do: Lines.start_of(doc, last_line + 1) - 1,
        else: content_byte_size(doc)

    {prefix, suffix} = split_around_span(doc, span_start, span_end)
    growth = byte_size(replacement) - (span_end - span_start)

    %{
      doc
      | before: prefix <> replacement,
        after: suffix,
        cursor_line: last_line,
        cursor_col: Lines.last_line_width(replacement),
        append_anchor: nil,
        line_offsets:
          Lines.update_after_span_replace(
            doc.line_offsets,
            first_line,
            last_line,
            span_start,
            breaks,
            growth
          )
    }
  end

  # Returns the text before `span_start` and after `span_end`, copying as
  # little as the gap position allows.
  @spec split_around_span(t(), non_neg_integer(), non_neg_integer()) :: {binary(), binary()}
  defp split_around_span(%__MODULE__{before: before, after: after_}, span_start, span_end) do
    gap = byte_size(before)

    cond do
      gap <= span_start ->
        skip = span_end - gap

        {before <> binary_part(after_, 0, span_start - gap),
         binary_part(after_, skip, byte_size(after_) - skip)}

      gap < span_end ->
        skip = span_end - gap
        {binary_part(before, 0, span_start), binary_part(after_, skip, byte_size(after_) - skip)}

      true ->
        {binary_part(before, 0, span_start),
         binary_part(before, span_end, gap - span_end) <> after_}
    end
  end

  # ── Range operations ──

  @doc """
  Returns the content between two positions **inclusive** on both ends.
  If the positions are reversed, they are normalised automatically.
  """
  @spec content_between_inclusive(t(), position(), position()) :: String.t()
  def content_between_inclusive(%__MODULE__{} = buf, from_pos, to_pos) do
    buf |> Selection.characterwise(from_pos, to_pos) |> then(&Selection.contents(buf, &1))
  end

  @doc """
  Returns the grapheme count between two positions **inclusive** on both ends.
  If the positions are reversed, they are normalised automatically.
  """
  @spec content_range_length(t(), position(), position()) :: non_neg_integer()
  def content_range_length(%__MODULE__{} = buf, from_pos, to_pos) do
    buf |> Selection.characterwise(from_pos, to_pos) |> then(&Selection.length(buf, &1))
  end

  @doc """
  Deletes the text between two positions **inclusive** on both ends.
  If the positions are reversed, they are normalised automatically.
  The cursor is placed at the earlier position.
  """
  @spec delete_range(t(), position(), position()) :: t()
  def delete_range(%__MODULE__{} = buf, from_pos, to_pos) do
    buf |> Selection.characterwise(from_pos, to_pos) |> then(&Selection.delete(buf, &1))
  end

  @doc """
  Deletes lines [start_line, end_line] inclusive from the buffer.

  The cursor is placed at the beginning of the line that now occupies
  the start position (or the last remaining line if fewer lines remain).
  """
  @spec delete_lines(t(), non_neg_integer(), non_neg_integer()) :: t()
  def delete_lines(%__MODULE__{} = buf, start_line, end_line)
      when start_line >= 0 and end_line >= 0 do
    buf |> Selection.linewise(start_line, end_line) |> then(&Selection.delete(buf, &1))
  end

  @doc """
  Removes the first `count` lines from the document without materializing the full content.

  Uses the existing line-offset index to find the prefix byte boundary,
  slices the gap buffer binaries with `binary_part` (O(1) sub-binary),
  and rebuilds the offset tuple from the resolved entries in O(remaining lines).

  The cursor is adjusted by subtracting `count` from the line number.
  When the cursor was within the removed prefix, it lands at `{0, 0}`.

  Returns the document unchanged when `count` is zero. Returns an empty
  document when `count` >= line_count.
  """
  @spec trim_leading_lines(t(), non_neg_integer()) :: t()
  def trim_leading_lines(%__MODULE__{} = doc, 0), do: doc

  def trim_leading_lines(%__MODULE__{line_count: lc}, count) when count >= lc do
    new("")
  end

  def trim_leading_lines(%__MODULE__{} = doc, count) when count > 0 do
    offsets = Lines.clean_starts(doc)
    trim_bytes = elem(offsets, count)
    gap = byte_size(doc.before)

    {new_before, new_after} =
      if trim_bytes <= gap do
        {binary_part(doc.before, trim_bytes, gap - trim_bytes), doc.after}
      else
        after_offset = trim_bytes - gap
        {"", binary_part(doc.after, after_offset, byte_size(doc.after) - after_offset)}
      end

    remaining = doc.line_count - count
    old_size = tuple_size(offsets)

    new_offsets =
      for i <- 0..(remaining - 1) do
        idx = i + count
        if idx < old_size, do: elem(offsets, idx) - trim_bytes, else: 0
      end
      |> List.to_tuple()

    {new_cursor_line, new_cursor_col} =
      if doc.cursor_line >= count do
        {doc.cursor_line - count, doc.cursor_col}
      else
        {0, 0}
      end

    %__MODULE__{
      before: new_before,
      after: new_after,
      cursor_line: new_cursor_line,
      cursor_col: new_cursor_col,
      line_count: remaining,
      line_offsets: new_offsets
    }
  end

  @doc false
  @spec replace_at_byte_range(t(), non_neg_integer(), non_neg_integer(), binary(), position()) ::
          t()
  def replace_at_byte_range(doc, start_byte, bytes_to_remove, text_to_insert, cursor_pos) do
    case splice_byte_range(doc, start_byte, bytes_to_remove, text_to_insert, cursor_pos) do
      {:ok, new_doc} ->
        new_doc

      {:error, :invalid_range} ->
        raise ArgumentError,
              "invalid byte range: start_byte=#{start_byte}, bytes_to_remove=#{bytes_to_remove}, content_size=#{content_byte_size(doc)}"

      {:error, :invalid_utf8} ->
        raise ArgumentError, "byte range replacement produced invalid UTF-8 content"
    end
  end

  @doc """
  Replaces `bytes_to_remove` bytes at `start_byte` with `text_to_insert` and places the cursor at `cursor_pos`.

  Returns `{:error, :invalid_range}` when the range is outside the content, and `{:error, :invalid_utf8}` when the resulting content would not be valid UTF-8. The fragments may split code points, as undo patches do, as long as the whole result is valid.
  """
  @spec splice_byte_range(t(), non_neg_integer(), non_neg_integer(), binary(), position()) ::
          {:ok, t()} | {:error, :invalid_range | :invalid_utf8}
  def splice_byte_range(
        %__MODULE__{} = doc,
        start_byte,
        bytes_to_remove,
        text_to_insert,
        cursor_pos
      )
      when is_integer(start_byte) and start_byte >= 0 and is_integer(bytes_to_remove) and
             bytes_to_remove >= 0 and is_binary(text_to_insert) do
    content = content(doc)
    content_size = byte_size(content)
    suffix_start = start_byte + bytes_to_remove

    if suffix_start <= content_size do
      prefix = binary_part(content, 0, start_byte)
      suffix = binary_part(content, suffix_start, content_size - suffix_start)
      new_content = prefix <> text_to_insert <> suffix

      if Unicode.valid_utf8?(new_content),
        do: {:ok, new_content |> new() |> move_to(cursor_pos)},
        else: {:error, :invalid_utf8}
    else
      {:error, :invalid_range}
    end
  end

  @doc """
  Returns the content and cursor position in a single call,
  avoiding separate content/1 + cursor/1 round-trips.
  """
  @spec content_and_cursor(t()) :: {String.t(), position()}
  def content_and_cursor(%__MODULE__{
        before: before,
        after: after_,
        cursor_line: line,
        cursor_col: col
      }) do
    {before <> after_, {line, col}}
  end

  # ── Private helpers ──

  @spec do_byte_at(binary(), binary(), non_neg_integer(), non_neg_integer(), non_neg_integer()) ::
          byte()
  defp do_byte_at(before, _after, offset, gap, _size) when offset < gap do
    :binary.at(before, offset)
  end

  defp do_byte_at(_before, after_, offset, gap, size) when offset < size do
    :binary.at(after_, offset - gap)
  end

  defp do_byte_at(_before, _after, offset, _gap, size) do
    raise ArgumentError, "byte offset out of bounds: offset=#{offset}, byte_size=#{size}"
  end

  @spec do_slice_byte_range(t(), non_neg_integer(), non_neg_integer()) :: binary()
  defp do_slice_byte_range(%__MODULE__{}, _start_byte, 0), do: ""

  defp do_slice_byte_range(%__MODULE__{before: before}, start_byte, byte_count)
       when start_byte + byte_count <= Kernel.byte_size(before) do
    binary_part(before, start_byte, byte_count)
  end

  defp do_slice_byte_range(%__MODULE__{before: before, after: after_}, start_byte, byte_count)
       when start_byte >= Kernel.byte_size(before) do
    binary_part(after_, start_byte - Kernel.byte_size(before), byte_count)
  end

  defp do_slice_byte_range(%__MODULE__{before: before, after: after_}, start_byte, byte_count) do
    before_count = Kernel.byte_size(before) - start_byte
    after_count = byte_count - before_count
    binary_part(before, start_byte, before_count) <> binary_part(after_, 0, after_count)
  end

  @spec validate_byte_range(non_neg_integer(), non_neg_integer(), non_neg_integer()) :: :ok
  defp validate_byte_range(start_byte, bytes_to_remove, content_size)
       when start_byte <= content_size and start_byte + bytes_to_remove <= content_size do
    :ok
  end

  defp validate_byte_range(start_byte, bytes_to_remove, content_size) do
    raise ArgumentError,
          "invalid byte range: start_byte=#{start_byte}, bytes_to_remove=#{bytes_to_remove}, content_size=#{content_size}"
  end

  # Computes new cursor position and line_count after inserting `text` at the current cursor.
  # Uses byte_size for column tracking.
  @spec compute_cursor_after_insert(
          non_neg_integer(),
          non_neg_integer(),
          pos_integer(),
          String.t()
        ) :: {non_neg_integer(), non_neg_integer(), pos_integer()}
  defp compute_cursor_after_insert(line, col, lc, text) do
    {new_line, new_col} = position_after_insert({line, col}, text)
    {new_line, new_col, lc + (new_line - line)}
  end

  @doc """
  Returns where the cursor lands after `insert_text/2` inserts `text` at `position`.

  ## Examples

      iex> Minga.Buffer.Document.position_after_insert({2, 3}, "ab")
      {2, 5}
      iex> Minga.Buffer.Document.position_after_insert({2, 3}, "a\\nbc")
      {3, 2}
  """
  @spec position_after_insert(position(), String.t()) :: position()
  def position_after_insert({line, col}, text) when is_binary(text) do
    case Lines.break_count(text) do
      0 -> {line, col + byte_size(text)}
      newline_count -> {line + newline_count, Lines.last_line_width(text)}
    end
  end

  @doc "Returns the position of the last selectable character on a line."
  @spec last_grapheme_byte_offset(String.t()) :: non_neg_integer()
  defdelegate last_grapheme_byte_offset(text), to: Position, as: :last_character_on_line

  @spec line_at(t(), non_neg_integer()) :: String.t() | nil
  defdelegate line_at(buf, line_num), to: Lines, as: :fetch

  @spec lines(t(), non_neg_integer(), non_neg_integer()) :: [String.t()]
  defdelegate lines(buf, start, count), to: Lines, as: :slice

  defdelegate move(buf, direction), to: Cursor, as: :move
  defdelegate move_to(buf, target), to: Cursor, as: :place

  defdelegate position_to_offset(buf, target), to: Position, as: :point_for
  defdelegate offset_to_position(doc, offset), to: Position, as: :from_point
  defdelegate grapheme_col(buf, value), to: Position, as: :display_column

  @spec content_on_lines(t(), non_neg_integer(), non_neg_integer()) :: String.t()
  defdelegate content_on_lines(buf, start_line, end_line), to: Selection, as: :line_contents

  defdelegate clear_line(buf, line_num), to: Selection
end

defimpl Minga.Editing.Text.Readable, for: Minga.Buffer.Document do
  @moduledoc false

  alias Minga.Buffer.{Document, Lines, Position}

  @spec content(Document.t()) :: String.t()
  def content(doc), do: Document.content(doc)

  @spec line_at(Document.t(), non_neg_integer()) :: String.t() | nil
  def line_at(doc, n), do: Lines.fetch(doc, n)

  @spec line_count(Document.t()) :: pos_integer()
  def line_count(doc), do: Document.line_count(doc)

  @spec offset_to_position(Document.t(), non_neg_integer()) :: Document.position()
  def offset_to_position(doc, offset), do: Position.from_point(doc, offset)
end
