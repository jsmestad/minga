defmodule Minga.Buffer.DocumentChange do
  @moduledoc """
  Describes how one document became another as edit deltas.

  Undo, redo and other operations that install a whole new document know the result but not the edits that produced it. Their consumers (the parser, the renderer, language servers, a window's folds, decorations) can only follow an edit they are told about, and otherwise rebuild everything. This module recovers the edits.

  It first finds the smallest replaced byte range, widened so it never splits a UTF-8 code point. A change on one line, a pure insertion and a pure removal are that range. Any other range over several lines is split into the regions of lines that differ, so text that did not change between two edited places is in no delta, and what is anchored there stays where it is.

  ## Bounds

  Describing a change is only worth it while it is cheaper for consumers than a full resync, and the split itself must not stall the buffer. A change is `:too_large` when the replaced or inserted text is over the caller's byte limit, when a range that needs splitting holds more than 2,000 lines on both sides together, or when it splits into more than 64 regions: each region is one change event and one pass over the buffer's decorations.
  """

  alias Minga.Buffer.Document
  alias Minga.Buffer.EditDelta
  alias Minga.Buffer.Position
  alias Minga.Buffer.UndoPatch

  # A line diff of this many lines costs a few milliseconds; its cost grows faster than its size.
  @max_split_lines 2_000
  @max_regions 64

  @doc """
  Returns the deltas that turn `old` into `new`, in the order to apply them: the one nearest the end of the document first.

  Each delta's offsets and positions are valid in the document the deltas before it leave, as for any sequence of edits. Because they run from the end to the start, each also names the same place in `old`.

  Returns `:unchanged` when both hold the same bytes, and `:too_large` when the replaced or the inserted text is over `max_bytes`: consumers keep inserted text, and past that size a full resync costs them less than following the edits.
  """
  @spec describe(Document.t(), Document.t(), pos_integer()) ::
          {:ok, [EditDelta.t(), ...]} | :unchanged | :too_large
  def describe(%Document{} = old, %Document{} = new, max_bytes)
      when is_integer(max_bytes) and max_bytes > 0 do
    {start, removed, inserted} = old |> UndoPatch.from_documents(new) |> UndoPatch.change()

    cond do
      removed == "" and inserted == "" ->
        :unchanged

      byte_size(removed) > max_bytes or byte_size(inserted) > max_bytes ->
        :too_large

      true ->
        deltas(old, new, span(old, start, byte_size(removed), byte_size(inserted)))
    end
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

  @spec deltas(
          Document.t(),
          Document.t(),
          {non_neg_integer(), non_neg_integer(), non_neg_integer()}
        ) :: {:ok, [EditDelta.t(), ...]} | :too_large
  defp deltas(old, new, {first, old_end, new_end}) do
    removed = Document.slice_byte_range(old, first, old_end - first)
    inserted = Document.slice_byte_range(new, first, new_end - first)
    lines = line_breaks(removed) + line_breaks(inserted)

    cond do
      # Nothing lies between the ends of such a range that did not change.
      removed == "" or inserted == "" or lines == 0 ->
        {:ok, [delta(old, first, removed, inserted)]}

      lines > @max_split_lines ->
        :too_large

      true ->
        removed
        |> Document.new()
        |> UndoPatch.changes(Document.new(inserted))
        |> region_deltas(old, first)
    end
  end

  @spec region_deltas([UndoPatch.t()], Document.t(), non_neg_integer()) ::
          {:ok, [EditDelta.t(), ...]} | :too_large
  defp region_deltas(patches, old, first) do
    case Enum.split(patches, @max_regions) do
      {regions, []} ->
        {:ok,
         Enum.reduce(regions, [], fn patch, later ->
           {offset, removed, inserted} = UndoPatch.change(patch)
           [delta(old, first + offset, removed, inserted) | later]
         end)}

      {_regions, [_ | _]} ->
        :too_large
    end
  end

  @spec line_breaks(binary()) :: non_neg_integer()
  defp line_breaks(text), do: length(:binary.matches(text, "\n"))

  # Everything before `start` is still the old text when this delta is applied, so its positions are read there.
  @spec delta(Document.t(), non_neg_integer(), binary(), binary()) :: EditDelta.t()
  defp delta(old, start, removed, inserted) do
    start_position = Position.from_point(old, start)
    old_end = start + byte_size(removed)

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
