defmodule Minga.Buffer.DocumentChange do
  @moduledoc """
  Describes how one document became another as edit deltas.

  Undo, redo and other operations that install a whole new document know the result but not the edits that produced it. Their consumers (the parser, the renderer, language servers, a window's folds, decorations) can only follow an edit they are told about, and otherwise rebuild everything. This module recovers the edits.

  It first finds the smallest replaced byte range, widened so it never splits a UTF-8 code point. A change on one line, a pure insertion and a pure removal are that range. Any other range over several lines is split into the regions of lines that differ, so text that did not change between two edited places is in no delta, and what is anchored there stays where it is.

  ## Bounds

  Describing a change is only worth it while it is cheaper for consumers than a full resync, and the split itself must not stall the buffer. A change is `:too_large` when the replaced or inserted text is over the caller's byte limit, or when a range that needs splitting holds more than 128 lines on both sides together. That also bounds the regions, each of which is one change event and one pass over the buffer's decorations: a region needs at least one changed line and one unchanged line after it, so there are at most about a third as many regions as lines.

  ## A change and its reverse

  The regions of `describe(a, b, n)` and `describe(b, a, n)` are exact inverses, and the two calls make the same `:too_large` decision. A line diff can pair repeated lines differently in each direction, so the regions are always computed in one canonical direction and inverted when the change runs the other way. An undo therefore moves anchored things back along the path the edit moved them.
  """

  alias Minga.Buffer.Document
  alias Minga.Buffer.EditDelta
  alias Minga.Buffer.Position
  alias Minga.Buffer.UndoPatch

  # The cost of a line diff grows with the square of its size on a reordered range: about a second for 1,000
  # reversed lines, and a few milliseconds at this size. Each region then costs one pass over the buffer's
  # decorations, and this many lines hold about 40 regions at most.
  @max_split_lines 128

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
        {:ok, Enum.map(regions(removed, inserted), &region_delta(&1, old, first))}
    end
  end

  # The regions that turn `removed` into `inserted`, as `{offset in removed, removed bytes, inserted bytes}`, the
  # one nearest the end first. They are computed from the smaller fragment to the larger in term order, and
  # inverted when that is not the direction asked for, so both directions agree.
  @spec regions(binary(), binary()) :: [{non_neg_integer(), binary(), binary()}, ...]
  defp regions(removed, inserted) when removed <= inserted do
    removed
    |> Document.new()
    |> UndoPatch.changes(Document.new(inserted))
    |> Enum.reduce([], fn patch, later -> [UndoPatch.change(patch) | later] end)
  end

  defp regions(removed, inserted) do
    {inverted, _shift} =
      inserted
      |> regions(removed)
      |> Enum.reverse()
      |> Enum.reduce({[], 0}, fn {offset, there, here}, {later, shift} ->
        {[{offset + shift, here, there} | later], shift + byte_size(here) - byte_size(there)}
      end)

    inverted
  end

  @spec region_delta({non_neg_integer(), binary(), binary()}, Document.t(), non_neg_integer()) ::
          EditDelta.t()
  defp region_delta({offset, removed, inserted}, old, first),
    do: delta(old, first + offset, removed, inserted)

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
