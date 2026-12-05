defmodule Minga.Buffer.DocumentChange do
  @moduledoc """
  Describes how one document became another as edit deltas.

  Undo, redo and other operations that install a whole new document know the result but not the edits that produced it. Their consumers (the parser, the renderer, language servers, a window's folds, decorations) can only follow an edit they are told about, and otherwise rebuild everything. This module recovers the edits.

  It first finds the smallest replaced byte range, widened so it never splits a UTF-8 code point. A change on one line, a pure insertion and a pure removal are that range. Any other range over several lines is split into the regions of lines that differ, so text that did not change between two edited places is in no delta, and what is anchored there stays where it is.

  ## Bounds

  Describing a change is only worth it while it is cheaper for consumers than a full resync, and finding the regions must not stall the buffer. A change is `:too_large` when:

  - its described text, replaced or inserted, is over the caller's byte limit: consumers keep inserted text;
  - more than 256 lines must be deleted or inserted to make it (a changed line counts twice). The line diff stops as soon as it passes that count, so its cost follows how much changed and not how far apart the changes are;
  - it has more than 64 regions: each region is one change event and one pass over the buffer's decorations;
  - the text between its first and its last changed byte is over 2 MiB and needs splitting: finding the regions reads every line in between, about 10 ms per 20,000 lines.

  ## A change and its reverse

  The regions of `describe(a, b, n)` and `describe(b, a, n)` are exact inverses, and the two calls make the same `:too_large` decision. A line diff can pair repeated lines differently in each direction, so the regions are always computed in one canonical direction and inverted when the change runs the other way. An undo therefore moves anchored things back along the path the edit moved them.
  """

  alias Minga.Buffer.CursorShift
  alias Minga.Buffer.Document
  alias Minga.Buffer.EditDelta
  alias Minga.Buffer.Position
  alias Minga.Buffer.UndoPatch
  alias Minga.Core.Diff

  @max_line_edits 256
  @max_regions 64
  @max_split_bytes 2 * 1024 * 1024

  @doc """
  Returns the deltas that turn `old` into `new`, in the order to apply them: the one nearest the end of the document first.

  Each delta's offsets and positions are valid in the document the deltas before it leave, as for any sequence of edits. Because they run from the end to the start, each also names the same place in `old`.

  Returns `:unchanged` when both hold the same bytes, and `:too_large` when the replaced or the inserted text is over `max_bytes`: consumers keep inserted text, and past that size a full resync costs them less than following the edits.
  If a change over the byte limit is an exact insertion or deletion of whole lines, `{:cursor_only, shift}` supplies its bounded geometry without a text delta.
  """
  @spec describe(Document.t(), Document.t(), pos_integer()) ::
          {:ok, [EditDelta.t(), ...]} | {:cursor_only, CursorShift.t()} | :unchanged | :too_large
  def describe(%Document{} = old, %Document{} = new, max_bytes)
      when is_integer(max_bytes) and max_bytes > 0 do
    {first, old_end, new_end} = raw_span = UndoPatch.changed_byte_span(old, new)

    if first == old_end and first == new_end do
      :unchanged
    else
      # The text delta may widen across a shared UTF-8 leading byte. Infer line
      # geometry from the exact splice before that widening turns it into a replacement.
      shift = whole_line_shift(old, new, raw_span)
      text_span = span(old, first, old_end - first, new_end - first)
      describe_span(old, new, text_span, max_bytes, shift)
    end
  end

  @spec describe_span(
          Document.t(),
          Document.t(),
          {non_neg_integer(), non_neg_integer(), non_neg_integer()},
          pos_integer(),
          CursorShift.t() | nil
        ) :: {:ok, [EditDelta.t(), ...]} | {:cursor_only, CursorShift.t()} | :too_large
  defp describe_span(_old, _new, {first, old_end, new_end}, max_bytes, %CursorShift{} = shift)
       when old_end - first > max_bytes or new_end - first > max_bytes,
       do: {:cursor_only, shift}

  defp describe_span(old, new, span, max_bytes, shift) do
    case deltas(old, new, span, max_bytes) do
      {:ok, [delta]} when shift != nil -> {:ok, [mark_whole_line_delta(delta, shift)]}
      result -> result
    end
  end

  @spec mark_whole_line_delta(EditDelta.t(), CursorShift.t()) :: EditDelta.t()
  defp mark_whole_line_delta(
         %EditDelta{old_end_position: {line, _}, new_end_position: {next_line, _}} = delta,
         %CursorShift{first_line: line, lines: lines}
       )
       when next_line - line == lines,
       do: EditDelta.mark_whole_line_splice(delta)

  defp mark_whole_line_delta(delta, _shift), do: delta

  # The minimal byte range may share an indent (or other prefix) with a surviving line.
  # Roll the boundaries back to the start of those lines only if the two prefixes agree.
  @spec whole_line_shift(
          Document.t(),
          Document.t(),
          {non_neg_integer(), non_neg_integer(), non_neg_integer()}
        ) :: CursorShift.t() | nil
  defp whole_line_shift(old, new, {first, old_end, new_end})
       when first == old_end or first == new_end do
    {start, col} = start_pos = Position.from_point(old, first)
    old_pos = if first == old_end, do: start_pos, else: Position.from_point(old, old_end)
    new_pos = if first == new_end, do: start_pos, else: Position.from_point(new, new_end)

    with {old_line, ^col} <- old_pos,
         {new_line, ^col} when old_line != new_line <- new_pos do
      if same_prefix?(old, old_end - col, new, new_end - col, col) do
        CursorShift.whole_lines({start, 0}, {old_line, 0}, {new_line, 0})
      end
    else
      _ -> nil
    end
  end

  defp whole_line_shift(_old, _new, _span), do: nil

  @spec same_prefix?(
          Document.t(),
          non_neg_integer(),
          Document.t(),
          non_neg_integer(),
          non_neg_integer()
        ) :: boolean()
  defp same_prefix?(_old, _left, _new, _right, 0), do: true

  defp same_prefix?(old, left, new, right, remaining) do
    count = min(remaining, 4_096)

    Document.slice_byte_range(old, left, count) == Document.slice_byte_range(new, right, count) and
      same_prefix?(old, left + count, new, right + count, remaining - count)
  end

  # The shared prefix and suffix are compared by byte, so either can end inside a code point the two documents
  # share only in part. The range grows left to that code point's first byte and right past its last.
  @spec span(Document.t(), non_neg_integer(), non_neg_integer(), non_neg_integer()) ::
          {non_neg_integer(), non_neg_integer(), non_neg_integer()}
  defp span(old, start, removed_size, inserted_size) do
    first = code_point_start(old, start)
    old_end = code_point_end(old, start + removed_size)
    grown = old_end - (start + removed_size)
    {first, old_end, start + inserted_size + grown}
  end

  @typep region :: {offset :: non_neg_integer(), removed :: binary(), inserted :: binary()}

  @spec deltas(
          Document.t(),
          Document.t(),
          {non_neg_integer(), non_neg_integer(), non_neg_integer()},
          pos_integer()
        ) :: {:ok, [EditDelta.t(), ...]} | :too_large
  defp deltas(old, new, {first, old_end, new_end}, max_bytes)
       when first == old_end or first == new_end do
    removed_size = old_end - first
    inserted_size = new_end - first

    if removed_size <= max_bytes and inserted_size <= max_bytes do
      inserted = Document.slice_byte_range(new, first, inserted_size)
      {:ok, [delta(old, first, removed_size, inserted)]}
    else
      :too_large
    end
  end

  defp deltas(old, new, {first, old_end, new_end} = span, max_bytes) do
    removed = Document.slice_byte_range(old, first, old_end - first)
    inserted = Document.slice_byte_range(new, first, new_end - first)

    cond do
      one_region?(removed, inserted) ->
        bounded([{0, removed, inserted}], old, first, max_bytes)

      byte_size(removed) > @max_split_bytes or byte_size(inserted) > @max_split_bytes ->
        :too_large

      true ->
        split(old, new, whole_lines(old, new, span), max_bytes)
    end
  end

  @spec split(
          Document.t(),
          Document.t(),
          {non_neg_integer(), non_neg_integer(), non_neg_integer()},
          pos_integer()
        ) :: {:ok, [EditDelta.t(), ...]} | :too_large
  defp split(old, new, {first, old_end, new_end}, max_bytes) do
    removed = Document.slice_byte_range(old, first, old_end - first)
    inserted = Document.slice_byte_range(new, first, new_end - first)

    with {:ok, regions} <- regions(removed, inserted) do
      bounded(regions, old, first, max_bytes)
    end
  end

  # A range on one line has nothing between its ends that did not change.
  @spec one_region?(binary(), binary()) :: boolean()
  defp one_region?(removed, inserted) do
    :binary.match(removed, "\n") == :nomatch and :binary.match(inserted, "\n") == :nomatch
  end

  @spec bounded([region(), ...], Document.t(), non_neg_integer(), pos_integer()) ::
          {:ok, [EditDelta.t(), ...]} | :too_large
  defp bounded(regions, old, first, max_bytes) do
    case within_bounds(regions, max_bytes) do
      :ok -> {:ok, Enum.map(regions, &region_delta(&1, old, first))}
      :too_large -> :too_large
    end
  end

  # Grows a range to whole lines, so the line diff sees the same lines in both texts. The text before the range
  # and the text after it are shared, so both ends grow by the same amount in each document. The end stays where it
  # is only when it starts a line in both; deciding from one document alone would differ by direction.
  @spec whole_lines(
          Document.t(),
          Document.t(),
          {non_neg_integer(), non_neg_integer(), non_neg_integer()}
        ) :: {non_neg_integer(), non_neg_integer(), non_neg_integer()}
  defp whole_lines(old, new, {first, old_end, new_end}) do
    {_line, column} = Position.from_point(old, first)

    grown =
      if line_start?(old, old_end) and line_start?(new, new_end),
        do: 0,
        else: next_line_start(old, old_end, Document.content_byte_size(old)) - old_end

    {first - column, old_end + grown, new_end + grown}
  end

  @spec line_start?(Document.t(), non_neg_integer()) :: boolean()
  defp line_start?(document, offset),
    do: match?({_line, 0}, Position.from_point(document, offset))

  @line_scan_bytes 4_096

  @spec next_line_start(Document.t(), non_neg_integer(), non_neg_integer()) :: non_neg_integer()
  defp next_line_start(_document, offset, size) when offset >= size, do: size

  defp next_line_start(document, offset, size) do
    count = min(@line_scan_bytes, size - offset)

    case :binary.match(Document.slice_byte_range(document, offset, count), "\n") do
      {at, 1} -> offset + at + 1
      :nomatch -> next_line_start(document, offset + count, size)
    end
  end

  @spec within_bounds([region()], pos_integer()) :: :ok | :too_large
  defp within_bounds(regions, max_bytes) do
    {count, removed, inserted} =
      Enum.reduce(regions, {0, 0, 0}, fn {_offset, there, here}, {count, removed, inserted} ->
        {count + 1, removed + byte_size(there), inserted + byte_size(here)}
      end)

    if count <= @max_regions and removed <= max_bytes and inserted <= max_bytes,
      do: :ok,
      else: :too_large
  end

  # The regions that turn `removed` into `inserted`, the one nearest the end first. The line diff runs from the
  # smaller fragment to the larger in term order, and is inverted when that is not the direction asked for, so both
  # directions agree.
  @spec regions(binary(), binary()) :: {:ok, [region(), ...]} | :too_large
  defp regions(removed, inserted) when removed <= inserted,
    do: diffed_regions({removed, lines(removed)}, {inserted, lines(inserted)})

  defp regions(removed, inserted) do
    with {:ok, regions} <- regions(inserted, removed) do
      {inverted, _shift} =
        regions
        |> Enum.reverse()
        |> Enum.reduce({[], 0}, fn {offset, there, here}, {later, shift} ->
          {[{offset + shift, here, there} | later], shift + byte_size(here) - byte_size(there)}
        end)

      {:ok, inverted}
    end
  end

  @typep indexed :: {binary(), {[binary()], tuple()}}

  @spec diffed_regions(indexed(), indexed()) :: {:ok, [region(), ...]} | :too_large
  defp diffed_regions({removed, {old_lines, old_starts}}, {inserted, {new_lines, new_starts}}) do
    case Diff.diff_lines_within(old_lines, new_lines, @max_line_edits) do
      {:ok, hunks} ->
        {:ok,
         Enum.reduce(hunks, [], fn hunk, later ->
           {from, size} = line_range(old_starts, hunk.old_start, hunk.old_count)
           {new_from, new_size} = line_range(new_starts, hunk.start_line, hunk.count)

           [
             {from, binary_part(removed, from, size), binary_part(inserted, new_from, new_size)}
             | later
           ]
         end)}

      :over_budget ->
        :too_large
    end
  end

  # A text's lines, each with its line break, and the byte offset each starts at, with the text's size last.
  @spec lines(binary()) :: {[binary()], tuple()}
  defp lines(text) do
    size = byte_size(text)
    after_breaks = for {at, 1} <- :binary.matches(text, "\n"), at + 1 < size, do: at + 1
    starts = [0 | after_breaks]

    {lines, _next_start} =
      starts
      |> Enum.reverse()
      |> Enum.reduce({[], size}, fn from, {lines, to} ->
        {[binary_part(text, from, to - from) | lines], from}
      end)

    {lines, List.to_tuple(Enum.reverse([size | Enum.reverse(starts)]))}
  end

  @spec line_range(tuple(), non_neg_integer(), non_neg_integer()) ::
          {non_neg_integer(), non_neg_integer()}
  defp line_range(starts, first, count) do
    from = elem(starts, first)
    {from, elem(starts, first + count) - from}
  end

  @spec region_delta({non_neg_integer(), binary(), binary()}, Document.t(), non_neg_integer()) ::
          EditDelta.t()
  defp region_delta({offset, removed, inserted}, old, first),
    do: delta(old, first + offset, byte_size(removed), inserted)

  # Everything before `start` is still the old text when this delta is applied, so its positions are read there.
  @spec delta(Document.t(), non_neg_integer(), non_neg_integer(), binary()) :: EditDelta.t()
  defp delta(old, start, removed_size, inserted) do
    start_position = Position.from_point(old, start)
    old_end = start + removed_size

    EditDelta.replacement(
      start,
      old_end,
      start_position,
      Position.from_point(old, old_end),
      inserted,
      position_after(start_position, inserted)
    )
  end

  @spec position_after(Position.t(), binary()) :: Position.t()
  defp position_after({line, column}, text) do
    case :binary.matches(text, "\n") do
      [] ->
        {line, column + byte_size(text)}

      breaks ->
        {count, last_break} =
          Enum.reduce(breaks, {0, 0}, fn {at, 1}, {count, _last} -> {count + 1, at} end)

        {line + count, byte_size(text) - last_break - 1}
    end
  end

  @spec code_point_start(Document.t(), non_neg_integer()) :: non_neg_integer()
  defp code_point_start(_document, 0), do: 0

  defp code_point_start(document, offset) do
    if offset < Document.content_byte_size(document) and continuation?(document, offset),
      do: code_point_start(document, offset - 1),
      else: offset
  end

  @spec code_point_end(Document.t(), non_neg_integer()) :: non_neg_integer()
  defp code_point_end(document, offset) do
    if offset < Document.content_byte_size(document) and continuation?(document, offset),
      do: code_point_end(document, offset + 1),
      else: offset
  end

  @spec continuation?(Document.t(), non_neg_integer()) :: boolean()
  defp continuation?(document, offset),
    do: Bitwise.band(Document.byte_at(document, offset), 0xC0) == 0x80
end
