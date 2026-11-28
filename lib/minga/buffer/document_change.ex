defmodule Minga.Buffer.DocumentChange do
  @moduledoc """
  Describes how one document became another as a single edit delta.

  Undo, redo and other operations that install a whole new document know the result but not the edit that produced it. Their consumers (the parser, the renderer, language servers, a window's folds) can only follow an edit they are told about, and otherwise rebuild everything. This module recovers the edit: the smallest replaced byte range, widened so it never splits a UTF-8 code point.

  One undo usually changes one place, and then the delta is exact. A change in several places becomes one delta that spans them, which is still correct: it replaces the text from the first changed byte to the last.
  """

  alias Minga.Buffer.Document
  alias Minga.Buffer.EditDelta
  alias Minga.Buffer.Position
  alias Minga.Buffer.UndoPatch

  @doc """
  Returns the delta that turns `old` into `new`.

  Returns `:unchanged` when both hold the same bytes, and `:too_large` when the replaced or the inserted text is over `max_bytes`: consumers keep inserted text, and past that size a full resync costs them less than following the edit.
  """
  @spec describe(Document.t(), Document.t(), pos_integer()) ::
          {:ok, EditDelta.t()} | :unchanged | :too_large
  def describe(%Document{} = old, %Document{} = new, max_bytes)
      when is_integer(max_bytes) and max_bytes > 0 do
    {start, removed, inserted} = old |> UndoPatch.from_documents(new) |> UndoPatch.change()

    cond do
      removed == "" and inserted == "" ->
        :unchanged

      byte_size(removed) > max_bytes or byte_size(inserted) > max_bytes ->
        :too_large

      true ->
        {:ok, delta(old, new, start, byte_size(removed), byte_size(inserted))}
    end
  end

  # The shared prefix and suffix are compared by byte, so either can end inside a code point the two documents
  # share only in part. The range grows left to that code point's first byte and right past its last.
  @spec delta(Document.t(), Document.t(), non_neg_integer(), non_neg_integer(), non_neg_integer()) ::
          EditDelta.t()
  defp delta(old, new, start, removed_size, inserted_size) do
    first = code_point_start(old, start)
    old_end = code_point_end(old, start + removed_size)
    grown = old_end - (start + removed_size)
    new_end = start + inserted_size + grown

    EditDelta.replacement(
      first,
      old_end,
      Position.from_point(old, first),
      Position.from_point(old, old_end),
      Document.slice_byte_range(new, first, new_end - first),
      Position.from_point(new, new_end)
    )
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
