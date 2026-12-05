defmodule Minga.Test.ReadableDocument do
  @moduledoc """
  Exposes a document through Readable without its concrete gap-buffer type.

  Text-object tests use this adapter to exercise the general line-based lookup.
  """
  @enforce_keys [:document]
  defstruct [:document]

  @type t :: %__MODULE__{document: Minga.Buffer.Document.t()}
end

defimpl Minga.Editing.Text.Readable, for: Minga.Test.ReadableDocument do
  @moduledoc false

  alias Minga.Editing.Text.Readable
  alias Minga.Test.ReadableDocument

  @spec content(ReadableDocument.t()) :: String.t()
  def content(%{document: doc}), do: Readable.content(doc)

  @spec line_at(ReadableDocument.t(), non_neg_integer()) :: String.t() | nil
  def line_at(%{document: doc}, line), do: Readable.line_at(doc, line)

  @spec line_count(ReadableDocument.t()) :: pos_integer()
  def line_count(%{document: doc}), do: Readable.line_count(doc)

  @spec offset_to_position(ReadableDocument.t(), non_neg_integer()) :: Readable.position()
  def offset_to_position(%{document: doc}, offset), do: Readable.offset_to_position(doc, offset)
end
