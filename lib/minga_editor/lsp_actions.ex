defmodule MingaEditor.LspActions do
  @moduledoc """
  LSP request/response handlers for navigation, refactoring, and code intelligence.

  Follows the same async pattern as completion: sends a request via
  `Client.request/3`, tracks the reference in `state.lsp`, and processes the
  response when it arrives in `MingaEditor.handle_info`.

  Supported LSP methods:
  - textDocument/definition (go to definition)
  - textDocument/hover (hover documentation)
  - textDocument/references (find all references)
  - textDocument/documentHighlight (highlight symbol occurrences)
  - textDocument/codeAction (quickfix and refactor)
  - textDocument/rename (rename symbol)
  - textDocument/prepareRename (validate rename position)
  - textDocument/typeDefinition (go to type definition)
  - textDocument/implementation (go to implementation)
  - textDocument/documentSymbol (document outline)
  - workspace/symbol (project-wide symbol search)
  - textDocument/selectionRange (smart expand/shrink selection)
  - callHierarchy/incomingCalls + outgoingCalls
  - textDocument/codeLens (inline code annotations)
  - textDocument/inlayHint (inline type hints)
  """

  alias Minga.Buffer
  alias Minga.Buffer.CursorContext
  alias Minga.Buffer.TextSnapshot
  alias Minga.Core.Plural
  alias MingaEditor.Shell.Traditional.NoticeWorkflow
  alias MingaEditor.Commands
  alias MingaEditor.Handlers.BufferRegistry
  alias MingaEditor.HoverPopup
  alias MingaEditor.LspDecorations
  alias MingaEditor.LspLocationNavigation
  alias MingaEditor.PickerUI
  alias MingaEditor.RenderModel.UI.EmptyStateBuilder
  alias MingaEditor.State, as: EditorState
  alias MingaEditor.State.Feedback
  alias MingaEditor.State.LSP, as: LSPState
  alias MingaEditor.State.Operation
  alias MingaEditor.State.OperationFeedback
  alias MingaEditor.SyntaxSelection
  alias MingaEditor.VimState
  alias Minga.Log
  alias Minga.LSP.BufferEdit
  alias Minga.LSP.Client.OpenDocument
  alias Minga.LSP.Client
  alias Minga.LSP.DocumentContext
  alias Minga.LSP.Location
  alias Minga.LSP.PositionEncoding
  alias Minga.LSP.DocumentHighlight
  alias Minga.LSP.SyncServer
  alias Minga.LSP.WorkspaceEdit
  alias Minga.Mode.CommandState
  alias Minga.Mode.VisualState
  alias MingaEditor.UI.Picker.LocationSource

  @type state :: EditorState.t()

  @highlight_debounce_ms 150

  # ── Request senders ────────────────────────────────────────────────────────

  @doc "Sends a textDocument/definition request for the symbol under the cursor."
  @spec goto_definition(state()) :: state()
  def goto_definition(%{workspace: %{buffers: %{active: nil}}} = state) do
    NoticeWorkflow.publish(state, "No active buffer")
  end

  def goto_definition(%{workspace: %{buffers: %{active: buf}}} = state) do
    case lsp_client_for(state, buf) do
      nil ->
        NoticeWorkflow.publish(state, "No language server")

      client ->
        send_navigation_request(state, client, buf, "textDocument/definition", :definition)
    end
  end

  # Empty answers stay in the echo area (docs/design/surfaces.md, "Diagnostics"): say so, where, and the next step.
  @spec no_code_actions(state(), String.t()) :: state()
  defp no_code_actions(%{workspace: %{buffers: %{active: buf}}} = state, why) when is_pid(buf) do
    {line, col} = Buffer.cursor(buf)

    NoticeWorkflow.publish(
      state,
      "No code actions at #{line + 1}:#{col + 1}#{why}",
      EmptyStateBuilder.next_steps([{:inline_ask, "ask Minga"}])
    )
  end

  defp no_code_actions(state, why),
    do:
      NoticeWorkflow.publish(
        state,
        "No code actions here#{why}",
        EmptyStateBuilder.next_steps([{:inline_ask, "ask Minga"}])
      )

  # Without a language server nothing can find references.
  # The next step searches the project for the word, which `SPC s p` carries.
  # The copy stays short so the step's key fits beside it in 80 columns.
  @spec references_without_server(state()) :: state()
  defp references_without_server(state) do
    step = EmptyStateBuilder.next_steps([{:search_project, "search the project"}])

    case symbol_at_cursor(state) do
      nil ->
        NoticeWorkflow.publish(state, "No references to this symbol (no server)", step)

      symbol ->
        search =
          MingaEditor.State.Search.offer_project_query(
            state.workspace.search,
            symbol,
            System.monotonic_time(:millisecond)
          )

        NoticeWorkflow.publish(
          %{state | workspace: MingaEditor.Session.State.set_search(state.workspace, search)},
          "No references to #{symbol} (no server)",
          step
        )
    end
  end

  # The word under the cursor, which a project search can look for, or nil when the cursor is not on a word.
  @spec symbol_at_cursor(state()) :: String.t() | nil
  defp symbol_at_cursor(%{workspace: %{buffers: %{active: buf}}}) when is_pid(buf) do
    {line, col} = Buffer.cursor(buf)
    text = buf |> Buffer.lines_at([line]) |> Map.get(line, "")

    Minga.Editing.Search.word_at_cursor(Minga.Buffer.Document.new(text), {0, col})
  end

  defp symbol_at_cursor(_state), do: nil

  @doc "Sends a textDocument/definition request and previews the target in a popup."
  @spec peek_definition(state()) :: state()
  def peek_definition(%{workspace: %{buffers: %{active: nil}}} = state) do
    NoticeWorkflow.publish(state, "No active buffer")
  end

  def peek_definition(%{workspace: %{buffers: %{active: buf}}} = state) do
    case lsp_client_for(state, buf) do
      nil ->
        NoticeWorkflow.publish(state, "No language server")

      client ->
        send_navigation_request(state, client, buf, "textDocument/definition", :peek_definition)
    end
  end

  @doc "Jumps to an already-resolved location with a byte column."
  @spec open_location(state(), String.t(), non_neg_integer(), non_neg_integer()) :: state()
  def open_location(state, uri, line, byte_col),
    do: open_location(state, uri, line, byte_col, nil)

  @doc "Jumps to a location, decoding an LSP column against the destination buffer when encoded."
  @spec open_location(
          state(),
          String.t(),
          non_neg_integer(),
          non_neg_integer(),
          PositionEncoding.encoding() | nil
        ) :: state()
  def open_location(
        %{workspace: %{buffers: %{active: nil}}} = state,
        _uri,
        _line,
        _col,
        _encoding
      ) do
    NoticeWorkflow.publish(state, "No active buffer")
  end

  def open_location(state, uri, line, col, encoding) do
    LspLocationNavigation.open(state, SyncServer.uri_to_path(uri), {line, col}, encoding)
  end

  # ── Find references ─────────────────────────────────────────────────────────

  @doc "Sends a textDocument/references request for the symbol under the cursor."
  @spec find_references(state()) :: state()
  def find_references(%{workspace: %{buffers: %{active: nil}}} = state) do
    NoticeWorkflow.publish(state, "No active buffer")
  end

  def find_references(%{workspace: %{buffers: %{active: buf}}} = state) do
    state = MingaEditor.Shell.Workflow.ensure_available(state)

    case lsp_client_for(state, buf) do
      nil ->
        references_without_server(state)

      client ->
        file_path = Buffer.file_path(buf)

        case file_path do
          nil ->
            NoticeWorkflow.publish(state, "Buffer has no file path")

          path ->
            uri = SyncServer.path_to_uri(path)
            {line, col} = Buffer.cursor(buf)
            encoding = Client.encoding(client)

            params = %{
              "textDocument" => %{"uri" => uri},
              "position" =>
                PositionEncoding.to_lsp(
                  {line, col},
                  buf |> Buffer.lines_at([line]) |> Map.get(line, ""),
                  encoding
                ),
              "context" => %{"includeDeclaration" => true}
            }

            {operation_feedback, operation} =
              OperationFeedback.start(
                state.feedback.operation_feedback,
                :lsp_references,
                "lsp:references:" <> path,
                "Finding references…",
                cancelable?: false
              )

            state = %{
              state
              | feedback: Feedback.accept_operation_feedback(state.feedback, operation_feedback)
            }

            ref = Client.request(client, "textDocument/references", params)

            state
            |> track_operation_request(
              ref,
              :references,
              operation.id,
              active_tab_id(state),
              encoding
            )
            |> mark_operation_running(operation.id, "Finding references…")
        end
    end
  end

  # ── Document highlight ────────────────────────────────────────────────────

  @doc """
  Sends a textDocument/documentHighlight request for the symbol under the cursor.

  Called on a debounce timer after cursor movement. Results are stored in
  `state.workspace.document_highlights` for the render pipeline to consume.
  """
  @spec document_highlight(state()) :: state()
  def document_highlight(%{workspace: %{buffers: %{active: nil}}} = state), do: state

  def document_highlight(%{workspace: %{buffers: %{active: buf}}} = state) do
    case lsp_client_for(state, buf) do
      nil ->
        state

      client ->
        if supports_capability?(client, "documentHighlightProvider") do
          send_lsp_request(
            state,
            client,
            buf,
            "textDocument/documentHighlight",
            :document_highlight
          )
        else
          state
        end
    end
  end

  @doc """
  Schedules a debounced document highlight request.

  Cancels any pending highlight timer and starts a new one. Called on
  cursor movement in normal mode.
  """
  @spec schedule_document_highlight(state()) :: state()
  def schedule_document_highlight(%{workspace: %{buffers: %{active: nil}}} = state), do: state

  def schedule_document_highlight(state) do
    # Cancel any pending timer
    state = cancel_highlight_timer(state)

    # Only schedule if there's an LSP client available
    case lsp_client_for(state, state.workspace.buffers.active) do
      nil ->
        state

      _client ->
        if state.frontend.backend != :headless do
          timer = Process.send_after(self(), :document_highlight_debounce, @highlight_debounce_ms)

          %{state | lsp: (&LSPState.set_highlight_timer(&1, timer)).(state.lsp)}
        else
          state
        end
    end
  end

  @doc "Cancels the debounce timer and clears highlights."
  @spec clear_document_highlights(state()) :: state()
  def clear_document_highlights(
        %{workspace: %{document_highlights: nil}, lsp: %{highlight_debounce_timer: nil}} = state
      ) do
    state
  end

  def clear_document_highlights(state) do
    state
    |> cancel_highlight_timer()
    |> then(&set_document_highlights(&1, nil))
  end

  @spec cancel_highlight_timer(state()) :: state()
  defp cancel_highlight_timer(state) do
    {:cancel_timer, lsp, timer} = LSPState.cancel_highlight_timer(state.lsp)
    cancel_timer(timer)
    %{state | lsp: lsp}
  end

  # ── Code actions ──────────────────────────────────────────────────────────

  @doc "Sends a textDocument/codeAction request for the cursor position."
  @spec code_action(state()) :: state()
  def code_action(%{workspace: %{buffers: %{active: nil}}} = state) do
    NoticeWorkflow.publish(state, "No active buffer")
  end

  def code_action(%{workspace: %{buffers: %{active: buf}}} = state) do
    case lsp_client_for(state, buf) do
      nil -> no_code_actions(state, " (no language server)")
      client -> code_action_for_client(state, buf, client, Buffer.file_path(buf))
    end
  end

  @spec code_action_for_client(state(), pid(), pid(), String.t() | nil) :: state()
  defp code_action_for_client(state, _buf, _client, nil),
    do: NoticeWorkflow.publish(state, "Buffer has no file path")

  defp code_action_for_client(state, buf, client, path) do
    uri = SyncServer.path_to_uri(path)
    {line, col} = Buffer.cursor(buf)
    {content, revision} = Buffer.content_with_version(buf)
    encoding = Client.encoding(client)
    range = build_action_range(state, content, line, col, encoding)

    params = %{
      "textDocument" => %{"uri" => uri},
      "range" => range,
      "context" => %{"diagnostics" => diagnostics_at_range(uri, range), "only" => nil}
    }

    admit_code_action_request(state, buf, client, revision, params, {line, col})
  end

  @spec admit_code_action_request(
          state(),
          pid(),
          pid(),
          non_neg_integer(),
          map(),
          {non_neg_integer(), non_neg_integer()}
        ) :: state()
  defp admit_code_action_request(state, buf, client, revision, params, cursor) do
    open_targets = capture_open_targets(state)

    case SyncServer.request_document(
           buf,
           client,
           revision,
           "textDocument/codeAction",
           params
         ) do
      {:ok, ref, context} ->
        context = DocumentContext.with_open_targets(context, open_targets)

        track_workspace_response_request(
          state,
          ref,
          :code_action,
          context,
          active_tab_id(state),
          cursor
        )

      {:error, _reason} ->
        NoticeWorkflow.publish(
          state,
          "Code action request rejected because the document changed"
        )
    end
  end

  # ── Rename ────────────────────────────────────────────────────────────────

  @doc "Sends a textDocument/prepareRename request to validate the rename position."
  @spec prepare_rename(state()) :: state()
  def prepare_rename(%{workspace: %{buffers: %{active: nil}}} = state) do
    NoticeWorkflow.publish(state, "No active buffer")
  end

  def prepare_rename(%{workspace: %{buffers: %{active: buf}}} = state) do
    case lsp_client_for(state, buf) do
      nil ->
        NoticeWorkflow.publish(state, "No language server")

      client ->
        send_lsp_request(state, client, buf, "textDocument/prepareRename", :prepare_rename)
    end
  end

  @doc "Sends a textDocument/rename request with the given new name."
  @spec rename(state(), String.t()) :: state()
  def rename(%{workspace: %{buffers: %{active: nil}}} = state, _new_name) do
    NoticeWorkflow.publish(state, "No active buffer")
  end

  def rename(%{workspace: %{buffers: %{active: buf}}} = state, new_name) do
    state = MingaEditor.Shell.Workflow.ensure_available(state)

    case lsp_client_for(state, buf) do
      nil -> NoticeWorkflow.publish(state, "No language server")
      client -> rename_for_client(state, buf, client, Buffer.file_path(buf), new_name)
    end
  end

  @spec rename_for_client(state(), pid(), pid(), String.t() | nil, String.t()) :: state()
  defp rename_for_client(state, _buf, _client, nil, _new_name),
    do: NoticeWorkflow.publish(state, "Buffer has no file path")

  defp rename_for_client(state, buf, client, path, new_name) do
    uri = SyncServer.path_to_uri(path)
    {line, col} = Buffer.cursor(buf)
    {content, revision} = Buffer.content_with_version(buf)
    encoding = Client.encoding(client)

    params = %{
      "textDocument" => %{"uri" => uri},
      "position" => encoded_position(content, {line, col}, encoding),
      "newName" => new_name
    }

    {operation_feedback, operation} =
      OperationFeedback.start(
        state.feedback.operation_feedback,
        :lsp_rename,
        "lsp:rename:" <> path,
        "Renaming…",
        cancelable?: false
      )

    state = %{
      state
      | feedback: Feedback.accept_operation_feedback(state.feedback, operation_feedback)
    }

    admit_rename_request(state, buf, client, revision, params, operation)
  end

  @spec admit_rename_request(state(), pid(), pid(), non_neg_integer(), map(), Operation.t()) ::
          state()
  defp admit_rename_request(state, buf, client, revision, params, operation) do
    open_targets = capture_open_targets(state)

    case SyncServer.request_document(buf, client, revision, "textDocument/rename", params) do
      {:ok, ref, context} ->
        context = DocumentContext.with_open_targets(context, open_targets)

        state
        |> track_workspace_operation_request(
          ref,
          :rename,
          operation.id,
          active_tab_id(state),
          context
        )
        |> mark_operation_running(operation.id, "Renaming…")

      {:error, _reason} ->
        finish_operation_error(
          state,
          operation.id,
          "Rename request rejected because the document changed"
        )
    end
  end

  # ── Type definition / Implementation ──────────────────────────────────────

  @doc "Sends a textDocument/typeDefinition request."
  @spec goto_type_definition(state()) :: state()
  def goto_type_definition(%{workspace: %{buffers: %{active: nil}}} = state) do
    NoticeWorkflow.publish(state, "No active buffer")
  end

  def goto_type_definition(%{workspace: %{buffers: %{active: buf}}} = state) do
    case lsp_client_for(state, buf) do
      nil ->
        NoticeWorkflow.publish(state, "No language server")

      client ->
        send_navigation_request(
          state,
          client,
          buf,
          "textDocument/typeDefinition",
          :type_definition
        )
    end
  end

  @doc "Sends a textDocument/implementation request."
  @spec goto_implementation(state()) :: state()
  def goto_implementation(%{workspace: %{buffers: %{active: nil}}} = state) do
    NoticeWorkflow.publish(state, "No active buffer")
  end

  def goto_implementation(%{workspace: %{buffers: %{active: buf}}} = state) do
    case lsp_client_for(state, buf) do
      nil ->
        NoticeWorkflow.publish(state, "No language server")

      client ->
        send_navigation_request(
          state,
          client,
          buf,
          "textDocument/implementation",
          :implementation
        )
    end
  end

  # ── Document symbols ──────────────────────────────────────────────────────

  @doc "Sends a textDocument/documentSymbol request."
  @spec document_symbols(state()) :: state()
  def document_symbols(%{workspace: %{buffers: %{active: nil}}} = state) do
    NoticeWorkflow.publish(state, "No active buffer")
  end

  def document_symbols(%{workspace: %{buffers: %{active: buf}}} = state) do
    case lsp_client_for(state, buf) do
      nil ->
        NoticeWorkflow.publish(state, "No language server")

      client ->
        file_path = Buffer.file_path(buf)

        case file_path do
          nil ->
            NoticeWorkflow.publish(state, "Buffer has no file path")

          path ->
            uri = SyncServer.path_to_uri(path)

            params = %{
              "textDocument" => %{"uri" => uri}
            }

            ref = Client.request(client, "textDocument/documentSymbol", params)

            track_response_request(state, ref, :document_symbol, client, buf, nil)
        end
    end
  end

  # ── Workspace symbols ─────────────────────────────────────────────────────

  @doc "Sends a workspace/symbol request with the given query."
  @spec workspace_symbols(state(), String.t()) :: state()
  def workspace_symbols(%{workspace: %{buffers: %{active: nil}}} = state, _query) do
    NoticeWorkflow.publish(state, "No active buffer")
  end

  def workspace_symbols(%{workspace: %{buffers: %{active: buf}}} = state, query) do
    case lsp_client_for(state, buf) do
      nil ->
        NoticeWorkflow.publish(state, "No language server")

      client ->
        params = %{"query" => query}
        ref = Client.request(client, "workspace/symbol", params)

        track_response_request(state, ref, :workspace_symbol, client, buf, nil)
    end
  end

  # ── Selection range ───────────────────────────────────────────────────────

  @doc "Sends a textDocument/selectionRange request."
  @spec selection_range(state()) :: state()
  def selection_range(%{workspace: %{buffers: %{active: nil}}} = state) do
    NoticeWorkflow.publish(state, "No active buffer")
  end

  def selection_range(%{workspace: %{buffers: %{active: buf}}} = state) do
    case lsp_client_for(state, buf) do
      nil -> NoticeWorkflow.publish(state, "No language server")
      client -> request_selection_range(state, buf, client)
    end
  end

  @spec request_selection_range(state(), pid(), pid()) :: state()
  defp request_selection_range(state, buf, client) do
    case Buffer.file_path(buf) do
      nil ->
        NoticeWorkflow.publish(state, "Buffer has no file path")

      path ->
        uri = SyncServer.path_to_uri(path)
        {line, col} = Buffer.cursor(buf)

        params = %{
          "textDocument" => %{"uri" => uri},
          "positions" => [%{"line" => line, "character" => col}]
        }

        ref = Client.request(client, "textDocument/selectionRange", params)

        track_response_request(state, ref, :selection_range, client, buf, {line, col})
    end
  end

  @doc """
  Expands or initiates smart selection.

  If the selection is still the step a stored chain left it on, moves to the next wider range. Otherwise it starts a new chain: from the language server's `selectionRange` when one serves the buffer, or from the syntax tree when none does (`MingaEditor.SyntaxSelection`), so `SPC c v` and `⌥h` work in every buffer with a grammar.
  """
  @spec selection_expand(state()) :: state()
  def selection_expand(%{lsp: %{selection_ranges: ranges, selection_range_index: idx}} = state)
      when is_list(ranges) do
    next = Enum.at(ranges, idx + 1)

    cond do
      not on_selection_step?(state, Enum.at(ranges, idx)) ->
        start_selection_chain(%{state | lsp: LSPState.clear_selection_ranges(state.lsp)})

      next != nil and encloses_selection?(state, next) ->
        state = %{state | lsp: LSPState.expand_selection(state.lsp)}
        apply_selection_range(state, next)

      true ->
        start_selection_chain(%{state | lsp: LSPState.clear_selection_ranges(state.lsp)})
    end
  end

  def selection_expand(state), do: start_selection_chain(state)

  @doc """
  Shrinks the smart selection to the previous (narrower) range.

  Walks back down the stored selection range chain. If already at the innermost range, exits visual mode. With no chain to walk and no language server, it selects the first named child of the syntax node at the cursor.
  """
  @spec selection_shrink(state()) :: state()
  def selection_shrink(%{lsp: %{selection_ranges: ranges, selection_range_index: idx}} = state)
      when is_list(ranges) and idx > 0 do
    if on_selection_step?(state, Enum.at(ranges, idx)) do
      state = %{state | lsp: LSPState.shrink_selection(state.lsp)}
      apply_selection_range(state, Enum.at(ranges, idx - 1))
    else
      selection_shrink(%{state | lsp: LSPState.clear_selection_ranges(state.lsp)})
    end
  end

  def selection_shrink(%{lsp: %{selection_ranges: [_ | _]}} = state) do
    # At innermost range, exit visual mode
    vim = VimState.transition(state.workspace.editing, :normal)

    %{
      %{state | workspace: MingaEditor.Session.State.set_editing(state.workspace, vim)}
      | lsp: LSPState.clear_selection_ranges(state.lsp)
    }
  end

  def selection_shrink(%{workspace: %{buffers: %{active: buf}}} = state) when is_pid(buf) do
    with nil <- selection_range_client(buf),
         %{} = child <-
           SyntaxSelection.first_child(buf, Buffer.cursor(buf), state.parser.parser_manager) do
      apply_selection_range(state, child)
    else
      _no_step -> NoticeWorkflow.publish(state, "No selection ranges to shrink")
    end
  end

  def selection_shrink(state) do
    NoticeWorkflow.publish(state, "No selection ranges to shrink")
  end

  # Starts a smart-selection chain.
  # The language server answers when one serves the buffer; otherwise the syntax tree does.
  @spec start_selection_chain(state()) :: state()
  defp start_selection_chain(%{workspace: %{buffers: %{active: buf}}} = state) when is_pid(buf) do
    case selection_range_client(buf) do
      nil -> start_syntax_selection(state, buf)
      client -> request_selection_range(state, buf, client)
    end
  end

  defp start_selection_chain(state), do: selection_range(state)

  @spec start_syntax_selection(state(), pid()) :: state()
  defp start_syntax_selection(state, buf) do
    case SyntaxSelection.ranges(buf, current_selection(state, buf), state.parser.parser_manager) do
      [] ->
        NoticeWorkflow.publish(state, "No larger syntax node to select")

      [first | _] = ranges ->
        state = %{state | lsp: LSPState.set_selection_ranges(state.lsp, ranges)}
        apply_selection_range(state, first)
    end
  end

  # The Visual selection as inclusive, ordered positions, or the cursor when nothing is selected.
  @spec current_selection(state(), pid()) :: SyntaxSelection.selection()
  defp current_selection(state, buf) do
    cursor = Buffer.cursor(buf)

    case MingaEditor.Editing.visual_anchor(state) do
      {_, _} = anchor -> {min(anchor, cursor), max(anchor, cursor)}
      nil -> {cursor, cursor}
    end
  end

  # The first language server on the buffer that answers selectionRange.
  # Linters and other servers without it do not count.
  @spec selection_range_client(pid()) :: pid() | nil
  defp selection_range_client(buf) do
    buf
    |> SyncServer.clients_for_buffer()
    |> Enum.find(&supports_capability?(&1, "selectionRangeProvider"))
  end

  # The next step must still cover what is selected now; a selection grown by hand past it starts a new chain.
  @spec encloses_selection?(state(), map()) :: boolean()
  defp encloses_selection?(%{workspace: %{buffers: %{active: buf}}} = state, range)
       when is_pid(buf) do
    {sel_start, sel_end} = current_selection(state, buf)

    {range.start_line, range.start_col} <= sel_start and
      {range.end_line, range.end_col} >= sel_end
  end

  defp encloses_selection?(_state, _range), do: true

  # A stored chain only continues while Visual still starts where its step did; leaving Visual starts over.
  # The cursor end is not compared: the buffer may clamp a server's exclusive end.
  @spec on_selection_step?(state(), map() | nil) :: boolean()
  defp on_selection_step?(state, %{} = range),
    do: MingaEditor.Editing.visual_anchor(state) == {range.start_line, range.start_col}

  defp on_selection_step?(_state, _range), do: false

  # ── Call hierarchy ────────────────────────────────────────────────────────

  @doc "Sends a textDocument/prepareCallHierarchy request."
  @spec prepare_call_hierarchy(state()) :: state()
  def prepare_call_hierarchy(%{workspace: %{buffers: %{active: nil}}} = state) do
    NoticeWorkflow.publish(state, "No active buffer")
  end

  def prepare_call_hierarchy(%{workspace: %{buffers: %{active: buf}}} = state) do
    case lsp_client_for(state, buf) do
      nil ->
        NoticeWorkflow.publish(state, "No language server")

      client ->
        send_lsp_request(
          state,
          client,
          buf,
          "textDocument/prepareCallHierarchy",
          :prepare_call_hierarchy
        )
    end
  end

  @doc "Sends a textDocument/prepareCallHierarchy request for outgoing calls."
  @spec prepare_outgoing_call_hierarchy(state()) :: state()
  def prepare_outgoing_call_hierarchy(%{workspace: %{buffers: %{active: nil}}} = state) do
    NoticeWorkflow.publish(state, "No active buffer")
  end

  def prepare_outgoing_call_hierarchy(%{workspace: %{buffers: %{active: buf}}} = state) do
    case lsp_client_for(state, buf) do
      nil ->
        NoticeWorkflow.publish(state, "No language server")

      client ->
        send_lsp_request(
          state,
          client,
          buf,
          "textDocument/prepareCallHierarchy",
          :prepare_outgoing_hierarchy
        )
    end
  end

  # ── Code lens ─────────────────────────────────────────────────────────────

  @doc "Sends a textDocument/codeLens request."
  @spec code_lens(state()) :: state()
  def code_lens(%{workspace: %{buffers: %{active: nil}}} = state) do
    NoticeWorkflow.publish(state, "No active buffer")
  end

  def code_lens(%{workspace: %{buffers: %{active: buf}}} = state) do
    request_code_lens(state, lsp_client_for(state, buf), buf)
  end

  @spec request_code_lens(state(), pid() | nil, pid()) :: state()
  defp request_code_lens(state, nil, _buf), do: state

  defp request_code_lens(state, client, buf) do
    state
    |> request_code_lens_for_capability(
      client,
      supports_capability?(client, "codeLensProvider"),
      buf
    )
  end

  @spec request_code_lens_for_capability(state(), pid(), boolean(), pid()) :: state()
  defp request_code_lens_for_capability(state, _client, false, _buf), do: state

  defp request_code_lens_for_capability(state, client, true, buf) do
    case capture_lsp_origin(state, buf) do
      {:ok, path, version, tab_id} ->
        uri = SyncServer.path_to_uri(path)
        params = %{"textDocument" => %{"uri" => uri}}
        ref = Client.request(client, "textDocument/codeLens", params)
        track_response_request(state, ref, :code_lens, client, buf, version, tab_id, nil)

      :no_file ->
        NoticeWorkflow.publish(state, "Buffer has no file path")

      :stale ->
        state
    end
  end

  # ── Inlay hints ───────────────────────────────────────────────────────────

  @doc "Sends a textDocument/inlayHint request for the visible range."
  @spec inlay_hints(state()) :: state()
  def inlay_hints(%{workspace: %{buffers: %{active: nil}}} = state) do
    NoticeWorkflow.publish(state, "No active buffer")
  end

  def inlay_hints(%{workspace: %{buffers: %{active: buf}}} = state) do
    request_inlay_hints(state, lsp_client_for(state, buf), buf)
  end

  @spec request_inlay_hints(state(), pid() | nil, pid()) :: state()
  defp request_inlay_hints(state, nil, _buf), do: state

  defp request_inlay_hints(state, client, buf) do
    request_inlay_hints_for_capability(
      state,
      client,
      supports_capability?(client, "inlayHintProvider"),
      buf
    )
  end

  @spec request_inlay_hints_for_capability(state(), pid(), boolean(), pid()) :: state()
  defp request_inlay_hints_for_capability(state, _client, false, _buf), do: state

  defp request_inlay_hints_for_capability(state, client, true, buf) do
    case capture_lsp_origin(state, buf) do
      {:ok, path, version, tab_id} ->
        viewport = effective_viewport(state)
        top = viewport.top
        rows = viewport.rows
        uri = SyncServer.path_to_uri(path)

        params = %{
          "textDocument" => %{"uri" => uri},
          "range" => %{
            "start" => %{"line" => top, "character" => 0},
            "end" => %{"line" => top + rows, "character" => 0}
          }
        }

        ref = Client.request(client, "textDocument/inlayHint", params)

        %{state | lsp: LSPState.remember_inlay_viewport(state.lsp, top)}
        |> track_inlay_hint_request(ref, client, buf, version, tab_id, top, rows)

      _ ->
        state
    end
  end

  @inlay_hint_scroll_debounce_ms 200

  @doc """
  Schedules a debounced inlay hint request when the viewport scrolls.

  Only fires the request if the viewport top has actually changed since
  the last inlay hint request. Debounced at 200ms to avoid flooding
  during rapid scrolling.
  """
  @spec schedule_inlay_hints_on_scroll(state()) :: state()
  def schedule_inlay_hints_on_scroll(%{workspace: %{buffers: %{active: nil}}} = state), do: state

  def schedule_inlay_hints_on_scroll(state) do
    vp_top = effective_viewport_top(state)

    if vp_top == state.lsp.last_inlay_viewport_top or state.frontend.backend == :headless do
      state
    else
      # Cancel any pending timer
      state = cancel_inlay_hint_timer(state)

      timer =
        Process.send_after(self(), :inlay_hint_scroll_debounce, @inlay_hint_scroll_debounce_ms)

      %{state | lsp: (&LSPState.set_inlay_hint_timer(&1, timer, vp_top)).(state.lsp)}
    end
  end

  @spec cancel_inlay_hint_timer(state()) :: state()
  defp cancel_inlay_hint_timer(state) do
    {:cancel_timer, lsp, timer} = LSPState.cancel_inlay_hint_timer(state.lsp)
    cancel_timer(timer)
    %{state | lsp: lsp}
  end

  defp cancel_timer(nil), do: :ok
  defp cancel_timer(timer), do: Process.cancel_timer(timer)

  @spec effective_viewport(state()) :: MingaEditor.Viewport.t()
  defp effective_viewport(%EditorState{} = state) do
    MingaEditor.Session.State.current_viewport(state.workspace, state.frontend.terminal_viewport)
  end

  defp effective_viewport(state), do: state.frontend.terminal_viewport

  @spec effective_viewport_top(state()) :: non_neg_integer()
  defp effective_viewport_top(state), do: effective_viewport(state).top

  # ── Response handlers ──────────────────────────────────────────────────────

  @doc """
  Handles a textDocument/definition response.

  Parses Location or LocationLink results and navigates to the target.
  Sets the `'` mark before jumping so `''` returns to the previous position.
  """
  @spec handle_definition_response(
          state(),
          {:ok, term()} | {:error, term()},
          PositionEncoding.encoding()
        ) ::
          state()
  def handle_definition_response(state, {:error, error}, _encoding) do
    Log.debug(:lsp, "Definition request failed: #{inspect(error)}")
    NoticeWorkflow.publish(state, "Definition request failed")
  end

  def handle_definition_response(state, {:ok, result}, encoding) do
    case Location.navigation_target(result) do
      nil ->
        NoticeWorkflow.publish(state, "No definition found")

      {uri, line, col} ->
        open_location(state, uri, line, col, encoding)
    end
  end

  @doc """
  Handles a textDocument/definition response for peek.

  Parses the target location and shows a focused popup with nearby source lines.
  The popup exposes an Open action that jumps to the resolved target location.
  """
  @spec handle_peek_definition_response(
          state(),
          {:ok, term()} | {:error, term()},
          PositionEncoding.encoding()
        ) ::
          state()
  def handle_peek_definition_response(state, {:error, error}, _encoding) do
    Log.debug(:lsp, "Peek definition request failed: #{inspect(error)}")
    NoticeWorkflow.publish(state, "Peek definition request failed")
  end

  def handle_peek_definition_response(state, {:ok, result}, encoding) do
    case Location.navigation_target(result) do
      nil ->
        NoticeWorkflow.publish(state, "No definition found")

      {uri, line, col} ->
        show_peek_definition_popup(state, uri, line, col, encoding)
    end
  end

  # ── References response ─────────────────────────────────────────────────────

  @doc """
  Handles a textDocument/references response.

  Domain effects are applied only while the correlated operation identity is active. A stale or
  replaced response is an identity-safe no-op.
  """
  @spec handle_references_response(
          state(),
          {:ok, term()} | {:error, term()},
          pos_integer()
        ) :: state()
  def handle_references_response(state, response, operation_id) do
    handle_references_response(state, response, operation_id, reference_encoding(state))
  end

  @doc "Handles a references response with the encoding negotiated for its request."
  @spec handle_references_response(
          state(),
          {:ok, term()} | {:error, term()},
          pos_integer(),
          PositionEncoding.encoding()
        ) :: state()
  def handle_references_response(state, response, operation_id, encoding)
      when encoding in [:utf8, :utf16, :utf32] do
    if OperationFeedback.active?(state.feedback.operation_feedback, operation_id) do
      do_handle_references_response(state, response, operation_id, encoding)
    else
      state
    end
  end

  @spec do_handle_references_response(
          state(),
          {:ok, term()} | {:error, term()},
          pos_integer(),
          PositionEncoding.encoding()
        ) :: state()
  defp do_handle_references_response(state, {:error, :timeout}, operation_id, _encoding) do
    %{
      state
      | feedback:
          Feedback.accept_operation_feedback(
            state.feedback,
            OperationFeedback.finish(
              state.feedback.operation_feedback,
              operation_id,
              :timeout,
              "References request timed out"
            )
          )
    }
  end

  defp do_handle_references_response(state, {:error, error}, operation_id, _encoding) do
    Log.debug(:lsp, "References request failed: #{inspect(error)}")

    %{
      state
      | feedback:
          Feedback.accept_operation_feedback(
            state.feedback,
            OperationFeedback.finish(
              state.feedback.operation_feedback,
              operation_id,
              :error,
              "References request failed"
            )
          )
    }
  end

  defp do_handle_references_response(state, {:ok, nil}, operation_id, _encoding),
    do: no_references(state, operation_id)

  defp do_handle_references_response(state, {:ok, []}, operation_id, _encoding),
    do: no_references(state, operation_id)

  defp do_handle_references_response(state, {:ok, [single]}, operation_id, encoding) do
    case Location.decode(single) do
      nil ->
        no_references(state, operation_id)

      {uri, line, col} ->
        {state, status, message} =
          case LspLocationNavigation.jump(
                 state,
                 SyncServer.uri_to_path(uri),
                 {line, col},
                 encoding
               ) do
            {:ok, state} ->
              {state, :success, "Reference found"}

            {:error, :target_changed, state} ->
              {state, :error, "Reference target changed"}

            {:error, reason, state} ->
              {state, :error, LspLocationNavigation.failure_message(reason)}
          end

        feedback =
          Feedback.accept_operation_feedback(
            state.feedback,
            OperationFeedback.finish(
              state.feedback.operation_feedback,
              operation_id,
              status,
              message
            )
          )

        %{state | feedback: feedback}
    end
  end

  defp do_handle_references_response(state, {:ok, locations}, operation_id, encoding)
       when is_list(locations) do
    items = locations_to_picker_items(locations, encoding, &Location.decode/1)
    finish_references_picker(state, operation_id, items)
  end

  @spec finish_references_picker(state(), pos_integer(), [map()]) :: state()
  defp finish_references_picker(state, operation_id, []), do: no_references(state, operation_id)

  defp finish_references_picker(state, operation_id, items) do
    count = Enum.count(items)

    state =
      PickerUI.open(state, LocationSource, %{locations: items, title: "References (#{count})"})

    feedback =
      Feedback.accept_operation_feedback(
        state.feedback,
        OperationFeedback.finish(
          state.feedback.operation_feedback,
          operation_id,
          :success,
          "Found #{Plural.count(count, "reference", "references")}"
        )
      )

    %{state | feedback: feedback}
  end

  # The server found none: the operation ends, and the echo line names the next step instead of opening an empty list.
  @spec no_references(state(), pos_integer()) :: state()
  defp no_references(state, operation_id) do
    feedback =
      Feedback.accept_operation_feedback(
        state.feedback,
        OperationFeedback.finish(
          state.feedback.operation_feedback,
          operation_id,
          :success,
          "No references found"
        )
      )

    NoticeWorkflow.publish(
      %{state | feedback: feedback},
      "No references to #{symbol_at_cursor(state) || "this symbol"}",
      EmptyStateBuilder.next_steps([{:goto_definition, "go to definition"}])
    )
  end

  # ── Document highlight response ───────────────────────────────────────────

  @doc """
  Handles a textDocument/documentHighlight response.

  Stores the highlight ranges in `state.workspace.document_highlights` for the
  render pipeline to consume.
  """
  @spec handle_document_highlight_response(state(), {:ok, term()} | {:error, term()}) :: state()
  def handle_document_highlight_response(state, {:error, _error}) do
    %{state | workspace: MingaEditor.Session.State.set_document_highlights(state.workspace, nil)}
  end

  def handle_document_highlight_response(state, {:ok, nil}) do
    %{state | workspace: MingaEditor.Session.State.set_document_highlights(state.workspace, nil)}
  end

  def handle_document_highlight_response(state, {:ok, []}) do
    %{state | workspace: MingaEditor.Session.State.set_document_highlights(state.workspace, nil)}
  end

  def handle_document_highlight_response(state, {:ok, highlights}) when is_list(highlights) do
    parsed = Enum.map(highlights, &DocumentHighlight.from_lsp/1)

    %{
      state
      | workspace: MingaEditor.Session.State.set_document_highlights(state.workspace, parsed)
    }
  end

  # ── Code action response ──────────────────────────────────────────────────

  @doc """
  Handles a textDocument/codeAction response.

  Opens a picker with available code actions. Selecting an action applies
  its workspace edit or executes its command.
  """
  @spec handle_code_action_response(state(), {:ok, term()} | {:error, term()}) :: state()
  def handle_code_action_response(state, result),
    do: handle_code_action_response(state, result, nil, nil)

  @doc "Handles a code-action response with the exact producing document context."
  @spec handle_code_action_response(
          state(),
          {:ok, term()} | {:error, term()},
          DocumentContext.t() | nil
        ) :: state()
  def handle_code_action_response(state, result, context),
    do: handle_code_action_response(state, result, context, nil)

  @doc "Handles a code-action response with its producing context and pending generation."
  @spec handle_code_action_response(
          state(),
          {:ok, term()} | {:error, term()},
          DocumentContext.t() | nil,
          LSPState.workspace_generation() | nil
        ) :: state()
  def handle_code_action_response(state, {:error, error}, _context, _generation) do
    Log.debug(:lsp, "Code action request failed: #{inspect(error)}")
    NoticeWorkflow.publish(state, "Code action request failed")
  end

  def handle_code_action_response(state, {:ok, nil}, _context, _generation),
    do: no_code_actions(state, "")

  def handle_code_action_response(state, {:ok, []}, _context, _generation),
    do: no_code_actions(state, "")

  def handle_code_action_response(state, {:ok, actions}, context, generation)
      when is_list(actions) do
    PickerUI.open(state, MingaEditor.UI.Picker.CodeActionSource, %{
      actions: actions,
      document_context: context,
      workspace_generation: generation
    })
  end

  # ── Rename response ───────────────────────────────────────────────────────

  @doc """
  Handles a textDocument/prepareRename response.

  If the server confirms the position is renameable, enters command mode
  with the current symbol name pre-filled for the user to edit.
  """
  @spec handle_prepare_rename_response(state(), {:ok, term()} | {:error, term()}) :: state()
  def handle_prepare_rename_response(state, {:error, error}) do
    Log.debug(:lsp, "Prepare rename failed: #{inspect(error)}")
    NoticeWorkflow.publish(state, "Cannot rename at this position")
  end

  def handle_prepare_rename_response(state, {:ok, nil}) do
    NoticeWorkflow.publish(state, "Cannot rename at this position")
  end

  def handle_prepare_rename_response(state, {:ok, result}) do
    placeholder = extract_rename_placeholder(result, state)

    # Enter command mode with "rename <placeholder>" pre-filled
    # The ex-command parser handles "rename <new_name>" → {:rename, new_name}
    command_state = CommandState.new("rename #{placeholder}")
    vim = VimState.transition(state.workspace.editing, :command, command_state)
    %{state | workspace: MingaEditor.Session.State.set_editing(state.workspace, vim)}
  end

  @doc """
  Handles a textDocument/rename response.

  Workspace edits are applied only while the correlated operation identity is active. A stale or
  replaced response is an identity-safe no-op.
  """
  @spec handle_rename_response(state(), {:ok, term()} | {:error, term()}, pos_integer()) ::
          state()
  def handle_rename_response(state, response, operation_id) do
    handle_rename_response(state, response, operation_id, nil)
  end

  @doc "Handles a rename response using its captured producing document context."
  @spec handle_rename_response(
          state(),
          {:ok, term()} | {:error, term()},
          pos_integer(),
          DocumentContext.t() | nil
        ) :: state()
  def handle_rename_response(state, response, operation_id, context) do
    if OperationFeedback.active?(state.feedback.operation_feedback, operation_id) do
      do_handle_rename_response(state, response, operation_id, context)
    else
      state
    end
  end

  @spec do_handle_rename_response(
          state(),
          {:ok, term()} | {:error, term()},
          pos_integer(),
          DocumentContext.t() | nil
        ) ::
          state()
  defp do_handle_rename_response(state, {:error, :timeout}, operation_id, _context) do
    %{
      state
      | feedback:
          Feedback.accept_operation_feedback(
            state.feedback,
            OperationFeedback.finish(
              state.feedback.operation_feedback,
              operation_id,
              :timeout,
              "Rename timed out"
            )
          )
    }
  end

  defp do_handle_rename_response(state, {:error, error}, operation_id, _context) do
    Log.debug(:lsp, "Rename failed: #{inspect(error)}")

    %{
      state
      | feedback:
          Feedback.accept_operation_feedback(
            state.feedback,
            OperationFeedback.finish(
              state.feedback.operation_feedback,
              operation_id,
              :error,
              "Rename failed"
            )
          )
    }
  end

  defp do_handle_rename_response(state, {:ok, nil}, operation_id, _context) do
    %{
      state
      | feedback:
          Feedback.accept_operation_feedback(
            state.feedback,
            OperationFeedback.finish(
              state.feedback.operation_feedback,
              operation_id,
              :success,
              "Rename returned no edits"
            )
          )
    }
  end

  defp do_handle_rename_response(state, {:ok, workspace_edit}, operation_id, context) do
    case apply_workspace_edit_result(state, workspace_edit, "Rename", context) do
      {:ok, state, message} ->
        %{
          state
          | feedback:
              Feedback.accept_operation_feedback(
                state.feedback,
                OperationFeedback.finish(
                  state.feedback.operation_feedback,
                  operation_id,
                  :success,
                  message
                )
              )
        }

      {:error, state, message} ->
        %{
          state
          | feedback:
              Feedback.accept_operation_feedback(
                state.feedback,
                OperationFeedback.finish(
                  state.feedback.operation_feedback,
                  operation_id,
                  :error,
                  message
                )
              )
        }
    end
  end

  # ── Formatting response ──────────────────────────────────────────────────

  @doc "Handles a textDocument/formatting response with staleness guard."
  @spec handle_formatting_response(
          state(),
          {:ok, term()} | {:error, term()},
          pid(),
          non_neg_integer(),
          Minga.LSP.PositionEncoding.encoding()
        ) :: {state(), MingaEditor.Commands.BufferManagement.format_terminal()}
  def handle_formatting_response(state, {:error, reason}, _buf, _version, _encoding) do
    Log.warning(:lsp, "LSP formatting error: #{inspect(reason)}")

    {NoticeWorkflow.publish(
       state,
       "Format error: LSP request failed"
     ), {:failed, reason}}
  end

  def handle_formatting_response(state, {:ok, response}, _buf, _version, _encoding)
      when response in [nil, []] do
    {NoticeWorkflow.publish(state, "No formatting changes"), :unchanged}
  end

  def handle_formatting_response(state, {:ok, edits}, buf, version, encoding)
      when is_list(edits) do
    case Commands.Formatting.apply_lsp_edits(buf, edits, version, encoding) do
      {:ok, committed_version} ->
        {NoticeWorkflow.publish(state, "Formatted (LSP)"), {:committed, committed_version}}

      {:error, :invalid_edits} ->
        {NoticeWorkflow.publish(state, "Invalid LSP formatting edits skipped"),
         {:failed, :invalid_edits}}

      {:error, :stale} ->
        {NoticeWorkflow.publish(state, "Buffer changed, format skipped"), :stale}

      {:error, :read_only} ->
        {NoticeWorkflow.publish(state, "Buffer is read-only, format skipped"),
         {:failed, :read_only}}

      {:error, :not_alive} ->
        {NoticeWorkflow.publish(state, "Buffer closed, format skipped"), {:failed, :not_alive}}
    end
  end

  def handle_formatting_response(state, {:ok, malformed}, _buf, _version, _encoding) do
    Log.warning(:lsp, "Invalid LSP formatting response: #{inspect(malformed)}")

    {NoticeWorkflow.publish(state, "Invalid LSP formatting response skipped"),
     {:failed, :invalid_response}}
  end

  # ── Type definition / Implementation responses ────────────────────────────

  @doc "Handles a textDocument/typeDefinition response (same format as definition)."
  @spec handle_type_definition_response(
          state(),
          {:ok, term()} | {:error, term()},
          PositionEncoding.encoding()
        ) ::
          state()
  def handle_type_definition_response(state, {:error, error}, _encoding) do
    Log.debug(:lsp, "Type definition request failed: #{inspect(error)}")
    NoticeWorkflow.publish(state, "Type definition request failed")
  end

  def handle_type_definition_response(state, {:ok, result}, encoding) do
    case Location.navigation_target(result) do
      nil ->
        NoticeWorkflow.publish(state, "No type definition found")

      {uri, line, col} ->
        open_location(state, uri, line, col, encoding)
    end
  end

  @doc "Handles a textDocument/implementation response (same format as definition)."
  @spec handle_implementation_response(
          state(),
          {:ok, term()} | {:error, term()},
          PositionEncoding.encoding()
        ) ::
          state()
  def handle_implementation_response(state, {:error, error}, _encoding) do
    Log.debug(:lsp, "Implementation request failed: #{inspect(error)}")
    NoticeWorkflow.publish(state, "Implementation request failed")
  end

  def handle_implementation_response(state, {:ok, [_, _ | _] = locations}, encoding) do
    items = locations_to_picker_items(locations, encoding, &Location.navigation_target/1)
    PickerUI.open(state, LocationSource, %{locations: items, title: "Implementations"})
  end

  def handle_implementation_response(state, {:ok, result}, encoding) do
    case Location.navigation_target(result) do
      nil ->
        NoticeWorkflow.publish(state, "No implementation found")

      {uri, line, col} ->
        open_location(state, uri, line, col, encoding)
    end
  end

  # ── Document symbol response ──────────────────────────────────────────────

  @doc "Handles a textDocument/documentSymbol response."
  @spec handle_document_symbol_response(state(), {:ok, term()} | {:error, term()}) :: state()
  def handle_document_symbol_response(state, {:error, error}) do
    Log.debug(:lsp, "Document symbol request failed: #{inspect(error)}")
    NoticeWorkflow.publish(state, "Document symbol request failed")
  end

  def handle_document_symbol_response(state, {:ok, nil}) do
    NoticeWorkflow.publish(state, "No symbols found")
  end

  def handle_document_symbol_response(state, {:ok, []}) do
    NoticeWorkflow.publish(state, "No symbols found")
  end

  def handle_document_symbol_response(state, {:ok, symbols}) when is_list(symbols) do
    items = flatten_document_symbols(symbols, 0)

    case items do
      [] ->
        NoticeWorkflow.publish(state, "No symbols found")

      _ ->
        PickerUI.open(state, LocationSource, %{
          locations: items,
          title: "Document Symbols (#{Enum.count(items)})"
        })
    end
  end

  # ── Workspace symbol response ─────────────────────────────────────────────

  @doc "Handles a workspace/symbol response."
  @spec handle_workspace_symbol_response(state(), {:ok, term()} | {:error, term()}) :: state()
  def handle_workspace_symbol_response(state, {:error, error}) do
    Log.debug(:lsp, "Workspace symbol request failed: #{inspect(error)}")
    NoticeWorkflow.publish(state, "Workspace symbol request failed")
  end

  def handle_workspace_symbol_response(state, {:ok, nil}) do
    NoticeWorkflow.publish(state, "No symbols found")
  end

  def handle_workspace_symbol_response(state, {:ok, []}) do
    NoticeWorkflow.publish(state, "No symbols found")
  end

  def handle_workspace_symbol_response(state, {:ok, symbols}) when is_list(symbols) do
    items = Enum.map(symbols, &workspace_symbol_to_location/1)

    case items do
      [] ->
        NoticeWorkflow.publish(state, "No symbols found")

      _ ->
        PickerUI.open(state, LocationSource, %{
          locations: items,
          title: "Workspace Symbols (#{Enum.count(items)})"
        })
    end
  end

  # ── Selection range response ──────────────────────────────────────────────

  @doc """
  Handles a textDocument/selectionRange response.

  Stores the selection range tree in state for expand/shrink navigation.
  Immediately expands to the first range.
  """
  @spec handle_selection_range_response(state(), {:ok, term()} | {:error, term()}) :: state()
  def handle_selection_range_response(state, {:error, error}) do
    Log.debug(:lsp, "Selection range request failed: #{inspect(error)}")
    NoticeWorkflow.publish(state, "Selection range request failed")
  end

  def handle_selection_range_response(state, {:ok, nil}) do
    NoticeWorkflow.publish(state, "No selection ranges available")
  end

  def handle_selection_range_response(state, {:ok, []}) do
    NoticeWorkflow.publish(state, "No selection ranges available")
  end

  def handle_selection_range_response(state, {:ok, [range | _]}) do
    # Parse the nested selection range structure and apply the first expansion
    ranges = flatten_selection_ranges(range)

    case ranges do
      [] ->
        NoticeWorkflow.publish(
          state,
          "No selection ranges available"
        )

      [first | _] ->
        # Store the range chain for subsequent expand/shrink operations
        state =
          %{state | lsp: (&LSPState.set_selection_ranges(&1, ranges)).(state.lsp)}

        apply_selection_range(state, first)
    end
  end

  # ── Call hierarchy response ───────────────────────────────────────────────

  @doc "Handles a textDocument/prepareCallHierarchy response."
  @spec handle_prepare_call_hierarchy_response(state(), {:ok, term()} | {:error, term()}) ::
          state()
  def handle_prepare_call_hierarchy_response(state, {:error, error}) do
    Log.debug(:lsp, "Call hierarchy request failed: #{inspect(error)}")
    NoticeWorkflow.publish(state, "Call hierarchy request failed")
  end

  def handle_prepare_call_hierarchy_response(state, {:ok, nil}) do
    NoticeWorkflow.publish(state, "No call hierarchy available")
  end

  def handle_prepare_call_hierarchy_response(state, {:ok, []}) do
    NoticeWorkflow.publish(state, "No call hierarchy available")
  end

  def handle_prepare_call_hierarchy_response(state, {:ok, [item | _]}) do
    request_incoming_calls(state, item)
  end

  @doc "Handles a prepareCallHierarchy response for outgoing calls."
  @spec handle_prepare_outgoing_hierarchy_response(state(), {:ok, term()} | {:error, term()}) ::
          state()
  def handle_prepare_outgoing_hierarchy_response(state, {:error, error}) do
    Log.debug(:lsp, "Call hierarchy request failed: #{inspect(error)}")
    NoticeWorkflow.publish(state, "Call hierarchy request failed")
  end

  def handle_prepare_outgoing_hierarchy_response(state, {:ok, nil}) do
    NoticeWorkflow.publish(state, "No call hierarchy available")
  end

  def handle_prepare_outgoing_hierarchy_response(state, {:ok, []}) do
    NoticeWorkflow.publish(state, "No call hierarchy available")
  end

  def handle_prepare_outgoing_hierarchy_response(state, {:ok, [item | _]}) do
    request_outgoing_calls(state, item)
  end

  @doc "Handles a callHierarchy/incomingCalls response."
  @spec handle_incoming_calls_response(state(), {:ok, term()} | {:error, term()}) :: state()
  def handle_incoming_calls_response(state, {:error, _}) do
    NoticeWorkflow.publish(state, "Failed to fetch incoming calls")
  end

  def handle_incoming_calls_response(state, {:ok, nil}) do
    NoticeWorkflow.publish(state, "No incoming calls")
  end

  def handle_incoming_calls_response(state, {:ok, []}) do
    NoticeWorkflow.publish(state, "No incoming calls")
  end

  def handle_incoming_calls_response(state, {:ok, calls}) when is_list(calls) do
    items =
      Enum.map(calls, fn call ->
        from = call["from"]
        uri = from["uri"]
        range = from["range"]
        {line, col} = Location.range_start(range["start"])
        path = SyncServer.uri_to_path(uri)
        name = from["name"]
        detail = Map.get(from, "detail", "")
        label = if detail != "", do: "#{name} (#{detail})", else: name
        {path, line, col, label}
      end)

    PickerUI.open(state, LocationSource, %{locations: items, title: "Incoming Calls"})
  end

  @doc "Handles a callHierarchy/outgoingCalls response."
  @spec handle_outgoing_calls_response(state(), {:ok, term()} | {:error, term()}) :: state()
  def handle_outgoing_calls_response(state, {:error, _}) do
    NoticeWorkflow.publish(state, "Failed to fetch outgoing calls")
  end

  def handle_outgoing_calls_response(state, {:ok, nil}) do
    NoticeWorkflow.publish(state, "No outgoing calls")
  end

  def handle_outgoing_calls_response(state, {:ok, []}) do
    NoticeWorkflow.publish(state, "No outgoing calls")
  end

  def handle_outgoing_calls_response(state, {:ok, calls}) when is_list(calls) do
    items =
      Enum.map(calls, fn call ->
        to = call["to"]
        uri = to["uri"]
        range = to["range"]
        {line, col} = Location.range_start(range["start"])
        path = SyncServer.uri_to_path(uri)
        name = to["name"]
        detail = Map.get(to, "detail", "")
        label = if detail != "", do: "#{name} (#{detail})", else: name
        {path, line, col, label}
      end)

    PickerUI.open(state, LocationSource, %{locations: items, title: "Outgoing Calls"})
  end

  @doc "Handles a textDocument/codeLens response (stores for rendering)."
  @spec handle_code_lens_response(state(), {:ok, term()} | {:error, term()}) :: state()
  def handle_code_lens_response(state, result), do: handle_code_lens_response(state, result, nil)

  @spec handle_code_lens_response(
          state(),
          {:ok, term()} | {:error, term()},
          {pid(), pid(), non_neg_integer(), MingaEditor.State.Tab.id() | nil} | nil
        ) :: state()
  def handle_code_lens_response(state, {:error, _}, _origin) do
    Log.debug(:lsp, "Code lens request failed")
    state
  end

  def handle_code_lens_response(state, {:ok, nil}, _origin), do: clear_code_lenses(state)
  def handle_code_lens_response(state, {:ok, []}, _origin), do: clear_code_lenses(state)

  def handle_code_lens_response(state, {:ok, lenses}, origin) when is_list(lenses) do
    {resolved, unresolved} =
      Enum.split_with(lenses, fn lens -> lens["command"] != nil end)

    state = resolve_code_lenses(state, unresolved, origin)

    parsed =
      Enum.map(resolved, fn lens ->
        range = lens["range"]
        {line, _col} = Location.range_start(range["start"])
        command = lens["command"]
        title = if command, do: command["title"], else: nil
        %{line: line, title: title, data: lens}
      end)
      |> Enum.filter(fn l -> l.title != nil end)

    state =
      %{state | lsp: (&LSPState.set_code_lenses(&1, parsed)).(state.lsp)}

    LspDecorations.apply_code_lenses(state)
  end

  def handle_code_lens_response(state, {:ok, _}, _origin), do: state

  defp clear_code_lenses(state) do
    %{state | lsp: LSPState.set_code_lenses(state.lsp, [])}
    |> LspDecorations.apply_code_lenses()
  end

  # ── Inlay hint response ──────────────────────────────────────────────────

  @doc "Handles a textDocument/inlayHint response (stores for rendering)."
  @spec handle_inlay_hint_response(state(), {:ok, term()} | {:error, term()}) :: state()
  def handle_inlay_hint_response(state, {:error, _}) do
    Log.debug(:lsp, "Inlay hint request failed")
    state
  end

  def handle_inlay_hint_response(state, {:ok, nil}), do: clear_inlay_hints(state)
  def handle_inlay_hint_response(state, {:ok, []}), do: clear_inlay_hints(state)

  def handle_inlay_hint_response(state, {:ok, hints}) when is_list(hints) do
    parsed =
      Enum.map(hints, fn hint ->
        pos = hint["position"]
        label = extract_inlay_label(hint["label"])

        kind =
          case hint["kind"] do
            1 -> :type
            2 -> :parameter
            _ -> :other
          end

        %{
          line: pos["line"],
          col: pos["character"],
          label: label,
          kind: kind,
          padding_left: Map.get(hint, "paddingLeft", false),
          padding_right: Map.get(hint, "paddingRight", false)
        }
      end)

    state =
      %{state | lsp: (&LSPState.set_inlay_hints(&1, parsed)).(state.lsp)}

    LspDecorations.apply_inlay_hints(state)
  end

  def handle_inlay_hint_response(state, {:ok, _}), do: state

  defp clear_inlay_hints(state) do
    %{state | lsp: LSPState.set_inlay_hints(state.lsp, [])}
    |> LspDecorations.apply_inlay_hints()
  end

  # ── WorkspaceEdit application ─────────────────────────────────────────────

  @doc """
  Applies a WorkspaceEdit to the editor, opening/modifying buffers as needed.

  Returns updated state with a status message indicating success or failure.
  """
  @spec apply_workspace_edit(state(), map(), String.t()) :: state()
  def apply_workspace_edit(state, workspace_edit, label) do
    apply_workspace_edit(state, workspace_edit, label, nil)
  end

  @doc "Applies a WorkspaceEdit using the captured producing-client document context."
  @spec apply_workspace_edit(state(), map(), String.t(), DocumentContext.t() | nil) :: state()
  def apply_workspace_edit(state, workspace_edit, label, context) do
    case apply_workspace_edit_result(state, workspace_edit, label, context) do
      {:ok, state, message} ->
        NoticeWorkflow.publish(state, message)

      {:error, state, message} ->
        NoticeWorkflow.publish(state, message)
    end
  end

  @doc "Applies a WorkspaceEdit and returns a terminal result before any follow-on command."
  @spec apply_workspace_edit_result(
          state(),
          map(),
          String.t(),
          DocumentContext.t() | nil
        ) ::
          {:ok, state(), String.t()} | {:error, state(), String.t()}
  def apply_workspace_edit_result(state, workspace_edit, label, context \\ nil) do
    with :ok <- validate_workspace_origin(state, context),
         {:ok, documents} <- WorkspaceEdit.parse(workspace_edit) do
      state
      |> apply_file_edits(documents, label, context)
      |> workspace_edit_result(label)
    else
      {:error, reason} ->
        {:error, state, "#{label}: could not apply edits (#{format_workspace_error(reason)})"}
    end
  end

  @spec apply_file_edits(
          state(),
          [WorkspaceEdit.Document.t()],
          String.t(),
          DocumentContext.t() | nil
        ) ::
          {state(), non_neg_integer(), non_neg_integer(), non_neg_integer(), [String.t()]}
  defp apply_file_edits(state, [], _label, _context), do: {state, 0, 0, 0, []}

  defp apply_file_edits(state, file_edits, label, context) do
    {state, requested_files, file_count, edit_count, errors} =
      Enum.reduce(file_edits, {state, 0, 0, 0, []}, fn document, counts ->
        apply_single_file_edit(document, counts, label, context)
      end)

    {state, requested_files, file_count, edit_count, Enum.reverse(errors)}
  end

  @spec workspace_edit_result(
          {state(), non_neg_integer(), non_neg_integer(), non_neg_integer(), [String.t()]},
          String.t()
        ) :: {:ok, state(), String.t()} | {:error, state(), String.t()}
  defp workspace_edit_result({state, 0, 0, 0, []}, label) do
    {:ok, state, "#{label}: no edits to apply"}
  end

  defp workspace_edit_result({state, _requested_files, 0, 0, []}, label) do
    {:ok, state, "#{label}: no edits to apply"}
  end

  defp workspace_edit_result({state, _requested_files, 0, 0, errors}, label) do
    {:error, state, "#{label}: could not apply edits; #{Enum.join(errors, "; ")}"}
  end

  defp workspace_edit_result({state, requested_files, file_count, edit_count, errors}, label)
       when file_count < requested_files do
    {:error, state,
     "#{label}: applied #{Plural.count(edit_count, "edit", "edits")} across #{file_count} of #{Plural.count(requested_files, "file", "files")}; failed: #{Enum.join(errors, "; ")}"}
  end

  defp workspace_edit_result({state, _requested_files, file_count, edit_count, []}, label) do
    {:ok, state,
     "#{label}: applied #{Plural.count(edit_count, "edit", "edits")} across #{Plural.count(file_count, "file", "files")}"}
  end

  @spec apply_single_file_edit(
          WorkspaceEdit.Document.t(),
          {state(), non_neg_integer(), non_neg_integer(), non_neg_integer(), [String.t()]},
          String.t(),
          DocumentContext.t() | nil
        ) ::
          {state(), non_neg_integer(), non_neg_integer(), non_neg_integer(), [String.t()]}
  defp apply_single_file_edit(
         %WorkspaceEdit.Document{edits: [], version: nil},
         counts,
         _label,
         _context
       ),
       do: counts

  defp apply_single_file_edit(
         %WorkspaceEdit.Document{edits: []} = document,
         counts,
         label,
         context
       ) do
    validate_empty_file_edit(document, counts, label, context)
  end

  defp apply_single_file_edit(
         %WorkspaceEdit.Document{} = document,
         {st, requested, fc, ec, errors},
         label,
         context
       ) do
    case open_edit_target(st, document, context) do
      {:ok, st, pid, acquisition} ->
        counts = {st, requested + 1, fc, ec, errors}
        apply_buffer_edits(pid, document, counts, label, context, acquisition)

      {:error, reason} ->
        Log.warning(:lsp, "#{label}: could not open target #{document.path}: #{inspect(reason)}")

        {st, requested + 1, fc, ec,
         ["#{document.path}: #{format_workspace_error(reason)}" | errors]}
    end
  end

  @spec validate_empty_file_edit(
          WorkspaceEdit.Document.t(),
          {state(), non_neg_integer(), non_neg_integer(), non_neg_integer(), [String.t()]},
          String.t(),
          DocumentContext.t() | nil
        ) ::
          {state(), non_neg_integer(), non_neg_integer(), non_neg_integer(), [String.t()]}
  defp validate_empty_file_edit(
         %WorkspaceEdit.Document{} = document,
         {state, requested, file_count, edit_count, errors} = counts,
         label,
         context
       ) do
    validation =
      case Buffer.editable_file_owner(document.path) do
        {:ok, pid} ->
          validate_target_version(context, document, pid, Buffer.text_snapshot(pid), :existing)

        :not_found ->
          {:error, :unknown_document_version}

        {:error, _reason} = error ->
          error
      end

    case validation do
      :ok ->
        counts

      {:error, reason} ->
        empty_file_edit_error(
          document,
          {state, requested + 1, file_count, edit_count, errors},
          label,
          reason
        )
    end
  catch
    :exit, reason ->
      empty_file_edit_error(
        document,
        {state, requested + 1, file_count, edit_count, errors},
        label,
        {:buffer_unavailable, reason}
      )
  end

  @spec empty_file_edit_error(
          WorkspaceEdit.Document.t(),
          {state(), non_neg_integer(), non_neg_integer(), non_neg_integer(), [String.t()]},
          String.t(),
          term()
        ) ::
          {state(), non_neg_integer(), non_neg_integer(), non_neg_integer(), [String.t()]}
  defp empty_file_edit_error(
         document,
         {state, requested, file_count, edit_count, errors},
         label,
         reason
       ) do
    Log.warning(
      :lsp,
      "#{label}: could not validate empty edit for #{document.path}: #{inspect(reason)}"
    )

    {state, requested, file_count, edit_count,
     ["#{document.path}: #{format_workspace_error(reason)}" | errors]}
  end

  @spec apply_buffer_edits(
          pid(),
          WorkspaceEdit.Document.t(),
          {state(), non_neg_integer(), non_neg_integer(), non_neg_integer(), [String.t()]},
          String.t(),
          DocumentContext.t() | nil,
          :existing | :started
        ) ::
          {state(), non_neg_integer(), non_neg_integer(), non_neg_integer(), [String.t()]}
  defp apply_buffer_edits(
         pid,
         %WorkspaceEdit.Document{} = document,
         {state, requested, file_count, edit_count, errors},
         label,
         context,
         acquisition
       ) do
    text = Buffer.text_snapshot(pid)
    encoding = if context, do: context.encoding, else: :utf16

    with :ok <- validate_target_path(document.path, text.file_path),
         :ok <- validate_target_version(context, document, pid, text, acquisition),
         {:ok, _new_revision} <-
           BufferEdit.apply(pid, text, document.edits, encoding, :lsp) do
      {state, requested, file_count + 1, edit_count + Enum.count(document.edits), errors}
    else
      {:error, reason} ->
        Log.warning(
          :lsp,
          "#{label}: could not apply edits to #{document.path}: #{inspect(reason)}"
        )

        {state, requested, file_count, edit_count,
         ["#{document.path}: #{format_workspace_error(reason)}" | errors]}
    end
  catch
    :exit, reason ->
      Log.warning(:lsp, "#{label}: buffer unavailable for #{document.path}: #{inspect(reason)}")

      {state, requested, file_count, edit_count,
       ["#{document.path}: buffer unavailable (#{inspect(reason)})" | errors]}
  end

  @spec validate_workspace_origin(state(), DocumentContext.t() | nil) :: :ok | {:error, atom()}
  defp validate_workspace_origin(_state, nil), do: :ok

  defp validate_workspace_origin(state, %DocumentContext{} = context) do
    if state.workspace.buffers.active == context.buffer and Client.context_current?(context) and
         context.client in SyncServer.clients_for_buffer(context.buffer) and
         Buffer.sync_revision(context.buffer) ==
           {context.buffer_revision, context.buffer_sequence} do
      :ok
    else
      {:error, :stale_origin}
    end
  catch
    :exit, _ -> {:error, :stale_origin}
  end

  @spec validate_target_path(String.t(), String.t() | nil) :: :ok | {:error, :stale_target}
  defp validate_target_path(path, path), do: :ok

  defp validate_target_path(path, observed) when is_binary(observed) do
    if Buffer.file_identity(path) == Buffer.file_identity(observed),
      do: :ok,
      else: {:error, :stale_target}
  end

  defp validate_target_path(_path, nil), do: {:error, :stale_target}

  # Unversioned ranges need their request-time target identity; numeric versions
  # still name the producing client's exact current snapshot.
  @spec validate_target_version(
          DocumentContext.t() | nil,
          WorkspaceEdit.Document.t(),
          pid(),
          TextSnapshot.t(),
          :existing | :started
        ) :: :ok | {:error, atom()}
  defp validate_target_version(
         nil,
         %WorkspaceEdit.Document{version: nil},
         _pid,
         _text,
         _acquisition
       ),
       do: :ok

  defp validate_target_version(
         %DocumentContext{} = context,
         %WorkspaceEdit.Document{version: nil} = document,
         pid,
         %TextSnapshot{} = text,
         acquisition
       ) do
    observed = Map.get(context.open_targets, Buffer.file_identity(document.path))

    case {observed, synchronized_target(context, document, pid)} do
      {:unavailable, _baseline} ->
        {:error, :stale_target}

      {{owner, {path, _, _}}, _baseline} when owner != pid or path != text.file_path ->
        {:error, :stale_target}

      {_observed, %OpenDocument{buffer: buffer} = baseline} when is_pid(buffer) ->
        case OpenDocument.validate(baseline, baseline.version, pid, text.version, text.sequence) do
          :ok -> :ok
          {:error, _reason} -> {:error, :stale_target}
        end

      {_observed, _baseline} ->
        validate_local_target(context, document, pid, text, acquisition)
    end
  end

  defp validate_target_version(
         %DocumentContext{client: client},
         %WorkspaceEdit.Document{uri: uri, version: version},
         pid,
         %TextSnapshot{version: revision, sequence: sequence},
         _acquisition
       ) do
    Client.validate_document_version(client, uri, version, pid, revision, sequence)
  catch
    :exit, _ -> {:error, :client_unavailable}
  end

  defp validate_target_version(nil, %WorkspaceEdit.Document{}, _pid, _text, _acquisition),
    do: {:error, :unknown_document_version}

  @spec synchronized_target(DocumentContext.t(), WorkspaceEdit.Document.t(), pid()) ::
          OpenDocument.t() | nil
  defp synchronized_target(context, document, pid) do
    case Map.fetch(context.workspace_baselines, document.uri) do
      {:ok, baseline} ->
        baseline

      :error ->
        synchronized_alias(context, document.path, pid)
    end
  end

  @spec synchronized_alias(DocumentContext.t(), String.t(), pid()) :: OpenDocument.t() | nil
  defp synchronized_alias(context, path, pid) do
    # An alternate URI may name the same observed local file. Do not
    # reuse a server record merely because the buffer has the same PID.
    case Map.get(context.open_targets, Buffer.file_identity(path)) do
      {^pid, _identity} ->
        Enum.find_value(context.workspace_baselines, fn
          {_uri, %OpenDocument{buffer: ^pid} = baseline} -> baseline
          _other -> nil
        end)

      _unobserved ->
        nil
    end
  end

  @spec validate_local_target(
          DocumentContext.t(),
          WorkspaceEdit.Document.t(),
          pid(),
          TextSnapshot.t(),
          :existing | :started
        ) :: :ok | {:error, :stale_target}
  defp validate_local_target(context, document, pid, text, acquisition) do
    identity = TextSnapshot.identity(text)

    case Map.fetch(context.open_targets, Buffer.file_identity(document.path)) do
      {:ok, {^pid, ^identity}} -> :ok
      {:ok, _changed} -> {:error, :stale_target}
      :error when acquisition == :started -> :ok
      :error -> {:error, :stale_target}
    end
  end

  @spec capture_open_targets(state()) :: DocumentContext.open_targets()
  defp capture_open_targets(state) do
    Enum.reduce(BufferRegistry.buffer_inventory(state), %{}, &capture_open_target/2)
  end

  @spec capture_open_target(pid(), DocumentContext.open_targets()) ::
          DocumentContext.open_targets()
  defp capture_open_target(buffer, targets) do
    keys = Buffer.file_identities(buffer)

    case observe_target(buffer, keys) do
      {key, identity} ->
        Map.update(targets, key, {buffer, identity}, fn _other -> :unavailable end)

      nil ->
        Enum.reduce(keys, targets, &Map.put(&2, &1, :unavailable))
    end
  end

  @spec observe_target(pid(), [String.t()]) :: {String.t(), TextSnapshot.identity()} | nil
  defp observe_target(_buffer, []), do: nil

  defp observe_target(buffer, _keys) do
    case Buffer.file_sync_revision(buffer) do
      {path, _, _} = identity when is_binary(path) ->
        {Buffer.file_identity(path), identity}

      _scratch ->
        nil
    end
  catch
    :exit, _reason -> nil
  end

  @spec known_open_target?(DocumentContext.t() | nil, WorkspaceEdit.Document.t()) :: boolean()
  defp known_open_target?(
         %DocumentContext{} = context,
         %WorkspaceEdit.Document{version: nil} = document
       ) do
    match?(
      %OpenDocument{buffer: buffer} when is_pid(buffer),
      Map.get(context.workspace_baselines, document.uri)
    ) or
      Map.has_key?(context.open_targets, Buffer.file_identity(document.path))
  end

  defp known_open_target?(_context, _document), do: false

  @spec open_edit_target(state(), WorkspaceEdit.Document.t(), DocumentContext.t() | nil) ::
          {:ok, state(), pid(), :existing | :started} | {:error, term()}
  defp open_edit_target(state, document, context) do
    case Buffer.editable_file_owner(document.path) do
      {:ok, buffer} ->
        {:ok, register_edit_target(state, buffer), buffer, :existing}

      :not_found ->
        if known_open_target?(context, document),
          do: {:error, :stale_target},
          else: acquire_edit_target(state, document.path)

      {:error, _reason} = error ->
        error
    end
  end

  @spec acquire_edit_target(state(), String.t()) ::
          {:ok, state(), pid(), :existing | :started} | {:error, term()}
  defp acquire_edit_target(state, path) do
    options = state.interaction.options_server || Minga.Config.Options.default_server()

    case MingaEditor.HugeFile.oversize(path, MingaEditor.HugeFile.limit(options)) do
      :ok ->
        case Buffer.acquire_file(path, state.extension_surfaces.events_registry,
               options_server: options
             ) do
          {:ok, buffer, acquisition} ->
            {:ok, register_edit_target(state, buffer), buffer, acquisition}

          {:error, _reason} ->
            {:error, :target_unavailable}
        end

      {:refuse, _, _} ->
        {:error, :target_unavailable}
    end
  end

  @spec register_edit_target(state(), pid()) :: state()
  defp register_edit_target(state, buffer) do
    if buffer in state.workspace.buffers.list, do: state, else: Commands.add_buffer(state, buffer)
  end

  @spec format_workspace_error(term()) :: String.t()
  defp format_workspace_error(:unsupported_resource_operation),
    do: "unsupported resource operation"

  defp format_workspace_error(:stale_origin), do: "source document changed"
  defp format_workspace_error(:stale_target), do: "target document changed"
  defp format_workspace_error(:target_unavailable), do: "could not open buffer"
  defp format_workspace_error(reason), do: inspect(reason)

  # ── Hover text extraction ──────────────────────────────────────────────────

  @doc """
  Extracts plain text from LSP hover contents.

  Handles MarkupContent (`%{"kind" => ..., "value" => ...}`), plain strings,
  and MarkedString arrays. Strips markdown fences for readability.
  """
  @spec extract_hover_text(term()) :: String.t()
  def extract_hover_text(%{"kind" => _, "value" => value}) when is_binary(value) do
    strip_markdown(value)
  end

  def extract_hover_text(text) when is_binary(text) do
    strip_markdown(text)
  end

  def extract_hover_text(items) when is_list(items) do
    items
    |> Enum.map(&extract_hover_text/1)
    |> Enum.reject(&(&1 == ""))
    |> Enum.join(" | ")
  end

  def extract_hover_text(%{"language" => _, "value" => value}) when is_binary(value) do
    String.trim(value)
  end

  def extract_hover_text(_), do: ""

  # ── Private ────────────────────────────────────────────────────────────────

  @spec supports_capability?(GenServer.server(), String.t()) :: boolean()
  defp supports_capability?(client, key) do
    caps = Client.capabilities(client)
    provider = caps[key]
    provider == true or is_map(provider)
  end

  @spec lsp_client_for(state(), pid()) :: pid() | nil
  defp lsp_client_for(_state, buffer_pid) do
    case SyncServer.clients_for_buffer(buffer_pid) do
      [client | _] -> client
      [] -> nil
    end
  end

  @spec reference_encoding(state()) :: PositionEncoding.encoding()
  defp reference_encoding(%{workspace: %{buffers: %{active: buffer}}} = state)
       when is_pid(buffer) do
    case lsp_client_for(state, buffer) do
      nil -> :utf16
      client -> Client.encoding(client)
    end
  end

  defp reference_encoding(_state), do: :utf16

  @spec send_navigation_request(state(), pid(), pid(), String.t(), LSPState.navigation_kind()) ::
          state()
  defp send_navigation_request(state, client, buffer, method, kind) do
    with %CursorContext{file_path: path} = context when is_binary(path) <-
           Buffer.cursor_context(buffer),
         {:ok, encoding} <- Client.ready_encoding(client) do
      cursor = CursorContext.position(context)

      params = %{
        "textDocument" => %{"uri" => SyncServer.path_to_uri(path)},
        "position" => PositionEncoding.to_lsp(cursor, context.line_text, encoding)
      }

      ref = Client.request(client, method, params)
      tab_id = active_tab_id(state)

      track_response_request(
        state,
        ref,
        {kind, encoding},
        client,
        buffer,
        context.version,
        tab_id,
        cursor
      )
    else
      %CursorContext{file_path: nil} ->
        NoticeWorkflow.publish(state, "Buffer has no file path")

      {:error, :client_not_ready} ->
        NoticeWorkflow.publish(state, "Language server is not ready")

      {:error, :client_unavailable} ->
        NoticeWorkflow.publish(state, "Language server is unavailable")
    end
  end

  @spec send_lsp_request(
          state(),
          pid(),
          pid(),
          String.t(),
          LSPState.current_origin_response_kind()
        ) :: state()
  defp send_lsp_request(state, client, buffer_pid, method, kind) do
    file_path = Buffer.file_path(buffer_pid)

    case file_path do
      nil ->
        NoticeWorkflow.publish(state, "Buffer has no file path")

      path ->
        uri = SyncServer.path_to_uri(path)
        {line, col} = cursor = Buffer.cursor(buffer_pid)

        params = %{
          "textDocument" => %{"uri" => uri},
          "position" => %{"line" => line, "character" => col}
        }

        ref = Client.request(client, method, params)

        track_response_request(state, ref, kind, client, buffer_pid, cursor)
    end
  end

  defp track_inlay_hint_request(
         state,
         ref,
         client,
         buffer,
         version,
         tab_id,
         viewport_top,
         viewport_rows
       ) do
    %{
      state
      | lsp:
          LSPState.track_inlay_hint_request(
            state.lsp,
            ref,
            client,
            buffer,
            version,
            tab_id,
            viewport_top,
            viewport_rows
          )
    }
  end

  defp track_response_request(state, ref, kind, client, buffer, cursor) do
    case capture_lsp_origin(state, buffer) do
      {:ok, _path, version, tab_id} ->
        track_response_request(state, ref, kind, client, buffer, version, tab_id, cursor)

      _ ->
        state
    end
  end

  defp track_response_request(state, ref, kind, client, buffer, version, tab_id, cursor) do
    lsp =
      LSPState.track_response_request(
        state.lsp,
        ref,
        kind,
        client,
        buffer,
        version,
        tab_id,
        cursor
      )

    %{state | lsp: lsp}
  end

  @spec track_workspace_response_request(
          state(),
          reference(),
          :code_action,
          DocumentContext.t(),
          pos_integer() | nil,
          {non_neg_integer(), non_neg_integer()}
        ) :: state()
  defp track_workspace_response_request(state, ref, kind, context, tab_id, cursor) do
    lsp =
      LSPState.track_workspace_response_request(
        state.lsp,
        ref,
        kind,
        context,
        tab_id,
        cursor
      )

    %{state | lsp: lsp}
  end

  defp capture_lsp_origin(state, buffer) do
    case Buffer.file_path(buffer) do
      nil -> :no_file
      path -> {:ok, path, Buffer.version(buffer), active_tab_id(state)}
    end
  catch
    :exit, _ -> :stale
  end

  @spec mark_operation_running(state(), Operation.id(), String.t()) :: state()
  defp mark_operation_running(state, operation_id, message) do
    operation_feedback =
      OperationFeedback.running(state.feedback.operation_feedback, operation_id, message)

    %{state | feedback: Feedback.accept_operation_feedback(state.feedback, operation_feedback)}
  end

  @spec finish_operation_error(state(), Operation.id(), String.t()) :: state()
  defp finish_operation_error(state, operation_id, message) do
    operation_feedback =
      OperationFeedback.finish(
        state.feedback.operation_feedback,
        operation_id,
        :error,
        message
      )

    %{state | feedback: Feedback.accept_operation_feedback(state.feedback, operation_feedback)}
  end

  @spec track_operation_request(
          state(),
          reference(),
          :references | :rename,
          Operation.id(),
          pos_integer() | nil,
          PositionEncoding.encoding() | nil
        ) :: state()
  defp track_operation_request(state, ref, kind, operation_id, tab_id, encoding) do
    %{
      state
      | lsp:
          LSPState.track_operation_request(state.lsp, ref, kind, operation_id, tab_id, encoding)
    }
  end

  @spec track_workspace_operation_request(
          state(),
          reference(),
          :rename,
          Operation.id(),
          pos_integer() | nil,
          DocumentContext.t()
        ) :: state()
  defp track_workspace_operation_request(state, ref, kind, operation_id, tab_id, context) do
    lsp =
      LSPState.track_workspace_operation_request(
        state.lsp,
        ref,
        kind,
        operation_id,
        tab_id,
        context
      )

    %{state | lsp: lsp}
  end

  @spec active_tab_id(state()) :: pos_integer() | nil
  defp active_tab_id(state) do
    case MingaEditor.Shell.Runtime.active_tab(state.shell_runtime) do
      %{id: id} -> id
      nil -> nil
    end
  end

  @spec set_document_highlights(state(), [DocumentHighlight.t()] | nil) :: state()
  defp set_document_highlights(state, highlights) do
    %{
      state
      | workspace: MingaEditor.Session.State.set_document_highlights(state.workspace, highlights)
    }
  end

  @spec show_peek_definition_popup(
          state(),
          String.t(),
          non_neg_integer(),
          non_neg_integer(),
          PositionEncoding.encoding()
        ) :: state()
  defp show_peek_definition_popup(state, uri, line, col, encoding) do
    path = SyncServer.uri_to_path(uri)

    case File.read(path) do
      {:ok, content} ->
        markdown = peek_definition_markdown(path, content, line, col)
        {cursor_row, cursor_col} = hover_cursor_screen_position(state)

        popup =
          markdown
          |> MingaEditor.HoverPopup.Builder.new(cursor_row, cursor_col)
          |> HoverPopup.focus()
          |> HoverPopup.with_open_action({:goto_location, uri, line, col, encoding})

        MingaEditor.Shell.Traditional.HoverPopupWorkflow.show(state, popup)

      {:error, reason} ->
        NoticeWorkflow.publish(
          state,
          "Could not read definition: #{inspect(reason)}"
        )
    end
  end

  @spec peek_definition_markdown(String.t(), String.t(), non_neg_integer(), non_neg_integer()) ::
          String.t()
  defp peek_definition_markdown(path, content, line, col) do
    lines = String.split(content, "\n", trim: false)
    start_line = max(line - 7, 0)
    end_line = min(line + 7, max(Enum.count(lines) - 1, 0))

    preview =
      lines
      |> Enum.slice(start_line, end_line - start_line + 1)
      |> Enum.with_index(start_line + 1)
      |> Enum.map_join("\n", fn {text, number} -> format_peek_line(text, number, line + 1) end)

    "### #{path}:#{line + 1}:#{col + 1}\n\n```\n#{preview}\n```"
  end

  @spec format_peek_line(String.t(), pos_integer(), pos_integer()) :: String.t()
  defp format_peek_line(text, number, target_line) when number == target_line do
    "▶ #{String.pad_leading(Integer.to_string(number), 4)} │ #{text}"
  end

  defp format_peek_line(text, number, _target_line) do
    "  #{String.pad_leading(Integer.to_string(number), 4)} │ #{text}"
  end

  # Computes the cursor's screen position for anchoring the hover popup.
  # Uses the last rendered cursor position from the compose stage.
  @spec hover_cursor_screen_position(state()) :: {non_neg_integer(), non_neg_integer()}
  defp hover_cursor_screen_position(state) do
    # Use the viewport cursor position from the active window
    buf = state.workspace.buffers.active

    if buf do
      {line, col} = Buffer.cursor(buf)
      # Approximate screen position: line offset from viewport top + gutter
      vp = state.frontend.terminal_viewport
      screen_row = line - vp.top + 1
      screen_col = col + 4
      {clamp(screen_row, 1, vp.rows - 2), clamp(screen_col, 0, vp.cols - 1)}
    else
      {div(state.frontend.terminal_viewport.rows, 2),
       div(state.frontend.terminal_viewport.cols, 2)}
    end
  end

  @spec clamp(integer(), integer(), integer()) :: integer()
  defp clamp(val, lo, hi), do: max(lo, min(val, hi))

  @spec strip_markdown(String.t()) :: String.t()
  defp strip_markdown(text) do
    text
    # Remove code fences
    |> String.replace(~r/```\w*\n?/, "")
    # Collapse multiple newlines into single space for minibuffer display
    |> String.replace(~r/\n+/, " ")
    |> String.trim()
  end

  # ── Helpers for new LSP features ──────────────────────────────────────────

  @spec locations_to_picker_items([term()], PositionEncoding.encoding(), (term() ->
                                                                            Location.t() | nil)) ::
          [
            {String.t(), non_neg_integer(), non_neg_integer(), String.t(), map()}
          ]
  defp locations_to_picker_items(locations, encoding, decode) do
    for location <- locations, decoded = decode.(location) do
      {uri, line, col} = decoded
      path = SyncServer.uri_to_path(uri)
      label = read_line_content(path, line)
      {path, line, col, label, %{lsp_encoding: encoding}}
    end
  end

  @spec read_line_content(String.t(), non_neg_integer()) :: String.t()
  defp read_line_content(path, line) do
    case File.read(path) do
      {:ok, content} ->
        content
        |> String.split("\n")
        |> Enum.at(line, "")
        |> String.trim()

      {:error, _} ->
        ""
    end
  end

  @spec build_action_range(
          state(),
          String.t(),
          non_neg_integer(),
          non_neg_integer(),
          PositionEncoding.encoding()
        ) :: map()
  defp build_action_range(state, content, line, col, encoding) do
    # If we're in visual mode, use the visual anchor
    case Minga.Editing.mode(state) do
      :visual ->
        anchor =
          case MingaEditor.Editing.visual_anchor(state) do
            {al, ac} -> {al, ac}
            _ -> {line, col}
          end

        {start_position, end_position} = ordered_positions(anchor, {line, col})

        %{
          "start" => encoded_position(content, start_position, encoding),
          "end" => encoded_position(content, end_position, encoding)
        }

      _ ->
        position = encoded_position(content, {line, col}, encoding)

        %{
          "start" => position,
          "end" => position
        }
    end
  end

  @spec ordered_positions(
          {non_neg_integer(), non_neg_integer()},
          {non_neg_integer(), non_neg_integer()}
        ) ::
          {{non_neg_integer(), non_neg_integer()}, {non_neg_integer(), non_neg_integer()}}
  defp ordered_positions(left, right) when left <= right, do: {left, right}
  defp ordered_positions(left, right), do: {right, left}

  @spec encoded_position(
          String.t(),
          {non_neg_integer(), non_neg_integer()},
          PositionEncoding.encoding()
        ) :: map()
  defp encoded_position(content, {line, col}, encoding) do
    line_text =
      content
      |> String.split(~r/\r\n|\n|\r/, trim: false)
      |> Enum.at(line, "")

    PositionEncoding.to_lsp({line, col}, line_text, encoding)
  end

  @spec diagnostics_at_range(String.t(), map()) :: [map()]
  defp diagnostics_at_range(uri, range) do
    start_line = range["start"]["line"]
    end_line = range["end"]["line"]

    uri
    |> Minga.Diagnostics.for_uri()
    |> Enum.filter(fn diag ->
      diag.range.start_line >= start_line and diag.range.start_line <= end_line
    end)
    |> Enum.map(fn diag ->
      %{
        "range" => %{
          "start" => %{"line" => diag.range.start_line, "character" => diag.range.start_col},
          "end" => %{"line" => diag.range.end_line, "character" => diag.range.end_col}
        },
        "message" => diag.message,
        "severity" => severity_to_lsp(diag.severity)
      }
    end)
  end

  @spec severity_to_lsp(atom()) :: non_neg_integer()
  defp severity_to_lsp(:error), do: 1
  defp severity_to_lsp(:warning), do: 2
  defp severity_to_lsp(:info), do: 3
  defp severity_to_lsp(:hint), do: 4

  defp resolve_code_lenses(state, [], _origin), do: state
  defp resolve_code_lenses(state, _unresolved, nil), do: state

  defp resolve_code_lenses(state, unresolved, {client, buffer, version, tab_id}) do
    Enum.reduce(unresolved, state, fn lens, st ->
      ref = Client.request(client, "codeLens/resolve", lens)
      track_response_request(st, ref, :code_lens_resolve, client, buffer, version, tab_id, nil)
    end)
  end

  @doc "Handles a codeLens/resolve response, merging the resolved lens into the existing list."
  @spec handle_code_lens_resolve_response(state(), {:ok, term()} | {:error, term()}) :: state()
  def handle_code_lens_resolve_response(state, {:error, _}) do
    Log.debug(:lsp, "Code lens resolve failed")
    state
  end

  def handle_code_lens_resolve_response(state, {:ok, nil}), do: state

  def handle_code_lens_resolve_response(state, {:ok, lens}) when is_map(lens) do
    command = lens["command"]

    case command do
      %{"title" => title} when is_binary(title) ->
        range = lens["range"]
        {line, _col} = Location.range_start(range["start"])
        entry = %{line: line, title: title, data: lens}

        state =
          %{state | lsp: (&LSPState.append_code_lens(&1, entry)).(state.lsp)}

        LspDecorations.apply_code_lenses(state)

      _ ->
        state
    end
  end

  def handle_code_lens_resolve_response(state, {:ok, _}), do: state

  @spec extract_rename_placeholder(map(), state()) :: String.t()
  defp extract_rename_placeholder(%{"placeholder" => name}, _state) when is_binary(name),
    do: name

  defp extract_rename_placeholder(%{"range" => _, "placeholder" => name}, _state)
       when is_binary(name),
       do: name

  defp extract_rename_placeholder(
         %{
           "start" => %{"line" => sl, "character" => sc},
           "end" => %{"line" => el, "character" => ec}
         },
         state
       ) do
    # Server returned a Range without placeholder; read text from buffer
    read_range_from_buffer(state, {sl, sc}, {el, ec})
  end

  defp extract_rename_placeholder(
         %{
           "range" => %{
             "start" => %{"line" => sl, "character" => sc},
             "end" => %{"line" => el, "character" => ec}
           }
         },
         state
       ) do
    # Range wrapper without placeholder; read text from buffer
    read_range_from_buffer(state, {sl, sc}, {el, ec})
  end

  defp extract_rename_placeholder(_, _state), do: ""

  # Reads text from the buffer for an LSP range (end is exclusive).
  # Buffer.text_between_inclusive/3 includes both endpoints, so we adjust end_col - 1.
  @spec read_range_from_buffer(
          state(),
          {non_neg_integer(), non_neg_integer()},
          {non_neg_integer(), non_neg_integer()}
        ) :: String.t()
  defp read_range_from_buffer(%{workspace: %{buffers: %{active: buf}}}, {sl, sc}, {el, ec})
       when is_pid(buf) do
    {adj_el, adj_ec} = adjust_lsp_end_position(buf, el, ec)
    Buffer.text_between_inclusive(buf, {sl, sc}, {adj_el, adj_ec})
  rescue
    _ -> ""
  catch
    :exit, _ -> ""
  end

  defp read_range_from_buffer(_, _, _), do: ""

  # LSP end position is exclusive. Buffer.text_between_inclusive/3 is inclusive.
  # Adjust end position back by 1 column (or to end of prev line if col is 0).
  @spec adjust_lsp_end_position(pid(), non_neg_integer(), non_neg_integer()) ::
          {non_neg_integer(), non_neg_integer()}
  defp adjust_lsp_end_position(_buf, el, ec) when ec > 0, do: {el, ec - 1}

  defp adjust_lsp_end_position(buf, el, 0) when el > 0 do
    case Buffer.lines(buf, el - 1, 1) do
      [prev_line] -> {el - 1, byte_size(prev_line)}
      _ -> {el, 0}
    end
  end

  defp adjust_lsp_end_position(_buf, el, ec), do: {el, ec}

  @spec flatten_document_symbols([map()], non_neg_integer()) :: [
          {String.t(), non_neg_integer(), non_neg_integer(), String.t()}
        ]
  defp flatten_document_symbols(symbols, depth) do
    Enum.flat_map(symbols, fn sym ->
      range = sym["range"] || sym["location"]["range"]
      {line, col} = Location.range_start(range["start"])
      name = sym["name"]
      kind = symbol_kind_name(sym["kind"])
      indent = String.duplicate("  ", depth)
      label = "#{indent}#{kind} #{name}"

      # For DocumentSymbol format (hierarchical)
      path =
        case sym do
          %{"location" => %{"uri" => uri}} -> SyncServer.uri_to_path(uri)
          _ -> nil
        end

      # Use empty path for document symbols (same file)
      entry = {path || "", line, col, label}

      children = Map.get(sym, "children", [])
      [entry | flatten_document_symbols(children, depth + 1)]
    end)
  end

  @spec workspace_symbol_to_location(map()) ::
          {String.t(), non_neg_integer(), non_neg_integer(), String.t()}
  defp workspace_symbol_to_location(sym) do
    location = sym["location"]
    uri = location["uri"]
    range = location["range"]
    {line, col} = Location.range_start(range["start"])
    path = SyncServer.uri_to_path(uri)
    kind = symbol_kind_name(sym["kind"])
    container = Map.get(sym, "containerName", "")
    name = sym["name"]
    label = if container != "", do: "#{kind} #{container}.#{name}", else: "#{kind} #{name}"
    {path, line, col, label}
  end

  @spec symbol_kind_name(non_neg_integer() | nil) :: String.t()
  defp symbol_kind_name(1), do: "File"
  defp symbol_kind_name(2), do: "Module"
  defp symbol_kind_name(3), do: "Namespace"
  defp symbol_kind_name(4), do: "Package"
  defp symbol_kind_name(5), do: "Class"
  defp symbol_kind_name(6), do: "Method"
  defp symbol_kind_name(7), do: "Property"
  defp symbol_kind_name(8), do: "Field"
  defp symbol_kind_name(9), do: "Constructor"
  defp symbol_kind_name(10), do: "Enum"
  defp symbol_kind_name(11), do: "Interface"
  defp symbol_kind_name(12), do: "Function"
  defp symbol_kind_name(13), do: "Variable"
  defp symbol_kind_name(14), do: "Constant"
  defp symbol_kind_name(15), do: "String"
  defp symbol_kind_name(16), do: "Number"
  defp symbol_kind_name(17), do: "Boolean"
  defp symbol_kind_name(18), do: "Array"
  defp symbol_kind_name(19), do: "Object"
  defp symbol_kind_name(20), do: "Key"
  defp symbol_kind_name(21), do: "Null"
  defp symbol_kind_name(22), do: "EnumMember"
  defp symbol_kind_name(23), do: "Struct"
  defp symbol_kind_name(24), do: "Event"
  defp symbol_kind_name(25), do: "Operator"
  defp symbol_kind_name(26), do: "TypeParameter"
  defp symbol_kind_name(_), do: "Symbol"

  @spec flatten_selection_ranges(map()) :: [map()]
  defp flatten_selection_ranges(%{"range" => range} = sel) do
    entry = %{
      start_line: range["start"]["line"],
      start_col: range["start"]["character"],
      end_line: range["end"]["line"],
      end_col: range["end"]["character"]
    }

    case Map.get(sel, "parent") do
      nil -> [entry]
      parent -> [entry | flatten_selection_ranges(parent)]
    end
  end

  defp flatten_selection_ranges(_), do: []

  @spec apply_selection_range(state(), map()) :: state()
  defp apply_selection_range(state, range) do
    buf = state.workspace.buffers.active

    if buf do
      # Move cursor to the end of the range
      Buffer.move_to(buf, {range.end_line, range.end_col})

      # Enter visual mode with the anchor at the start of the range
      visual_state = %VisualState{
        visual_anchor: {range.start_line, range.start_col},
        visual_type: :char
      }

      vim = VimState.transition(state.workspace.editing, :visual, visual_state)
      %{state | workspace: MingaEditor.Session.State.set_editing(state.workspace, vim)}
    else
      state
    end
  end

  @spec request_incoming_calls(state(), map()) :: state()
  defp request_incoming_calls(state, item) do
    buf = state.workspace.buffers.active

    case lsp_client_for(state, buf) do
      nil ->
        NoticeWorkflow.publish(state, "No language server")

      client ->
        params = %{"item" => item}
        ref = Client.request(client, "callHierarchy/incomingCalls", params)

        track_response_request(state, ref, :incoming_calls, client, buf, nil)
    end
  end

  @spec request_outgoing_calls(state(), map()) :: state()
  defp request_outgoing_calls(state, item) do
    buf = state.workspace.buffers.active

    case lsp_client_for(state, buf) do
      nil ->
        NoticeWorkflow.publish(state, "No language server")

      client ->
        params = %{"item" => item}
        ref = Client.request(client, "callHierarchy/outgoingCalls", params)

        track_response_request(state, ref, :outgoing_calls, client, buf, nil)
    end
  end

  @spec extract_inlay_label(term()) :: String.t()
  defp extract_inlay_label(label) when is_binary(label), do: label

  defp extract_inlay_label(parts) when is_list(parts) do
    Enum.map_join(parts, fn
      %{"value" => v} when is_binary(v) -> v
      s when is_binary(s) -> s
      _ -> ""
    end)
  end

  defp extract_inlay_label(_), do: ""
end
