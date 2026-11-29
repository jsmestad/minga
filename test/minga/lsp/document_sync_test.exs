defmodule Minga.LSP.DocumentSyncTest do
  @moduledoc """
  The language server's copy of a document follows the buffer through edits, undos, redos, reloads and agent writes.

  These tests run the real `Minga.LSP.SyncServer` and `Minga.LSP.Client` against `MockLSPServer`, and compare the text the mock server rebuilt from the notifications it received with the buffer's text.
  """

  # async: false because MockLSPServer spawns OS processes that can race under heavy parallel load.
  use ExUnit.Case, async: false
  use ExUnitProperties

  @moduletag :heavy
  @moduletag :tmp_dir

  alias Minga.Buffer.Document
  alias Minga.Buffer.Process, as: BufferProcess
  alias Minga.Config.Options
  alias Minga.Diagnostics
  alias Minga.Events
  alias Minga.LSP.Client
  alias Minga.LSP.RootDetector
  alias Minga.LSP.Supervisor, as: LSPSupervisor
  alias Minga.LSP.SyncServer
  alias Minga.Test.MockLSPServer

  @response_timeout 10_000
  @filetype :document_sync_mock
  @root_marker "document-sync-root"
  @hover "textDocument/hover"

  # Each test owns its LSP supervisor, diagnostics store, event bus, options and SyncServer.
  setup %{tmp_dir: dir} = context do
    id = System.unique_integer([:positive])
    events = :"document_sync_events_#{id}"
    start_supervised!(Events.child_spec(name: events))
    options = start_supervised!({Options, name: nil, events_registry: events}, id: :options)
    {:ok, true} = Options.set(options, :lsp_auto_start, true)
    diagnostics = start_supervised!({Diagnostics, name: :"document_sync_diag_#{id}"})
    lsp_supervisor = :"document_sync_lsp_#{id}"
    start_supervised!({LSPSupervisor, name: lsp_supervisor})

    File.write!(Path.join(dir, @root_marker), "")
    sync_kind = Map.get(context, :sync_kind, :incremental)
    server_config = MockLSPServer.server_config(incremental_sync: sync_kind == :incremental)
    config = %{server_config | root_markers: [@root_marker]}
    root = RootDetector.find_root(Path.join(dir, "probe.txt"), config.root_markers)

    {:ok, client} =
      LSPSupervisor.ensure_client(lsp_supervisor, config, root, diagnostics: diagnostics)

    await_ready(client)
    assert Client.sync_kind(client) == sync_kind
    assert Client.encoding(client) == :utf8

    sync = %{
      name: :"document_sync_server_#{id}",
      table: :"document_sync_registry_#{id}",
      events: events,
      options: options,
      lsp_supervisor: lsp_supervisor,
      config: config
    }

    start_sync_server(sync)
    %{sync: sync, client: client, dir: dir}
  end

  for sync_kind <- [:incremental, :full] do
    describe "#{sync_kind} sync" do
      @describetag sync_kind: sync_kind

      test "an edit and its undo, flushed after each, leave the server with the buffer's text",
           ctx do
        doc = open_document(ctx, "base\n")

        :ok = BufferProcess.insert_text(doc.buffer, "x")
        assert_synced(ctx, doc)

        assert :ok = BufferProcess.undo(doc.buffer)
        assert BufferProcess.content(doc.buffer) == "base\n"
        assert_synced(ctx, doc)
      end

      test "several undos and redos inside one debounce window reach the server", ctx do
        doc = open_document(ctx, "base\n")
        edit_lines(doc.buffer, ["one\n", "two\n", "three\n"])
        assert_synced(ctx, doc)

        for step <- [:undo, :undo, :undo, :redo, :redo, :undo], do: history(doc.buffer, step)
        assert BufferProcess.content(doc.buffer) == "one\nbase\n"
        assert_synced(ctx, doc)

        # An edit and its undo in one window: the undo returns the buffer to the version before the edit.
        :ok = BufferProcess.insert_text(doc.buffer, "x")
        :ok = BufferProcess.break_undo_coalescing(doc.buffer)
        history(doc.buffer, :undo)
        assert_synced(ctx, doc)
      end

      test "undos and redos flushed one at a time reach the server", ctx do
        doc = open_document(ctx, "base\n")
        edit_lines(doc.buffer, ["one\n", "two\n"])
        assert_synced(ctx, doc)

        for step <- [:undo, :undo, :redo, :undo, :redo, :redo] do
          history(doc.buffer, step)
          assert_synced(ctx, doc)
        end
      end

      test "a request after an undo is admitted against the buffer's current revision", ctx do
        doc = open_document(ctx, "base\n")
        :ok = BufferProcess.insert_text(doc.buffer, "x")
        assert_synced(ctx, doc)

        history(doc.buffer, :undo)
        assert_admitted(ctx, doc)

        # The same holds when the undo was already sent before the request.
        :ok = BufferProcess.insert_text(doc.buffer, "y")
        assert_synced(ctx, doc)
        history(doc.buffer, :undo)
        assert_synced(ctx, doc)
        assert_admitted(ctx, doc)
      end

      test "a request admitted before queued change events reach the sync server applies each change once",
           ctx do
        # The buffer publishes on a registry the sync server does not read.
        # So the test decides when the sync server sees each change: after the request that already sent their text.
        capture = :"document_sync_capture_#{System.unique_integer([:positive])}"
        start_supervised!(Events.child_spec(name: capture), id: :capture_events)
        Events.subscribe(:buffer_changed, capture)
        doc = open_document(ctx, "base\n", events_registry: capture)

        :ok = BufferProcess.insert_text(doc.buffer, "a")
        :ok = BufferProcess.break_undo_coalescing(doc.buffer)
        :ok = BufferProcess.insert_text(doc.buffer, "b")
        history(doc.buffer, :undo)
        changes = receive_changes(doc.buffer, 3)

        assert_admitted(ctx, doc)
        assert did_change_count(ctx.client, doc.uri) == 1

        Enum.each(changes, &send(ctx.sync.name, {:minga_event, :buffer_changed, &1}))
        flush(ctx, doc)

        assert server_text(ctx.client, doc.uri) == BufferProcess.content(doc.buffer)
        assert did_change_count(ctx.client, doc.uri) == 1
      end

      test "wire versions only grow across undo, redo, reload and an agent's write", ctx do
        doc = open_document(ctx, "base\n")
        edit_lines(doc.buffer, ["one\n"])
        assert_synced(ctx, doc)

        history(doc.buffer, :undo)
        assert_synced(ctx, doc)
        history(doc.buffer, :redo)
        assert_synced(ctx, doc)

        File.write!(doc.path, "reloaded\nfrom disk\n")
        :ok = BufferProcess.reload(doc.buffer)
        assert_synced(ctx, doc)

        :ok = BufferProcess.accept_saved_content(doc.buffer, "agent\nwrote this\n")
        assert_synced(ctx, doc)

        :ok = BufferProcess.insert_text(doc.buffer, "z")
        history(doc.buffer, :undo)
        assert_synced(ctx, doc)

        assert [{"textDocument/didOpen", 1} | changes] = document_versions(ctx.client, doc.uri)
        versions = Enum.map(changes, fn {"textDocument/didChange", version} -> version end)
        assert versions != []
        assert versions == Enum.to_list(2..(length(versions) + 1))
      end

      test "an unknown change reaches the server as the buffer's whole text", ctx do
        doc = open_document(ctx, "base\n")
        :ok = BufferProcess.insert_text(doc.buffer, "x")
        assert_synced(ctx, doc)

        :ok = BufferProcess.commit_snapshot(doc.buffer, Document.new("committed\ntext\n"))
        assert_synced(ctx, doc)

        assert [{"textDocument/didChange", _version, "full"} | _earlier] =
                 Enum.reverse(document_events(ctx.client, doc.uri))
      end

      test "a replacement with identical text sends nothing", ctx do
        doc = open_document(ctx, "same\n")
        :ok = BufferProcess.insert_text(doc.buffer, "x")
        assert_synced(ctx, doc)
        sent = did_change_count(ctx.client, doc.uri)

        :ok = BufferProcess.replace_content(doc.buffer, BufferProcess.content(doc.buffer))
        assert_synced(ctx, doc)

        assert did_change_count(ctx.client, doc.uri) == sent
      end

      # Accepting the text the buffer already has moves its version, and the buffer publishes one empty edit (#4498).
      # The client sends it like any change, so the request validation revision stays exact.
      test "a version change with identical text sends one change that leaves the text as it was",
           ctx do
        doc = open_document(ctx, "same\n")
        :ok = BufferProcess.insert_text(doc.buffer, "x")
        assert_synced(ctx, doc)

        [{"textDocument/didOpen", 1}, {"textDocument/didChange", 2}] =
          document_versions(ctx.client, doc.uri)

        :ok = BufferProcess.accept_saved_content(doc.buffer, BufferProcess.content(doc.buffer))
        assert_synced(ctx, doc)

        assert [{"textDocument/didChange", 3} | _earlier] =
                 Enum.reverse(document_versions(ctx.client, doc.uri))

        assert_admitted(ctx, doc)
      end

      test "edits made before the server opened the buffer are in the text it opens with", ctx do
        path = Path.join(ctx.dir, "late.txt")
        File.write!(path, "late\n")

        buffer =
          start_supervised!(
            {BufferProcess,
             events_registry: ctx.sync.events, file_path: path, filetype: @filetype},
            id: {:buffer, path}
          )

        # The sync server sees these changes before it attaches a client, so it does not forward them.
        :ok = BufferProcess.insert_text(buffer, "early ")
        :sys.get_state(buffer)
        sync_server(ctx.sync)

        doc = %{buffer: buffer, path: path, uri: SyncServer.path_to_uri(path)}

        send(
          ctx.sync.name,
          {:minga_event, :buffer_opened, %Events.BufferEvent{buffer: buffer, path: path}}
        )

        sync_server(ctx.sync)
        assert SyncServer.clients_for_buffer(buffer, ctx.sync.table) == [ctx.client]
        assert server_text(ctx.client, doc.uri) == "early late\n"

        :ok = BufferProcess.insert_text(buffer, "then ")
        assert_synced(ctx, doc)
      end
    end
  end

  describe "random histories" do
    @describetag sync_kind: :incremental
    property "an incremental server holds the buffer's text after every flush and request", ctx do
      check_histories(ctx)
    end
  end

  describe "random histories with full sync" do
    @describetag sync_kind: :full
    property "a full-sync server holds the buffer's text after every flush and request", ctx do
      check_histories(ctx)
    end
  end

  defp check_histories(ctx) do
    check all(
            steps <- list_of(step(), min_length: 4, max_length: 16),
            max_runs: 15,
            initial_size: 8
          ) do
      doc = open_document(ctx, "alpha\nbeta\n")
      Enum.each(steps, &run_step(ctx, doc, &1))
      assert_synced(ctx, doc)
    end
  end

  defp step do
    frequency([
      {3, tuple({constant(:insert), member_of(["x", "yz", "\n", "é", "😀"])})},
      {1, constant(:delete)},
      {2, constant(:break)},
      {3, constant(:undo)},
      {1, constant(:redo)},
      {3, constant(:flush)},
      {2, constant(:request)}
    ])
  end

  defp run_step(_ctx, doc, {:insert, text}) do
    :ok = BufferProcess.move_to(doc.buffer, {0, 0})
    :ok = BufferProcess.insert_text(doc.buffer, text)
  end

  # Positions are byte columns, so the step deletes the whole first character and keeps the text valid UTF-8.
  defp run_step(_ctx, doc, :delete) do
    case doc.buffer |> BufferProcess.content() |> String.first() do
      nil -> :ok
      "\n" -> :ok = BufferProcess.delete_range(doc.buffer, {0, 0}, {1, 0})
      first -> :ok = BufferProcess.delete_range(doc.buffer, {0, 0}, {0, byte_size(first)})
    end
  end

  defp run_step(_ctx, doc, :break), do: :ok = BufferProcess.break_undo_coalescing(doc.buffer)
  defp run_step(_ctx, doc, :undo), do: BufferProcess.undo(doc.buffer)
  defp run_step(_ctx, doc, :redo), do: BufferProcess.redo(doc.buffer)
  defp run_step(ctx, doc, :flush), do: assert_synced(ctx, doc)
  defp run_step(ctx, doc, :request), do: assert_admitted(ctx, doc)

  # ── Helpers ──────────────────────────────────────────────────────────────

  defp open_document(ctx, content, opts \\ []) do
    path = Path.join(ctx.dir, "document-#{System.unique_integer([:positive])}.txt")
    File.write!(path, content)
    events = Keyword.get(opts, :events_registry, ctx.sync.events)

    buffer =
      start_supervised!(
        {BufferProcess, events_registry: events, file_path: path, filetype: @filetype},
        id: {:buffer, path}
      )

    send(
      ctx.sync.name,
      {:minga_event, :buffer_opened, %Events.BufferEvent{buffer: buffer, path: path}}
    )

    sync_server(ctx.sync)
    assert SyncServer.clients_for_buffer(buffer, ctx.sync.table) == [ctx.client]

    %{buffer: buffer, path: path, uri: SyncServer.path_to_uri(path)}
  end

  defp edit_lines(buffer, lines) do
    for line <- lines do
      :ok = BufferProcess.move_to(buffer, {0, 0})
      :ok = BufferProcess.insert_text(buffer, line)
      :ok = BufferProcess.break_undo_coalescing(buffer)
    end
  end

  defp history(buffer, :undo), do: assert(:ok = BufferProcess.undo(buffer))
  defp history(buffer, :redo), do: assert(:ok = BufferProcess.redo(buffer))

  defp assert_synced(ctx, doc) do
    flush(ctx, doc)
    assert server_text(ctx.client, doc.uri) == BufferProcess.content(doc.buffer)
  end

  # A document request flushes the buffer's pending changes itself, so the server holds the requested text.
  defp assert_admitted(ctx, doc) do
    :sys.get_state(doc.buffer)
    revision = BufferProcess.version(doc.buffer)

    params = %{
      "textDocument" => %{"uri" => doc.uri},
      "position" => %{"line" => 0, "character" => 0}
    }

    assert {:ok, ref, context} =
             SyncServer.request_document(
               doc.buffer,
               ctx.client,
               revision,
               @hover,
               params,
               ctx.sync.name
             )

    assert_receive {:lsp_response, ^ref, {:ok, nil}}, @response_timeout
    assert context.buffer_revision == revision
    assert Client.context_current?(context)
    assert server_text(ctx.client, doc.uri) == BufferProcess.content(doc.buffer)
  end

  # The buffer publishes its changes after it replies, so wait for it, then for the sync server, then flush.
  defp flush(ctx, doc) do
    :sys.get_state(doc.buffer)
    sync_server(ctx.sync)
    send(ctx.sync.name, {:flush_did_change, doc.buffer})
    sync_server(ctx.sync)
    :sys.get_state(ctx.client)
    :ok
  end

  defp receive_changes(buffer, count) do
    :sys.get_state(buffer)

    for _ <- 1..count do
      assert_receive {:minga_event, :buffer_changed,
                      %Events.BufferChangedEvent{buffer: ^buffer} = event}

      event
    end
  end

  defp transcript(client) do
    ref = Client.request(client, "mock/transcript", %{})
    assert_receive {:lsp_response, ^ref, {:ok, transcript}}, @response_timeout
    transcript
  end

  defp document_events(client, uri) do
    for %{"uri" => ^uri} = event <- transcript(client)["events"],
        do: {event["method"], event["version"], event["changeKind"]}
  end

  defp document_versions(client, uri) do
    for {method, version, _kind} <- document_events(client, uri), do: {method, version}
  end

  defp did_change_count(client, uri) do
    Enum.count(document_events(client, uri), &match?({"textDocument/didChange", _, _}, &1))
  end

  defp server_text(client, uri), do: transcript(client)["documents"][uri]["text"]

  defp start_sync_server(sync) do
    config = sync.config

    start_supervised!(
      {SyncServer,
       name: sync.name,
       table: sync.table,
       events_registry: sync.events,
       options_server: sync.options,
       lsp_supervisor: sync.lsp_supervisor,
       servers_for: fn
         @filetype -> [config]
         _filetype -> []
       end},
      id: :sync_server
    )
  end

  defp sync_server(sync) do
    :sys.get_state(sync.name)
    :ok
  end

  # Polls the client's own status, so a readiness event from an earlier client cannot satisfy the wait.
  defp await_ready(client, attempts \\ 500) do
    case Client.status(client) do
      :ready ->
        :ok

      status when attempts > 0 ->
        _ = status

        receive do
        after
          20 -> await_ready(client, attempts - 1)
        end

      status ->
        flunk("client never became ready, last status #{inspect(status)}")
    end
  end
end
