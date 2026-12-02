defmodule Minga.LSP.SupervisorTest do
  # async: false because mock LSP server spawns OS processes that may not
  # start in time under heavy parallel test load
  use ExUnit.Case, async: false

  # OS process startup (MockLSPServer) makes these inherently slow (~250-1300ms).
  # Excluded from test.llm; runs in test.heavy and full suite.
  @moduletag :heavy

  alias Minga.Diagnostics
  alias Minga.LSP.Client
  alias Minga.LSP.Supervisor, as: LSPSupervisor
  alias Minga.Test.MockLSPServer

  @ready_timeout 15_000

  setup do
    diag_name = :"diag_sup_#{System.unique_integer()}"
    sup_name = :"lsp_sup_#{System.unique_integer()}"

    start_supervised!({Diagnostics, name: diag_name})
    start_supervised!({LSPSupervisor, name: sup_name})

    %{supervisor: sup_name, diag_server: diag_name}
  end

  # Subscribes to LSP status events and waits for the handshake to complete.
  # If the handshake already finished before we subscribed, the status check
  # catches it immediately.
  defp await_ready(client) do
    Minga.Events.subscribe(:lsp_status_changed)

    case Client.status(client) do
      :ready ->
        :ok

      _ ->
        assert_receive {:minga_event, :lsp_status_changed,
                        %Minga.Events.LspStatusEvent{name: :mock_lsp, status: :ready}},
                       @ready_timeout
    end
  end

  describe "ensure_client/3" do
    test "starts a new client for a server+root pair", %{supervisor: sup} do
      config = MockLSPServer.server_config()
      root = System.tmp_dir!()

      assert {:ok, pid} = LSPSupervisor.ensure_client(sup, config, root)
      assert is_pid(pid)
      await_ready(pid)
      assert Client.server_name(pid) == :mock_lsp
    end

    test "returns the same pid for duplicate server+root", %{supervisor: sup} do
      config = MockLSPServer.server_config()
      root = System.tmp_dir!()

      {:ok, pid1} = LSPSupervisor.ensure_client(sup, config, root)
      await_ready(pid1)

      {:ok, pid2} = LSPSupervisor.ensure_client(sup, config, root)
      assert pid1 == pid2
    end

    test "starts separate clients for different roots", %{supervisor: sup} do
      config = MockLSPServer.server_config()
      root1 = System.tmp_dir!()
      root2 = Path.join(System.tmp_dir!(), "other_project")
      File.mkdir_p!(root2)

      {:ok, pid1} = LSPSupervisor.ensure_client(sup, config, root1)
      {:ok, pid2} = LSPSupervisor.ensure_client(sup, config, root2)

      assert pid1 != pid2
      assert Client.server_key(pid1) == {:mock_lsp, root1}
      assert Client.server_key(pid2) == {:mock_lsp, root2}
      assert LSPSupervisor.find_client(sup, {:mock_lsp, root1}) == {:ok, pid1}
      assert LSPSupervisor.find_client(sup, {:mock_lsp, root2}) == {:ok, pid2}
    end

    test "returns error for unavailable server", %{supervisor: sup} do
      config = %Minga.LSP.ServerConfig{
        name: :nonexistent,
        command: "definitely_not_a_binary_#{System.unique_integer()}"
      }

      assert {:error, :not_available} = LSPSupervisor.ensure_client(sup, config, "/tmp")
    end

    @tag :tmp_dir
    test "a real launch failure leaves the healthy peer and its supervisor intact", %{
      supervisor: sup,
      tmp_dir: dir
    } do
      events = :"lsp_start_failure_events_#{System.unique_integer([:positive])}"
      start_supervised!(Minga.Events.child_spec(name: events))
      Minga.Events.subscribe(:lsp_status_changed, events)

      root = Path.join(dir, "missing project")
      uri = "file://#{root}"
      config = MockLSPServer.server_config()
      {:ok, peer} = LSPSupervisor.ensure_client(sup, config, dir)
      await_ready(peer)

      # Port creation can succeed before the child discovers that the project is gone.
      {:ok, doomed} = LSPSupervisor.ensure_client(sup, config, root, events_registry: events)
      doomed_ref = Process.monitor(doomed)

      assert_receive {:minga_event, :lsp_status_changed,
                      %Minga.Events.LspStatusEvent{
                        name: :mock_lsp,
                        uri: ^uri,
                        status: :crashed,
                        failure: failure
                      }}

      assert failure != nil
      assert_receive {:DOWN, ^doomed_ref, :process, ^doomed, _reason}
      assert LSPSupervisor.find_client(sup, {:mock_lsp, root}) == :not_found
      assert Client.status(peer) == :ready
    end
  end

  @tag :tmp_dir
  test "rejected, malformed or stalled initialization retires only the failed root", %{
    supervisor: sup,
    tmp_dir: dir
  } do
    events = :"lsp_init_failure_#{System.unique_integer([:positive])}"
    start_supervised!(Minga.Events.child_spec(name: events))
    Minga.Events.subscribe(:lsp_status_changed, events)
    config = MockLSPServer.server_config()

    for mode <- [:reject, :malformed, :stall] do
      root = Path.join(dir, Atom.to_string(mode))
      File.mkdir_p!(root)
      uri = "file://#{root}"
      failing = %{config | args: config.args ++ ["--#{mode}-initialize"]}
      {:ok, client} = LSPSupervisor.ensure_client(sup, failing, root, events_registry: events)

      if mode == :stall do
        assert_receive {:minga_event, :lsp_status_changed,
                        %Minga.Events.LspStatusEvent{uri: ^uri, status: :initializing}}

        send(client, {:request_timeout, 1})
      end

      assert_receive {:minga_event, :lsp_status_changed,
                      %Minga.Events.LspStatusEvent{
                        uri: ^uri,
                        status: :crashed,
                        failure: {:initialize_failed, reason}
                      }},
                     @ready_timeout

      case mode do
        :reject -> assert %{"message" => "Initialization rejected"} = reason
        :malformed -> assert reason == :invalid_response
        :stall -> assert reason == :timeout
      end

      assert LSPSupervisor.find_client(sup, {:mock_lsp, root}) == :not_found
    end
  end

  @tag :tmp_dir
  test "retry reopens documents for the named server root, not a peer root", %{
    supervisor: sup,
    tmp_dir: dir
  } do
    id = System.unique_integer([:positive])
    events = :"lsp_retry_events_#{id}"
    buffers = :"lsp_retry_buffers_#{id}"
    sync = :"lsp_retry_sync_#{id}"
    table = :"lsp_retry_table_#{id}"
    start_supervised!(Minga.Events.child_spec(name: events))
    start_supervised!({Registry, keys: :unique, name: buffers})
    options = start_supervised!({Minga.Config.Options, name: nil, events_registry: events})
    assert {:ok, false} = Minga.Config.Options.set(options, :lsp_auto_start, false)
    Minga.Events.subscribe(:lsp_document_synced, events)
    Minga.Events.subscribe(:lsp_status_changed, events)

    config = %{MockLSPServer.server_config() | root_markers: ["mix.exs"]}

    start_supervised!(
      {Minga.LSP.SyncServer,
       name: sync,
       table: table,
       options_server: options,
       lsp_supervisor: sup,
       buffer_registry: buffers,
       events_registry: events,
       servers_for: fn :elixir -> [config] end}
    )

    [{root, wanted}, {_peer_root, peer}] =
      for folder <- ["failed", "peer"] do
        root = Path.join(dir, folder)
        File.mkdir_p!(root)
        File.write!(Path.join(root, "mix.exs"), "")
        path = Path.join(root, "sample.ex")
        File.write!(path, "IO.puts(:ok)")

        buffer =
          start_supervised!(
            {Minga.Buffer.Process,
             name: {:via, Registry, {buffers, path}}, file_path: path, events_registry: events},
            id: {:buffer, folder}
          )

        {root, buffer}
      end

    :ok = Minga.LSP.SyncServer.retry_client({:mock_lsp, root}, sync)

    assert_receive {:minga_event, :lsp_document_synced,
                    %{context: %{buffer: ^wanted, client: client}}},
                   @ready_timeout

    assert Client.server_key(client) == {:mock_lsp, root}
    assert Minga.LSP.SyncServer.clients_for_buffer(wanted, table) == [client]
    assert Minga.LSP.SyncServer.clients_for_buffer(peer, table) == []
    assert LSPSupervisor.all_clients(sup) == [client]

    # A replacement can be ready while the sync registry has not reattached the buffer yet.
    true = Minga.LSP.SyncServer.remove_buffer(wanted, table)
    ref = make_ref()
    uri = "file://#{root}"
    :ok = Minga.LSP.SyncServer.reconcile_recovery({:mock_lsp, root}, ref, sync)

    assert_receive {:minga_event, :lsp_status_changed,
                    %Minga.Events.LspStatusEvent{
                      uri: ^uri,
                      status: :ready,
                      reconciliation_ref: ^ref
                    }},
                   @ready_timeout

    assert Minga.LSP.SyncServer.clients_for_buffer(wanted, table) == [client]
    assert Minga.LSP.SyncServer.clients_for_buffer(peer, table) == []

    key = {:mock_lsp, root}
    :ok = Minga.LSP.SyncServer.stop_clients([key], events, sync)
    :sys.get_state(sync)
    assert LSPSupervisor.find_client(sup, key) == :not_found

    :ok = Minga.LSP.SyncServer.retry_client(key, sync)
    :ok = Minga.LSP.SyncServer.stop_clients([key], events, sync)
    :sys.get_state(sync)
    assert LSPSupervisor.find_client(sup, key) == :not_found
  end

  describe "all_clients/1" do
    test "returns empty list when no clients", %{supervisor: sup} do
      assert LSPSupervisor.all_clients(sup) == []
    end

    test "returns all running client pids", %{supervisor: sup} do
      config = MockLSPServer.server_config()

      {:ok, pid1} = LSPSupervisor.ensure_client(sup, config, System.tmp_dir!())
      await_ready(pid1)

      root2 = Path.join(System.tmp_dir!(), "proj2")
      File.mkdir_p!(root2)
      {:ok, pid2} = LSPSupervisor.ensure_client(sup, config, root2)
      await_ready(pid2)

      clients = LSPSupervisor.all_clients(sup)
      assert Enum.count(clients) == 2
      assert pid1 in clients
      assert pid2 in clients
    end
  end

  describe "restart_all_clients/1" do
    test "restarts each running server root pair", %{supervisor: sup} do
      config = MockLSPServer.server_config()
      root1 = System.tmp_dir!()
      root2 = Path.join(System.tmp_dir!(), "restart_all_proj")
      File.mkdir_p!(root2)

      {:ok, pid1} = LSPSupervisor.ensure_client(sup, config, root1)
      {:ok, pid2} = LSPSupervisor.ensure_client(sup, config, root2)
      await_ready(pid1)
      await_ready(pid2)

      results = LSPSupervisor.restart_all_clients(sup)

      assert {{:mock_lsp, ^root1}, {:ok, new_pid1}} =
               Enum.find(results, fn {key, _result} -> key == {:mock_lsp, root1} end)

      assert {{:mock_lsp, ^root2}, {:ok, new_pid2}} =
               Enum.find(results, fn {key, _result} -> key == {:mock_lsp, root2} end)

      assert new_pid1 != pid1
      assert new_pid2 != pid2
      assert is_pid(new_pid1)
      assert is_pid(new_pid2)
    end
  end
end
