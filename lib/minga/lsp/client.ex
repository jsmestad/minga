defmodule Minga.LSP.Client do
  @moduledoc """
  GenServer managing a single language server instance.

  Spawns a language server as an Erlang Port, handles the JSON-RPC
  protocol, and manages the LSP lifecycle (initialize → initialized →
  working → shutdown → exit).

  One Client process exists per `{server_name, root_path}` pair. Multiple
  buffers of the same filetype in the same project share a single Client.

  ## Lifecycle

  1. `init/1` — spawns the language server Port
  2. Sends `initialize` request, waits for response
  3. Parses `ServerCapabilities`, negotiates offset encoding
  4. Sends `initialized` notification
  5. Status becomes `:ready` — document sync and diagnostics flow

  ## Diagnostics

  When the server sends `textDocument/publishDiagnostics`, this Client
  converts the positions and publishes them via `Minga.Diagnostics.publish/3`,
  making the Client just another diagnostic producer in the source-agnostic
  framework.

  ## Document synchronization

  The client keeps one `Minga.LSP.Client.OpenDocument` per document the server holds. For a document bound to a buffer, the record holds the wire `version` of the last notification sent, the buffer change sequence (`buffer_sequence`) the server's text corresponds to, and the buffer version (`buffer_revision`) reported with that text. The wire version grows by one with every `didChange` and is the only number the server sees. The change sequence only grows, and it is the only number that orders changes. The buffer version is kept for request validation and orders nothing, because an undo can return the buffer to an earlier version.

  Every send and every request admission compares change sequences:

  * A whole text (a reopen, a full-sync `didChange`) carries the sequence it was read at. It is sent only when that sequence is higher than `buffer_sequence`.
  * An incremental change carries the sequence of each delta. Deltas at or below `buffer_sequence` are already in the server's text and are skipped. The rest are sent when the first one directly follows `buffer_sequence`. If one is missing, the client reads the buffer's whole text and sends that instead.
  * A request admission (`request_document/7`) carries the text, version and sequence `Minga.LSP.SyncServer` read for it. At an equal sequence the request is admitted under that version. When the server's text is older, the read text is sent first. When it is newer, the request is refused with `:stale_document`.

  The invariant: `buffer_sequence` is always the sequence of the text the server holds, and it changes only when that text does. Each published buffer change advances the sequence by exactly one, and `Minga.LSP.SyncServer` forwards every change of an attached buffer in sequence order. So a change at or below `buffer_sequence` is already applied and is never applied twice, for example when a request sent the whole text while the change events were still queued for the sync server. A change above it is sent, or is contained in a whole text that is sent, and is never dropped, for example when an undo returns the buffer to an earlier version.

  A client that is not ready queues the open with its text, version and sequence, and a later whole text replaces the queued one only when its sequence is higher. It never receives an incremental change: until it is ready, `sync_kind/1` reports `:full`, so the sync server sends it whole texts.

  ## Synced documents

  After each notification that changes the server's copy of a document bound to a buffer (a `didOpen`, including the flush of an open queued until the server was ready, and every `didChange`), the client publishes `:lsp_document_synced` through its events registry (the `:events_registry` start option). The payload, `Minga.LSP.DocumentSyncedEvent`, carries the `Minga.LSP.DocumentContext` of the text the server now holds and the server's semantic token legend, so a subscriber needs no call to the client to act on it. `announce_document/2` publishes the event again, without sending anything, for a subscriber that started after the server received the text. `request_semantic_tokens/1` takes that context and sends the request only while the server still holds that text (`Minga.LSP.Client.OpenDocument.holds?/3`); otherwise it answers `{:error, :stale_document}` without sending anything.
  """

  use GenServer, restart: :transient

  alias Minga.Buffer.EffectAdmission
  alias Minga.Buffer.FileMutation.Admission
  alias Minga.Buffer.TextSnapshot
  alias Minga.Config
  alias Minga.Diagnostics
  alias Minga.Diagnostics.Diagnostic
  alias Minga.LSP.Client.OpenDocument
  alias Minga.LSP.Client.RequestRegistry
  alias Minga.LSP.Client.State
  alias Minga.LSP.DocumentContext
  alias Minga.LSP.DocumentSyncedEvent
  alias Minga.LSP.GlobMatcher
  alias Minga.LSP.JsonRpc
  alias Minga.LSP.PositionEncoding
  alias Minga.LSP.SemanticTokens
  alias Minga.LSP.SyncServer
  alias Minga.Log

  @request_timeout 30_000
  @shutdown_timeout 2_000
  @canceled_request_tombstone_ttl 30_000

  # ── Client API ─────────────────────────────────────────────────────────────

  @typedoc "Options for starting the client."
  @type start_opt ::
          {:server_config, Minga.LSP.ServerRegistry.server_config()}
          | {:root_path, String.t()}
          | {:diagnostics, GenServer.server()}
          | {:events_registry, Minga.Events.registry()}
          | {:name, GenServer.name()}

  @doc "Starts an LSP client for a specific server and project root."
  @spec start_link([start_opt()]) :: GenServer.on_start()
  def start_link(opts) do
    {name, opts} = Keyword.pop(opts, :name)
    gen_opts = if name, do: [name: name], else: []
    GenServer.start_link(__MODULE__, opts, gen_opts)
  end

  @doc "Returns the server's negotiated capabilities."
  @spec capabilities(GenServer.server()) :: map()
  def capabilities(server) do
    GenServer.call(server, :capabilities)
  end

  @doc "Returns the client's current status."
  @spec status(GenServer.server()) :: State.status()
  def status(server) do
    GenServer.call(server, :status)
  end

  @doc "Returns the server name atom from config."
  @spec server_name(GenServer.server()) :: atom()
  def server_name(server) do
    GenServer.call(server, :server_name)
  end

  @doc "Returns the server name and project root used to identify this client."
  @spec server_key(GenServer.server()) :: {atom(), String.t()}
  def server_key(server), do: GenServer.call(server, :server_key)

  @doc "Returns the negotiated position encoding."
  @spec encoding(GenServer.server()) :: PositionEncoding.encoding()
  def encoding(server) do
    GenServer.call(server, :encoding)
  end

  @doc "Returns the negotiated position encoding only after initialization completes."
  @spec ready_encoding(GenServer.server()) ::
          {:ok, PositionEncoding.encoding()} | {:error, :client_not_ready | :client_unavailable}
  def ready_encoding(server) do
    GenServer.call(server, :ready_encoding)
  catch
    :exit, {_reason, {GenServer, :call, _args}} -> {:error, :client_unavailable}
  end

  @doc "Returns the project root path."
  @spec root_path(GenServer.server()) :: String.t()
  def root_path(server) do
    GenServer.call(server, :root_path)
  end

  @doc "Returns the monotonic start time (seconds) for uptime calculation."
  @spec started_at(GenServer.server()) :: integer() | nil
  def started_at(server) do
    GenServer.call(server, :started_at)
  end

  @doc """
  Notifies the server that a document was opened.

  Sends `textDocument/didOpen` with the full document content, or a full change when the document is already open.
  """
  @spec did_open(GenServer.server(), String.t(), String.t(), String.t()) :: :ok
  def did_open(server, uri, language_id, text)
      when is_binary(uri) and is_binary(language_id) and is_binary(text) do
    GenServer.cast(server, {:did_open, uri, language_id, text})
  end

  @doc """
  Attaches a buffer's text to the server's view of a document.

  A document the server does not hold yet is opened as wire version 1. A document already open for the same buffer is not opened again: text at a later change sequence is sent as a full change at the next wire version, and text at an equal or earlier sequence is ignored. A document open for a different buffer is closed before the new buffer opens it.
  """
  @spec did_open(GenServer.server(), String.t(), String.t(), pid(), TextSnapshot.t()) :: :ok
  def did_open(server, uri, language_id, buffer, %TextSnapshot{} = snapshot)
      when is_binary(uri) and is_binary(language_id) and is_pid(buffer) do
    GenServer.cast(server, {:did_open, uri, language_id, buffer, snapshot})
  end

  @doc """
  Notifies the server that a document changed.

  Sends `textDocument/didChange` with full document content (full sync).
  """
  @spec did_change(GenServer.server(), String.t(), String.t()) :: :ok
  def did_change(server, uri, text) when is_binary(uri) and is_binary(text) do
    GenServer.cast(server, {:did_change, uri, text})
  end

  @doc "Sends a buffer's whole text when it is newer than the text the server holds, at the next wire version."
  @spec did_change(GenServer.server(), String.t(), pid(), TextSnapshot.t()) :: :ok
  def did_change(server, uri, buffer, %TextSnapshot{} = snapshot)
      when is_binary(uri) and is_pid(buffer) do
    GenServer.cast(server, {:did_change, uri, buffer, snapshot})
  end

  @doc """
  Publishes `:lsp_document_synced` again for the document the server holds for `buffer`, without sending anything to the server.

  A subscriber that started after the server received the text, such as a restarted Editor, learns of that text this way. Nothing is published when the server holds no document for `buffer` or the client is not ready; a document queued until the server is ready is published when the client opens it.
  """
  @spec announce_document(GenServer.server(), pid()) :: :ok
  def announce_document(server, buffer) when is_pid(buffer) do
    GenServer.cast(server, {:announce_document, buffer})
  end

  @doc "Notifies the server that a document was saved."
  @spec did_save(GenServer.server(), String.t()) :: :ok
  def did_save(server, uri) when is_binary(uri) do
    GenServer.cast(server, {:did_save, uri})
  end

  @doc "Notifies the server that a document was closed."
  @spec did_close(GenServer.server(), String.t()) :: :ok
  def did_close(server, uri) when is_binary(uri) do
    GenServer.cast(server, {:did_close, uri})
  end

  @doc """
  Sends `workspace/didChangeWatchedFiles` for file changes matching registered watchers.

  Accepts a list of `{path, change_type}` tuples where `change_type` is
  `:created`, `:changed`, or `:deleted`. Filters against registered glob
  patterns and watch kinds, then sends the notification for matching changes.
  No-op when no watchers are registered or no changes match.
  """
  @spec notify_file_changes(GenServer.server(), [{String.t(), GlobMatcher.change_type()}]) :: :ok
  def notify_file_changes(server, changes) when is_list(changes) do
    GenServer.cast(server, {:notify_file_changes, changes})
  end

  @doc """
  Sends an async LSP request and returns a reference.

  The response will be delivered as `{:lsp_response, ref, {:ok, result} | {:error, error}}`
  to the calling process. This is the primary API for features like completion,
  go-to-definition, and hover that need request/response semantics without
  blocking the caller.

  If the client stops before the server responds, the caller receives `{:error, {:client_exited, reason}}` instead.
  """
  @spec request(GenServer.server(), String.t(), map()) :: reference()
  def request(server, method, params) when is_binary(method) and is_map(params) do
    ref = make_ref()
    GenServer.cast(server, {:async_request, method, params, self(), ref})
    ref
  end

  @doc """
  Admits and registers a document request against one exact buffer state.

  `snapshot` is the buffer's text with the version and change sequence it was read at. The request is admitted when the server holds the text at that sequence. When the server holds older text, the snapshot's text is sent as a full change first; the didChange and the request are emitted from the same Client callback, which gives them one mailbox ordering authority. When the server already holds newer text, the request is refused with `:stale_document`.

  The returned document context also carries the synchronized workspace identities at dispatch for callers that receive workspace edits.
  """
  @spec request_document(
          GenServer.server(),
          String.t(),
          pid(),
          TextSnapshot.t(),
          String.t(),
          map()
        ) :: {:ok, reference(), DocumentContext.t()} | {:error, atom()}
  def request_document(server, uri, buffer, %TextSnapshot{} = snapshot, method, params)
      when is_binary(uri) and is_pid(buffer) and is_binary(method) and is_map(params) do
    request_document(server, uri, buffer, snapshot, method, params, self())
  end

  @doc "Admits a document request and delivers its eventual response to `response_to`."
  @spec request_document(
          GenServer.server(),
          String.t(),
          pid(),
          TextSnapshot.t(),
          String.t(),
          map(),
          pid()
        ) :: {:ok, reference(), DocumentContext.t()} | {:error, atom()}
  def request_document(
        server,
        uri,
        buffer,
        %TextSnapshot{} = snapshot,
        method,
        params,
        response_to
      )
      when is_binary(uri) and is_pid(buffer) and is_binary(method) and is_map(params) and
             is_pid(response_to) do
    ref = make_ref()

    GenServer.call(
      server,
      {:request_document, uri, buffer, snapshot, method, params, response_to, ref}
    )
  end

  @typedoc "The synchronized document identities when a workspace-edit request was sent."
  @type workspace_baselines :: %{String.t() => OpenDocument.t()}

  @doc "Admits a document request and captures the server's complete synchronized workspace baseline at dispatch."
  @spec request_workspace_edit(
          GenServer.server(),
          String.t(),
          pid(),
          TextSnapshot.t(),
          String.t(),
          map()
        ) ::
          {:ok, reference(), workspace_baselines()} | {:error, atom()}
  def request_workspace_edit(server, uri, buffer, %TextSnapshot{} = snapshot, method, params) do
    ref = make_ref()

    GenServer.call(
      server,
      {:request_document, uri, buffer, snapshot, method, params, self(), ref, :workspace}
    )
  end

  @doc """
  Returns whether a numeric wire version represents the exact target buffer snapshot: the buffer's text at `buffer_revision` and change sequence `buffer_sequence`.

  Read the revision and the sequence together (`Minga.Buffer.text_snapshot/1`). The sequence is the proof: one operation can publish several changes at the same final revision, and between them the server holds a text that the revision alone would also name.
  """
  @spec validate_document_version(
          GenServer.server(),
          String.t(),
          non_neg_integer(),
          pid(),
          non_neg_integer(),
          Minga.Buffer.ChangeLog.sequence()
        ) :: :ok | {:error, atom()}
  def validate_document_version(server, uri, wire_version, buffer, buffer_revision, sequence)
      when is_binary(uri) and is_integer(wire_version) and wire_version >= 0 and is_pid(buffer) and
             is_integer(buffer_revision) and buffer_revision >= 0 and is_integer(sequence) and
             sequence >= 0 do
    GenServer.call(
      server,
      {:validate_document_version, uri, wire_version, buffer, buffer_revision, sequence}
    )
  end

  @doc "Returns whether a captured request context still names the client's current snapshot."
  @spec context_current?(DocumentContext.t()) :: boolean()
  def context_current?(%DocumentContext{} = context) do
    validate_document_version(
      context.client,
      context.uri,
      context.lsp_version,
      context.buffer,
      context.buffer_revision,
      context.buffer_sequence
    ) == :ok
  catch
    :exit, _ -> false
  end

  @doc "Queues cancellation of an asynchronous request by the reference returned from `request/3`."
  @spec cancel_request(GenServer.server(), reference()) :: :ok
  def cancel_request(server, ref) when is_reference(ref) do
    GenServer.cast(server, {:cancel_request, ref})
  end

  @doc """
  Returns the sync kind negotiated with the server.

  - `:full` (1) — server expects full content on every change
  - `:incremental` (2) — server accepts incremental content changes
  - `:none` (0) — server doesn't want change notifications
  """
  @spec sync_kind(GenServer.server()) :: :none | :full | :incremental
  def sync_kind(server) do
    GenServer.call(server, :sync_kind)
  end

  @doc """
  Sends `textDocument/didChange` with incremental content changes.

  Each change is a `{start_line, start_col, end_line, end_col, new_text}`
  tuple matching the LSP TextDocumentContentChangeEvent format.
  """
  @spec did_change_incremental(
          GenServer.server(),
          String.t(),
          [
            {non_neg_integer(), non_neg_integer(), non_neg_integer(), non_neg_integer(),
             String.t()}
          ]
        ) :: :ok
  def did_change_incremental(server, uri, changes)
      when is_binary(uri) and is_list(changes) do
    GenServer.cast(server, {:did_change_incremental, uri, changes})
  end

  @doc """
  Sends a buffer's incremental changes that the server's text does not contain yet.

  Each change is paired with the buffer change sequence it advances to, in sequence order. `buffer_revision` is the buffer version after the last change.
  """
  @spec did_change_incremental(
          GenServer.server(),
          String.t(),
          [OpenDocument.sequenced_change()],
          pid(),
          non_neg_integer()
        ) :: :ok
  def did_change_incremental(server, uri, changes, buffer, buffer_revision)
      when is_binary(uri) and is_list(changes) and is_pid(buffer) and
             is_integer(buffer_revision) and buffer_revision >= 0 do
    GenServer.cast(
      server,
      {:did_change_incremental, uri, changes, buffer, buffer_revision}
    )
  end

  @doc """
  Sends a synchronous LSP request and waits for the response.

  Blocks the caller for up to `timeout` milliseconds. Returns
  `{:ok, result}` or `{:error, reason}`. Use sparingly; prefer
  the async `request/3` for most features. This is intended for
  picker sources that need results before building candidates.
  """
  @spec request_sync(GenServer.server(), String.t(), map(), non_neg_integer()) ::
          {:ok, term()} | {:error, term()}
  def request_sync(server, method, params, timeout \\ @request_timeout)
      when is_binary(method) and is_map(params) do
    ref = request(server, method, params)

    await_response(ref, timeout)
  end

  @doc "Sends a mutating command only if the client claims its live admission before Stop."
  @spec execute_admitted_command(GenServer.server(), map(), Admission.t(), timeout()) ::
          {:ok, term()} | {:error, term()}
  def execute_admitted_command(server, params, %Admission{} = admission, timeout) do
    ref = make_ref()
    GenServer.cast(server, {:execute_admitted_command, params, self(), ref, admission})
    await_response(ref, timeout)
  end

  @spec await_response(reference(), timeout()) :: {:ok, term()} | {:error, term()}
  defp await_response(ref, timeout) do
    receive do
      {:lsp_response, ^ref, result} -> result
    after
      timeout -> {:error, :timeout}
    end
  end

  @doc """
  Returns the semantic token legend if the server supports semantic tokens.

  Returns `{token_types, token_modifiers}` or `nil`.
  """
  @spec semantic_token_legend(GenServer.server()) :: {[String.t()], [String.t()]} | nil
  def semantic_token_legend(server) do
    GenServer.call(server, :semantic_token_legend)
  end

  @doc """
  Requests full semantic tokens for exactly the document text `context` names, usually from a `Minga.LSP.DocumentSyncedEvent`.

  Asynchronous: returns a reference, and the answer arrives as `{:lsp_response, ref, result}` in every case. The client sends `textDocument/semanticTokens/full` only while the server still holds the buffer's text at `context.buffer_sequence`, so the answer is `{:ok, %{"data" => [...]}}` for that text. Otherwise nothing is sent and the answer is `{:error, :stale_document}` (the server holds other text or no longer holds the document), `{:error, :unsupported}` (the server offers no semantic tokens) or `{:error, :client_not_ready}`. The check runs when the client handles the request, so it does not depend on how the request is ordered with changes sent by other processes.
  """
  @spec request_semantic_tokens(DocumentContext.t()) :: reference()
  def request_semantic_tokens(%DocumentContext{client: client} = context) do
    ref = make_ref()
    GenServer.cast(client, {:semantic_tokens_request, context, self(), ref})
    ref
  end

  @doc """
  Requests semantic tokens for a specific range of a document.

  More efficient than full tokens when only the visible viewport
  needs highlighting.
  """
  @spec request_semantic_tokens_range(GenServer.server(), String.t(), map()) :: reference()
  def request_semantic_tokens_range(server, uri, range) when is_binary(uri) and is_map(range) do
    request(server, "textDocument/semanticTokens/range", %{
      "textDocument" => %{"uri" => uri},
      "range" => range
    })
  end

  @doc """
  Requests formatting for the entire document.

  Returns a reference. The response will be delivered as
  `{:lsp_response, ref, {:ok, [text_edits]}}` with an array of TextEdit objects,
  or empty array if no changes needed.
  """
  @spec request_formatting(GenServer.server(), String.t()) :: reference()
  def request_formatting(server, uri) when is_binary(uri) do
    request(server, "textDocument/formatting", %{
      "textDocument" => %{"uri" => uri},
      "options" => %{
        "tabSize" => 2,
        "insertSpaces" => true
      }
    })
  end

  @doc """
  Requests formatting for a specific range of a document.

  The range is specified as `{start_line, start_col, end_line, end_col}`.
  Returns a reference. The response will be delivered as
  `{:lsp_response, ref, {:ok, [text_edits]}}`.
  """
  @spec request_range_formatting(
          GenServer.server(),
          String.t(),
          {non_neg_integer(), non_neg_integer(), non_neg_integer(), non_neg_integer()}
        ) :: reference()
  def request_range_formatting(server, uri, {start_line, start_col, end_line, end_col})
      when is_binary(uri) do
    request(server, "textDocument/rangeFormatting", %{
      "textDocument" => %{"uri" => uri},
      "range" => %{
        "start" => %{"line" => start_line, "character" => start_col},
        "end" => %{"line" => end_line, "character" => end_col}
      },
      "options" => %{
        "tabSize" => 2,
        "insertSpaces" => true
      }
    })
  end

  @doc "Stops the client after a bounded shutdown and exit handshake with its server."
  @spec shutdown(GenServer.server()) :: :ok
  def shutdown(server) do
    GenServer.stop(server, :normal, @request_timeout)
  end

  # ── Server Callbacks ───────────────────────────────────────────────────────

  @impl true
  @spec init(keyword()) :: {:ok, State.t()} | {:stop, term()}
  def init(opts) do
    Process.flag(:trap_exit, true)

    server_config = Keyword.fetch!(opts, :server_config)
    root_path = Keyword.fetch!(opts, :root_path)
    diagnostics = Keyword.get(opts, :diagnostics, Diagnostics)
    events_registry = Keyword.get(opts, :events_registry, Minga.Events.default_registry())

    case find_executable(server_config) do
      {:ok, executable} ->
        port = spawn_server(executable, server_config.args, root_path)

        state = %State{
          server_config: server_config,
          root_path: root_path,
          port: port,
          encoding: :utf16,
          diagnostics: diagnostics,
          events_registry: events_registry,
          started_at: System.monotonic_time(:second)
        }

        broadcast_status_changed(state, :starting)
        send(self(), :send_initialize)
        {:ok, state}

      :error ->
        msg = "#{server_config.name}: #{server_config.command} not found on PATH"
        Log.warning(:lsp, msg)

        Minga.Events.broadcast(:log_message, %Minga.Events.LogMessageEvent{
          text: msg,
          level: :warning
        })

        {:stop, {:server_not_found, server_config.command}}
    end
  end

  @impl true
  @spec handle_call(term(), GenServer.from(), State.t()) ::
          {:reply, term(), State.t()} | {:noreply, State.t()}
  def handle_call(:capabilities, _from, state) do
    {:reply, state.capabilities, state}
  end

  def handle_call(:sync_kind, _from, state) do
    {:reply, extract_sync_kind(state.capabilities), state}
  end

  def handle_call(:semantic_token_legend, _from, state) do
    {:reply, state.semantic_token_legend, state}
  end

  def handle_call(:status, _from, state) do
    {:reply, state.status, state}
  end

  def handle_call(:server_name, _from, state) do
    {:reply, state.server_config.name, state}
  end

  def handle_call(:server_key, _from, state) do
    {:reply, {state.server_config.name, state.root_path}, state}
  end

  def handle_call(:encoding, _from, state) do
    {:reply, state.encoding, state}
  end

  def handle_call(:ready_encoding, _from, %{status: :ready, encoding: encoding} = state),
    do: {:reply, {:ok, encoding}, state}

  def handle_call(:ready_encoding, _from, state),
    do: {:reply, {:error, :client_not_ready}, state}

  def handle_call(:root_path, _from, state) do
    {:reply, state.root_path, state}
  end

  def handle_call(:server_config, _from, state) do
    {:reply, state.server_config, state}
  end

  def handle_call(:started_at, _from, state) do
    {:reply, state.started_at, state}
  end

  def handle_call(
        {:request_document, uri, buffer, snapshot, method, params, caller, ref},
        from,
        state
      ) do
    handle_call(
      {:request_document, uri, buffer, snapshot, method, params, caller, ref, :document},
      from,
      state
    )
  end

  def handle_call(
        {:request_document, uri, buffer, snapshot, method, params, caller, ref, scope},
        _from,
        %{status: :ready} = state
      ) do
    with :ok <- require_formatting_uri(method, params, uri),
         {:ok, state, doc} <- synchronize_document(state, uri, buffer, snapshot) do
      {id, state} = send_request(state, method, params)
      state = put_pending(state, id, method, {:async, caller, ref})

      baseline =
        if scope == :workspace do
          state.open_documents
        else
          %{
            document_context(state, doc)
            | workspace_baselines: state.open_documents,
              buffer_file_path: snapshot.file_path
          }
        end

      {:reply, {:ok, ref, baseline}, state}
    else
      {:error, reason} -> {:reply, {:error, reason}, state}
    end
  end

  def handle_call(
        {:request_document, _uri, _buffer, _snapshot, _method, _params, _caller, _ref, _scope},
        _from,
        state
      ) do
    {:reply, {:error, :client_not_ready}, state}
  end

  def handle_call(
        {:validate_document_version, uri, wire_version, buffer, buffer_revision, sequence},
        _from,
        state
      ) do
    reply =
      case Map.fetch(state.open_documents, uri) do
        {:ok, doc} -> OpenDocument.validate(doc, wire_version, buffer, buffer_revision, sequence)
        :error -> {:error, :unknown_document}
      end

    {:reply, reply, state}
  end

  @impl true
  def handle_cast({:did_open, uri, language_id, text}, %{status: :ready} = state) do
    {:noreply, open_document(state, uri, language_id, text, nil, nil)}
  end

  def handle_cast({:did_open, uri, language_id, buffer, snapshot}, %{status: :ready} = state) do
    {:noreply, open_document(state, uri, language_id, snapshot.content, buffer, snapshot)}
  end

  def handle_cast({:did_open, uri, language_id, text}, state) do
    {:noreply, queue_document_open(state, uri, language_id, text, nil, nil)}
  end

  def handle_cast({:did_open, uri, language_id, buffer, snapshot}, state) do
    {:noreply, queue_document_open(state, uri, language_id, snapshot.content, buffer, snapshot)}
  end

  def handle_cast({:did_change, uri, text}, %{status: :ready} = state) do
    {:noreply, maybe_send_full_change(state, uri, text, nil, nil)}
  end

  def handle_cast({:did_change, uri, buffer, snapshot}, %{status: :ready} = state) do
    {:noreply, maybe_send_full_change(state, uri, snapshot.content, buffer, snapshot)}
  end

  def handle_cast({:did_change, uri, text}, state) do
    {:noreply, update_queued_document_text(state, uri, text, nil, nil)}
  end

  def handle_cast({:did_change, uri, buffer, snapshot}, state) do
    {:noreply, update_queued_document_text(state, uri, snapshot.content, buffer, snapshot)}
  end

  def handle_cast({:did_change_incremental, uri, changes}, %{status: :ready} = state) do
    {:noreply, maybe_send_incremental_change(state, uri, changes, nil, nil)}
  end

  def handle_cast(
        {:did_change_incremental, uri, changes, buffer, buffer_revision},
        %{status: :ready} = state
      ) do
    {:noreply, maybe_send_incremental_change(state, uri, changes, buffer, buffer_revision)}
  end

  def handle_cast({:semantic_tokens_request, context, caller, ref}, %{status: :ready} = state) do
    case admit_semantic_tokens(state, context) do
      :ok ->
        params = %{"textDocument" => %{"uri" => context.uri}}
        {id, state} = send_request(state, "textDocument/semanticTokens/full", params)

        {:noreply,
         put_pending(state, id, "textDocument/semanticTokens/full", {:async, caller, ref})}

      {:error, _reason} = refused ->
        send(caller, {:lsp_response, ref, refused})
        {:noreply, state}
    end
  end

  def handle_cast({:semantic_tokens_request, _context, caller, ref}, state) do
    send(caller, {:lsp_response, ref, {:error, :client_not_ready}})
    {:noreply, state}
  end

  def handle_cast({:announce_document, buffer}, %{status: :ready} = state) do
    state.open_documents
    |> Map.values()
    |> Enum.filter(&match?(%OpenDocument{buffer: ^buffer}, &1))
    |> Enum.each(&broadcast_document_synced(state, &1))

    {:noreply, state}
  end

  def handle_cast({:did_save, uri}, %{status: :ready} = state) do
    if Map.has_key?(state.open_documents, uri) do
      send_notification(state, "textDocument/didSave", %{
        "textDocument" => %{"uri" => uri}
      })
    end

    {:noreply, state}
  end

  def handle_cast({:did_close, uri}, %{status: :ready} = state) do
    if Map.has_key?(state.open_documents, uri) do
      {:noreply, close_document(state, uri)}
    else
      {:noreply, state}
    end
  end

  def handle_cast({:did_close, uri}, state) do
    {:noreply, %{state | pending_document_opens: Map.delete(state.pending_document_opens, uri)}}
  end

  def handle_cast({:async_request, method, params, caller, ref}, %{status: :ready} = state) do
    {id, state} = send_request(state, method, params)
    state = put_pending(state, id, method, {:async, caller, ref})
    {:noreply, state}
  end

  def handle_cast(
        {:execute_admitted_command, params, caller, ref, admission},
        %{status: :ready} = state
      ) do
    case EffectAdmission.claim(admission) do
      :ok ->
        {id, state} = send_request(state, "workspace/executeCommand", params)
        EffectAdmission.settled(admission, :dispatched)
        {:noreply, put_pending(state, id, "workspace/executeCommand", {:async, caller, ref})}

      {:error, :stopped} = error ->
        send(caller, {:lsp_response, ref, error})
        {:noreply, state}
    end
  end

  def handle_cast({:execute_admitted_command, _params, caller, ref, _admission}, state) do
    send(caller, {:lsp_response, ref, {:error, :client_not_ready}})
    {:noreply, state}
  end

  def handle_cast({:cancel_request, ref}, state) do
    case cancel_request_by_ref(state, ref) do
      {:ok, state} ->
        {:noreply, state}

      {:error, :not_found, state} ->
        Log.debug(:lsp, "Skipping cancellation for unknown LSP request ref=#{inspect(ref)}")
        {:noreply, state}
    end
  end

  def handle_cast({:notify_file_changes, changes}, %{status: :ready} = state) do
    matching = filter_matching_changes(state, changes)

    if matching != [] do
      send_notification(state, "workspace/didChangeWatchedFiles", %{"changes" => matching})
    end

    {:noreply, state}
  end

  # Ignore casts when not ready
  def handle_cast(_msg, state) do
    {:noreply, state}
  end

  @impl true
  @spec handle_info(term(), State.t()) ::
          {:noreply, State.t()} | {:stop, term(), State.t()}
  def handle_info(:send_initialize, state) do
    root_uri = SyncServer.path_to_uri(state.root_path)

    params = %{
      "processId" => System.pid() |> String.to_integer(),
      "rootUri" => root_uri,
      "capabilities" => client_capabilities(),
      "initializationOptions" => state.server_config.init_options
    }

    {id, state} = send_request(state, "initialize", params)
    state = put_pending(state, id, "initialize", nil)
    broadcast_status_changed(state, :initializing)
    {:noreply, %{state | status: :initializing}}
  rescue
    error in ArgumentError ->
      stop_failed_server(state, {:initialize_failed, Exception.message(error)})
  end

  def handle_info({port, {:data, data}}, %{port: port} = state) do
    buffer = state.buffer <> data

    case JsonRpc.decode(buffer) do
      {messages, remaining} when is_list(messages) ->
        state = %{state | buffer: remaining}
        state = Enum.reduce(messages, state, &handle_message/2)
        {:noreply, state}

      {:error, reason} ->
        Log.warning(
          :lsp,
          "LSP #{state.server_config.name} framing error: #{inspect(reason)}, stopping client"
        )

        {:stop, {:framing_error, reason}, %{state | buffer: ""}}
    end
  end

  # Unexpected exit: server died on its own.
  def handle_info({port, {:exit_status, code}}, %{port: port} = state) do
    msg = "LSP server #{state.server_config.name} exited with code #{code}"
    Log.warning(:lsp, msg)

    Minga.Events.broadcast(:log_message, %Minga.Events.LogMessageEvent{text: msg, level: :warning})

    stop_failed_server(%{state | port: nil}, {:server_exited, code})
  end

  # Unexpected port crash.
  def handle_info({:EXIT, port, reason}, %{port: port} = state) do
    msg = "LSP server #{state.server_config.name} crashed: #{inspect(reason)}"
    Log.warning(:lsp, msg)

    Minga.Events.broadcast(:log_message, %Minga.Events.LogMessageEvent{text: msg, level: :warning})

    stop_failed_server(%{state | port: nil}, {:port_crashed, reason})
  end

  def handle_info({:initialize_failed, reason}, %{status: :initializing} = state) do
    stop_failed_server(state, {:initialize_failed, reason})
  end

  def handle_info({:request_timeout, id}, state) do
    case RequestRegistry.pop(state.requests, id) do
      {nil, _requests} ->
        {:noreply, state}

      {%{method: "initialize"} = entry, requests} ->
        release_pending(entry)
        Log.warning(:lsp, "LSP #{state.server_config.name} initialization timed out")
        stop_failed_server(%{state | requests: requests}, {:initialize_failed, :timeout})

      {%{from: from, method: method} = entry, requests} ->
        Log.warning(:lsp, "LSP request #{method} (id=#{id}) timed out")
        state = cancel_popped_request(%{state | requests: requests}, id, entry)
        reply_to_caller(from, {:error, :timeout})
        {:noreply, state}
    end
  end

  def handle_info({:expire_canceled_request, id}, state) do
    requests = RequestRegistry.drop_canceled(state.requests, id)
    {:noreply, %{state | requests: requests}}
  end

  def handle_info({:DOWN, monitor, :process, _caller, _reason}, state) do
    case RequestRegistry.id_for_monitor(state.requests, monitor) do
      {:ok, id} -> {:noreply, cancel_request_by_id(state, id)}
      :error -> {:noreply, state}
    end
  end

  def handle_info(_msg, state) do
    {:noreply, state}
  end

  # Every stop from a callback, including a framing-limit failure, runs terminate/2.
  # No response can arrive after the client exits, and the request timers die with this process.
  # Each pending caller therefore receives a terminal failure here.
  @impl true
  @spec terminate(term(), State.t()) :: :ok
  def terminate(reason, state) do
    reason =
      case reason do
        {:shutdown, {:lsp_failed, failure}} -> failure
        other -> other
      end

    fail_pending_requests(state, reason)

    if reason in [:normal, :shutdown] do
      broadcast_status_changed(state, :stopped)
      shutdown_server(state)
    else
      broadcast_status_changed(state, :crashed, reason)
    end

    # Ordinary owner exit may leave the Port draining buffered writes to a wedged server.
    # Force-close the Port so the native guard sees EOF even if the editor stays alive.
    if is_port(state.port), do: :erlang.exit(state.port, :kill)

    :ok
  end

  @spec stop_failed_server(State.t(), term()) :: {:stop, term(), State.t()}
  defp stop_failed_server(state, failure), do: {:stop, {:shutdown, {:lsp_failed, failure}}, state}

  @spec fail_pending_requests(State.t(), term()) :: :ok
  defp fail_pending_requests(state, reason) do
    Enum.each(RequestRegistry.pending_entries(state.requests), fn %{from: from} ->
      reply_to_caller(from, {:error, {:client_exited, reason}})
    end)
  end

  @spec shutdown_server(State.t()) :: :ok
  defp shutdown_server(%{status: :ready, port: port, next_id: id, buffer: buffer}) do
    deadline = System.monotonic_time(:millisecond) + @shutdown_timeout

    with :ok <- shutdown_port_command(port, JsonRpc.encode_request(id, "shutdown", %{})),
         :ok <- await_shutdown_response(port, id, buffer, deadline),
         :ok <- shutdown_port_command(port, JsonRpc.encode_notification("exit", %{})) do
      receive do
        {^port, {:exit_status, _code}} -> :ok
        {:EXIT, ^port, _reason} -> :ok
      after
        remaining_shutdown_ms(deadline) -> :ok
      end
    else
      :closed -> :ok
    end
  end

  defp shutdown_server(_state), do: :ok

  @spec await_shutdown_response(port(), integer(), binary(), integer()) :: :ok | :closed
  defp await_shutdown_response(port, id, buffer, deadline) do
    receive do
      {^port, {:data, data}} ->
        case JsonRpc.decode(buffer <> data) do
          {messages, rest} when is_list(messages) ->
            cond do
              Enum.any?(messages, &shutdown_response?(&1, id)) -> :ok
              remaining_shutdown_ms(deadline) == 0 -> :closed
              true -> await_shutdown_response(port, id, rest, deadline)
            end

          {:error, _reason} ->
            :closed
        end

      {^port, {:exit_status, _code}} ->
        :closed

      {:EXIT, ^port, _reason} ->
        :closed
    after
      remaining_shutdown_ms(deadline) -> :closed
    end
  end

  @spec shutdown_response?(map(), integer()) :: boolean()
  defp shutdown_response?(%{"id" => id, "result" => _result}, id), do: true
  defp shutdown_response?(%{"id" => id, "error" => _error}, id), do: true
  defp shutdown_response?(_message, _id), do: false

  @spec remaining_shutdown_ms(integer()) :: non_neg_integer()
  defp remaining_shutdown_ms(deadline), do: max(0, deadline - System.monotonic_time(:millisecond))

  # A wedged or already closed port must not block its owner's shutdown.
  @spec shutdown_port_command(port(), iodata()) :: :ok | :closed
  defp shutdown_port_command(port, message) do
    if Port.command(port, message, [:nosuspend]), do: :ok, else: :closed
  rescue
    ArgumentError -> :closed
  end

  # ── Message Handling ───────────────────────────────────────────────────────

  @spec handle_message(map(), State.t()) :: State.t()
  defp handle_message(%{"id" => id, "result" => result}, state) do
    handle_response(id, {:ok, result}, state)
  end

  defp handle_message(%{"id" => id, "error" => error}, state) do
    handle_response(id, {:error, error}, state)
  end

  defp handle_message(%{"method" => method, "id" => id, "params" => params}, state)
       when is_binary(method) do
    handle_server_request(method, id, params, state)
  end

  defp handle_message(%{"method" => method, "id" => id}, state)
       when is_binary(method) do
    handle_server_request(method, id, %{}, state)
  end

  defp handle_message(%{"method" => method, "params" => params}, state)
       when is_binary(method) do
    handle_server_notification(method, params, state)
  end

  defp handle_message(_msg, state), do: state

  @spec handle_response(JsonRpc.id(), {:ok, term()} | {:error, map()}, State.t()) :: State.t()
  defp handle_response(id, result, state) do
    case RequestRegistry.pop(state.requests, id) do
      {nil, _requests} ->
        discard_or_log_unknown_response(state, id)

      {%{method: method, from: from} = entry, requests} ->
        release_pending(entry)

        case result do
          {:ok, _} ->
            Log.debug(:lsp, "← #{method} (id: #{id}, ok)")

          {:error, err} ->
            Log.debug(:lsp, "← #{method} (id: #{id}, error: #{inspect(err)})")
        end

        handle_method_response(method, result, from, %{state | requests: requests})
    end
  end

  @spec handle_method_response(
          String.t(),
          {:ok, term()} | {:error, term()},
          State.pending_from(),
          State.t()
        ) :: State.t()
  defp handle_method_response(
         "initialize",
         {:ok, %{"capabilities" => capabilities}},
         _from,
         state
       )
       when is_map(capabilities) do
    encoding =
      capabilities
      |> Map.get("positionEncoding")
      |> List.wrap()
      |> PositionEncoding.negotiate()

    send_notification(state, "initialized", %{})

    Log.info(
      :lsp,
      "LSP server #{state.server_config.name} initialized (encoding: #{encoding})"
    )

    legend =
      case SemanticTokens.extract_legend(capabilities) do
        {types, mods} ->
          Log.info(
            :lsp,
            "LSP #{state.server_config.name} supports semantic tokens (#{Enum.count(types)} types, #{Enum.count(mods)} modifiers)"
          )

          {types, mods}

        :not_supported ->
          nil
      end

    broadcast_status_changed(state, :ready)

    state = %{
      state
      | capabilities: capabilities,
        encoding: encoding,
        status: :ready,
        semantic_token_legend: legend
    }

    flush_queued_document_opens(state)
  end

  defp handle_method_response("initialize", {:ok, _invalid}, _from, state) do
    send(self(), {:initialize_failed, :invalid_response})
    state
  end

  defp handle_method_response("initialize", {:error, error}, _from, state) do
    msg = "LSP #{state.server_config.name} initialization failed: #{inspect(error)}"
    Log.error(:lsp, msg)
    Minga.Events.broadcast(:log_message, %Minga.Events.LogMessageEvent{text: msg, level: :error})
    send(self(), {:initialize_failed, error})
    state
  end

  defp handle_method_response(_method, result, {:async, caller, ref}, state) do
    send(caller, {:lsp_response, ref, result})
    state
  end

  defp handle_method_response(_method, _result, from, state) do
    if from do
      GenServer.reply(from, :ok)
    end

    state
  end

  @spec handle_server_notification(String.t(), map(), State.t()) :: State.t()
  defp handle_server_notification("textDocument/publishDiagnostics" = method, params, state) do
    diag_count = params |> Map.get("diagnostics", []) |> Enum.count()
    Log.debug(:lsp, "← #{method} (#{diag_count} items)")
    uri = Map.get(params, "uri", "")
    raw_diags = Map.get(params, "diagnostics", [])

    diagnostics =
      Enum.map(raw_diags, fn raw ->
        convert_diagnostic(raw, uri, state)
      end)

    Diagnostics.publish(state.diagnostics, state.server_config.name, uri, diagnostics)
    state
  end

  defp handle_server_notification("window/logMessage", params, state) do
    surface_lsp_message(params, state)
    state
  end

  defp handle_server_notification("window/showMessage", params, state) do
    surface_lsp_message(params, state)
    state
  end

  defp handle_server_notification(_method, _params, state), do: state

  @spec handle_server_request(String.t(), JsonRpc.id(), map(), State.t()) :: State.t()
  defp handle_server_request("window/workDoneProgress/create", id, _params, state) do
    send_response(state, id, nil)
    state
  end

  defp handle_server_request("client/registerCapability", id, params, state) do
    send_response(state, id, nil)
    registrations = Map.get(params, "registrations", [])
    new_watchers = extract_file_watchers(registrations)

    if new_watchers != [] do
      Log.debug(:lsp, "Registered #{Enum.count(new_watchers)} file watcher(s)")
    end

    %{state | file_watchers: state.file_watchers ++ new_watchers}
  end

  defp handle_server_request("client/unregisterCapability", id, params, state) do
    send_response(state, id, nil)
    # "unregisterations" is the LSP spec's spelling (intentionally misspelled on the wire)
    unregistrations = Map.get(params, "unregisterations", [])

    ids_to_remove =
      for %{"id" => uid, "method" => "workspace/didChangeWatchedFiles"} <- unregistrations,
          do: uid

    remaining = Enum.reject(state.file_watchers, fn w -> w.id in ids_to_remove end)
    %{state | file_watchers: remaining}
  end

  defp handle_server_request("workspace/configuration", id, params, state) do
    settings = Config.get_lsp_settings(state.server_config)
    results = Enum.map(configuration_items(params), &configuration_item(settings, &1))

    send_response(state, id, results)
    state
  end

  defp handle_server_request("window/showMessageRequest", id, params, state) do
    # Shrunk scope: surface the message to the user via the log pipeline and
    # respond with `null` (no action selected) so the server does not hang
    # waiting on a choice. A minibuffer picker over `actions` is a follow-up
    # (see ticket #1270, step 3-7).
    surface_lsp_message(params, state)
    send_response(state, id, nil)
    state
  end

  defp handle_server_request(method, id, _params, state) do
    Log.debug(:lsp, "Unhandled server request: #{method} (id=#{id})")
    send_error_response(state, id, -32_601, "Method not found: #{method}")
    state
  end

  @spec configuration_items(map()) :: [term()]
  defp configuration_items(%{"items" => items}) when is_list(items), do: items
  defp configuration_items(_params), do: []

  @spec configuration_item(map(), term()) :: term()
  defp configuration_item(settings, %{"section" => section}) when is_binary(section) do
    configuration_section(settings, section)
  end

  defp configuration_item(settings, _item), do: settings

  @spec surface_lsp_message(map(), State.t()) :: :ok
  defp surface_lsp_message(params, state) do
    type = Map.get(params, "type", 4)
    message = Map.get(params, "message", "")
    {severity, level} = lsp_message_severity(type)
    text = "[LSP/#{severity}] #{state.server_config.name}: #{message}"

    Log.info(:lsp, text)
    Minga.Events.broadcast(:log_message, %Minga.Events.LogMessageEvent{text: text, level: level})
  end

  @spec lsp_message_severity(integer()) :: {String.t(), Minga.Events.LogMessageEvent.level()}
  defp lsp_message_severity(1), do: {"error", :error}
  defp lsp_message_severity(2), do: {"warning", :warning}
  defp lsp_message_severity(3), do: {"info", :info}
  defp lsp_message_severity(_), do: {"log", :info}

  @spec configuration_section(map(), String.t()) :: term()
  defp configuration_section(settings, section) do
    case fetch_configuration_section(settings, section) do
      {:ok, value} -> value
      :error -> %{}
    end
  end

  @spec fetch_configuration_section(map(), String.t()) :: {:ok, term()} | :error
  defp fetch_configuration_section(settings, section) do
    case Map.fetch(settings, section) do
      {:ok, value} -> {:ok, value}
      :error -> fetch_configuration_path(settings, String.split(section, "."))
    end
  end

  @spec fetch_configuration_path(term(), [String.t()]) :: {:ok, term()} | :error
  defp fetch_configuration_path(settings, [key]) when is_map(settings),
    do: Map.fetch(settings, key)

  defp fetch_configuration_path(settings, [key | rest]) when is_map(settings) do
    case Map.fetch(settings, key) do
      {:ok, value} -> fetch_configuration_path(value, rest)
      :error -> :error
    end
  end

  defp fetch_configuration_path(_settings, _path), do: :error

  # ── File Watcher Registration ─────────────────────────────────────────────

  @default_watch_kind 7

  @spec extract_file_watchers([map()]) :: [State.file_watcher()]
  defp extract_file_watchers(registrations) do
    registrations
    |> Enum.filter(&(&1["method"] == "workspace/didChangeWatchedFiles"))
    |> Enum.flat_map(fn reg ->
      id = reg["id"] || ""
      watchers = get_in(reg, ["registerOptions", "watchers"]) || []
      Enum.flat_map(watchers, &compile_watcher(&1, id))
    end)
  end

  @spec compile_watcher(map(), String.t()) :: [State.file_watcher()]
  defp compile_watcher(watcher_spec, registration_id) do
    pattern = watcher_spec["globPattern"]
    kind = watcher_spec["kind"] || @default_watch_kind

    case GlobMatcher.compile(pattern) do
      {:ok, compiled} ->
        [%{id: registration_id, pattern: compiled, kind: kind}]

      {:error, _} ->
        Log.warning(:lsp, "Invalid glob pattern in file watcher: #{inspect(pattern)}")
        []
    end
  end

  @spec filter_matching_changes(State.t(), [{String.t(), GlobMatcher.change_type()}]) :: [map()]
  defp filter_matching_changes(%{file_watchers: []}, _changes), do: []

  defp filter_matching_changes(state, changes) do
    root = state.root_path

    Enum.flat_map(changes, fn {path, change_type} ->
      rel_path = Path.relative_to(path, root)

      matched =
        Enum.any?(state.file_watchers, fn watcher ->
          GlobMatcher.matches?(watcher.pattern, rel_path) and
            GlobMatcher.matches_kind?(watcher.kind, change_type)
        end)

      if matched do
        [%{"uri" => SyncServer.path_to_uri(path), "type" => change_type_to_lsp(change_type)}]
      else
        []
      end
    end)
  end

  @spec change_type_to_lsp(GlobMatcher.change_type()) :: 1 | 2 | 3
  defp change_type_to_lsp(:created), do: 1
  defp change_type_to_lsp(:changed), do: 2
  defp change_type_to_lsp(:deleted), do: 3

  # ── Diagnostic Conversion ─────────────────────────────────────────────────

  @spec convert_diagnostic(map(), String.t(), State.t()) :: Diagnostic.t()
  defp convert_diagnostic(raw, _uri, state) do
    range = Map.get(raw, "range", %{})
    start_pos = Map.get(range, "start", %{"line" => 0, "character" => 0})
    end_pos = Map.get(range, "end", %{"line" => 0, "character" => 0})

    start_line = Map.get(start_pos, "line", 0)
    start_col = Map.get(start_pos, "character", 0)
    end_line = Map.get(end_pos, "line", 0)
    end_col = Map.get(end_pos, "character", 0)

    %Diagnostic{
      range: %{
        start_line: start_line,
        start_col: start_col,
        end_line: end_line,
        end_col: end_col
      },
      severity: convert_severity(Map.get(raw, "severity", 1)),
      message: Map.get(raw, "message", ""),
      source: Map.get(raw, "source", to_string(state.server_config.name)),
      code: convert_code(Map.get(raw, "code")),
      encoding: state.encoding
    }
  end

  @spec convert_severity(integer()) :: Diagnostic.severity()
  defp convert_severity(1), do: :error
  defp convert_severity(2), do: :warning
  defp convert_severity(3), do: :info
  defp convert_severity(4), do: :hint
  defp convert_severity(_), do: :info

  @spec convert_code(term()) :: String.t() | integer() | nil
  defp convert_code(nil), do: nil
  defp convert_code(code) when is_integer(code), do: code
  defp convert_code(code) when is_binary(code), do: code
  defp convert_code(code), do: inspect(code)

  # ── Document Sync Helpers ─────────────────────────────────────────────────

  # An attachment owner can reopen a document the server already holds, for example after SyncServer restarts.
  # LSP forbids a second didOpen for an open document.
  # The same buffer advances to later text with a full change and ignores text at an equal or earlier sequence.
  # A different buffer replaces the document, so the server sees didClose before the new didOpen.
  @spec open_document(
          State.t(),
          String.t(),
          String.t(),
          String.t(),
          pid() | nil,
          TextSnapshot.t() | nil
        ) :: State.t()
  defp open_document(state, uri, language_id, text, buffer, snapshot) do
    case Map.get(state.open_documents, uri) do
      nil ->
        send_did_open(state, uri, language_id, text, buffer, snapshot)

      %OpenDocument{buffer: ^buffer} ->
        maybe_send_full_change(state, uri, text, buffer, snapshot)

      _replaced ->
        state
        |> close_document(uri)
        |> send_did_open(uri, language_id, text, buffer, snapshot)
    end
  end

  @spec close_document(State.t(), String.t()) :: State.t()
  defp close_document(state, uri) do
    send_notification(state, "textDocument/didClose", %{"textDocument" => %{"uri" => uri}})
    Diagnostics.clear(state.diagnostics, state.server_config.name, uri)
    %{state | open_documents: Map.delete(state.open_documents, uri)}
  end

  @spec send_did_open(
          State.t(),
          String.t(),
          String.t(),
          String.t(),
          pid() | nil,
          TextSnapshot.t() | nil
        ) :: State.t()
  defp send_did_open(state, uri, language_id, text, buffer, snapshot) do
    doc = new_open_document(uri, buffer, snapshot)
    state = put_open_document(state, doc)

    send_notification(state, "textDocument/didOpen", %{
      "textDocument" => %{
        "uri" => uri,
        "languageId" => language_id,
        "version" => doc.version,
        "text" => text
      }
    })

    broadcast_document_synced(state, doc)
    state
  end

  @spec new_open_document(String.t(), pid() | nil, TextSnapshot.t() | nil) :: OpenDocument.t()
  defp new_open_document(uri, nil, nil), do: OpenDocument.open(uri)
  defp new_open_document(uri, buffer, snapshot), do: OpenDocument.open(uri, buffer, snapshot)

  @spec put_open_document(State.t(), OpenDocument.t()) :: State.t()
  defp put_open_document(state, %OpenDocument{uri: uri} = doc) do
    %{state | open_documents: Map.put(state.open_documents, uri, doc)}
  end

  @spec queue_document_open(
          State.t(),
          String.t(),
          String.t(),
          String.t(),
          pid() | nil,
          TextSnapshot.t() | nil
        ) :: State.t()
  defp queue_document_open(state, uri, language_id, text, buffer, snapshot) do
    pending_open = %{
      uri: uri,
      language_id: language_id,
      text: text,
      buffer: buffer,
      snapshot: snapshot
    }

    pending = Map.put(state.pending_document_opens, uri, pending_open)
    %{state | pending_document_opens: pending}
  end

  # A queued open moves forward only: a buffer's text replaces the queued text when its sequence is higher.
  # An unbound queued open takes every text, as an open unbound document does.
  @spec update_queued_document_text(
          State.t(),
          String.t(),
          String.t(),
          pid() | nil,
          TextSnapshot.t() | nil
        ) :: State.t()
  defp update_queued_document_text(state, uri, text, buffer, snapshot) do
    case Map.fetch(state.pending_document_opens, uri) do
      {:ok, pending_open} ->
        updated = requeue_document_text(pending_open, text, buffer, snapshot)
        pending = Map.put(state.pending_document_opens, uri, updated)
        %{state | pending_document_opens: pending}

      :error ->
        state
    end
  end

  @spec requeue_document_text(
          State.pending_document_open(),
          String.t(),
          pid() | nil,
          TextSnapshot.t() | nil
        ) :: State.pending_document_open()
  defp requeue_document_text(%{buffer: nil} = pending_open, text, _buffer, _snapshot),
    do: %{pending_open | text: text}

  defp requeue_document_text(
         %{buffer: buffer, snapshot: %TextSnapshot{sequence: queued}} = pending_open,
         text,
         buffer,
         %TextSnapshot{sequence: sequence} = snapshot
       )
       when sequence > queued,
       do: %{pending_open | text: text, snapshot: snapshot}

  defp requeue_document_text(pending_open, _text, _buffer, _snapshot), do: pending_open

  @spec flush_queued_document_opens(State.t()) :: State.t()
  defp flush_queued_document_opens(state) do
    pending_opens = Map.values(state.pending_document_opens)
    state = %{state | pending_document_opens: %{}}

    Enum.reduce(pending_opens, state, fn pending, acc ->
      send_did_open(
        acc,
        pending.uri,
        pending.language_id,
        pending.text,
        pending.buffer,
        pending.snapshot
      )
    end)
  end

  @spec require_formatting_uri(String.t(), map(), String.t()) :: :ok | {:error, :stale_document}
  defp require_formatting_uri("textDocument/formatting", params, uri) do
    if get_in(params, ["textDocument", "uri"]) == uri,
      do: :ok,
      else: {:error, :stale_document}
  end

  defp require_formatting_uri(_method, _params, _uri), do: :ok

  # Admits a request for the buffer state in `snapshot`, sending the snapshot's text first when the server is behind.
  @spec synchronize_document(State.t(), String.t(), pid(), TextSnapshot.t()) ::
          {:ok, State.t(), OpenDocument.t()} | {:error, atom()}
  defp synchronize_document(state, uri, buffer, snapshot) do
    with {:ok, doc} <- fetch_open_document(state, uri) do
      case OpenDocument.admit(doc, buffer, snapshot) do
        {:held, doc} ->
          {:ok, put_open_document(state, doc), doc}

        :behind ->
          state = maybe_send_full_change(state, uri, snapshot.content, buffer, snapshot)
          {:ok, state, Map.fetch!(state.open_documents, uri)}

        {:error, _reason} = error ->
          error
      end
    end
  end

  @spec fetch_open_document(State.t(), String.t()) ::
          {:ok, OpenDocument.t()} | {:error, :unknown_document}
  defp fetch_open_document(state, uri) do
    case Map.fetch(state.open_documents, uri) do
      {:ok, doc} -> {:ok, doc}
      :error -> {:error, :unknown_document}
    end
  end

  @spec maybe_send_full_change(
          State.t(),
          String.t(),
          String.t(),
          pid() | nil,
          TextSnapshot.t() | nil
        ) :: State.t()
  defp maybe_send_full_change(state, uri, text, buffer, snapshot) do
    with {:ok, doc} <- Map.fetch(state.open_documents, uri),
         {:send, doc} <- OpenDocument.full_change(doc, buffer, snapshot) do
      send_full_change(state, doc, text)
    else
      _not_sent -> state
    end
  end

  @spec send_full_change(State.t(), OpenDocument.t(), String.t()) :: State.t()
  defp send_full_change(state, %OpenDocument{} = doc, text) do
    state = put_open_document(state, doc)

    send_notification(state, "textDocument/didChange", %{
      "textDocument" => %{"uri" => doc.uri, "version" => doc.version},
      "contentChanges" => [%{"text" => text}]
    })

    broadcast_document_synced(state, doc)
    state
  end

  @spec maybe_send_incremental_change(
          State.t(),
          String.t(),
          [OpenDocument.sequenced_change()] | [OpenDocument.change()],
          pid() | nil,
          non_neg_integer() | nil
        ) :: State.t()
  defp maybe_send_incremental_change(state, uri, changes, buffer, buffer_revision) do
    case Map.fetch(state.open_documents, uri) do
      {:ok, doc} ->
        outcome = OpenDocument.incremental_change(doc, buffer, changes, buffer_revision)
        apply_incremental_outcome(state, doc, outcome)

      :error ->
        state
    end
  end

  @spec apply_incremental_outcome(
          State.t(),
          OpenDocument.t(),
          {:send, OpenDocument.t(), [OpenDocument.change()]} | :ignore | :gap
        ) :: State.t()
  defp apply_incremental_outcome(state, _held, {:send, doc, changes}),
    do: send_incremental_change(state, doc, changes)

  defp apply_incremental_outcome(state, _held, :ignore), do: state
  defp apply_incremental_outcome(state, held, :gap), do: resynchronize_document(state, held)

  # A change the server's text needs is missing, so the remaining changes cannot be applied to that text.
  # The buffer's whole text contains every change, so sending it repairs the document instead of dropping changes.
  @spec resynchronize_document(State.t(), OpenDocument.t()) :: State.t()
  defp resynchronize_document(state, %OpenDocument{buffer: buffer} = doc) do
    Log.warning(
      :lsp,
      "LSP #{state.server_config.name}: #{doc.uri} missed a change after sequence #{doc.buffer_sequence}; " <>
        "sending the whole text"
    )

    snapshot = Minga.Buffer.text_snapshot(buffer)
    maybe_send_full_change(state, doc.uri, snapshot.content, buffer, snapshot)
  catch
    :exit, _reason -> state
  end

  @spec send_incremental_change(State.t(), OpenDocument.t(), [OpenDocument.change()]) ::
          State.t()
  defp send_incremental_change(state, %OpenDocument{} = doc, changes) do
    state = put_open_document(state, doc)

    content_changes =
      Enum.map(changes, fn {sl, sc, el, ec, text} ->
        %{
          "range" => %{
            "start" => %{"line" => sl, "character" => sc},
            "end" => %{"line" => el, "character" => ec}
          },
          "text" => text
        }
      end)

    send_notification(state, "textDocument/didChange", %{
      "textDocument" => %{"uri" => doc.uri, "version" => doc.version},
      "contentChanges" => content_changes
    })

    broadcast_document_synced(state, doc)
    state
  end

  # Every notification that advances the server's copy of a buffer's document is published after the write.
  # The event names exactly the text the server now holds.
  # A document opened without a buffer has no change sequence to name, so it is not published.
  @spec broadcast_document_synced(State.t(), OpenDocument.t()) :: :ok
  defp broadcast_document_synced(_state, %OpenDocument{buffer: nil}), do: :ok

  defp broadcast_document_synced(state, %OpenDocument{} = doc) do
    Minga.Events.broadcast(
      :lsp_document_synced,
      %DocumentSyncedEvent{
        context: document_context(state, doc),
        semantic_token_legend: state.semantic_token_legend
      },
      state.events_registry
    )
  end

  @spec document_context(State.t(), OpenDocument.t()) :: DocumentContext.t()
  defp document_context(state, %OpenDocument{} = doc) do
    %DocumentContext{
      client: self(),
      buffer: doc.buffer,
      uri: doc.uri,
      buffer_revision: doc.buffer_revision,
      buffer_sequence: doc.buffer_sequence,
      lsp_version: doc.version,
      encoding: state.encoding
    }
  end

  # A semantic token request is sent only for the text the server holds now, and only to a server that offers tokens.
  @spec admit_semantic_tokens(State.t(), DocumentContext.t()) ::
          :ok | {:error, :unsupported | :stale_document}
  defp admit_semantic_tokens(%{semantic_token_legend: nil}, _context), do: {:error, :unsupported}

  defp admit_semantic_tokens(state, %DocumentContext{} = context) do
    case Map.fetch(state.open_documents, context.uri) do
      {:ok, doc} ->
        if OpenDocument.holds?(doc, context.buffer, context.buffer_sequence),
          do: :ok,
          else: {:error, :stale_document}

      :error ->
        {:error, :stale_document}
    end
  end

  # ── Port & Protocol Helpers ────────────────────────────────────────────────

  @spec spawn_server(String.t(), [String.t()], String.t()) :: port()
  defp spawn_server(executable, args, root_path) do
    guard = Path.join(:code.priv_dir(:minga), "minga-lsp-guard")
    argv = [child_stderr_log_path(), executable | args]

    Port.open(
      {:spawn_executable, guard},
      [
        {:args, argv},
        {:cd, String.to_charlist(root_path)},
        {:env, []},
        :binary,
        :exit_status,
        :use_stdio,
        :stream
      ]
    )
  end

  @spec child_stderr_log_path() :: String.t()
  defp child_stderr_log_path do
    log_dir = Minga.UserPaths.data_dir()
    File.mkdir_p!(log_dir)
    Path.join(log_dir, "minga.log")
  end

  @spec find_executable(Minga.LSP.ServerConfig.t()) ::
          {:ok, String.t()} | :error
  defp find_executable(%Minga.LSP.ServerConfig{command: command}) do
    case System.find_executable(command) do
      nil -> :error
      path -> {:ok, path}
    end
  end

  @spec send_request(State.t(), String.t(), map()) :: {integer(), State.t()}
  defp send_request(state, method, params) do
    id = state.next_id
    Log.debug(:lsp, "→ #{method} (id: #{id})")
    msg = JsonRpc.encode_request(id, method, params)
    port_send(state.port, msg)
    {id, %{state | next_id: id + 1}}
  end

  @spec send_notification(State.t(), String.t(), map()) :: :ok
  defp send_notification(state, method, params) do
    Log.debug(:lsp, "→ #{method} (notification)")
    msg = JsonRpc.encode_notification(method, params)
    port_send(state.port, msg)
  end

  @spec send_response(State.t(), JsonRpc.id(), JsonRpc.json_value()) :: :ok
  defp send_response(state, id, result) do
    msg = JsonRpc.encode_response(id, result)
    port_send(state.port, msg)
  end

  @spec send_error_response(State.t(), JsonRpc.id(), integer(), String.t()) :: :ok
  defp send_error_response(state, id, code, message) do
    msg = JsonRpc.encode_error_response(id, code, message)
    port_send(state.port, msg)
  end

  @spec port_send(port(), iodata()) :: :ok
  defp port_send(port, msg) do
    Port.command(port, IO.iodata_to_binary(msg))
    :ok
  end

  @spec put_pending(State.t(), integer(), String.t(), State.pending_from()) :: State.t()
  defp put_pending(state, id, method, from) do
    timer = Process.send_after(self(), {:request_timeout, id}, @request_timeout)
    {request_ref, caller_monitor} = pending_identity(from)

    entry = %{
      method: method,
      from: from,
      timer: timer,
      request_ref: request_ref,
      caller_monitor: caller_monitor
    }

    %{state | requests: RequestRegistry.put(state.requests, id, entry)}
  end

  @spec pending_identity(State.pending_from()) :: {reference() | nil, reference() | nil}
  defp pending_identity({:async, caller, request_ref}) do
    {request_ref, Process.monitor(caller)}
  end

  defp pending_identity(_from), do: {nil, nil}

  @spec cancel_request_by_ref(State.t(), reference()) ::
          {:ok, State.t()} | {:error, :not_found, State.t()}
  defp cancel_request_by_ref(state, ref) do
    case RequestRegistry.id_for_ref(state.requests, ref) do
      {:ok, id} -> {:ok, cancel_request_by_id(state, id)}
      :error -> {:error, :not_found, state}
    end
  end

  @spec cancel_request_by_id(State.t(), integer()) :: State.t()
  defp cancel_request_by_id(state, id) do
    case RequestRegistry.pop(state.requests, id) do
      {nil, _requests} ->
        state

      {entry, requests} ->
        cancel_popped_request(%{state | requests: requests}, id, entry)
    end
  end

  @spec cancel_popped_request(State.t(), integer(), State.pending_entry()) :: State.t()
  defp cancel_popped_request(state, id, entry) do
    send_notification(state, "$/cancelRequest", %{"id" => id})
    release_pending(entry)
    put_canceled_tombstone(state, id)
  end

  @spec release_pending(State.pending_entry()) :: :ok
  defp release_pending(%{timer: timer, caller_monitor: monitor}) do
    if timer, do: Process.cancel_timer(timer)
    if monitor, do: Process.demonitor(monitor, [:flush])
    :ok
  end

  @spec put_canceled_tombstone(State.t(), integer()) :: State.t()
  defp put_canceled_tombstone(state, id) do
    timer =
      Process.send_after(self(), {:expire_canceled_request, id}, @canceled_request_tombstone_ttl)

    %{state | requests: RequestRegistry.put_canceled(state.requests, id, timer)}
  end

  @spec discard_or_log_unknown_response(State.t(), integer()) :: State.t()
  defp discard_or_log_unknown_response(state, id) do
    case RequestRegistry.pop_canceled(state.requests, id) do
      {nil, _requests} ->
        Log.warning(:lsp, "Received response for unknown request id=#{id}")
        state

      {timer, requests} ->
        Process.cancel_timer(timer)
        %{state | requests: requests}
    end
  end

  @spec client_capabilities() :: map()
  defp client_capabilities do
    %{
      "general" => %{
        "positionEncodings" => PositionEncoding.client_supported_encodings()
      },
      "textDocument" => %{
        "synchronization" => %{
          "dynamicRegistration" => false,
          "didSave" => true
        },
        "publishDiagnostics" => %{
          "relatedInformation" => true
        },
        "completion" => %{
          "dynamicRegistration" => false,
          "completionItem" => %{
            "snippetSupport" => false,
            "insertReplaceSupport" => true,
            "documentationFormat" => ["markdown", "plaintext"],
            "resolveSupport" => %{
              "properties" => ["documentation", "detail", "additionalTextEdits"]
            }
          },
          "completionItemKind" => %{
            "valueSet" => Enum.to_list(1..25)
          }
        },
        "definition" => %{
          "dynamicRegistration" => false
        },
        "hover" => %{
          "dynamicRegistration" => false,
          "contentFormat" => ["markdown", "plaintext"]
        },
        "signatureHelp" => %{
          "dynamicRegistration" => false,
          "signatureInformation" => %{
            "documentationFormat" => ["markdown", "plaintext"],
            "parameterInformation" => %{"labelOffsetSupport" => true},
            "activeParameterSupport" => true
          }
        },
        "semanticTokens" => %{
          "dynamicRegistration" => false,
          "requests" => %{
            "full" => true,
            "range" => true
          },
          "tokenTypes" => SemanticTokens.standard_token_types(),
          "tokenModifiers" => SemanticTokens.standard_token_modifiers(),
          "formats" => ["relative"],
          "overlappingTokenSupport" => false,
          "multilineTokenSupport" => false
        },
        "references" => %{
          "dynamicRegistration" => false
        },
        "documentHighlight" => %{
          "dynamicRegistration" => false
        },
        "codeAction" => %{
          "dynamicRegistration" => false,
          "codeActionLiteralSupport" => %{
            "codeActionKind" => %{
              "valueSet" => [
                "quickfix",
                "refactor",
                "refactor.extract",
                "refactor.inline",
                "refactor.rewrite",
                "source",
                "source.organizeImports",
                "source.fixAll"
              ]
            }
          },
          "isPreferredSupport" => true,
          "resolveSupport" => %{
            "properties" => ["edit"]
          }
        },
        "rename" => %{
          "dynamicRegistration" => false,
          "prepareSupport" => true
        },
        "documentSymbol" => %{
          "dynamicRegistration" => false,
          "hierarchicalDocumentSymbolSupport" => true,
          "symbolKind" => %{
            "valueSet" => Enum.to_list(1..26)
          }
        },
        "typeDefinition" => %{
          "dynamicRegistration" => false
        },
        "implementation" => %{
          "dynamicRegistration" => false
        },
        "selectionRange" => %{
          "dynamicRegistration" => false
        },
        "callHierarchy" => %{
          "dynamicRegistration" => false
        },
        "codeLens" => %{
          "dynamicRegistration" => false
        },
        "inlayHint" => %{
          "dynamicRegistration" => false
        },
        "formatting" => %{
          "dynamicRegistration" => false
        },
        "rangeFormatting" => %{
          "dynamicRegistration" => false
        }
      },
      "workspace" => %{
        "configuration" => true,
        "didChangeWatchedFiles" => %{
          "dynamicRegistration" => true
        },
        "symbol" => %{
          "dynamicRegistration" => false,
          "symbolKind" => %{
            "valueSet" => Enum.to_list(1..26)
          }
        },
        "workspaceEdit" => %{
          "documentChanges" => true
        }
      }
    }
  end

  @spec extract_sync_kind(map()) :: :none | :full | :incremental
  defp extract_sync_kind(capabilities) do
    sync = get_in(capabilities, ["textDocumentSync"])

    case sync do
      # TextDocumentSyncOptions object
      %{"change" => 2} -> :incremental
      %{"change" => 1} -> :full
      %{"change" => 0} -> :none
      # Shorthand integer
      2 -> :incremental
      1 -> :full
      0 -> :none
      # Default to full
      _ -> :full
    end
  end

  @spec reply_to_caller(State.pending_from(), term()) :: :ok
  defp reply_to_caller(nil, _result), do: :ok

  defp reply_to_caller({:async, caller, ref}, result) do
    send(caller, {:lsp_response, ref, result})
    :ok
  end

  defp reply_to_caller(from, result) do
    GenServer.reply(from, result)
    :ok
  end

  @spec broadcast_status_changed(State.t(), Minga.Events.LspStatusEvent.status(), term()) :: :ok
  defp broadcast_status_changed(state, status, failure \\ nil) do
    Minga.Events.LspStatusEvent.publish(
      {state.server_config.name, state.root_path},
      status,
      state.events_registry,
      failure
    )
  end
end
