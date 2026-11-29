defmodule MingaEditor.SemanticTokenSyncTest do
  @moduledoc """
  Semantic tokens are requested when the language server has the buffer's text, and only the answer for the newest text is painted (#4483).

  These tests drive the Editor's handlers as the Editor process does: `:lsp_document_synced` through `EventDispatcher`, answers and conversions through `LspEventHandler`, buffer changes through `FileEventHandler`. A fake client process stands in for `Minga.LSP.Client` and reports every message it receives. The buffer publishes its changes on a private registry, so the test decides when the Editor sees each change.
  """

  use ExUnit.Case, async: true

  alias Minga.Buffer.Process, as: BufferProcess
  alias Minga.Buffer.TextSnapshot
  alias Minga.Events
  alias Minga.Language.Highlight.LineSpans
  alias Minga.LSP.DocumentContext
  alias Minga.LSP.DocumentSyncedEvent
  alias Minga.LSP.SyncServer
  alias MingaEditor.Handlers.EventDispatcher
  alias MingaEditor.Handlers.FileEventHandler
  alias MingaEditor.Handlers.LspEventHandler
  alias MingaEditor.SemanticTokenSync
  alias MingaEditor.State, as: EditorState
  alias MingaEditor.State.Buffers
  alias MingaEditor.State.LSP, as: LSPState
  alias MingaEditor.State.Windows
  alias MingaEditor.UI.Highlight.SemanticLayer
  alias MingaEditor.VimState
  alias MingaEditor.Window
  alias MingaEditor.WindowTree

  @legend {["variable", "function"], []}
  @timeout 1_000

  # Each test registers its buffers' clients in a private table, which the Editor state names.
  setup do
    id = System.unique_integer([:positive])
    events = :"semantic_sync_events_#{id}"
    start_supervised!(Events.child_spec(name: events))
    Events.subscribe(:buffer_changed, events)
    table = :ets.new(:"semantic_sync_table_#{id}", [:named_table, :public, :set])
    %{events: events, table: table}
  end

  describe "requesting tokens" do
    test "the first synced state of a shown buffer is requested once, for exactly that text, without an edit",
         ctx do
      {state, buffer, client} = shown_buffer(ctx, "one\ntwo\n")

      # The first synced state is the open.
      # A server that became ready late sends it when it flushes its queued open.
      # A replacement client sends it after a restart.
      state = synced(state, client, buffer)
      {context, _ref} = assert_requested(client)
      assert context.buffer_sequence == current_sequence(buffer)
      assert context.lsp_version == 1

      # The same state announced again asks for nothing.
      _state = synced(state, client, buffer, lsp_version: 1)
      refute_received {:client, ^client, _message}
    end

    test "a hidden buffer keeps its synced state and requests it when it becomes the active buffer",
         ctx do
      {state, shown, _client} = shown_buffer(ctx, "shown\n")
      hidden = start_buffer(ctx, "hidden\n")
      client = start_client(ctx, hidden)

      state = synced(state, client, hidden)
      refute_received {:client, ^client, _message}

      # The buffer was set up before, so becoming active does no setup; its tokens are still requested.
      state =
        MingaEditor.HighlightSync.put_highlight(state, hidden, MingaEditor.UI.Highlight.new())

      state = activate(state, hidden)
      _state = MingaEditor.HighlightSync.ensure_active_buffer_presentation(state, shown)
      {context, _ref} = assert_requested(client)
      assert context.buffer == hidden
    end

    test "a hidden buffer that another window starts to show requests its synced state, the active buffer unchanged",
         ctx do
      {state, shown, _client} = shown_buffer(ctx, "shown\n")
      hidden = start_buffer(ctx, "hidden\n")
      client = start_client(ctx, hidden)

      state = synced(state, client, hidden)
      refute_received {:client, ^client, _message}

      # A tab switch or a split shows the buffer in a window that is not the active one.
      windows = %{
        state.workspace.windows
        | map: Map.put(state.workspace.windows.map, 2, Window.new(2, hidden, 24, 80))
      }

      state = %{state | workspace: %{state.workspace | windows: windows}}
      state = MingaEditor.HighlightSync.ensure_active_buffer_presentation(state, shown)
      {context, ref} = assert_requested(client)
      assert context.buffer == hidden

      # Showing it again asks for nothing more while that request is with the client.
      _state = MingaEditor.HighlightSync.ensure_active_buffer_presentation(state, shown)
      refute_received {:client, ^client, _message}
      assert is_reference(ref)
    end

    test "an Editor that starts while the client holds a shown buffer's text gets its tokens without an edit",
         ctx do
      # A restarted Editor's fresh LSP state records no synced state, and the client sends no change for text it holds.
      {state, buffer, client} = shown_buffer(ctx, "one\n")

      # Its start asks the buffer's primary client to announce the document again, and requests nothing yet.
      state = SemanticTokenSync.buffers_shown(state)
      assert_receive {:client, ^client, {:announce_document, ^buffer}}
      refute_received {:client, ^client, _message}

      # The client announces the text it holds, as `Minga.LSP.Client.announce_document/2` does.
      state = synced(state, client, buffer)
      {_context, ref} = assert_requested(client)
      {state, []} = LspEventHandler.handle(state, response(ref, [0, 0, 3, 0, 0]))
      {state, [:render_now]} = converted(state, ref)
      assert records(state, buffer, 0) == [{0, 3, 0}]

      # With a synced state recorded, showing the buffer again asks for nothing.
      _state = SemanticTokenSync.buffers_shown(state)
      refute_received {:client, ^client, _message}
    end

    test "a shown buffer without a language client asks no one", ctx do
      {state, _buffer, _client} = shown_buffer(ctx, "one\n")
      plain = start_buffer(ctx, "plain\n")
      state = activate(state, plain)

      assert SemanticTokenSync.buffers_shown(state).lsp == state.lsp
      assert_receive {:client, _client, {:announce_document, _shown}}
      refute_received {:client, _client, _message}
    end

    test "another client of the buffer does not supply its tokens", ctx do
      {state, buffer, client} = shown_buffer(ctx, "one\n")
      secondary = start_client(ctx, buffer, :secondary)
      SyncServer.put_clients(buffer, [client, secondary], ctx.table)

      state = synced(state, secondary, buffer)
      refute_received {:client, ^secondary, _message}
      assert SemanticTokenSync.buffer_shown(state, buffer) == state
    end

    test "requests and answers never call the language client or the buffer synchronously", ctx do
      {state, _buffer, _client} = shown_buffer(ctx, "unused\n")
      buffer = start_fake_buffer(["alpha beta", "gamma"])
      client = start_client(ctx, buffer)
      state = activate(state, buffer)

      state = synced(state, client, buffer, sequence: 4)
      {_context, ref} = assert_requested(client)
      {state, []} = LspEventHandler.handle(state, response(ref, [0, 0, 5, 0, 0, 1, 0, 5, 1, 0]))

      assert_receive {:buffer_lines, {:semantic_tokens, ^ref}, {:ok, _records}} = lines, @timeout
      {state, [:render_now]} = LspEventHandler.handle(state, lines)

      assert records(state, buffer, 1) == [{0, 5, 1}]
      refute_received {:unexpected_call, _process, _message}
    end
  end

  describe "accepting answers" do
    test "an answer is converted by the buffer and installed at the requested text, drawing one frame",
         ctx do
      {state, buffer, client} = shown_buffer(ctx, "one\ntwo\n")
      state = synced(state, client, buffer)
      {_context, ref} = assert_requested(client)

      # The answer itself changes nothing a frame shows.
      {state, effects} =
        LspEventHandler.handle(state, response(ref, [0, 0, 3, 0, 0, 1, 0, 3, 1, 0]))

      assert effects == []
      refute Map.has_key?(state.lsp.semantic_tokens, buffer)

      {state, effects} = converted(state, ref)
      assert effects == [:render_now]

      layer = Map.fetch!(state.lsp.semantic_tokens, buffer)
      assert layer.sequence == current_sequence(buffer)
      assert layer.names == {"@lsp.type.variable", "@lsp.type.function"}
      assert records(state, buffer, 0) == [{0, 3, 0}]
      assert records(state, buffer, 1) == [{0, 3, 1}]
    end

    test "two edits before the first answer: the first answer is dropped, and each synced state is requested once",
         ctx do
      {state, buffer, client} = shown_buffer(ctx, "one\n")
      state = synced(state, client, buffer)
      {_context, first} = assert_requested(client)

      # The edit reaches the Editor: the request for the text before it is settled and cancelled at the client.
      :ok = BufferProcess.insert_text(buffer, "a")
      state = follow_changes(state, buffer)
      assert_receive {:client, ^client, {:cancel_request, ^first}}

      state = synced(state, client, buffer)
      {_context, second} = assert_requested(client)

      :ok = BufferProcess.insert_text(buffer, "b")
      state = follow_changes(state, buffer)
      assert_receive {:client, ^client, {:cancel_request, ^second}}
      state = synced(state, client, buffer)
      {_context, third} = assert_requested(client)

      # Late answers for the superseded requests are dropped without a conversion or a frame.
      for late <- [first, second] do
        assert {^state, [:render_now]} = handle_unknown(state, late)
      end

      refute_received {:buffer_lines, _tag, _result}

      {state, []} = LspEventHandler.handle(state, response(third, [0, 0, 3, 0, 0]))
      {state, [:render_now]} = converted(state, third)
      assert Map.fetch!(state.lsp.semantic_tokens, buffer).sequence == current_sequence(buffer)
      refute_received {:client, ^client, {:semantic_tokens_request, _context, _caller, _ref}}
    end

    test "a newer synced state supersedes a request still with the client", ctx do
      {state, buffer, client} = shown_buffer(ctx, "one\n")
      state = synced(state, client, buffer)
      {_context, first} = assert_requested(client)

      # The server receives the edit before the Editor sees the buffer's change event.
      :ok = BufferProcess.insert_text(buffer, "a")
      state = synced(state, client, buffer, lsp_version: 2)
      assert_receive {:client, ^client, {:cancel_request, ^first}}
      {_context, second} = assert_requested(client)

      state = follow_changes(state, buffer)
      refute_received {:client, ^client, {:cancel_request, ^second}}

      {state, []} = LspEventHandler.handle(state, response(second, [0, 0, 4, 0, 0]))
      {state, [:render_now]} = converted(state, second)
      assert records(state, buffer, 0) == [{0, 4, 0}]
    end

    test "an undo back to an earlier buffer version is not mistaken for the earlier request",
         ctx do
      {state, buffer, client} = shown_buffer(ctx, "one\n")
      state = synced(state, client, buffer)
      {before, first} = assert_requested(client)

      :ok = BufferProcess.insert_text(buffer, "a")
      :ok = BufferProcess.break_undo_coalescing(buffer)
      :ok = BufferProcess.undo(buffer)
      assert BufferProcess.version(buffer) == before.buffer_revision
      state = follow_changes(state, buffer)

      # The first request's answer is for the same version but an earlier change sequence.
      assert {_state, [:render_now]} = handle_unknown(state, first)

      state = synced(state, client, buffer, lsp_version: 3)
      {after_undo, second} = assert_requested(client)
      assert after_undo.buffer_revision == before.buffer_revision
      assert after_undo.buffer_sequence > before.buffer_sequence

      {state, []} = LspEventHandler.handle(state, response(second, [0, 0, 3, 0, 0]))
      {state, [:render_now]} = converted(state, second)
      assert Map.fetch!(state.lsp.semantic_tokens, buffer).sequence == after_undo.buffer_sequence
    end

    test "an answer whose text the buffer left before the conversion is never painted", ctx do
      {state, buffer, client} = shown_buffer(ctx, "one\n")
      state = synced(state, client, buffer)
      {_context, ref} = assert_requested(client)

      # The buffer moves on, and the Editor has not seen the change yet when the answer arrives.
      :ok = BufferProcess.insert_text(buffer, "\n")
      {state, []} = LspEventHandler.handle(state, response(ref, [0, 0, 3, 0, 0]))

      assert_receive {:buffer_lines, {:semantic_tokens, ^ref}, :stale} = lines, @timeout
      assert {state, []} = LspEventHandler.handle(state, lines)
      refute Map.has_key?(state.lsp.semantic_tokens, buffer)
    end

    test "a zero-width change makes an answer for the text before it stale", ctx do
      {state, buffer, client} = shown_buffer(ctx, "same\n")
      state = synced(state, client, buffer)
      {_context, ref} = assert_requested(client)

      :ok = BufferProcess.accept_saved_content(buffer, "same\n")
      {state, []} = LspEventHandler.handle(state, response(ref, [0, 0, 4, 0, 0]))
      assert_receive {:buffer_lines, {:semantic_tokens, ^ref}, :stale}, @timeout
      _state = follow_changes(state, buffer)
    end

    test "an error, an empty result or malformed tokens settle the request without a conversion",
         ctx do
      for result <- [
            {:error, %{"code" => -32_801}},
            {:error, :stale_document},
            {:ok, nil},
            {:ok, %{"data" => [0, "bad", 5]}},
            {:ok, %{"data" => [0, 0, -1, 0, 0]}}
          ] do
        {state, buffer, client} = shown_buffer(ctx, "one\n")
        state = synced(state, client, buffer)
        {_context, ref} = assert_requested(client)

        {state, effects} = LspEventHandler.handle(state, {:lsp_response, ref, result})
        assert effects == []
        refute_received {:buffer_lines, _tag, _result}
        refute Map.has_key?(state.lsp.semantic_tokens, buffer)
        assert SemanticTokenSync.buffer_shown(state, buffer) == state
      end
    end

    test "an empty token list at the requested text empties the layer", ctx do
      {state, buffer, client} = shown_buffer(ctx, "one\n")
      state = with_tokens(state, client, buffer, [0, 0, 3, 0, 0])
      state = synced(state, client, buffer, lsp_version: 2)
      {_context, ref} = assert_requested(client)

      {state, []} = LspEventHandler.handle(state, response(ref, []))
      {state, [:render_now]} = converted(state, ref)
      refute SemanticLayer.any_records?(Map.fetch!(state.lsp.semantic_tokens, buffer))
    end

    test "an answer replaces the tokens line by line, stamping only the lines whose tokens changed",
         ctx do
      {state, buffer, client} = shown_buffer(ctx, "one\ntwo\nthree\n")
      state = with_tokens(state, client, buffer, [0, 0, 3, 0, 0, 1, 0, 3, 0, 0, 1, 0, 5, 0, 0])
      first = Map.fetch!(state.lsp.semantic_tokens, buffer)

      state = synced(state, client, buffer, lsp_version: 2)
      {_context, ref} = assert_requested(client)

      {state, []} =
        LspEventHandler.handle(
          state,
          response(ref, [0, 0, 3, 0, 0, 1, 1, 2, 0, 0, 1, 0, 5, 0, 0])
        )

      {state, [:render_now]} = converted(state, ref)
      second = Map.fetch!(state.lsp.semantic_tokens, buffer)

      assert second.identity == first.identity
      assert second.names == first.names
      assert LineSpans.changed_since(second.store, LineSpans.revision(first.store)) == [1]
    end
  end

  describe "keeping tokens" do
    test "an edit inside a token keeps its color, off by the edit's width, until the answer",
         ctx do
      {state, buffer, client} = shown_buffer(ctx, "alpha beta\nnext\n")
      state = with_tokens(state, client, buffer, [0, 0, 5, 0, 0, 0, 6, 4, 1, 0, 1, 0, 4, 0, 0])

      :ok = BufferProcess.move_to(buffer, {0, 2})
      :ok = BufferProcess.insert_text(buffer, "XY")
      state = follow_changes(state, buffer)

      # The tokens keep their columns on the edited line, and every other line keeps its tokens.
      assert records(state, buffer, 0) == [{0, 5, 0}, {6, 10, 1}]
      assert records(state, buffer, 1) == [{0, 4, 0}]

      state = synced(state, client, buffer, lsp_version: 2)
      {_context, ref} = assert_requested(client)

      {state, []} =
        LspEventHandler.handle(
          state,
          response(ref, [0, 0, 7, 0, 0, 0, 8, 4, 1, 0, 1, 0, 4, 0, 0])
        )

      {state, [:render_now]} = converted(state, ref)
      assert records(state, buffer, 0) == [{0, 7, 0}, {8, 12, 1}]
    end

    test "a server without semantic tokens drops the buffer's tokens", ctx do
      {state, buffer, client} = shown_buffer(ctx, "one\n")
      state = with_tokens(state, client, buffer, [0, 0, 3, 0, 0])

      state = synced_without_frame(state, client, buffer, lsp_version: 2, legend: nil)
      refute Map.has_key?(state.lsp.semantic_tokens, buffer)
      refute Map.has_key?(state.lsp.semantic_token_revisions, buffer)
      refute_received {:client, ^client, {:semantic_tokens_request, _context, _caller, _ref}}
    end
  end

  describe "a language server restart" do
    test "the old client's exit drops its tokens, the new client's first sync requests them, and the old client's late answer is dropped",
         ctx do
      {state, buffer, old} = shown_buffer(ctx, "one\n")
      state = with_tokens(state, old, buffer, [0, 0, 3, 0, 0])
      state = synced(state, old, buffer, lsp_version: 2)
      {_context, late} = assert_requested(old)

      state = exit_client(state, old)
      refute Map.has_key?(state.lsp.semantic_tokens, buffer)

      new = start_client(ctx, buffer, :replacement)
      state = synced(state, new, buffer)
      {_context, ref} = assert_requested(new)

      assert {state, [:render_now]} = handle_unknown(state, late)
      {state, []} = LspEventHandler.handle(state, response(ref, [0, 0, 2, 0, 0]))
      {state, [:render_now]} = converted(state, ref)
      assert records(state, buffer, 0) == [{0, 2, 0}]
    end

    test "a replacement whose first sync arrives before the old client's exit keeps its tokens",
         ctx do
      {state, buffer, old} = shown_buffer(ctx, "one\n")
      state = synced(state, old, buffer)
      {_context, late} = assert_requested(old)

      new = start_client(ctx, buffer, :replacement)
      state = synced(state, new, buffer)
      assert_receive {:client, ^old, {:cancel_request, ^late}}
      {_context, ref} = assert_requested(new)
      {state, []} = LspEventHandler.handle(state, response(ref, [0, 0, 2, 0, 0]))
      {state, [:render_now]} = converted(state, ref)

      state = exit_client(state, old)
      assert records(state, buffer, 0) == [{0, 2, 0}]
    end
  end

  describe "retiring a buffer" do
    test "forgets its tokens and its request", ctx do
      {state, buffer, client} = shown_buffer(ctx, "one\n")
      state = synced(state, client, buffer)
      {_context, ref} = assert_requested(client)

      lsp = LSPState.retire_buffer(state.lsp, buffer)
      assert LSPState.fetch_semantic_request(lsp, ref) == :unknown
      assert LSPState.semantic_due(lsp, buffer) == :not_due
    end
  end

  # ── Helpers ──────────────────────────────────────────────────────────────

  # A buffer shown in the only window, with a fake language client as its primary client.
  defp shown_buffer(ctx, content) do
    buffer = start_buffer(ctx, content)
    client = start_client(ctx, buffer)

    state = %EditorState{
      frontend: %MingaEditor.State.Frontend{port_manager: self()},
      lsp: LSPState.new(sync_table: ctx.table),
      workspace: %MingaEditor.Session.State{
        editing: VimState.new(),
        buffers: %Buffers{active: buffer, list: [buffer], active_index: 0},
        windows: %Windows{
          tree: WindowTree.new(1),
          map: %{1 => Window.new(1, buffer, 24, 80)},
          active: 1,
          next_id: 2
        }
      }
    }

    {state, buffer, client}
  end

  defp start_buffer(ctx, content) do
    start_supervised!({BufferProcess, content: content, events_registry: ctx.events},
      id: {:buffer, make_ref()}
    )
  end

  # Makes `buffer` the active buffer, as an activation does, without touching windows.
  defp activate(state, buffer) do
    buffers = %Buffers{
      active: buffer,
      list: [buffer | state.workspace.buffers.list],
      active_index: 0
    }

    %{state | workspace: %{state.workspace | buffers: buffers}}
  end

  # A fake `Minga.LSP.Client`: it reports every cast it receives, and any call, which nothing here may make.
  defp start_client(ctx, buffer, id \\ :client) do
    parent = self()

    client =
      start_supervised!({Task, fn -> client_loop(parent) end}, id: {:fake_client, id, make_ref()})

    SyncServer.put_clients(buffer, [client], ctx.table)
    client
  end

  defp client_loop(parent) do
    receive do
      {:"$gen_cast", message} ->
        send(parent, {:client, self(), message})
        client_loop(parent)

      {:"$gen_call", _from, message} ->
        send(parent, {:unexpected_call, self(), message})
        client_loop(parent)

      :exit ->
        :ok
    end
  end

  # A fake buffer process: it answers line requests at change sequence 4 with `lines`, and reports any call.
  defp start_fake_buffer(lines) do
    parent = self()
    tuple = List.to_tuple(lines)

    start_supervised!({Task, fn -> fake_buffer_loop(parent, tuple) end},
      id: {:fake_buffer, make_ref()}
    )
  end

  defp fake_buffer_loop(parent, lines) do
    receive do
      {:request_lines, 4, fun, reply_to, tag} ->
        line_at = fn index -> if index < tuple_size(lines), do: elem(lines, index) end
        send(reply_to, {:buffer_lines, tag, {:ok, fun.(tuple_size(lines), line_at)}})
        fake_buffer_loop(parent, lines)

      {:"$gen_call", _from, message} ->
        send(parent, {:unexpected_call, self(), message})
        fake_buffer_loop(parent, lines)
    end
  end

  # Announces the server's copy of the buffer's text, as `Minga.LSP.Client` does after a notification.
  defp synced(state, client, buffer, opts \\ []) do
    sequence = Keyword.get_lazy(opts, :sequence, fn -> current_sequence(buffer) end)

    revision =
      if Keyword.has_key?(opts, :sequence), do: 0, else: BufferProcess.version(buffer)

    context = %DocumentContext{
      client: client,
      buffer: buffer,
      uri: "file:///tmp/semantic-sync.ex",
      buffer_revision: revision,
      buffer_sequence: sequence,
      lsp_version: Keyword.get(opts, :lsp_version, 1),
      encoding: :utf16
    }

    legend = Keyword.get(opts, :legend, @legend)
    event = %DocumentSyncedEvent{context: context, semantic_token_legend: legend}

    EventDispatcher.dispatch(
      state,
      :lsp_document_synced,
      event,
      {:minga_event, :lsp_document_synced, event}
    )
  end

  # The same announcement handled without the dispatcher, which would draw the frame a dropped layer needs.
  defp synced_without_frame(state, client, buffer, opts) do
    context = %DocumentContext{
      client: client,
      buffer: buffer,
      uri: "file:///tmp/semantic-sync.ex",
      buffer_revision: BufferProcess.version(buffer),
      buffer_sequence: current_sequence(buffer),
      lsp_version: Keyword.fetch!(opts, :lsp_version),
      encoding: :utf16
    }

    event = %DocumentSyncedEvent{
      context: context,
      semantic_token_legend: Keyword.fetch!(opts, :legend)
    }

    SemanticTokenSync.document_synced(state, event)
  end

  defp assert_requested(client) do
    assert_receive {:client, ^client,
                    {:semantic_tokens_request, %DocumentContext{} = context, caller, ref}},
                   @timeout

    assert caller == self()
    assert context.client == client
    {context, ref}
  end

  defp response(ref, data), do: {:lsp_response, ref, {:ok, %{"data" => data}}}

  # An answer no buffer waits for changes no state; an unknown response draws a frame as any other does.
  defp handle_unknown(state, ref),
    do: LspEventHandler.handle(state, response(ref, [0, 0, 1, 0, 0]))

  defp converted(state, ref) do
    assert_receive {:buffer_lines, {:semantic_tokens, ^ref}, {:ok, _records}} = lines, @timeout
    LspEventHandler.handle(state, lines)
  end

  # The buffer's tokens from `data`, through a complete synced request at its current text.
  defp with_tokens(state, client, buffer, data) do
    state = synced(state, client, buffer, lsp_version: 100 + current_sequence(buffer))
    {_context, ref} = assert_requested(client)
    {state, []} = LspEventHandler.handle(state, response(ref, data))
    {state, [:render_now]} = converted(state, ref)
    state
  end

  # Delivers every change the buffer published up to its current sequence, in order.
  defp follow_changes(state, buffer) do
    sequence = current_sequence(buffer)

    receive do
      {:minga_event, :buffer_changed, %Events.BufferChangedEvent{buffer: ^buffer} = event} =
          message ->
        {state, _effects} = FileEventHandler.handle(state, message)
        if event.sequence < sequence, do: follow_changes(state, buffer), else: state
    after
      @timeout -> flunk("the buffer published no change up to sequence #{sequence}")
    end
  end

  defp exit_client(state, client) do
    monitor = Process.monitor(client)
    send(client, :exit)
    assert_receive {:DOWN, ^monitor, :process, ^client, _reason}, @timeout

    assert_receive {:DOWN, editor_monitor, :process, ^client, _reason}, @timeout

    case SemanticTokenSync.client_down(state, editor_monitor, client) do
      {:ok, state} -> state
      :unknown -> flunk("the Editor did not monitor the client")
    end
  end

  defp current_sequence(buffer) do
    %TextSnapshot{sequence: sequence} = BufferProcess.text_snapshot(buffer)
    sequence
  end

  defp records(state, buffer, line) do
    layer = Map.fetch!(state.lsp.semantic_tokens, buffer)

    for record <- LineSpans.records(layer.store, line),
        do: {record.start_col, record.end_col, record.capture_id}
  end
end
