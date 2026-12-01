defmodule Minga.LSP.DocumentSyncedEvent do
  @moduledoc """
  Payload for `:lsp_document_synced` events: a language server's copy of a buffer's document advanced.

  `Minga.LSP.Client` publishes one after every notification that changes the server's text for a document bound to a buffer: `textDocument/didOpen` (including an open queued until the server was ready, and the open a replacement client sends after a restart) and every `textDocument/didChange`. `context` names exactly the text the server now holds, by buffer change sequence and wire version, so a subscriber can ask the server about that text with `Minga.LSP.Client.request_semantic_tokens/1` and no further call.

  `semantic_token_legend` is the server's token legend, `{token_types, token_modifiers}`, or `nil` when the server offers no semantic tokens. It is fixed once the server is initialized; carrying it here spares a subscriber a synchronous call to learn it.
  """

  alias Minga.LSP.DocumentContext

  @enforce_keys [:context, :semantic_token_legend]
  defstruct [:context, :semantic_token_legend]

  @typedoc "A semantic token legend: the server's token type names and modifier names, in index order."
  @type legend :: {[String.t()], [String.t()]}

  @type t :: %__MODULE__{context: DocumentContext.t(), semantic_token_legend: legend() | nil}
end
