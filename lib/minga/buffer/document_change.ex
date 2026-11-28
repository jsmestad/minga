defmodule Minga.Buffer.DocumentChange do
  @moduledoc """
  Describes how one document became another as edit deltas.

  Undo, redo and other operations that install a whole new document know the result but not the edits that produced it. Their consumers (the parser, the renderer, language servers, a window's folds, decorations) can only follow an edit they are told about, and otherwise rebuild everything. This module recovers the edits.

  It first finds the smallest replaced byte range, widened so it never splits a UTF-8 code point. A change on one line is that range. A range over several lines is split into the regions of lines that differ, so text that did not change between two edited places is in no delta, and what is anchored there stays where it is.
  """

  alias Minga.Buffer.Document
  alias Minga.Buffer.EditDelta
  alias Minga.Buffer.Position
  alias Minga.Buffer.UndoPatch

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
        {:ok, deltas(old, new, span(old, start, byte_size(removed), byte_size(inserted)))}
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
        ) ::
          [EditDelta.t(), ...]
  defp deltas(old, new, {first, old_end, new_end}) do
    removed = Document.slice_byte_range(old, first, old_end - first)
    inserted = Document.slice_byte_range(new, first, new_end - first)

    if :binary.match(removed, "\n") == :nomatch and :binary.match(inserted, "\n") == :nomatch do
      [delta(old, first, removed, inserted)]
    else
      removed
      |> Document.new()
      |> UndoPatch.changes(Document.new(inserted))
      |> Enum.reduce([], fn patch, later ->
        {offset, region_removed, region_inserted} = UndoPatch.change(patch)
        [delta(old, first + offset, region_removed, region_inserted) | later]
      end)
    end
  end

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
