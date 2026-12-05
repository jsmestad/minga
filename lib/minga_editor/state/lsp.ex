defmodule MingaEditor.State.LSP do
  @moduledoc """
  LSP coordination state for the Editor.

  Groups the Editor's LSP-related fields into a focused sub-struct:
  server status tracking, cached responses (code lenses, inlay hints,
  selection ranges), and debounce timers for highlight and inlay hint
  requests.

  All mutations go through functions on this module. Other modules
  read fields directly but never do `%{lsp | field: value}`.
  """

  alias Minga.Events.LspStatusEvent
  alias MingaEditor.State.LSP.FormatOperation
  alias MingaEditor.State.LSP.PendingRequests
  alias MingaEditor.State.LSP.SemanticRequests
  alias MingaEditor.UI.Highlight.SemanticLayer

  @type server_instance :: {atom(), String.t() | nil}
  @type server_status ::
          :starting | :initializing | :ready | {:crashed, term(), reference() | nil}
  @type navigation_kind :: :definition | :peek_definition | :type_definition | :implementation
  @type current_origin_response_kind ::
          {navigation_kind(), Minga.LSP.PositionEncoding.encoding()}
          | :document_highlight
          | :code_action
          | :prepare_rename
          | :document_symbol
          | :workspace_symbol
          | :selection_range
          | :prepare_call_hierarchy
          | :prepare_outgoing_hierarchy
          | :incoming_calls
          | :outgoing_calls
          | :code_lens
          | :code_lens_resolve
  @type pending_request :: PendingRequests.request()
  @type workspace_generation :: PendingRequests.workspace_generation()
  @type semantic_layer :: SemanticLayer.t()
  @type operation_request ::
          {:operation, :references | :rename, MingaEditor.State.Operation.id(),
           MingaEditor.State.Tab.id() | nil}
          | {:operation, :references | :rename, MingaEditor.State.Operation.id(),
             MingaEditor.State.Tab.id() | nil, Minga.LSP.PositionEncoding.encoding() | nil}
          | {:workspace_operation, :rename, MingaEditor.State.Operation.id(),
             MingaEditor.State.Tab.id() | nil, Minga.LSP.DocumentContext.t()}

  @type t :: %__MODULE__{
          status: MingaEditor.Shell.Traditional.Modeline.lsp_status(),
          server_statuses: %{server_instance() => server_status()},
          code_lenses: [map()],
          inlay_hints: [map()],
          selection_ranges: [map()] | nil,
          selection_range_index: non_neg_integer(),
          pending_requests: PendingRequests.t(),
          semantic_tokens: %{pid() => semantic_layer()},
          semantic_token_revisions: %{pid() => reference()},
          semantic_requests: SemanticRequests.t(),
          semantic_clients: %{pid() => reference()},
          sync_table: atom(),
          highlight_debounce_timer: reference() | nil,
          inlay_hint_debounce_timer: reference() | nil,
          last_inlay_viewport_top: non_neg_integer() | nil
        }

  defstruct status: :none,
            server_statuses: %{},
            code_lenses: [],
            inlay_hints: [],
            selection_ranges: nil,
            selection_range_index: 0,
            pending_requests: PendingRequests.new(),
            semantic_tokens: %{},
            semantic_token_revisions: %{},
            semantic_requests: %SemanticRequests{},
            semantic_clients: %{},
            sync_table: Minga.LSP.SyncServer.Registry,
            highlight_debounce_timer: nil,
            inlay_hint_debounce_timer: nil,
            last_inlay_viewport_top: nil

  @doc """
  Returns empty LSP state.

  `sync_table` names the `Minga.LSP.SyncServer` table the Editor reads a buffer's language clients from (`Minga.LSP.SyncServer.clients_for_buffer/2`). It defaults to the production table, `Minga.LSP.SyncServer.registry_table/0`; a test passes a private one.
  """
  @spec new(keyword()) :: t()
  def new(opts \\ []) when is_list(opts),
    do: %__MODULE__{
      sync_table: Keyword.get(opts, :sync_table, Minga.LSP.SyncServer.Registry)
    }

  # ── Status tracking ──────────────────────────────────────────────────────

  @doc """
  Records an instance transition. A failed instance stays failed until document reconciliation is confirmed; an explicit stop retires it.
  """
  @spec update_server_status(t(), LspStatusEvent.t()) :: t()
  def update_server_status(%__MODULE__{} = lsp, %LspStatusEvent{} = event) do
    key = {event.name, event.uri}

    server_statuses =
      case event.status do
        :stopped -> Map.delete(lsp.server_statuses, key)
        :crashed -> Map.put(lsp.server_statuses, key, {:crashed, event.failure, nil})
        :ready -> ready_instance(lsp.server_statuses, key, event.reconciliation_ref)
        phase -> Map.update(lsp.server_statuses, key, phase, &retrying_status(&1, phase))
      end

    %{lsp | server_statuses: server_statuses, status: aggregate(server_statuses)}
  end

  @doc "Reports failed instance identities and their last failure reason."
  @spec failed_servers(t()) :: [{server_instance(), term()}]
  def failed_servers(%__MODULE__{server_statuses: statuses}) do
    for {instance, {:crashed, reason, _ref}} <- statuses, do: {instance, reason}
  end

  @doc "Checks whether the exact instance still needs recovery."
  @spec failed_server?(t(), server_instance()) :: boolean()
  def failed_server?(%__MODULE__{server_statuses: statuses}, instance) do
    match?({:crashed, _, _}, Map.get(statuses, instance))
  end

  @doc "Correlates a ready handshake with a reconciliation of this exact instance's documents."
  @spec begin_reconciliation(t(), server_instance(), reference()) :: t()
  def begin_reconciliation(%__MODULE__{} = lsp, instance, ref) when is_reference(ref) do
    case Map.fetch(lsp.server_statuses, instance) do
      {:ok, {:crashed, reason, _previous}} ->
        %{lsp | server_statuses: Map.put(lsp.server_statuses, instance, {:crashed, reason, ref})}

      _not_failed ->
        lsp
    end
  end

  @spec ready_instance(
          %{server_instance() => server_status()},
          server_instance(),
          reference() | nil
        ) ::
          %{server_instance() => server_status()}
  defp ready_instance(statuses, instance, ref) do
    case Map.get(statuses, instance) do
      {:crashed, _reason, ^ref} when is_reference(ref) ->
        Map.put(statuses, instance, :ready)

      {:crashed, _reason, _other} ->
        statuses

      _running_or_unknown when is_nil(ref) ->
        Map.put(statuses, instance, :ready)

      _stale_confirmation ->
        statuses
    end
  end

  @spec retrying_status(server_status(), :starting | :initializing) :: server_status()
  defp retrying_status({:crashed, _reason, _ref} = failure, _phase), do: failure
  defp retrying_status(_status, phase), do: phase

  # ── Code lenses ──────────────────────────────────────────────────────────

  @doc "Replaces the stored code lenses."
  @spec set_code_lenses(t(), [map()]) :: t()
  def set_code_lenses(%__MODULE__{} = lsp, lenses) when is_list(lenses) do
    %{lsp | code_lenses: lenses}
  end

  @doc "Appends a single resolved code lens entry."
  @spec append_code_lens(t(), map()) :: t()
  def append_code_lens(%__MODULE__{} = lsp, entry) when is_map(entry) do
    %{lsp | code_lenses: Enum.concat(lsp.code_lenses, [entry])}
  end

  # ── Inlay hints ──────────────────────────────────────────────────────────

  @doc "Replaces the stored inlay hints."
  @spec set_inlay_hints(t(), [map()]) :: t()
  def set_inlay_hints(%__MODULE__{} = lsp, hints) when is_list(hints) do
    %{lsp | inlay_hints: hints}
  end

  # ── Selection ranges ─────────────────────────────────────────────────────

  @doc "Stores a selection range chain and resets the index to 0."
  @spec set_selection_ranges(t(), [map()]) :: t()
  def set_selection_ranges(%__MODULE__{} = lsp, ranges) when is_list(ranges) do
    %{lsp | selection_ranges: ranges, selection_range_index: 0}
  end

  @doc "Clears the stored selection ranges and resets the index."
  @spec clear_selection_ranges(t()) :: t()
  def clear_selection_ranges(%__MODULE__{} = lsp) do
    %{lsp | selection_ranges: nil, selection_range_index: 0}
  end

  @doc "Moves the selection range index forward (expand) by one step."
  @spec expand_selection(t()) :: t()
  def expand_selection(%__MODULE__{selection_range_index: idx} = lsp) do
    %{lsp | selection_range_index: idx + 1}
  end

  @doc "Moves the selection range index backward (shrink) by one step."
  @spec shrink_selection(t()) :: t()
  def shrink_selection(%__MODULE__{selection_range_index: idx} = lsp) when idx > 0 do
    %{lsp | selection_range_index: idx - 1}
  end

  # ── Pending requests and formatting operations ────────────────────────────

  @spec track_response_request(
          t(),
          reference(),
          current_origin_response_kind(),
          pid(),
          pid(),
          non_neg_integer(),
          MingaEditor.State.Tab.id() | nil,
          {non_neg_integer(), non_neg_integer()} | nil
        ) :: t()
  def track_response_request(
        %__MODULE__{} = lsp,
        ref,
        kind,
        client,
        buffer,
        version,
        tab_id,
        cursor
      )
      when is_reference(ref) do
    {:ok, pending_requests} =
      PendingRequests.track_response(
        lsp.pending_requests,
        ref,
        kind,
        client,
        buffer,
        version,
        tab_id,
        cursor
      )

    %{lsp | pending_requests: pending_requests}
  end

  @spec track_inlay_hint_request(
          t(),
          reference(),
          pid(),
          pid(),
          non_neg_integer(),
          MingaEditor.State.Tab.id() | nil,
          non_neg_integer(),
          pos_integer()
        ) :: t()
  def track_inlay_hint_request(
        %__MODULE__{} = lsp,
        ref,
        client,
        buffer,
        version,
        tab_id,
        viewport_top,
        viewport_rows
      ) do
    accept_pending(
      lsp,
      PendingRequests.track_inlay_hint(
        lsp.pending_requests,
        ref,
        client,
        buffer,
        version,
        tab_id,
        viewport_top,
        viewport_rows
      )
    )
  end

  @typedoc "Lazy resolve request identity tracked until its LSP response arrives."
  @type resolve_tracking_fact ::
          {reference(), pid(), pid(), non_neg_integer(), reference(), non_neg_integer(),
           Minga.Editing.Completion.Item.provider_id(), Minga.Editing.Completion.Item.id(), map()}

  @doc "Tracks one provider-owned completion result request."
  @spec track_completion_result_request(t(), MingaEditor.CompletionTrigger.tracking_fact()) :: t()
  def track_completion_result_request(%__MODULE__{} = lsp, fact) do
    accept_pending(
      lsp,
      PendingRequests.track_completion_result(lsp.pending_requests, fact)
    )
  end

  @doc "Tracks a legacy completion request that predates stable session ownership."
  @spec track_completion_result_request(
          t(),
          reference(),
          MingaEditor.CompletionTrigger.response_role(),
          pid(),
          pid(),
          non_neg_integer(),
          non_neg_integer(),
          {non_neg_integer(), non_neg_integer()}
        ) :: t()
  def track_completion_result_request(lsp, ref, role, client, buffer, version, gen, pos) do
    accept_pending(
      lsp,
      PendingRequests.track_completion_result(
        lsp.pending_requests,
        ref,
        role,
        client,
        buffer,
        version,
        gen,
        pos
      )
    )
  end

  @doc "Tracks one lazy completion resolve request by its stable identity."
  @spec track_completion_resolve_request(t(), resolve_tracking_fact()) :: t()
  def track_completion_resolve_request(%__MODULE__{} = lsp, fact) do
    accept_pending(
      lsp,
      PendingRequests.track_completion_resolve(lsp.pending_requests, fact)
    )
  end

  @doc "Tracks a legacy completion resolve request that predates stable item identity."
  @spec track_completion_resolve_request(
          t(),
          reference(),
          pid(),
          pid(),
          non_neg_integer(),
          non_neg_integer(),
          map()
        ) :: t()
  def track_completion_resolve_request(lsp, ref, client, buffer, version, gen, raw_item) do
    accept_pending(
      lsp,
      PendingRequests.track_completion_resolve(
        lsp.pending_requests,
        ref,
        client,
        buffer,
        version,
        gen,
        raw_item
      )
    )
  end

  @spec track_signature_help_request(
          t(),
          reference(),
          pid(),
          pid(),
          non_neg_integer(),
          {non_neg_integer(), non_neg_integer()}
        ) :: t()
  def track_signature_help_request(%__MODULE__{} = lsp, ref, client, buffer, version, cursor) do
    accept_pending(
      lsp,
      PendingRequests.track_signature_help(
        lsp.pending_requests,
        ref,
        client,
        buffer,
        version,
        cursor
      )
    )
  end

  @doc "Tracks a hover reply for the popup workflow to admit using its actual request ref."
  @spec track_hover_request(t(), reference(), pid()) :: t()
  def track_hover_request(%__MODULE__{} = lsp, ref, client) do
    accept_pending(lsp, PendingRequests.track_hover(lsp.pending_requests, ref, client))
  end

  # ── Semantic token requests ──────────────────────────────────────────────

  @doc """
  Records the latest synced state of a buffer's document, as its language server announced it (`MingaEditor.State.LSP.SemanticRequests.synced/3`). Returns a request the client still holds for the previous state, for cancellation.
  """
  @spec semantic_synced(
          t(),
          Minga.LSP.DocumentContext.t(),
          Minga.LSP.DocumentSyncedEvent.legend() | nil
        ) :: {t(), SemanticRequests.cancel()}
  def semantic_synced(%__MODULE__{} = lsp, context, legend) do
    {requests, cancel} = SemanticRequests.synced(lsp.semantic_requests, context, legend)
    {%{lsp | semantic_requests: requests}, cancel}
  end

  @doc "Returns whether a language server's synced state of the buffer's document is recorded."
  @spec semantic_synced?(t(), pid()) :: boolean()
  def semantic_synced?(%__MODULE__{} = lsp, buffer),
    do: SemanticRequests.tracked?(lsp.semantic_requests, buffer)

  @doc "Returns the synced state to request for a buffer, when one is due."
  @spec semantic_due(t(), pid()) :: {:ok, Minga.LSP.DocumentContext.t()} | :not_due
  def semantic_due(%__MODULE__{} = lsp, buffer),
    do: SemanticRequests.due(lsp.semantic_requests, buffer)

  @doc "Records that a buffer's due synced state was requested under `ref`."
  @spec semantic_requested(t(), pid(), reference()) :: t()
  def semantic_requested(%__MODULE__{} = lsp, buffer, ref),
    do: %{lsp | semantic_requests: SemanticRequests.requested(lsp.semantic_requests, buffer, ref)}

  @doc "Finds the semantic token request an answer under `ref` belongs to, if a buffer is still waiting for it."
  @spec fetch_semantic_request(t(), reference()) ::
          {:ok, pid(), Minga.LSP.DocumentContext.t(), Minga.LSP.DocumentSyncedEvent.legend()}
          | :unknown
  def fetch_semantic_request(%__MODULE__{} = lsp, ref),
    do: SemanticRequests.fetch_requested(lsp.semantic_requests, ref)

  @doc "Records that the answer under `ref` is being converted in the buffer's process into records indexing `names`."
  @spec semantic_converting(t(), reference(), tuple()) :: t()
  def semantic_converting(%__MODULE__{} = lsp, ref, names),
    do: %{lsp | semantic_requests: SemanticRequests.converting(lsp.semantic_requests, ref, names)}

  @doc "Settles the semantic token request under `ref` without a result."
  @spec settle_semantic_request(t(), reference()) :: t()
  def settle_semantic_request(%__MODULE__{} = lsp, ref),
    do: %{lsp | semantic_requests: SemanticRequests.settle(lsp.semantic_requests, ref)}

  @doc """
  Takes the conversion under `ref`, if its buffer is still waiting for it: the buffer, the capture names and the change sequence of the text the converted records describe.
  """
  @spec take_semantic_conversion(t(), reference()) ::
          {:ok, pid(), tuple(), Minga.Buffer.ChangeLog.sequence(), t()} | :unknown
  def take_semantic_conversion(%__MODULE__{} = lsp, ref) do
    case SemanticRequests.converted(lsp.semantic_requests, ref) do
      {:ok, buffer, names, sequence, requests} ->
        {:ok, buffer, names, sequence, %{lsp | semantic_requests: requests}}

      :unknown ->
        :unknown
    end
  end

  @doc """
  Follows a buffer change for the buffer's semantic token request: a change past its synced state settles it (`MingaEditor.State.LSP.SemanticRequests.buffer_changed/3`). Returns a request the client still holds, for cancellation.
  """
  @spec semantic_buffer_changed(t(), pid(), Minga.Buffer.ChangeLog.sequence()) ::
          {t(), SemanticRequests.cancel()}
  def semantic_buffer_changed(%__MODULE__{} = lsp, buffer, sequence) do
    {requests, cancel} = SemanticRequests.buffer_changed(lsp.semantic_requests, buffer, sequence)
    {%{lsp | semantic_requests: requests}, cancel}
  end

  @doc "Returns whether a language client is monitored for the semantic tokens it supplies."
  @spec semantic_client_monitored?(t(), pid()) :: boolean()
  def semantic_client_monitored?(%__MODULE__{} = lsp, client),
    do: Map.has_key?(lsp.semantic_clients, client)

  @doc "Records the monitor of a language client that supplies semantic tokens."
  @spec monitor_semantic_client(t(), pid(), reference()) :: t()
  def monitor_semantic_client(%__MODULE__{} = lsp, client, monitor)
      when is_pid(client) and is_reference(monitor),
      do: %{lsp | semantic_clients: Map.put(lsp.semantic_clients, client, monitor)}

  @doc """
  Forgets a language client that exited, with its monitor `monitor`: every buffer whose tokens it supplied loses them, and their requests are forgotten. Returns the buffers whose tokens were dropped, or `:unknown` for another monitor.
  """
  @spec semantic_client_down(t(), reference(), pid()) :: {:ok, [pid()], t()} | :unknown
  def semantic_client_down(%__MODULE__{} = lsp, monitor, client) do
    case Map.fetch(lsp.semantic_clients, client) do
      {:ok, ^monitor} ->
        buffers = SemanticRequests.buffers_of_client(lsp.semantic_requests, client)
        lsp = %{lsp | semantic_clients: Map.delete(lsp.semantic_clients, client)}
        {:ok, buffers, Enum.reduce(buffers, lsp, &drop_semantic_tokens(&2, &1))}

      _other ->
        :unknown
    end
  end

  @doc "Drops a buffer's semantic tokens and its request: no server supplies them any more."
  @spec drop_semantic_tokens(t(), pid()) :: t()
  def drop_semantic_tokens(%__MODULE__{} = lsp, buffer) when is_pid(buffer) do
    {requests, _cancel} = SemanticRequests.forget(lsp.semantic_requests, buffer)
    clear_semantic_tokens(%{lsp | semantic_requests: requests}, buffer)
  end

  @doc """
  Installs a buffer's accepted semantic token result: its capture names and the lines of records converted from the text at buffer change `sequence` (`MingaEditor.UI.Highlight.SemanticLayer.install/4`).
  """
  @spec accept_semantic_tokens(
          t(),
          pid(),
          tuple(),
          Minga.Language.Highlight.LineSpans.lines(),
          Minga.Buffer.ChangeLog.sequence()
        ) :: t()
  def accept_semantic_tokens(%__MODULE__{} = lsp, buffer, names, lines, sequence)
      when is_pid(buffer) and is_tuple(names) and is_tuple(lines) and is_integer(sequence) do
    layer = SemanticLayer.install(Map.get(lsp.semantic_tokens, buffer), names, lines, sequence)
    put_semantic_layer(lsp, buffer, layer)
  end

  @doc """
  Carries a buffer's semantic tokens through one of its changes, so they stay on their characters until the next result (`MingaEditor.UI.Highlight.SemanticLayer.apply_buffer_change/3`). A buffer without tokens is left alone.
  """
  @spec follow_buffer_change(
          t(),
          pid(),
          Minga.Buffer.EditDelta.t() | nil,
          Minga.Buffer.ChangeLog.sequence()
        ) :: t()
  def follow_buffer_change(%__MODULE__{} = lsp, buffer, delta, sequence) when is_pid(buffer) do
    case Map.fetch(lsp.semantic_tokens, buffer) do
      # A change the layer already reflects leaves its sequence, and the layer, as they were.
      {:ok, layer} ->
        moved = SemanticLayer.apply_buffer_change(layer, delta, sequence)

        if moved.sequence == layer.sequence,
          do: lsp,
          else: put_semantic_layer(lsp, buffer, moved)

      :error ->
        lsp
    end
  end

  # A new revision for every change of the layer, so the renderer receives it.
  @spec put_semantic_layer(t(), pid(), SemanticLayer.t()) :: t()
  defp put_semantic_layer(lsp, buffer, layer),
    do: %{
      lsp
      | semantic_tokens: Map.put(lsp.semantic_tokens, buffer, layer),
        semantic_token_revisions: Map.put(lsp.semantic_token_revisions, buffer, make_ref())
    }

  @spec clear_semantic_tokens(t(), pid()) :: t()
  def clear_semantic_tokens(%__MODULE__{} = lsp, buffer) when is_pid(buffer),
    do: %{
      lsp
      | semantic_tokens: Map.delete(lsp.semantic_tokens, buffer),
        semantic_token_revisions: Map.delete(lsp.semantic_token_revisions, buffer)
    }

  @spec retire_buffer(t(), pid()) :: t()
  def retire_buffer(%__MODULE__{} = lsp, buffer) when is_pid(buffer) do
    lsp = drop_semantic_tokens(lsp, buffer)
    %{lsp | pending_requests: PendingRequests.retire_buffer(lsp.pending_requests, buffer)}
  end

  @doc "Tracks an Editor-global LSP request for a structured operation."
  @spec track_operation_request(
          t(),
          reference(),
          :references | :rename,
          MingaEditor.State.Operation.id(),
          MingaEditor.State.Tab.id() | nil
        ) :: t()
  def track_operation_request(%__MODULE__{} = lsp, ref, kind, operation_id, tab_id),
    do: track_operation_request(lsp, ref, kind, operation_id, tab_id, nil)

  @spec track_operation_request(
          t(),
          reference(),
          :references | :rename,
          MingaEditor.State.Operation.id(),
          MingaEditor.State.Tab.id() | nil,
          Minga.LSP.PositionEncoding.encoding() | nil
        ) :: t()
  def track_operation_request(%__MODULE__{} = lsp, ref, kind, operation_id, tab_id, encoding) do
    {:ok, pending_requests} =
      PendingRequests.track_operation(
        lsp.pending_requests,
        ref,
        kind,
        operation_id,
        tab_id,
        encoding
      )

    %{lsp | pending_requests: pending_requests}
  end

  @doc "Tracks a code-action response with its producing document context."
  @spec track_workspace_response_request(
          t(),
          reference(),
          :code_action,
          Minga.LSP.DocumentContext.t(),
          MingaEditor.State.Tab.id() | nil,
          {non_neg_integer(), non_neg_integer()}
        ) :: t()
  def track_workspace_response_request(lsp, ref, kind, context, tab_id, cursor) do
    accept_pending(
      lsp,
      PendingRequests.track_workspace_response(
        lsp.pending_requests,
        ref,
        kind,
        context,
        tab_id,
        cursor
      )
    )
  end

  @doc "Returns whether a code-action generation is still current for its origin buffer."
  @spec workspace_generation_current?(t(), :code_action, pid(), workspace_generation()) ::
          boolean()
  def workspace_generation_current?(lsp, kind, buffer, generation) do
    PendingRequests.workspace_generation_current?(
      lsp.pending_requests,
      kind,
      buffer,
      generation
    )
  end

  @doc "Tracks a rename operation with its producing document context."
  @spec track_workspace_operation_request(
          t(),
          reference(),
          :rename,
          MingaEditor.State.Operation.id(),
          MingaEditor.State.Tab.id() | nil,
          Minga.LSP.DocumentContext.t()
        ) :: t()
  def track_workspace_operation_request(lsp, ref, kind, operation_id, tab_id, context) do
    accept_pending(
      lsp,
      PendingRequests.track_workspace_operation(
        lsp.pending_requests,
        ref,
        kind,
        operation_id,
        tab_id,
        context
      )
    )
  end

  @doc "Tracks an Editor-global formatting operation."
  @spec track_format(t(), FormatOperation.t()) :: t()
  def track_format(%__MODULE__{} = lsp, %FormatOperation{} = operation) do
    {:ok, pending_requests} = PendingRequests.track_format(lsp.pending_requests, operation)
    %{lsp | pending_requests: pending_requests}
  end

  @doc "Takes an Editor-global LSP request by response reference."
  @spec take_pending_request(t(), reference()) :: {:ok, pending_request(), t()} | :error
  def take_pending_request(%__MODULE__{} = lsp, ref) when is_reference(ref) do
    case PendingRequests.take(lsp.pending_requests, ref) do
      {:ok, request, pending_requests} ->
        {:ok, request, %{lsp | pending_requests: pending_requests}}

      :error ->
        :error
    end
  end

  @doc "Takes all structured operation requests originating from one departing tab."
  @spec take_operation_requests_for_tab(t(), pos_integer()) :: {[operation_request()], t()}
  def take_operation_requests_for_tab(%__MODULE__{} = lsp, tab_id) do
    {requests, pending_requests} =
      PendingRequests.take_operations_for_tab(lsp.pending_requests, tab_id)

    {requests, %{lsp | pending_requests: pending_requests}}
  end

  @doc "Drops pending requests owned by the active completion lifecycle."
  @spec drop_completion_requests(t()) :: t()
  def drop_completion_requests(%__MODULE__{} = lsp) do
    %{lsp | pending_requests: PendingRequests.drop_completion_requests(lsp.pending_requests)}
  end

  @doc "Fetches an Editor-global LSP pending request by response reference."
  @spec fetch_pending_request(t(), reference()) :: {:ok, pending_request()} | :error
  def fetch_pending_request(%__MODULE__{} = lsp, ref) when is_reference(ref) do
    PendingRequests.fetch(lsp.pending_requests, ref)
  end

  @doc "Fetches a formatting operation by request reference."
  @spec fetch_format(t(), reference()) :: {:ok, FormatOperation.t()} | :error
  def fetch_format(%__MODULE__{} = lsp, ref) when is_reference(ref) do
    PendingRequests.fetch_format(lsp.pending_requests, ref)
  end

  @doc "Returns the formatting operation for one Buffer."
  @spec format_for_buffer(t(), pid()) :: FormatOperation.t() | nil
  def format_for_buffer(%__MODULE__{} = lsp, buffer) when is_pid(buffer) do
    PendingRequests.format_for_buffer(lsp.pending_requests, buffer)
  end

  @doc "Returns the newest active formatting operation."
  @spec newest_format(t()) :: FormatOperation.t() | nil
  def newest_format(%__MODULE__{} = lsp), do: PendingRequests.newest_format(lsp.pending_requests)

  @doc "Drops a formatting operation by request reference."
  @spec drop_format(t(), reference()) :: t()
  def drop_format(%__MODULE__{} = lsp, ref) when is_reference(ref) do
    %{lsp | pending_requests: PendingRequests.drop_format(lsp.pending_requests, ref)}
  end

  @doc "Returns whether a formatting operation is active."
  @spec format_active?(t(), reference()) :: boolean()
  def format_active?(%__MODULE__{} = lsp, ref) when is_reference(ref) do
    PendingRequests.format_active?(lsp.pending_requests, ref)
  end

  # ── Highlight debounce timer ─────────────────────────────────────────────

  @doc "Sets the highlight debounce timer reference."
  @spec set_highlight_timer(t(), reference()) :: t()
  def set_highlight_timer(%__MODULE__{} = lsp, timer) when is_reference(timer) do
    %{lsp | highlight_debounce_timer: timer}
  end

  @doc "Returns a pure instruction for canceling the highlight debounce timer."
  @spec cancel_highlight_timer(t()) :: {:cancel_timer, t(), reference() | nil}
  def cancel_highlight_timer(%__MODULE__{highlight_debounce_timer: nil} = lsp),
    do: {:cancel_timer, lsp, nil}

  def cancel_highlight_timer(%__MODULE__{highlight_debounce_timer: timer} = lsp) do
    {:cancel_timer, %{lsp | highlight_debounce_timer: nil}, timer}
  end

  # ── Inlay hint debounce timer ────────────────────────────────────────────

  @doc "Sets the inlay hint debounce timer and records the viewport top."
  @spec set_inlay_hint_timer(t(), reference(), non_neg_integer()) :: t()
  def set_inlay_hint_timer(%__MODULE__{} = lsp, timer, viewport_top)
      when is_reference(timer) do
    %{lsp | inlay_hint_debounce_timer: timer, last_inlay_viewport_top: viewport_top}
  end

  @doc "Records the viewport top used by the latest inlay-hint request."
  @spec remember_inlay_viewport(t(), non_neg_integer()) :: t()
  def remember_inlay_viewport(%__MODULE__{} = lsp, viewport_top) do
    %{lsp | last_inlay_viewport_top: viewport_top}
  end

  @doc "Returns a pure instruction for canceling the inlay hint debounce timer."
  @spec cancel_inlay_hint_timer(t()) :: {:cancel_timer, t(), reference() | nil}
  def cancel_inlay_hint_timer(%__MODULE__{inlay_hint_debounce_timer: nil} = lsp),
    do: {:cancel_timer, lsp, nil}

  def cancel_inlay_hint_timer(%__MODULE__{inlay_hint_debounce_timer: timer} = lsp) do
    {:cancel_timer, %{lsp | inlay_hint_debounce_timer: nil}, timer}
  end

  @doc "Clears the inlay hint debounce timer reference without cancelling it."
  @spec clear_inlay_hint_timer(t()) :: t()
  def clear_inlay_hint_timer(%__MODULE__{} = lsp) do
    %{lsp | inlay_hint_debounce_timer: nil}
  end

  @spec accept_pending(t(), {:ok, PendingRequests.t()}) :: t()
  defp accept_pending(%__MODULE__{} = lsp, {:ok, pending_requests}),
    do: %{lsp | pending_requests: pending_requests}

  @doc "Clears the highlight debounce timer reference without cancelling it."
  @spec clear_highlight_timer(t()) :: t()
  def clear_highlight_timer(%__MODULE__{} = lsp) do
    %{lsp | highlight_debounce_timer: nil}
  end

  # ── Aggregation ──────────────────────────────────────────────────────────

  # Derives an aggregate LSP status from the per-server status map.
  # A healthy peer must not hide a failed server instance.
  @spec aggregate(%{server_instance() => server_status()}) ::
          MingaEditor.Shell.Traditional.Modeline.lsp_status()
  defp aggregate(server_statuses) when server_statuses == %{}, do: :none

  defp aggregate(server_statuses) do
    server_statuses
    |> Map.values()
    |> Enum.reduce(:none, fn
      {:crashed, _, _}, _acc -> :error
      _status, :error -> :error
      :ready, _acc -> :ready
      _status, :ready -> :ready
      :initializing, _acc -> :initializing
      _status, :initializing -> :initializing
      :starting, _acc -> :starting
      _status, :starting -> :starting
      _status, acc -> acc
    end)
  end
end
