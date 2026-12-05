defmodule Minga.LSP.DocumentContext do
  @moduledoc """
  Identifies the exact client-side document representation used for an LSP request.

  Buffer revisions, buffer change sequences and LSP wire versions are independent counters. This value records their relationship without comparing their numbers. `buffer_sequence` is the buffer change sequence of the text the server held when it received the request; unlike the revision, it never repeats for a buffer.

  Admitted requests also carry `buffer_file_path`, the exact path spelling in the buffer snapshot. A file URI normalizes that spelling and is not a substitute for the buffer's own identity.

  Interactive workspace edit requests also retain the producing client's synchronized documents
  and the request-time identities of locally open targets.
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
  defstruct [
    :client,
    :buffer,
    :uri,
    :buffer_file_path,
    :buffer_revision,
    :buffer_sequence,
    :lsp_version,
    :encoding,
    workspace_baselines: %{},
    open_targets: %{}
  ]

  @type open_targets :: %{
          String.t() => {pid(), Minga.Buffer.TextSnapshot.identity()} | :unavailable
        }

  @type t :: %__MODULE__{
          client: pid(),
          buffer: pid(),
          uri: String.t(),
          buffer_file_path: String.t() | nil,
          buffer_revision: non_neg_integer(),
          buffer_sequence: Minga.Buffer.ChangeLog.sequence(),
          lsp_version: pos_integer(),
          encoding: Minga.LSP.PositionEncoding.encoding(),
          workspace_baselines: %{String.t() => Minga.LSP.Client.OpenDocument.t()},
          open_targets: open_targets()
        }

  @doc "Attaches the identities observed before dispatch for locally open targets."
  @spec with_open_targets(t(), open_targets()) :: t()
  def with_open_targets(%__MODULE__{} = context, targets) when is_map(targets),
    do: %{context | open_targets: targets}
end
