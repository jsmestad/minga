defmodule Minga.LSP.ClientTest do
  # async: false because MockLSPServer spawns OS processes that can race under heavy parallel load.
  use ExUnit.Case, async: false

  @moduletag :heavy

  alias Minga.Diagnostics
  alias Minga.LSP.Client
  alias Minga.Test.MockLSPServer

  @ready_timeout 10_000
  @event_timeout 5_000
  @uri "file:///tmp/test.ex"

  setup context do
    diag_server = start_supervised!({Diagnostics, name: :"diag_#{System.unique_integer()}"})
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

    Minga.Events.subscribe(:lsp_status_changed)

    client =
      start_supervised!(
        {Client,
         server_config: server_config, root_path: System.tmp_dir!(), diagnostics: diag_server}
      )

    wait_until_ready(client)

    %{client: client, diag_server: diag_server}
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

    test "server stderr output does not break stdio protocol", %{diag_server: diag_server} do
      root_path = Path.join(System.tmp_dir!(), "stderr_lsp_#{System.unique_integer([:positive])}")
      File.mkdir_p!(root_path)
      Minga.Events.subscribe(:lsp_status_changed)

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

    test "didOpen during startup is sent once the client becomes ready", %{
      diag_server: diag_server
    } do
      uri = "file:///tmp/queued_open.ex"

      root_path =
        Path.join(System.tmp_dir!(), "queued_open_#{System.unique_integer([:positive])}")

      File.mkdir_p!(root_path)
      Minga.Events.subscribe(:lsp_status_changed)
      Minga.Events.subscribe(:diagnostics_updated)

      client =
        start_supervised!(
          Supervisor.child_spec(
            {Client,
             server_config: MockLSPServer.server_config(),
             root_path: root_path,
             diagnostics: diag_server},
            id: :queued_open_lsp_client
          )
        )

      Client.did_open(client, uri, "elixir", "defmodule QueuedOpen do\nend\n")

      wait_until_ready(client)

      assert_receive {:minga_event, :diagnostics_updated,
                      %Minga.Events.DiagnosticsUpdatedEvent{uri: ^uri}},
                     @event_timeout

      assert [_diag] = Diagnostics.for_uri(diag_server, uri)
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

      Client.did_open(client, @uri, "elixir", "original", buffer, 42)
      assert Client.validate_document_version(client, @uri, 1, buffer, 42) == :ok

      assert Client.validate_document_version(client, @uri, 42, buffer, 42) ==
               {:error, :version_mismatch}

      Client.did_change(client, @uri, "changed", buffer, 45)
      assert Client.validate_document_version(client, @uri, 2, buffer, 45) == :ok

      assert Client.validate_document_version(client, @uri, 1, buffer, 42) ==
               {:error, :version_mismatch}

      Client.did_change(client, @uri, "stale", buffer, 44)
      assert Client.validate_document_version(client, @uri, 2, buffer, 45) == :ok
    end

    test "document request admission synchronizes and registers one exact context", %{
      client: client
    } do
      buffer = self()
      Client.did_open(client, @uri, "elixir", "one", buffer, 7)

      assert {:ok, ref, context} =
               Client.request_document(
                 client,
                 @uri,
                 buffer,
                 11,
                 "textDocument/hover",
                 %{"textDocument" => %{"uri" => @uri}},
                 "eleven"
               )

      assert context.client == client
      assert context.buffer == buffer
      assert context.buffer_revision == 11
      assert context.lsp_version == 2
      assert context.encoding == :utf8
      assert Client.context_current?(context)
      assert_receive {:lsp_response, ^ref, {:ok, nil}}, @event_timeout
    end

    test "reopen replaces document identity and resets the wire mapping", %{client: client} do
      first_buffer = spawn(fn -> receive do: (:stop -> :ok) end)
      second_buffer = spawn(fn -> receive do: (:stop -> :ok) end)

      on_exit(fn ->
        send(first_buffer, :stop)
        send(second_buffer, :stop)
      end)

      Client.did_open(client, @uri, "elixir", "first", first_buffer, 9)
      assert Client.validate_document_version(client, @uri, 1, first_buffer, 9) == :ok

      Client.did_close(client, @uri)
      Client.did_open(client, @uri, "elixir", "second", second_buffer, 3)

      assert Client.validate_document_version(client, @uri, 1, second_buffer, 3) == :ok

      assert Client.validate_document_version(client, @uri, 1, first_buffer, 9) ==
               {:error, :version_mismatch}
    end

    test "reopening a document for its open buffer reconciles without a second didOpen", %{
      client: client
    } do
      buffer = self()

      Client.did_open(client, @uri, "elixir", "first", buffer, 3)
      Client.did_open(client, @uri, "elixir", "first", buffer, 3)
      Client.did_open(client, @uri, "elixir", "second", buffer, 5)
      Client.did_open(client, @uri, "elixir", "stale", buffer, 4)

      assert Client.validate_document_version(client, @uri, 2, buffer, 5) == :ok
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

      Client.did_open(client, @uri, "elixir", "first", first_buffer, 9)
      Client.did_open(client, @uri, "elixir", "second", second_buffer, 3)

      assert Client.validate_document_version(client, @uri, 1, second_buffer, 3) == :ok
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
    test "a framing-limit exit fails every pending caller", %{diag_server: diag_server} do
      root = Path.join(System.tmp_dir!(), "framing_lsp_#{System.unique_integer([:positive])}")
      File.mkdir_p!(root)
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

      refute_receive {:minga_event, :lsp_status_changed,
                      %Minga.Events.LspStatusEvent{status: :crashed}},
                     200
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
      refute_receive {:lsp_response, ^stalled_ref, _result}, 100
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
      refute_receive {:lsp_response, ^canceled_ref, _result}, 100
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
      refute_receive {:lsp_response, ^abandoned_ref, _result}, 100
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

  defp transcript(client) do
    ref = Client.request(client, "mock/transcript", %{})
    assert_receive {:lsp_response, ^ref, {:ok, transcript}}, @event_timeout
    transcript
  end

  defp document_events(transcript, uri) do
    for %{"uri" => ^uri} = event <- transcript["events"],
        do: {event["method"], event["version"]}
  end

  defp wait_until_ready(client) do
    case Client.status(client) do
      :ready ->
        :ok

      _ ->
        assert_receive {:minga_event, :lsp_status_changed,
                        %Minga.Events.LspStatusEvent{name: :mock_lsp, status: :ready}},
                       @ready_timeout
    end
  end
end
