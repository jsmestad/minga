defmodule Minga.LSP.ClientTest do
  # async: false because MockLSPServer spawns OS processes that can race under heavy parallel load.
  use ExUnit.Case, async: false

  @moduletag :heavy
  @moduletag timeout: 60_000

  alias Minga.Buffer.Process, as: BufferProcess
  alias Minga.Buffer.TextSnapshot
  alias Minga.Diagnostics
  alias Minga.LSP.Client
  alias Minga.Test.MockLSPServer

  @ready_timeout 10_000
  @event_timeout 5_000
  @uri "file:///tmp/test.ex"

  setup [:start_diagnostics, :start_default_client]

  defp start_diagnostics(_context) do
    Minga.Events.subscribe(:lsp_status_changed)
    diag_server = start_supervised!({Diagnostics, name: :"diag_#{System.unique_integer()}"})
    %{diag_server: diag_server}
  end

  # These tests start their own client to control startup or select a different destination.
  defp start_default_client(%{custom_client: true}), do: :ok

  defp start_default_client(%{diag_server: diag_server} = context) do
    server_settings = Map.get(context, :server_settings, %{})

    server_config =
      MockLSPServer.server_config(
        request_configuration: Map.get(context, :request_configuration, false),
        request_unknown: Map.get(context, :request_unknown, false),
        show_message: Map.get(context, :show_message, false),
        show_message_request: Map.get(context, :show_message_request, false),
        report_cancellations: Map.get(context, :report_cancellations, false),
        position_encoding: Map.get(context, :position_encoding, "utf-8"),
        settings: server_settings
      )

    if Map.get(context, :request_configuration, false) or
         Map.get(context, :request_unknown, false) or
         Map.get(context, :show_message_request, false) or
         Map.get(context, :report_cancellations, false) do
      Minga.Events.subscribe(:diagnostics_updated)
    end

    if Map.get(context, :show_message, false) do
      Minga.Events.subscribe(:log_message)
    end

    client =
      start_supervised!(
        {Client,
         server_config: server_config, root_path: System.tmp_dir!(), diagnostics: diag_server}
      )

    wait_until_ready(client)

    %{client: client}
  end

  describe "initialize handshake" do
    test "client exposes negotiated server metadata", %{client: client} do
      caps = Client.capabilities(client)

      assert Client.status(client) == :ready
      assert is_map(caps)
      assert caps["textDocumentSync"]["openClose"] == true
      assert Client.encoding(client) == :utf8
      assert Client.server_name(client) == :mock_lsp
    end

    test "stores the configured diagnostics destination in client state", %{
      client: client,
      diag_server: diag_server
    } do
      assert :sys.get_state(client).diagnostics == diag_server
      assert {:dictionary, dictionary} = Process.info(client, :dictionary)
      refute Keyword.has_key?(dictionary, :diagnostics_server)
    end

    @tag custom_client: true
    test "uses the supervised diagnostics service by default" do
      uri = "file:///tmp/default-diagnostics-#{System.unique_integer([:positive])}.ex"
      Minga.Events.subscribe(:diagnostics_updated)

      client =
        start_supervised!(
          Supervisor.child_spec(
            {Client, server_config: MockLSPServer.server_config(), root_path: System.tmp_dir!()},
            id: :default_diagnostics_lsp_client
          )
        )

      wait_until_ready(client)
      assert :sys.get_state(client).diagnostics == Diagnostics

      Client.did_open(client, uri, "elixir", "content")

      assert_receive {:minga_event, :diagnostics_updated,
                      %Minga.Events.DiagnosticsUpdatedEvent{uri: ^uri}},
                     @event_timeout

      assert [_diagnostic] = Diagnostics.for_uri(uri)
      Client.did_close(client, uri)
      _state = :sys.get_state(client)
      assert Diagnostics.for_uri(uri) == []
    end

    @tag custom_client: true
    test "server stderr output does not break stdio protocol", %{diag_server: diag_server} do
      root_path = Minga.Test.TempDir.create!()

      client =
        start_supervised!(
          Supervisor.child_spec(
            {Client,
             server_config: MockLSPServer.server_config(stderr_banner: true),
             root_path: root_path,
             diagnostics: diag_server},
            id: :stderr_lsp_client
          )
        )

      wait_until_ready(client)

      assert Client.status(client) == :ready
      assert Client.server_name(client) == :mock_lsp
    end
  end

  describe "document sync" do
    test "didOpen sends notification and stores diagnostics", %{
      client: client,
      diag_server: diag_server
    } do
      Minga.Events.subscribe(:diagnostics_updated)

      Client.did_open(client, @uri, "elixir", "defmodule Test do\nend\n")

      assert_receive {:minga_event, :diagnostics_updated,
                      %Minga.Events.DiagnosticsUpdatedEvent{uri: @uri}},
                     @event_timeout

      assert [diag] = Diagnostics.for_uri(diag_server, @uri)
      assert diag.severity == :warning
      assert diag.message == "mock warning on line 1"
      assert diag.source == "mock_lsp"
      assert diag.code == "W001"
      assert diag.range.start_line == 0
      assert diag.range.start_col == 0
    end

    @tag position_encoding: "utf-16"
    test "didOpen stores diagnostics with the negotiated UTF-16 encoding", %{
      client: client,
      diag_server: diag_server
    } do
      Minga.Events.subscribe(:diagnostics_updated)

      Client.did_open(client, @uri, "elixir", "\"héllo wörld\" <> undefined_var\n")

      assert_receive {:minga_event, :diagnostics_updated,
                      %Minga.Events.DiagnosticsUpdatedEvent{uri: @uri}},
                     @event_timeout

      assert Client.encoding(client) == :utf16
      assert [diag] = Diagnostics.for_uri(diag_server, @uri)
      assert diag.encoding == :utf16
      assert diag.range.start_col == 0
      assert diag.range.end_col == 5
    end

    @tag custom_client: true
    test "didOpen during startup is sent once the client becomes ready", %{
      diag_server: diag_server
    } do
      uri = "file:///tmp/queued_open.ex"

      root_path = Minga.Test.TempDir.create!()
      gate = Path.join(root_path, "initialize")
      Minga.Events.subscribe(:diagnostics_updated)

      client =
        start_supervised!(
          Supervisor.child_spec(
            {Client,
             server_config: MockLSPServer.server_config(initialize: {:gate, gate}),
             root_path: root_path,
             diagnostics: diag_server},
            id: :queued_open_lsp_client
          )
        )

      Client.did_open(client, uri, "elixir", "defmodule QueuedOpen do\nend\n")
      assert Client.status(client) == :initializing
      File.touch!(gate)

      wait_until_ready(client)

      assert_receive {:minga_event, :diagnostics_updated,
                      %Minga.Events.DiagnosticsUpdatedEvent{uri: ^uri}},
                     @event_timeout

      assert [_diag] = Diagnostics.for_uri(diag_server, uri)
    end

    @tag custom_client: true
    test "a buffer's open queued during startup is sent with its newest text once ready", %{
      diag_server: diag_server
    } do
      uri = "file:///tmp/queued_buffer_open.ex"
      buffer = self()

      root_path = Minga.Test.TempDir.create!()
      gate = Path.join(root_path, "initialize")

      client =
        start_supervised!(
          Supervisor.child_spec(
            {Client,
             server_config: MockLSPServer.server_config(initialize: {:gate, gate}),
             root_path: root_path,
             diagnostics: diag_server},
            id: :queued_buffer_open_lsp_client
          )
        )

      Client.did_open(client, uri, "elixir", buffer, snapshot("one", 1, 1))
      Client.did_change(client, uri, buffer, snapshot("three", 3, 3))
      Client.did_change(client, uri, buffer, snapshot("two", 2, 2))
      assert Client.status(client) == :initializing
      File.touch!(gate)
      wait_until_ready(client)

      assert transcript(client)["documents"][uri]["text"] == "three"
    end

    @tag custom_client: true
    # A client that is not ready has no capabilities yet, so it asks for whole texts.
    # It never receives an incremental change it would have to discard.
    # The server here never answers `initialize`.
    test "a client that is not ready asks for full sync and keeps its queued open", %{
      diag_server: diag_server
    } do
      config = %{MockLSPServer.server_config(initialize: :stall) | name: :silent_lsp}

      client =
        start_supervised!(
          Supervisor.child_spec(
            {Client,
             server_config: config, root_path: System.tmp_dir!(), diagnostics: diag_server},
            id: :silent_lsp_client
          )
        )

      Client.did_open(client, @uri, "elixir", self(), snapshot("one", 1, 1))
      Client.did_change_incremental(client, @uri, [{2, {0, 0, 0, 0, "x"}}], self(), 2)
      Client.did_change(client, @uri, self(), snapshot("three", 3, 3))

      assert Client.sync_kind(client) == :full
      assert Client.status(client) == :initializing

      assert %{@uri => %{text: "three", snapshot: %TextSnapshot{sequence: 3}}} =
               :sys.get_state(client).pending_document_opens
    end

    test "didChange, didSave, and unknown-uri didChange are safe no-ops", %{client: client} do
      Client.did_open(client, @uri, "elixir", "original")
      assert Client.status(client) == :ready

      Client.did_change(client, @uri, "modified")
      assert Client.status(client) == :ready

      Client.did_save(client, @uri)
      assert Client.status(client) == :ready

      Client.did_change(client, "file:///unknown", "text")
      assert Client.status(client) == :ready
    end

    test "didClose clears diagnostics", %{client: client, diag_server: diag_server} do
      Minga.Events.subscribe(:diagnostics_updated)

      Client.did_open(client, @uri, "elixir", "content")

      assert_receive {:minga_event, :diagnostics_updated,
                      %Minga.Events.DiagnosticsUpdatedEvent{uri: @uri}},
                     @event_timeout

      assert Diagnostics.for_uri(diag_server, @uri) != []

      Client.did_close(client, @uri)

      assert_receive {:minga_event, :diagnostics_updated,
                      %Minga.Events.DiagnosticsUpdatedEvent{uri: @uri}},
                     @event_timeout

      assert Diagnostics.for_uri(diag_server, @uri) == []
    end

    test "two clients publish and clear only their configured diagnostics destination", %{
      client: first_client,
      diag_server: first_diagnostics
    } do
      uri = "file:///tmp/independent-diagnostics-#{System.unique_integer([:positive])}.ex"

      second_diagnostics =
        start_supervised!(
          Supervisor.child_spec(
            {Diagnostics, name: :second_lsp_diagnostics},
            id: :second_lsp_diagnostics
          )
        )

      second_client =
        start_supervised!(
          Supervisor.child_spec(
            {Client,
             server_config: MockLSPServer.server_config(),
             root_path: System.tmp_dir!(),
             diagnostics: second_diagnostics},
            id: :second_diagnostics_lsp_client
          )
        )

      wait_until_ready(second_client)
      Minga.Events.subscribe(:diagnostics_updated)

      Client.did_open(first_client, uri, "elixir", "first")
      Client.did_open(second_client, uri, "elixir", "second")

      assert_receive {:minga_event, :diagnostics_updated,
                      %Minga.Events.DiagnosticsUpdatedEvent{uri: ^uri}},
                     @event_timeout

      assert_receive {:minga_event, :diagnostics_updated,
                      %Minga.Events.DiagnosticsUpdatedEvent{uri: ^uri}},
                     @event_timeout

      assert [_diagnostic] = Diagnostics.for_uri(first_diagnostics, uri)
      assert [_diagnostic] = Diagnostics.for_uri(second_diagnostics, uri)

      Client.did_close(first_client, uri)
      _state = :sys.get_state(first_client)

      assert Diagnostics.for_uri(first_diagnostics, uri) == []
      assert [_diagnostic] = Diagnostics.for_uri(second_diagnostics, uri)
    end

    test "binds independent wire versions to exact buffer revisions", %{client: client} do
      buffer = self()

      Client.did_open(client, @uri, "elixir", buffer, snapshot("original", 42, 10))
      assert Client.validate_document_version(client, @uri, 1, buffer, 42, 10) == :ok

      assert Client.validate_document_version(client, @uri, 42, buffer, 42, 10) ==
               {:error, :version_mismatch}

      # The revision names the text only together with its change sequence.
      assert Client.validate_document_version(client, @uri, 1, buffer, 42, 11) ==
               {:error, :version_mismatch}

      Client.did_change(client, @uri, buffer, snapshot("changed", 45, 11))
      assert Client.validate_document_version(client, @uri, 2, buffer, 45, 11) == :ok

      assert Client.validate_document_version(client, @uri, 1, buffer, 42, 10) ==
               {:error, :version_mismatch}
    end

    test "a change is ordered by change sequence, so an undo to an earlier revision is sent", %{
      client: client
    } do
      buffer = self()

      Client.did_open(client, @uri, "elixir", buffer, snapshot("original", 42, 10))
      Client.did_change(client, @uri, buffer, snapshot("changed", 45, 11))

      # The undo returns the buffer to revision 42, at a later change sequence.
      Client.did_change(client, @uri, buffer, snapshot("original", 42, 12))
      assert Client.validate_document_version(client, @uri, 3, buffer, 42, 12) == :ok

      # Text read before the text the server holds is not sent again.
      Client.did_change(client, @uri, buffer, snapshot("changed", 45, 11))
      Client.did_change(client, @uri, buffer, snapshot("original", 42, 12))
      assert Client.validate_document_version(client, @uri, 3, buffer, 42, 12) == :ok

      transcript = transcript(client)
      assert transcript["documents"][@uri]["text"] == "original"

      assert document_events(transcript, @uri) == [
               {"textDocument/didOpen", 1},
               {"textDocument/didChange", 2},
               {"textDocument/didChange", 3}
             ]
    end

    @tag :capture_log
    test "a missing change makes the client send the buffer's whole text", %{client: client} do
      events = :"client_gap_events_#{System.unique_integer([:positive])}"
      start_supervised!(Minga.Events.child_spec(name: events))
      buffer = start_supervised!({BufferProcess, content: "hello", events_registry: events})

      Client.did_open(client, @uri, "elixir", buffer, BufferProcess.text_snapshot(buffer))
      :ok = BufferProcess.insert_text(buffer, "ab")
      %TextSnapshot{version: revision, sequence: sequence} = BufferProcess.text_snapshot(buffer)

      # The change at `sequence` never arrives, so the next one cannot be applied to the server's text.
      Client.did_change_incremental(
        client,
        @uri,
        [{sequence + 1, {0, 0, 0, 0, "zz"}}],
        buffer,
        revision
      )

      transcript = transcript(client)
      assert transcript["documents"][@uri]["text"] == "abhello"
      assert Client.validate_document_version(client, @uri, 2, buffer, revision, sequence) == :ok
    end

    test "document request admission synchronizes and registers one exact context", %{
      client: client
    } do
      buffer = self()
      Client.did_open(client, @uri, "elixir", buffer, snapshot("one", 7, 3))

      assert {:ok, ref, context} =
               Client.request_document(
                 client,
                 @uri,
                 buffer,
                 snapshot("eleven", 11, 5),
                 "textDocument/hover",
                 %{"textDocument" => %{"uri" => @uri}}
               )

      assert context.client == client
      assert context.buffer == buffer
      assert context.buffer_revision == 11
      assert context.buffer_sequence == 5
      assert context.lsp_version == 2
      assert context.encoding == :utf8
      assert Client.context_current?(context)
      assert_receive {:lsp_response, ^ref, {:ok, nil}}, @event_timeout
      assert transcript(client)["documents"][@uri]["text"] == "eleven"
    end

    test "a request for the held text is admitted under the buffer's current revision", %{
      client: client
    } do
      buffer = self()
      Client.did_open(client, @uri, "elixir", buffer, snapshot("one", 7, 3))

      # A later version can name the same text, for example after a save.
      assert {:ok, ref, context} =
               Client.request_document(
                 client,
                 @uri,
                 buffer,
                 snapshot("one", 8, 3),
                 "textDocument/hover",
                 %{"textDocument" => %{"uri" => @uri}}
               )

      assert {context.buffer_revision, context.buffer_sequence, context.lsp_version} == {8, 3, 1}
      assert_receive {:lsp_response, ^ref, {:ok, nil}}, @event_timeout
    end

    test "a request for text older than the server holds is refused", %{client: client} do
      buffer = self()
      Client.did_open(client, @uri, "elixir", buffer, snapshot("newer", 7, 5))

      assert Client.request_document(
               client,
               @uri,
               buffer,
               snapshot("older", 6, 4),
               "textDocument/hover",
               %{"textDocument" => %{"uri" => @uri}}
             ) == {:error, :stale_document}
    end

    test "reopen replaces document identity and resets the wire mapping", %{client: client} do
      first_buffer = spawn(fn -> receive do: (:stop -> :ok) end)
      second_buffer = spawn(fn -> receive do: (:stop -> :ok) end)

      on_exit(fn ->
        send(first_buffer, :stop)
        send(second_buffer, :stop)
      end)

      Client.did_open(client, @uri, "elixir", first_buffer, snapshot("first", 9, 9))
      assert Client.validate_document_version(client, @uri, 1, first_buffer, 9, 9) == :ok

      Client.did_close(client, @uri)
      Client.did_open(client, @uri, "elixir", second_buffer, snapshot("second", 3, 3))

      assert Client.validate_document_version(client, @uri, 1, second_buffer, 3, 3) == :ok

      assert Client.validate_document_version(client, @uri, 1, first_buffer, 9, 9) ==
               {:error, :version_mismatch}
    end

    test "reopening a document for its open buffer reconciles without a second didOpen", %{
      client: client
    } do
      buffer = self()

      Client.did_open(client, @uri, "elixir", buffer, snapshot("first", 3, 3))
      Client.did_open(client, @uri, "elixir", buffer, snapshot("first", 3, 3))
      Client.did_open(client, @uri, "elixir", buffer, snapshot("second", 5, 5))
      Client.did_open(client, @uri, "elixir", buffer, snapshot("stale", 4, 4))

      assert Client.validate_document_version(client, @uri, 2, buffer, 5, 5) == :ok
      transcript = transcript(client)

      assert document_events(transcript, @uri) == [
               {"textDocument/didOpen", 1},
               {"textDocument/didChange", 2}
             ]

      assert transcript["documents"][@uri]["text"] == "second"
    end

    test "opening a document for another buffer closes the previous document first", %{
      client: client
    } do
      first_buffer = spawn(fn -> receive do: (:stop -> :ok) end)
      second_buffer = spawn(fn -> receive do: (:stop -> :ok) end)

      on_exit(fn ->
        send(first_buffer, :stop)
        send(second_buffer, :stop)
      end)

      Client.did_open(client, @uri, "elixir", first_buffer, snapshot("first", 9, 9))
      Client.did_open(client, @uri, "elixir", second_buffer, snapshot("second", 3, 3))

      assert Client.validate_document_version(client, @uri, 1, second_buffer, 3, 3) == :ok
      transcript = transcript(client)

      assert document_events(transcript, @uri) == [
               {"textDocument/didOpen", 1},
               {"textDocument/didClose", nil},
               {"textDocument/didOpen", 1}
             ]

      assert transcript["documents"][@uri]["text"] == "second"
    end
  end

  describe "client exit" do
    @tag :capture_log
    @tag custom_client: true
    test "a framing-limit exit fails every pending caller", %{diag_server: diag_server} do
      root = Minga.Test.TempDir.create!()
      root_uri = "file://#{root}"

      client =
        start_supervised!(
          Supervisor.child_spec(
            {Client,
             server_config: MockLSPServer.server_config(),
             root_path: root,
             diagnostics: diag_server},
            id: :framing_lsp_client,
            restart: :temporary
          )
        )

      if Client.status(client) != :ready do
        assert_receive {:minga_event, :lsp_status_changed,
                        %Minga.Events.LspStatusEvent{status: :ready, uri: ^root_uri}},
                       @ready_timeout
      end

      stalled_ref = Client.request(client, "mock/stall", %{})
      monitor = Process.monitor(client)
      trigger_ref = Client.request(client, "mock/oversized_frame", %{})
      reason = {:framing_error, {:body_too_large, 60_000_000}}

      assert_receive {:DOWN, ^monitor, :process, ^client, ^reason}, @event_timeout
      assert_receive {:lsp_response, ^stalled_ref, {:error, {:client_exited, ^reason}}}
      assert_receive {:lsp_response, ^trigger_ref, {:error, {:client_exited, ^reason}}}
    end
  end

  describe "workspace/configuration" do
    @tag request_configuration: true,
         server_settings: %{"mock_lsp" => %{"nested" => %{"enabled" => true}, "value" => 1}}
    test "responds to server configuration requests with section results", %{
      diag_server: diag_server
    } do
      assert_receive {:minga_event, :diagnostics_updated,
                      %Minga.Events.DiagnosticsUpdatedEvent{
                        uri: "file:///tmp/configuration-test.ex"
                      }},
                     @event_timeout

      [diag] = Diagnostics.for_uri(diag_server, "file:///tmp/configuration-test.ex")

      assert JSON.decode!(diag.message) == [
               %{"enabled" => true},
               %{},
               %{"mock_lsp" => %{"nested" => %{"enabled" => true}, "value" => 1}}
             ]
    end
  end

  describe "server requests" do
    @tag request_unknown: true
    test "unhandled requests receive a method-not-found error", %{diag_server: diag_server} do
      assert_receive {:minga_event, :diagnostics_updated,
                      %Minga.Events.DiagnosticsUpdatedEvent{
                        uri: "file:///tmp/unknown-request-test.ex"
                      }},
                     @event_timeout

      [diag] = Diagnostics.for_uri(diag_server, "file:///tmp/unknown-request-test.ex")

      assert diag.code == "UNKNOWN"
      assert diag.message == "-32601:Method not found: mock/unknown"
    end
  end

  describe "window/showMessage" do
    @tag show_message: true
    test "routes the message to the :log_message pipeline with severity prefix" do
      assert_receive {:minga_event, :log_message,
                      %Minga.Events.LogMessageEvent{text: text, level: :error}},
                     @event_timeout

      assert text == "[LSP/error] mock_lsp: mock show message"
    end
  end

  describe "window/showMessageRequest" do
    @tag show_message_request: true
    test "responds with null so the server does not hang", %{diag_server: diag_server} do
      # The mock server echoes the client's response back as a diagnostic.
      # If the client did not respond, the mock never emits this and the
      # assert_receive times out.
      assert_receive {:minga_event, :diagnostics_updated,
                      %Minga.Events.DiagnosticsUpdatedEvent{
                        uri: "file:///tmp/show-message-request-test.ex"
                      }},
                     @event_timeout

      [diag] = Diagnostics.for_uri(diag_server, "file:///tmp/show-message-request-test.ex")

      assert diag.code == "SHOWMSG"
      assert diag.message == "nil"
    end
  end

  describe "status events" do
    test "client broadcasts stopped without a spurious crash event on shutdown", %{client: client} do
      Minga.Events.subscribe(:lsp_status_changed)

      Client.shutdown(client)

      assert_receive {:minga_event, :lsp_status_changed,
                      %Minga.Events.LspStatusEvent{name: :mock_lsp, status: :stopped}},
                     @event_timeout

      # shutdown/1 returns after the client has terminated and sent its final status.
      refute_received {:minga_event, :lsp_status_changed,
                       %Minga.Events.LspStatusEvent{status: :crashed}}
    end
  end

  describe "async request/response" do
    @tag report_cancellations: true
    test "completing one concurrent request preserves the other's ref correlation", %{
      client: client,
      diag_server: diag_server
    } do
      stalled_ref = Client.request(client, "mock/stall", %{})
      completed_ref = Client.request(client, "textDocument/hover", %{})

      assert is_reference(stalled_ref)
      assert is_reference(completed_ref)
      assert stalled_ref != completed_ref
      assert_receive {:lsp_response, ^completed_ref, {:ok, nil}}

      assert Client.cancel_request(client, stalled_ref) == :ok
      assert_cancel_diagnostic(diag_server)
      assert_no_late_response(client, stalled_ref)
      assert Client.status(client) == :ready
    end

    @tag report_cancellations: true
    test "canceling one concurrent request preserves the other's ref correlation", %{
      client: client,
      diag_server: diag_server
    } do
      canceled_ref = Client.request(client, "mock/stall", %{})
      assert Client.cancel_request(client, canceled_ref) == :ok
      completed_ref = Client.request(client, "textDocument/hover", %{})

      assert_receive {:lsp_response, ^completed_ref, {:ok, nil}}
      assert_cancel_diagnostic(diag_server)
      assert_no_late_response(client, canceled_ref)
    end

    @tag report_cancellations: true
    test "an async caller exit cancels only its request", %{
      client: client,
      diag_server: diag_server
    } do
      parent = self()

      caller =
        spawn(fn ->
          ref = Client.request(client, "mock/stall", %{})
          send(parent, {:request_ref, ref})
          receive do: (:stop -> :ok)
        end)

      assert_receive {:request_ref, abandoned_ref}
      completed_ref = Client.request(client, "textDocument/hover", %{})
      monitor = Process.monitor(caller)
      Process.exit(caller, :kill)
      assert_receive {:DOWN, ^monitor, :process, ^caller, :killed}
      assert_receive {:lsp_response, ^completed_ref, {:ok, nil}}
      assert_cancel_diagnostic(diag_server)
      assert_no_late_response(client, abandoned_ref)
    end

    @tag report_cancellations: true
    test "a timed-out request is canceled once and ignores its late response", %{
      client: client,
      diag_server: diag_server
    } do
      ref = Client.request(client, "mock/stall", %{})
      assert %{"events" => [%{"method" => "mock/stall", "id" => id}]} = transcript(client)

      send(client, {:request_timeout, id})
      assert_receive {:lsp_response, ^ref, {:error, :timeout}}, @event_timeout
      assert_cancel_diagnostic(diag_server)

      send(client, {:request_timeout, id})

      assert %{
               "events" => [
                 %{"method" => "mock/stall", "id" => ^id},
                 %{"method" => "$/cancelRequest", "id" => ^id}
               ]
             } = transcript(client)

      refute_received {:lsp_response, ^ref, _result}
    end
  end

  defp assert_cancel_diagnostic(diag_server) do
    assert_receive {:minga_event, :diagnostics_updated,
                    %Minga.Events.DiagnosticsUpdatedEvent{
                      uri: "file:///tmp/cancel-request-test.ex"
                    }},
                   @event_timeout

    assert [%{code: "CANCEL"}] =
             Diagnostics.for_uri(diag_server, "file:///tmp/cancel-request-test.ex")
  end

  defp snapshot(content, version, sequence),
    do: %TextSnapshot{content: content, version: version, sequence: sequence}

  defp transcript(client) do
    ref = Client.request(client, "mock/transcript", %{})
    assert_receive {:lsp_response, ^ref, {:ok, transcript}}, @event_timeout
    transcript
  end

  defp document_events(transcript, uri) do
    for %{"uri" => ^uri} = event <- transcript["events"],
        do: {event["method"], event["version"]}
  end

  # The server writes its late reply before answering this transcript request.
  defp assert_no_late_response(client, ref) do
    transcript(client)
    refute_received {:lsp_response, ^ref, _result}
  end

  defp wait_until_ready(client) do
    case Client.status(client) do
      :ready ->
        :ok

      _ ->
        {name, root} = Client.server_key(client)
        uri = "file://#{root}"

        assert_receive {:minga_event, :lsp_status_changed,
                        %Minga.Events.LspStatusEvent{name: ^name, uri: ^uri, status: :ready}},
                       @ready_timeout
    end
  end
end
