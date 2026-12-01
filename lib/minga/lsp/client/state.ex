defmodule Minga.LSP.Client.State do
  @moduledoc """
  Internal state for an `LSP.Client` GenServer.
  """

  alias Minga.LSP.Client.RequestRegistry
  alias Minga.LSP.ServerConfig

  @enforce_keys [:server_config, :root_path]
  defstruct [
    :server_config,
    :root_path,
    :port,
    :encoding,
    diagnostics: Minga.Diagnostics,
    events_registry: Minga.Events.default_registry(),
    buffer: "",
    next_id: 1,
    started_at: nil,
    requests: RequestRegistry.new(),
    pending_document_opens: %{},
    open_documents: %{},
    capabilities: %{},
    semantic_token_legend: nil,
    status: :starting,
    file_watchers: []
  ]

  @typedoc "Client lifecycle status."
  @type status :: :starting | :initializing | :ready

  @typedoc "Caller for a pending request: a GenServer reply target, an async caller, or nil."
  @type pending_from :: RequestRegistry.pending_from()

  @typedoc "A pending request awaiting a response."
  @type pending_entry :: RequestRegistry.pending_entry()

  @typedoc """
  A document open notification queued until the client is ready.

  `snapshot` holds the version and change sequence of `text` for an open bound to a buffer, and is `nil` for an unbound open.
  """
  @type pending_document_open :: %{
          uri: String.t(),
          language_id: String.t(),
          text: String.t(),
          buffer: pid() | nil,
          snapshot: Minga.Buffer.TextSnapshot.t() | nil
        }

  @typedoc "A compiled file watcher from `client/registerCapability`."
  @type file_watcher :: %{
          id: String.t(),
          pattern: Minga.LSP.GlobMatcher.compiled(),
          kind: non_neg_integer()
        }

  @type t :: %__MODULE__{
          server_config: ServerConfig.t(),
          root_path: String.t(),
          port: port() | nil,
          encoding: Minga.LSP.PositionEncoding.encoding(),
          diagnostics: GenServer.server(),
          events_registry: Minga.Events.registry(),
          buffer: binary(),
          started_at: integer() | nil,
          next_id: pos_integer(),
          requests: RequestRegistry.t(),
          pending_document_opens: %{String.t() => pending_document_open()},
          open_documents: %{String.t() => Minga.LSP.Client.OpenDocument.t()},
          capabilities: map(),
          semantic_token_legend: {[String.t()], [String.t()]} | nil,
          status: status(),
          file_watchers: [file_watcher()]
        }
end
