defmodule MingaEditor.SemanticTokenSync do
  @moduledoc """
  Requests a buffer's semantic tokens when its language server has its text, and paints only the answer for the newest text (#4483).

  ## When tokens are requested

  `Minga.LSP.Client` publishes `:lsp_document_synced` each time a server's copy of a buffer's document advances: the first open, an open queued until the server was ready, the open a replacement client sends after a restart, and every change. The event names the text the server now holds by buffer change sequence, and carries the server's token legend. `document_synced/2` records it for the buffer's primary client (`MingaEditor.State.LSP.SemanticRequests`) and, for a buffer a window shows, requests tokens for exactly that text (`Minga.LSP.Client.request_semantic_tokens/1`). The client sends the request only while the server still holds that text, so a request never reaches a server that has moved on. A hidden buffer keeps its latest synced state and requests it when a window shows it again (`buffers_shown/1`, called when the Editor starts and when the active buffer, window or tab changes). A shown buffer with no synced state recorded, as after an Editor restart while its language clients stayed up, asks its primary client to announce the document it holds again (`Minga.LSP.Client.announce_document/2`). A newer synced state supersedes a request still waiting: the client cancels it with `$/cancelRequest`.

  ## Which answer is painted

  An answer is taken only for the request its buffer is waiting for. A change of the buffer past the request's text settles the request (`buffer_changed/3`), because its answer would describe text the buffer has left; the change reaches the server and its synced state is requested next. The answer is converted where the text lives: this process gives each token an id in the layer's names and packs the tokens into one binary (`Minga.LSP.SemanticTokens.pack/2`), and the buffer's process converts their columns to bytes of its lines at the request's change sequence (`Minga.Buffer.request_lines/5`) and sends one packed binary of per-line records back. A buffer at another sequence answers `:stale` and nothing is painted. Converted records are installed at that sequence (`MingaEditor.State.LSP.accept_semantic_tokens/5`). The buffer sends the converted records before any later change, so the layer has followed every change up to that sequence and none after it, and the records replace it line by line.

  Nothing here waits on another process: the request, its cancellation and the conversion are messages, and the client's legend and position encoding come with the synced state.

  ## When tokens are dropped

  A buffer keeps its tokens while new ones are on their way: `MingaEditor.State.LSP.follow_buffer_change/4` carries them through each edit. They are dropped when no server supplies them: its primary client's synced state says the server offers no semantic tokens, or the client that supplied them exits (`client_down/3`). A replacement client's first synced state requests them again.
  """

  alias Minga.Buffer
  alias Minga.Language.Highlight.LineSpans
  alias Minga.LSP.Client
  alias Minga.LSP.DocumentContext
  alias Minga.LSP.DocumentSyncedEvent
  alias Minga.LSP.SemanticTokens
  alias Minga.LSP.SyncServer
  alias MingaEditor.State, as: EditorState
  alias MingaEditor.State.LSP, as: LSPState
  alias MingaEditor.State.LSP.SemanticRequests

  @typedoc "What a converted answer did: installed tokens a frame must show, or nothing."
  @type install_outcome :: :installed | :dropped

  @doc """
  Records a language server's synced document state, and requests its tokens when a window shows the buffer.

  Only the buffer's primary client supplies its tokens; another client's state is ignored. A state without a legend means the server offers no semantic tokens, so the buffer's tokens are dropped.
  """
  @spec document_synced(EditorState.t(), DocumentSyncedEvent.t()) :: EditorState.t()
  def document_synced(
        %EditorState{} = state,
        %DocumentSyncedEvent{context: %DocumentContext{} = context, semantic_token_legend: legend}
      ) do
    if primary_client?(state.lsp, context.buffer, context.client) do
      state
      |> install_superseding(LSPState.semantic_synced(state.lsp, context, legend))
      |> monitor_client(context.client)
      |> drop_unsupported(context.buffer, legend)
      |> request_if_shown(context.buffer)
    else
      state
    end
  end

  @doc "Requests the latest synced state of a buffer that a window now shows, unless it was already requested."
  @spec buffer_shown(EditorState.t(), pid()) :: EditorState.t()
  def buffer_shown(%EditorState{} = state, buffer) when is_pid(buffer) do
    case LSPState.semantic_due(state.lsp, buffer) do
      {:ok, context} ->
        ref = Client.request_semantic_tokens(context)
        %{state | lsp: LSPState.semantic_requested(state.lsp, buffer, ref)}

      :not_due ->
        state
    end
  end

  @doc """
  Requests the latest synced state of every buffer the active window or another window shows, where one is due.

  Called when the Editor starts and when what the windows show may have changed, so a buffer gets the tokens of the text its server already holds, without an edit. A shown buffer with no synced state recorded, such as every buffer of an Editor that restarted while its language clients stayed up, asks its primary client to announce the document again (`Minga.LSP.Client.announce_document/2`); the announcement requests its tokens.
  """
  @spec buffers_shown(EditorState.t()) :: EditorState.t()
  def buffers_shown(%EditorState{} = state) do
    window_buffers =
      for {_id, %{content: {:buffer, buffer}}} <- state.workspace.windows.map, do: buffer

    [state.workspace.buffers.active | window_buffers]
    |> Enum.filter(&is_pid/1)
    |> Enum.uniq()
    |> Enum.reduce(state, &show_buffer(&2, &1))
  end

  @doc """
  Handles an answer to a semantic token request.

  Returns `:unknown` for a reference no buffer is waiting for, which includes the answer to a superseded or settled request. A usable answer is sent to the buffer's process for conversion; anything else settles the request.
  """
  @spec handle_response(EditorState.t(), reference(), {:ok, term()} | {:error, term()}) ::
          {:ok, EditorState.t()} | :unknown
  def handle_response(%EditorState{} = state, ref, result) when is_reference(ref) do
    case LSPState.fetch_semantic_request(state.lsp, ref) do
      {:ok, buffer, context, legend} ->
        {:ok, answer(state, ref, buffer, context, legend, result)}

      :unknown ->
        :unknown
    end
  end

  @doc """
  Installs the records a buffer's process converted for the request under `ref`, if the buffer is still waiting for them and its text was still at the request's change sequence.
  """
  @spec handle_lines(EditorState.t(), reference(), {:ok, binary()} | :stale) ::
          {install_outcome(), EditorState.t()}
  def handle_lines(%EditorState{} = state, ref, result) when is_reference(ref) do
    case LSPState.take_semantic_conversion(state.lsp, ref) do
      {:ok, buffer, names, sequence, lsp} ->
        install(state, lsp, buffer, names, sequence, result)

      :unknown ->
        {:dropped, state}
    end
  end

  @doc "Follows a change of `buffer` to change sequence `sequence`: a request for older text is settled and cancelled."
  @spec buffer_changed(EditorState.t(), pid(), Minga.Buffer.ChangeLog.sequence()) ::
          EditorState.t()
  def buffer_changed(%EditorState{} = state, buffer, sequence),
    do: install_superseding(state, LSPState.semantic_buffer_changed(state.lsp, buffer, sequence))

  @doc """
  Handles the exit of a language client that supplied semantic tokens: the buffers whose tokens it supplied lose them. Returns `:unknown` for another monitor.
  """
  @spec client_down(EditorState.t(), reference(), pid()) :: {:ok, EditorState.t()} | :unknown
  def client_down(%EditorState{} = state, monitor, client) do
    case LSPState.semantic_client_down(state.lsp, monitor, client) do
      {:ok, _buffers, lsp} -> {:ok, install_lsp(state, lsp)}
      :unknown -> :unknown
    end
  end

  # ── Private ─────────────────────────────────────────────────────────────

  @spec answer(
          EditorState.t(),
          reference(),
          pid(),
          DocumentContext.t(),
          DocumentSyncedEvent.legend(),
          term()
        ) :: EditorState.t()
  defp answer(state, ref, buffer, context, {types, mods}, {:ok, %{"data" => data}})
       when is_list(data) do
    if valid_data?(data) do
      convert(state, ref, buffer, context, SemanticTokens.decode(data, types, mods))
    else
      %{state | lsp: LSPState.settle_semantic_request(state.lsp, ref)}
    end
  end

  defp answer(state, ref, _buffer, _context, _legend, _nil_error_or_malformed),
    do: %{state | lsp: LSPState.settle_semantic_request(state.lsp, ref)}

  # Only the packed tokens cross to the buffer's process, and only one packed binary of records crosses back.
  @spec convert(EditorState.t(), reference(), pid(), DocumentContext.t(), [SemanticTokens.token()]) ::
          EditorState.t()
  defp convert(state, ref, buffer, context, tokens) do
    {names, packed} = SemanticTokens.pack(tokens, layer_names(state.lsp, buffer))
    encoding = context.encoding

    convert = fn line_count, line_at ->
      SemanticTokens.line_spans(packed, line_count, line_at, encoding)
    end

    :ok =
      Buffer.request_lines(
        buffer,
        context.buffer_sequence,
        convert,
        self(),
        {:semantic_tokens, ref}
      )

    %{state | lsp: LSPState.semantic_converting(state.lsp, ref, names)}
  end

  # `lsp` is the LSP state that took the conversion; the converted records are installed on it.
  @spec install(
          EditorState.t(),
          LSPState.t(),
          pid(),
          tuple(),
          Minga.Buffer.ChangeLog.sequence(),
          term()
        ) :: {install_outcome(), EditorState.t()}
  defp install(state, lsp, buffer, names, sequence, {:ok, records}) when is_binary(records) do
    lines = LineSpans.unpack(records)

    {:installed,
     %{state | lsp: LSPState.accept_semantic_tokens(lsp, buffer, names, lines, sequence)}}
  end

  defp install(state, lsp, _buffer, _names, _sequence, :stale),
    do: {:dropped, install_lsp(state, lsp)}

  # Installs the LSP state a request transition returned and cancels at the client the request it superseded.
  @spec install_superseding(EditorState.t(), {LSPState.t(), SemanticRequests.cancel()}) ::
          EditorState.t()
  defp install_superseding(state, {lsp, cancel}) do
    cancel_request(cancel)
    install_lsp(state, lsp)
  end

  # The LSP state an `MingaEditor.State.LSP` transition returned beside an outcome.
  @spec install_lsp(EditorState.t(), LSPState.t()) :: EditorState.t()
  defp install_lsp(state, %LSPState{} = lsp), do: %{state | lsp: lsp}

  # The names of the buffer's current layer, which a new result extends, so every id keeps its name.
  @spec layer_names(LSPState.t(), pid()) :: tuple()
  defp layer_names(lsp, buffer) do
    case Map.fetch(lsp.semantic_tokens, buffer) do
      {:ok, layer} -> layer.names
      :error -> {}
    end
  end

  @spec show_buffer(EditorState.t(), pid()) :: EditorState.t()
  defp show_buffer(state, buffer) do
    if LSPState.semantic_synced?(state.lsp, buffer) do
      buffer_shown(state, buffer)
    else
      announce(state, buffer)
    end
  end

  # The buffer's primary client publishes the document it holds for the buffer again, if it holds one.
  @spec announce(EditorState.t(), pid()) :: EditorState.t()
  defp announce(state, buffer) do
    case SyncServer.clients_for_buffer(buffer, state.lsp.sync_table) do
      [client | _] -> Client.announce_document(client, buffer)
      [] -> :ok
    end

    state
  end

  @spec request_if_shown(EditorState.t(), pid()) :: EditorState.t()
  defp request_if_shown(state, buffer) do
    if shown?(state, buffer), do: buffer_shown(state, buffer), else: state
  end

  # A server without semantic tokens supplies none: whatever tokens the buffer kept are dropped.
  @spec drop_unsupported(EditorState.t(), pid(), DocumentSyncedEvent.legend() | nil) ::
          EditorState.t()
  defp drop_unsupported(state, buffer, nil),
    do: %{state | lsp: LSPState.clear_semantic_tokens(state.lsp, buffer)}

  defp drop_unsupported(state, _buffer, {_types, _mods}), do: state

  # The client's exit is what tells the Editor its tokens have no server any more.
  @spec monitor_client(EditorState.t(), pid()) :: EditorState.t()
  defp monitor_client(state, client) do
    if LSPState.semantic_client_monitored?(state.lsp, client),
      do: state,
      else: %{
        state
        | lsp: LSPState.monitor_semantic_client(state.lsp, client, Process.monitor(client))
      }
  end

  @spec cancel_request(SemanticRequests.cancel()) :: :ok
  defp cancel_request({:cancel, client, ref}), do: Client.cancel_request(client, ref)
  defp cancel_request(:none), do: :ok

  @spec primary_client?(LSPState.t(), pid(), pid()) :: boolean()
  defp primary_client?(lsp, buffer, client),
    do: match?([^client | _], SyncServer.clients_for_buffer(buffer, lsp.sync_table))

  @spec shown?(EditorState.t(), pid()) :: boolean()
  defp shown?(%EditorState{workspace: %{buffers: %{active: buffer}}}, buffer), do: true

  defp shown?(%EditorState{} = state, buffer),
    do: MingaEditor.State.Windows.find_by_buffer(state.workspace.windows, buffer) != nil

  @spec valid_data?([term()]) :: boolean()
  defp valid_data?(data),
    do: rem(length(data), 5) == 0 and Enum.all?(data, &(is_integer(&1) and &1 >= 0))
end
