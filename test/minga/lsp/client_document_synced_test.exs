defmodule Minga.LSP.ClientDocumentSyncedTest do
  @moduledoc """
  A subscriber learns of every text a language server receives for a buffer, and a semantic token request reaches the server only for the text it holds (#4483). A stale request would color the wrong characters.

  These tests run the real `Minga.LSP.Client` against `MockLSPServer` and read the server's transcript.
  """

  # async: false because MockLSPServer spawns OS processes that can race under heavy parallel load.
  use ExUnit.Case, async: false

  @moduletag :heavy
  @moduletag timeout: 60_000

  alias Minga.Buffer.TextSnapshot
  alias Minga.Diagnostics
  alias Minga.Events
  alias Minga.LSP.Client
  alias Minga.LSP.DocumentContext
  alias Minga.LSP.DocumentSyncedEvent
  alias Minga.Test.MockLSPServer

  @response_timeout 10_000
  @uri "file:///tmp/document-synced.ex"
  @legend {["variable"], []}

  setup context do
    events = :"client_synced_events_#{System.unique_integer([:positive])}"
    start_supervised!(Events.child_spec(name: events))
    Events.subscribe(:lsp_document_synced, events)
    Events.subscribe(:lsp_status_changed, events)

    if context[:custom_client] do
      %{events: events}
    else
      client = start_client(events, semantic_tokens: Map.get(context, :semantic_tokens, true))
      %{client: client, events: events}
    end
  end

  describe "the synced document signal" do
    test "every notification that advances the server's text publishes one event naming that text",
         %{
           client: client
         } do
      await_ready()
      buffer = self()

      Client.did_open(client, @uri, "elixir", buffer, snapshot("one\n", 7, 3))
      assert_synced(client, 3, 1, 7)

      Client.did_change(client, @uri, buffer, snapshot("two\n", 8, 4))
      assert_synced(client, 4, 2, 8)

      Client.did_change_incremental(client, @uri, [{5, {0, 0, 0, 0, "x"}}], buffer, 9)
      assert_synced(client, 5, 3, 9)

      # A request that finds the server behind sends the text first, and that send is published too.
      params = %{
        "textDocument" => %{"uri" => @uri},
        "position" => %{"line" => 0, "character" => 0}
      }

      assert {:ok, ref, _context} =
               Client.request_document(
                 client,
                 @uri,
                 buffer,
                 snapshot("three\n", 10, 6),
                 "textDocument/hover",
                 params
               )

      assert_synced(client, 6, 4, 10)
      assert_receive {:lsp_response, ^ref, {:ok, nil}}, @response_timeout

      # Text the server already holds is not sent, and nothing is published for it.
      Client.did_change(client, @uri, buffer, snapshot("two\n", 8, 4))
      Client.did_change_incremental(client, @uri, [{5, {0, 0, 0, 0, "x"}}], buffer, 9)

      # A document opened without a buffer has no change sequence to name.
      Client.did_open(client, "file:///tmp/unbound.ex", "elixir", "unbound\n")
      Client.did_change(client, "file:///tmp/unbound.ex", "changed\n")

      :sys.get_state(client)
      refute_received {:minga_event, :lsp_document_synced, _event}

      assert document_events(transcript(client), @uri) == [
               {"textDocument/didOpen", 1},
               {"textDocument/didChange", 2},
               {"textDocument/didChange", 3},
               {"textDocument/didChange", 4}
             ]
    end

    @tag custom_client: true
    test "an open queued before the server is ready is published once, when the client flushes it",
         %{
           events: events
         } do
      root = Minga.Test.TempDir.create!()
      gate = Path.join(root, "initialize")

      client =
        start_client(events, [semantic_tokens: true, initialize: {:gate, gate}], root: root)

      Client.did_open(client, @uri, "elixir", self(), snapshot("one\n", 7, 3))

      # The status call is answered after the open was handled, and the client was not ready for it.
      refute Client.status(client) == :ready
      refute_received {:minga_event, :lsp_document_synced, _event}

      File.touch!(gate)
      await_ready()
      assert_synced(client, 3, 1, 7)
      assert Client.status(client) == :ready
      refute_received {:minga_event, :lsp_document_synced, _event}
    end

    test "announcing a buffer's document publishes it once more, with the text the server holds, and sends nothing",
         %{client: client, events: events} do
      await_ready()
      buffer = self()
      Client.did_open(client, @uri, "elixir", buffer, snapshot("one\n", 7, 3))
      Client.did_change(client, @uri, buffer, snapshot("two\n", 8, 4))
      assert_synced(client, 3, 1, 7)
      assert_synced(client, 4, 2, 8)

      Client.announce_document(client, buffer)
      assert_synced(client, 4, 2, 8)

      # A buffer the server holds no document for is announced by nothing.
      Client.announce_document(client, spawn(fn -> :ok end))
      :sys.get_state(client)
      refute_received {:minga_event, :lsp_document_synced, _event}

      assert document_events(transcript(client), @uri) == [
               {"textDocument/didOpen", 1},
               {"textDocument/didChange", 2}
             ]

      # A client that is not ready announces nothing; its queued open is published when the server is ready.
      late = start_client(events, [semantic_tokens: true, initialize: :stall], id: :late_client)
      Client.announce_document(late, buffer)
      refute Client.status(late) == :ready
      refute_received {:minga_event, :lsp_document_synced, _event}
    end

    @tag semantic_tokens: false
    test "a server without semantic tokens publishes no legend", %{client: client} do
      await_ready()
      Client.did_open(client, @uri, "elixir", self(), snapshot("one\n", 7, 3))

      assert_receive {:minga_event, :lsp_document_synced,
                      %DocumentSyncedEvent{semantic_token_legend: nil, context: context}},
                     @response_timeout

      ref = Client.request_semantic_tokens(context)
      assert_receive {:lsp_response, ^ref, {:error, :unsupported}}, @response_timeout
    end
  end

  describe "requesting semantic tokens for a synced document" do
    test "a request for the text the server holds is sent once and answers tokens for that text",
         %{
           client: client
         } do
      await_ready()
      Client.did_open(client, @uri, "elixir", self(), snapshot("one\n\ntwo\n", 7, 3))
      context = assert_synced(client, 3, 1, 7)

      ref = Client.request_semantic_tokens(context)

      assert_receive {:lsp_response, ^ref, {:ok, %{"data" => [0, 0, 1, 0, 0, 2, 0, 1, 0, 0]}}},
                     @response_timeout

      assert semantic_requests(client) == [1]
    end

    test "a request for text the server no longer holds sends nothing and answers stale_document",
         %{
           client: client
         } do
      await_ready()
      Client.did_open(client, @uri, "elixir", self(), snapshot("one\n", 7, 3))
      first = assert_synced(client, 3, 1, 7)
      Client.did_change(client, @uri, self(), snapshot("one\ntwo\n", 7, 4))
      second = assert_synced(client, 4, 2, 7)

      # The same buffer version names both texts; the change sequence tells them apart.
      stale = Client.request_semantic_tokens(first)
      assert_receive {:lsp_response, ^stale, {:error, :stale_document}}, @response_timeout

      # Another buffer, and a document the server never opened, are not held either.
      other = Client.request_semantic_tokens(%{second | buffer: spawn(fn -> :ok end)})
      assert_receive {:lsp_response, ^other, {:error, :stale_document}}, @response_timeout

      unknown = Client.request_semantic_tokens(%{second | uri: "file:///tmp/never-opened.ex"})
      assert_receive {:lsp_response, ^unknown, {:error, :stale_document}}, @response_timeout

      assert semantic_requests(client) == []

      current = Client.request_semantic_tokens(second)
      assert_receive {:lsp_response, ^current, {:ok, %{"data" => _data}}}, @response_timeout
      assert semantic_requests(client) == [2]
    end

    @tag custom_client: true
    test "a client that is not ready answers client_not_ready", %{events: events} do
      client = start_client(events, semantic_tokens: true, initialize: :stall)

      context = %DocumentContext{
        client: client,
        buffer: self(),
        uri: @uri,
        buffer_revision: 7,
        buffer_sequence: 3,
        lsp_version: 1,
        encoding: :utf16
      }

      ref = Client.request_semantic_tokens(context)
      assert_receive {:lsp_response, ^ref, {:error, :client_not_ready}}, @response_timeout
    end
  end

  # ── Helpers ──────────────────────────────────────────────────────────────

  defp start_client(events, server_opts, opts \\ []) do
    id = Keyword.get(opts, :id, :client)

    diagnostics =
      start_supervised!(
        {Diagnostics, name: :"client_synced_diag_#{System.unique_integer([:positive])}"},
        id: {:diagnostics, id}
      )

    start_supervised!(
      {Client,
       server_config: MockLSPServer.server_config(server_opts),
       root_path: Keyword.get_lazy(opts, :root, &System.tmp_dir!/0),
       diagnostics: diagnostics,
       events_registry: events},
      id: id
    )
  end

  defp assert_synced(client, sequence, lsp_version, revision) do
    buffer = self()

    assert_receive {:minga_event, :lsp_document_synced,
                    %DocumentSyncedEvent{context: context, semantic_token_legend: legend}},
                   @response_timeout

    assert %DocumentContext{
             client: ^client,
             buffer: ^buffer,
             uri: @uri,
             buffer_sequence: ^sequence,
             lsp_version: ^lsp_version,
             buffer_revision: ^revision,
             encoding: :utf8
           } = context

    assert legend == @legend
    context
  end

  defp snapshot(content, version, sequence),
    do: %TextSnapshot{content: content, version: version, sequence: sequence}

  defp transcript(client) do
    ref = Client.request(client, "mock/transcript", %{})
    assert_receive {:lsp_response, ^ref, {:ok, transcript}}, @response_timeout
    transcript
  end

  defp document_events(transcript, uri) do
    for %{"uri" => ^uri, "method" => "textDocument/did" <> _} = event <- transcript["events"],
        do: {event["method"], event["version"]}
  end

  # The document version the server held for each semantic token request it received.
  defp semantic_requests(client) do
    for %{"method" => "textDocument/semanticTokens/full"} = event <- transcript(client)["events"],
        do: event["documentVersion"]
  end

  defp await_ready do
    assert_receive {:minga_event, :lsp_status_changed, %Events.LspStatusEvent{status: :ready}},
                   @response_timeout
  end
end
