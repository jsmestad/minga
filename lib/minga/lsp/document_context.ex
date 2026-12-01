defmodule Minga.LSP.DocumentContext do
  @moduledoc """
  Identifies the exact client-side document representation used for an LSP request.

  Buffer revisions, buffer change sequences and LSP wire versions are independent counters. This value records their relationship without comparing their numbers. `buffer_sequence` is the buffer change sequence of the text the server held when it received the request; unlike the revision, it never repeats for a buffer.
  """

  @enforce_keys [
    :client,
    :buffer,
    :uri,
    :buffer_revision,
    :buffer_sequence,
    :lsp_version,
    :encoding
  ]
  defstruct [:client, :buffer, :uri, :buffer_revision, :buffer_sequence, :lsp_version, :encoding]

  @type t :: %__MODULE__{
          client: pid(),
          buffer: pid(),
          uri: String.t(),
          buffer_revision: non_neg_integer(),
          buffer_sequence: Minga.Buffer.ChangeLog.sequence(),
          lsp_version: pos_integer(),
          encoding: Minga.LSP.PositionEncoding.encoding()
        }
end
