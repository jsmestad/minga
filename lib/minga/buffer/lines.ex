defmodule Minga.Buffer.Lines do
  @moduledoc """
  Presents document content as editor lines.

  This module owns line-oriented questions: fetching visible line text,
  taking line ranges, maintaining the cached line index, resolving document
  points to lines and line starts, and measuring how inserted text changes
  the current line.

  ## Line index representation

  The line index (`line_offsets` on `Document`) has four states:

  - **Clean tuple** `{0, 6, 12, ...}`: accurate line-start byte offsets.
  - **Pending delta** `{:pending, starts, adjust_after, delta}`: the tuple
    `starts` is stale; lines after `adjust_after` are shifted by `delta`.
    Queries apply the delta on the fly in O(1).
  - **Appended tail** `{:appended, base, tail}`: `base` is a clean tuple and `tail` is an `:array` holding the starts of the lines appended after it. Queries read either part without flushing.
  - **`nil`**: needs a full rebuild from content.

  Single-character inserts and deletes (the hot path) produce pending
  deltas in O(1). Newline insertion/deletion flushes the delta and
  splices entries, which is O(line_count) but rare relative to
  non-newline edits.

  ## Appending at the end

  A tuple cannot grow in place, so adding lines to a clean tuple copies every start: a stream of output that appends chunk after chunk would pay for the whole index on each chunk. `update_after_append/3` adds the new starts to the tail instead, which costs O(log lines) per line, and an append never moves a start that already exists, so the tail needs no delta.

  Only `update_after_append/3` creates or extends the appended form. It joins the tail into a clean tuple when the tail outgrows the base, so the base at least doubles each time and every start is copied a bounded number of times over the life of the stream. Every other update joins the tail first and continues from the clean tuple: an edit that is not an append at the end pays O(line_count) once, as a cross-line edit on a pending index does. Reads never join; `snapshot/1` builds a clean tuple for its caller without storing it.
  """

  alias Minga.Buffer.Document

  @type line_index :: non_neg_integer()
  @type line_count :: pos_integer()
  @type line_starts :: tuple()
  @type line_span :: {start :: non_neg_integer(), length :: non_neg_integer()}
  @type snapshot :: {line_starts(), String.t()}

  @typep tail :: :array.array(non_neg_integer())

  # What a query reads line starts from: a tuple with the pending shift applied to lines after
  # `adjust_after`, or a clean base followed by the appended tail.
  @typep index_view ::
           {line_starts(), adjust_after :: non_neg_integer(), delta :: integer()}
           | {:appended, line_starts(), tail()}

  # ── Line extraction (zero-copy from gap buffer halves) ──

  @doc "Returns the content of one editor line without its trailing newline."
  @spec fetch(Document.t(), line_index()) :: String.t() | nil

  def fetch(%Document{before: before, after: after_, line_offsets: ls}, line)
      when is_tuple(ls) and is_integer(elem(ls, 0)) and line >= 0 do
    text_size = byte_size(before) + byte_size(after_)

    case span(ls, line, text_size) do
      nil -> nil
      {start, length} -> extract_from_gap(before, after_, start, length)
    end
  end

  def fetch(
        %Document{
          before: before,
          after: after_,
          line_offsets: {:pending, starts, adjust_after, delta}
        },
        line
      )
      when line >= 0 do
    text_size = byte_size(before) + byte_size(after_)

    case adjusted_span(starts, line, text_size, adjust_after, delta) do
      nil -> nil
      {start, length} -> extract_from_gap(before, after_, start, length)
    end
  end

  def fetch(
        %Document{before: before, after: after_, line_offsets: {:appended, _base, _tail} = view},
        line
      )
      when line >= 0 do
    case view_span(view, line, byte_size(before) + byte_size(after_)) do
      nil -> nil
      {start, length} -> extract_from_gap(before, after_, start, length)
    end
  end

  def fetch(%Document{line_offsets: nil} = doc, line) when line >= 0 do
    {line_starts, text} = snapshot(doc)

    case span(line_starts, line, byte_size(text)) do
      nil -> nil
      {start, length} -> binary_part(text, start, length)
    end
  end

  @doc "Fetches existing lines by number without materializing unrequested lines."
  @spec fetch_many(Document.t(), [line_index()]) :: %{line_index() => String.t()}
  def fetch_many(%Document{}, []), do: %{}

  def fetch_many(%Document{before: before, after: after_} = doc, line_numbers) do
    view = index_view(doc)
    text_size = byte_size(before) + byte_size(after_)

    Enum.reduce(line_numbers, %{}, fn line, lines ->
      case view_span(view, line, text_size) do
        nil -> lines
        {start, length} -> Map.put(lines, line, extract_from_gap(before, after_, start, length))
      end
    end)
  end

  @doc "Returns up to `count` editor lines starting at `first_line`."
  @spec slice(Document.t(), line_index(), non_neg_integer()) :: [String.t()]

  def slice(
        %Document{before: before, after: after_, line_offsets: ls},
        first_line,
        count
      )
      when is_tuple(ls) and is_integer(elem(ls, 0)) and first_line >= 0 and count >= 0 do
    text_size = byte_size(before) + byte_size(after_)
    last_line = tuple_size(ls) - 1
    final_line = min(first_line + count - 1, last_line)

    if first_line > last_line do
      []
    else
      for line <- first_line..final_line do
        {start, length} = span(ls, line, text_size)
        extract_from_gap(before, after_, start, length)
      end
    end
  end

  def slice(
        %Document{
          before: before,
          after: after_,
          line_offsets: {:pending, starts, adjust_after, delta}
        },
        first_line,
        count
      )
      when first_line >= 0 and count >= 0 do
    text_size = byte_size(before) + byte_size(after_)
    last_line = tuple_size(starts) - 1
    final_line = min(first_line + count - 1, last_line)

    if first_line > last_line do
      []
    else
      for line <- first_line..final_line do
        {start, length} = adjusted_span(starts, line, text_size, adjust_after, delta)
        extract_from_gap(before, after_, start, length)
      end
    end
  end

  def slice(
        %Document{before: before, after: after_, line_offsets: {:appended, _base, _tail} = view},
        first_line,
        count
      )
      when first_line >= 0 and count >= 0 do
    text_size = byte_size(before) + byte_size(after_)
    last_line = view_total(view) - 1
    final_line = min(first_line + count - 1, last_line)

    if first_line > last_line do
      []
    else
      for line <- first_line..final_line do
        {start, length} = view_span(view, line, text_size)
        extract_from_gap(before, after_, start, length)
      end
    end
  end

  def slice(%Document{line_offsets: nil} = doc, first_line, count)
      when first_line >= 0 and count >= 0 do
    {line_starts, text} = snapshot(doc)
    text_size = byte_size(text)
    last_line = tuple_size(line_starts) - 1
    final_line = min(first_line + count - 1, last_line)

    if first_line > last_line do
      []
    else
      for line <- first_line..final_line do
        {start, length} = span(line_starts, line, text_size)
        binary_part(text, start, length)
      end
    end
  end

  @doc """
  Joins a line range up to a byte limit without copying unselected document content.

  The byte limit can split a multibyte character without changing the selected-line count.
  """
  @spec bounded_contents(Document.t(), line_index(), non_neg_integer(), non_neg_integer()) ::
          {String.t(), non_neg_integer(), line_count(), boolean()}
  def bounded_contents(
        %Document{before: before, after: after_} = document,
        first_line,
        count,
        max_bytes
      )
      when first_line >= 0 and count >= 0 and max_bytes >= 0 do
    view = index_view(document)
    total = view_total(view)
    selected_count = min(max(total - first_line, 0), count)

    if selected_count == 0 do
      {"", 0, total, true}
    else
      start_byte = view_offset(view, first_line)
      next_line = first_line + selected_count

      stop_byte =
        if next_line == total do
          byte_size(before) + byte_size(after_)
        else
          view_offset(view, next_line) - 1
        end

      wanted_bytes = stop_byte - start_byte
      accepted_bytes = min(wanted_bytes, max_bytes)
      content = extract_from_gap(before, after_, start_byte, accepted_bytes)
      {content, selected_count, total, accepted_bytes == wanted_bytes}
    end
  end

  @doc "Returns indexed document text so callers can answer multiple line questions without rebuilding the line index."
  @spec snapshot(Document.t()) :: snapshot()

  def snapshot(%Document{line_offsets: ls} = doc) when is_tuple(ls) and is_integer(elem(ls, 0)) do
    {ls, Document.content(doc)}
  end

  def snapshot(%Document{line_offsets: {:pending, starts, adjust_after, delta}} = doc) do
    {flush_to_tuple(starts, adjust_after, delta), Document.content(doc)}
  end

  def snapshot(%Document{line_offsets: {:appended, base, tail}} = doc) do
    {join_appended(base, tail), Document.content(doc)}
  end

  def snapshot(%Document{line_offsets: nil} = doc) do
    text = Document.content(doc)
    {build_index(text), text}
  end

  @doc """
  Returns the document's line starts as a clean tuple.

  A clean index is returned as it is. A pending or appended index is resolved for the caller in O(line_count) without being stored, and a missing index is built from the content.
  """
  @spec clean_starts(Document.t()) :: line_starts()
  def clean_starts(%Document{line_offsets: nil} = doc),
    do: doc |> Document.content() |> build_index()

  def clean_starts(%Document{line_offsets: ls}), do: ensure_clean(ls)

  # ── Line metrics ──

  @doc "Returns how many editor lines `text` occupies."
  @spec count(String.t()) :: line_count()
  def count(""), do: 1
  def count(text) when is_binary(text), do: break_count(text) + 1

  @doc "Returns how many line breaks appear in `text`."
  @spec break_count(String.t()) :: non_neg_integer()
  def break_count(text) when is_binary(text), do: length(:binary.matches(text, "\n"))

  @doc "Returns the cursor column at the end of the final line in `text`."
  @spec last_line_width(String.t()) :: non_neg_integer()
  def last_line_width(""), do: 0

  def last_line_width(text) do
    byte_size(text) - last_line_start(text)
  end

  # ── Index queries ──

  @doc "Returns the content span for one editor line."
  @spec span(line_starts(), line_index(), non_neg_integer()) :: line_span() | nil
  def span(line_starts, line, _text_size) when line > tuple_size(line_starts) - 1, do: nil

  def span(line_starts, line, text_size) when line == tuple_size(line_starts) - 1 do
    start = elem(line_starts, line)
    {start, text_size - start}
  end

  def span(line_starts, line, _text_size) do
    start = elem(line_starts, line)
    next_start = elem(line_starts, line + 1)
    {start, next_start - start - 1}
  end

  @doc """
  Returns the byte length of one existing editor line's content, against a line-indexed snapshot.

  A line's content ends before its terminator. For a CRLF terminator that is before the `\\r`, because `\\r\\n` is one character and LSP positions end the line there too, so a caret or an edit at the line end never splits the pair. A `\\r` that no `\\n` follows, such as one at the end of the final line, is content.
  """
  @spec content_length_in(snapshot(), line_index()) :: non_neg_integer()
  def content_length_in({line_starts, text}, line)
      when is_tuple(line_starts) and is_binary(text) and line < tuple_size(line_starts) do
    {start, length} = span(line_starts, line, byte_size(text))
    final_line? = line == tuple_size(line_starts) - 1

    if not final_line? and length > 0 and :binary.at(text, start + length - 1) == ?\r,
      do: length - 1,
      else: length
  end

  @doc "Returns the byte length of one existing editor line's content, with the CRLF rule of `content_length_in/2`."
  @spec content_length(Document.t(), line_index()) :: non_neg_integer()
  def content_length(%Document{} = doc, line) when is_integer(line) and line >= 0 do
    line_start = start_of(doc, line)

    if line + 1 < Document.line_count(doc) do
      length = start_of(doc, line + 1) - 1 - line_start

      if length > 0 and Document.byte_at(doc, line_start + length - 1) == ?\r,
        do: length - 1,
        else: length
    else
      Document.content_byte_size(doc) - line_start
    end
  end

  @doc "Returns the last editable text row of the document, not the caret position after its final separator."
  @spec last_text_line(Document.t()) :: line_index()
  def last_text_line(%Document{} = doc),
    do: last_text_line(Document.line_count(doc), Document.ends_with_newline?(doc))

  @doc "Returns the last physical text row, excluding the empty EOF position of a terminated file."
  @spec last_text_line(non_neg_integer(), boolean()) :: line_index()
  def last_text_line(line_count, true) when line_count > 1, do: line_count - 2
  def last_text_line(line_count, _ends_with_newline) when line_count > 0, do: line_count - 1
  def last_text_line(0, _ends_with_newline), do: 0

  @doc """
  Returns the separator to use when inserting a line at an existing line.

  Use that line's terminator, or the preceding terminator for the final
  unterminated line. A document without any terminators defaults to LF.
  """
  @spec separator_for_insert(Document.t(), line_index()) :: String.t()
  def separator_for_insert(%Document{} = doc, line) do
    # The following line starts immediately after the current terminator.
    # On the final line, that start instead identifies the preceding terminator.
    next_start = start_of(doc, line + 1)

    if next_start >= 2 and Document.byte_at(doc, next_start - 2) == ?\r,
      do: "\r\n",
      else: "\n"
  end

  @doc "Returns where one editor line starts in the document text."
  @spec start(line_starts(), line_index()) :: non_neg_integer()
  def start(line_starts, line) when is_tuple(line_starts) and line >= 0 do
    elem(line_starts, line)
  end

  @doc """
  Returns the line containing document point `point` and the point where that line starts.

  A terminating newline belongs to the line it ends. Points past the end of the document
  resolve to the final line. Clean, pending and appended indexes are searched in O(log lines)
  without flushing the index or copying content.
  """
  @spec containing(Document.t(), non_neg_integer()) :: {line_index(), non_neg_integer()}
  def containing(%Document{} = doc, point) when is_integer(point) and point >= 0 do
    view = index_view(doc)
    line = search_containing(view, point, 0, view_total(view) - 1)
    {line, view_offset(view, line)}
  end

  @doc """
  Returns the document point where `line` starts.

  Lines past the final line resolve to the final line's start. Clean and pending indexes are
  answered in O(1) and an appended index in O(log lines), without flushing the index or copying content.
  """
  @spec start_of(Document.t(), line_index()) :: non_neg_integer()
  def start_of(%Document{} = doc, line) when is_integer(line) and line >= 0 do
    view = index_view(doc)
    view_offset(view, min(line, view_total(view) - 1))
  end

  # ── Index construction and incremental update ──

  @doc "Builds a line-start index from a complete text."
  @spec build_index(String.t()) :: line_starts()
  def build_index(text) do
    newline_positions = :binary.matches(text, "\n")

    [0 | Enum.map(newline_positions, fn {pos, _len} -> pos + 1 end)]
    |> List.to_tuple()
  end

  @doc "Applies the pending delta to produce a clean tuple."
  @spec flush_to_tuple(line_starts(), non_neg_integer(), integer()) :: line_starts()
  def flush_to_tuple(starts, adjust_after, delta) do
    total = tuple_size(starts)

    for i <- 0..(total - 1) do
      raw = elem(starts, i)
      if i > adjust_after, do: raw + delta, else: raw
    end
    |> List.to_tuple()
  end

  @doc "Updates line_offsets after inserting `text` at the cursor. O(1) when text has no newlines."
  @spec update_after_insert(
          Document.line_offsets(),
          non_neg_integer(),
          non_neg_integer(),
          String.t()
        ) ::
          Document.line_offsets()
  def update_after_insert(nil, _cursor_line, _gap, _text), do: nil

  def update_after_insert(ls, cursor_line, gap, text) do
    case :binary.match(text, "\n") do
      :nomatch ->
        accumulate_delta(ls, cursor_line, byte_size(text))

      _ ->
        clean = ensure_clean(ls)
        splice_newline_insert(clean, cursor_line, gap, text)
    end
  end

  @doc """
  Updates line_offsets after `text` is added at the end of the document, where the content was `end_byte` bytes long.

  Nothing that already has a start moves, so text without a line break leaves every form of the index as it is. New lines go to the appended tail: O(log lines) for each new line, and O(line_count) on the appends where the tail outgrows its base and is joined into a clean tuple, which is a bounded number of copies per line over a stream of appends.
  """
  @spec update_after_append(Document.line_offsets(), non_neg_integer(), String.t()) ::
          Document.line_offsets()
  def update_after_append(nil, _end_byte, _text), do: nil

  def update_after_append(ls, end_byte, text) do
    case :binary.matches(text, "\n") do
      [] -> ls
      breaks -> append_starts(ls, Enum.map(breaks, fn {pos, _len} -> end_byte + pos + 1 end))
    end
  end

  @doc """
  Updates line_offsets after the text of lines `first_line..last_line` is replaced in place by text with the same number of line breaks.

  `span_start` is where `first_line` starts, `breaks` are the `:binary.matches/2` line-break positions inside the replacement, and `growth` is the replacement's byte size minus the replaced span's. O(1) for a single line, as for an insert; O(line_count) otherwise.
  """
  @spec update_after_span_replace(
          Document.line_offsets(),
          line_index(),
          line_index(),
          non_neg_integer(),
          [{non_neg_integer(), pos_integer()}],
          integer()
        ) :: Document.line_offsets()
  def update_after_span_replace(nil, _first_line, _last_line, _span_start, _breaks, _growth),
    do: nil

  def update_after_span_replace(ls, line, line, _span_start, [], growth),
    do: accumulate_delta(ls, line, growth)

  def update_after_span_replace(ls, first_line, last_line, span_start, breaks, growth) do
    starts = ensure_clean(ls)
    total = tuple_size(starts)
    kept = for i <- 0..first_line, do: elem(starts, i)
    inner = Enum.map(breaks, fn {pos, _len} -> span_start + pos + 1 end)
    shifted = for i <- (last_line + 1)..(total - 1)//1, do: elem(starts, i) + growth
    List.to_tuple(kept ++ inner ++ shifted)
  end

  @doc "Updates line_offsets after deleting one character before the cursor."
  @spec update_after_delete_before(
          Document.line_offsets(),
          non_neg_integer(),
          non_neg_integer(),
          boolean()
        ) ::
          Document.line_offsets()
  def update_after_delete_before(nil, _cursor_line, _char_size, _newline?), do: nil

  def update_after_delete_before(ls, cursor_line, char_size, newline?) do
    if newline? do
      clean = ensure_clean(ls)
      remove_and_shift(clean, cursor_line, char_size)
    else
      accumulate_delta(ls, cursor_line, -char_size)
    end
  end

  @doc "Updates line_offsets after deleting one character at the cursor (forward delete)."
  @spec update_after_delete_at(
          Document.line_offsets(),
          non_neg_integer(),
          non_neg_integer(),
          boolean()
        ) ::
          Document.line_offsets()
  def update_after_delete_at(nil, _cursor_line, _char_size, _newline?), do: nil

  def update_after_delete_at(ls, cursor_line, char_size, newline?) do
    if newline? do
      clean = ensure_clean(ls)
      remove_and_shift(clean, cursor_line + 1, char_size)
    else
      accumulate_delta(ls, cursor_line, -char_size)
    end
  end

  # ── Private helpers ──

  @spec extract_from_gap(String.t(), String.t(), non_neg_integer(), non_neg_integer()) ::
          String.t()
  defp extract_from_gap(before, after_, start, length) do
    gap = byte_size(before)
    line_end = start + length

    case {start >= gap, line_end <= gap} do
      {_, true} ->
        before |> binary_part(start, length) |> :binary.copy()

      {true, _} ->
        after_ |> binary_part(start - gap, length) |> :binary.copy()

      _ ->
        before_len = gap - start
        binary_part(before, start, before_len) <> binary_part(after_, 0, length - before_len)
    end
  end

  @spec adjusted_span(
          line_starts(),
          line_index(),
          non_neg_integer(),
          non_neg_integer(),
          integer()
        ) ::
          line_span() | nil
  defp adjusted_span(starts, line, _text_size, _adjust_after, _delta)
       when line > tuple_size(starts) - 1,
       do: nil

  defp adjusted_span(starts, line, text_size, adjust_after, delta)
       when line == tuple_size(starts) - 1 do
    start = adjusted_offset(starts, line, adjust_after, delta)
    {start, text_size - start}
  end

  defp adjusted_span(starts, line, _text_size, adjust_after, delta) do
    start = adjusted_offset(starts, line, adjust_after, delta)
    next = adjusted_offset(starts, line + 1, adjust_after, delta)
    {start, next - start - 1}
  end

  @spec adjusted_offset(line_starts(), line_index(), non_neg_integer(), integer()) ::
          non_neg_integer()
  defp adjusted_offset(starts, line, adjust_after, delta) do
    raw = elem(starts, line)
    if line > adjust_after, do: raw + delta, else: raw
  end

  @spec index_view(Document.t()) :: index_view()
  defp index_view(%Document{line_offsets: {:pending, starts, adjust_after, delta}}),
    do: {starts, adjust_after, delta}

  defp index_view(%Document{line_offsets: {:appended, _base, _tail} = view}), do: view

  defp index_view(%Document{line_offsets: starts})
       when is_tuple(starts) and is_integer(elem(starts, 0)),
       do: {starts, tuple_size(starts) - 1, 0}

  defp index_view(%Document{line_offsets: nil} = doc) do
    starts = doc |> Document.content() |> build_index()
    {starts, tuple_size(starts) - 1, 0}
  end

  @spec view_total(index_view()) :: line_count()
  defp view_total({:appended, base, tail}), do: tuple_size(base) + :array.size(tail)
  defp view_total({starts, _adjust_after, _delta}), do: tuple_size(starts)

  @spec view_offset(index_view(), line_index()) :: non_neg_integer()
  defp view_offset({:appended, base, tail}, line) do
    base_size = tuple_size(base)
    if line < base_size, do: elem(base, line), else: :array.get(line - base_size, tail)
  end

  defp view_offset({starts, adjust_after, delta}, line),
    do: adjusted_offset(starts, line, adjust_after, delta)

  @spec view_span(index_view(), line_index(), non_neg_integer()) :: line_span() | nil
  defp view_span(view, line, text_size) do
    last_line = view_total(view) - 1

    cond do
      line > last_line ->
        nil

      line == last_line ->
        start = view_offset(view, line)
        {start, text_size - start}

      true ->
        start = view_offset(view, line)
        {start, view_offset(view, line + 1) - start - 1}
    end
  end

  # Finds the greatest line whose start is at or before `point`. The upper
  # midpoint guarantees progress when `low` moves up to `mid`.
  @spec search_containing(index_view(), non_neg_integer(), line_index(), line_index()) ::
          line_index()
  defp search_containing(_view, _point, low, low), do: low

  defp search_containing(view, point, low, high) do
    mid = div(low + high + 1, 2)

    if view_offset(view, mid) <= point,
      do: search_containing(view, point, mid, high),
      else: search_containing(view, point, low, mid - 1)
  end

  @spec accumulate_delta(Document.line_offsets(), non_neg_integer(), integer()) ::
          Document.line_offsets()
  defp accumulate_delta({:pending, starts, adjust_after, delta}, line, new_delta)
       when adjust_after == line do
    {:pending, starts, adjust_after, delta + new_delta}
  end

  # Edits on a different line than the pending delta require a flush because
  # a single {adjust_after, delta} pair can't represent two independent shifts.
  # This is O(line_count) but only triggers when the cursor crosses lines
  # during editing, not on cursor movement alone.
  defp accumulate_delta({:pending, starts, adjust_after, delta}, line, new_delta) do
    clean = flush_to_tuple(starts, adjust_after, delta)
    {:pending, clean, line, new_delta}
  end

  # An edit that is not an append at the end ends the appended form: join once, then defer the shift.
  defp accumulate_delta({:appended, base, tail}, line, new_delta),
    do: {:pending, join_appended(base, tail), line, new_delta}

  defp accumulate_delta(starts, line, new_delta)
       when is_tuple(starts) and is_integer(elem(starts, 0)) do
    {:pending, starts, line, new_delta}
  end

  @spec ensure_clean(Document.line_offsets()) :: line_starts()
  defp ensure_clean({:pending, starts, adjust_after, delta}) do
    flush_to_tuple(starts, adjust_after, delta)
  end

  defp ensure_clean({:appended, base, tail}), do: join_appended(base, tail)

  defp ensure_clean(starts) when is_tuple(starts) and is_integer(elem(starts, 0)), do: starts

  @spec append_starts(Document.line_offsets(), [non_neg_integer(), ...]) ::
          Document.line_offsets()
  defp append_starts({:appended, base, tail}, new_starts) do
    tail =
      Enum.reduce(new_starts, tail, fn start, tail ->
        :array.set(:array.size(tail), start, tail)
      end)

    # The base at least doubles on each join, so a start is copied a bounded number of times.
    if :array.size(tail) > tuple_size(base),
      do: join_appended(base, tail),
      else: {:appended, base, tail}
  end

  defp append_starts({:pending, starts, adjust_after, delta}, new_starts),
    do: append_starts(flush_to_tuple(starts, adjust_after, delta), new_starts)

  defp append_starts(starts, new_starts) when is_tuple(starts) and is_integer(elem(starts, 0)),
    do: append_starts({:appended, starts, :array.new()}, new_starts)

  @spec join_appended(line_starts(), tail()) :: line_starts()
  defp join_appended(base, tail),
    do: List.to_tuple(Tuple.to_list(base) ++ :array.to_list(tail))

  @spec splice_newline_insert(line_starts(), non_neg_integer(), non_neg_integer(), String.t()) ::
          line_starts()
  defp splice_newline_insert(starts, cursor_line, gap, text) do
    text_size = byte_size(text)
    newline_positions = :binary.matches(text, "\n")
    total = tuple_size(starts)
    new_entries = Enum.map(newline_positions, fn {pos, _len} -> gap + pos + 1 end)

    kept = for i <- 0..cursor_line, do: elem(starts, i)

    shifted =
      if cursor_line + 1 < total do
        for i <- (cursor_line + 1)..(total - 1), do: elem(starts, i) + text_size
      else
        []
      end

    (kept ++ new_entries ++ shifted) |> List.to_tuple()
  end

  @spec remove_and_shift(line_starts(), pos_integer(), non_neg_integer()) :: line_starts()
  defp remove_and_shift(starts, remove_line, char_size) when remove_line >= 1 do
    total = tuple_size(starts)
    kept = for i <- 0..(remove_line - 1)//1, do: elem(starts, i)

    shifted =
      if remove_line + 1 < total do
        for i <- (remove_line + 1)..(total - 1), do: elem(starts, i) - char_size
      else
        []
      end

    (kept ++ shifted) |> List.to_tuple()
  end

  @spec last_line_start(String.t()) :: non_neg_integer()
  defp last_line_start(text) do
    text_size = byte_size(text)

    if text_size > 0 and :binary.last(text) == ?\n,
      do: text_size,
      else: last_line_start(text, text_size)
  end

  @spec last_line_start(String.t(), non_neg_integer()) :: non_neg_integer()
  defp last_line_start(_text, 0), do: 0

  defp last_line_start(text, stop) do
    start = max(stop - 4096, 0)

    case :binary.matches(text, "\n", scope: {start, stop - start}) do
      [] -> last_line_start(text, start)
      matches -> elem(List.last(matches), 0) + 1
    end
  end
end
