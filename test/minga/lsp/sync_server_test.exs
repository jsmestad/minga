defmodule Minga.LSP.SyncServerTest do
  use ExUnit.Case, async: true

  alias Minga.Buffer.EditDelta
  alias Minga.Buffer.EditSource
  alias Minga.Buffer.Process, as: BufferProcess
  alias Minga.Buffer.TextSnapshot
  alias Minga.Config.Options
  alias Minga.Events
  alias Minga.LSP.Client.OpenDocument
  alias Minga.LSP.ServerRegistry
  alias Minga.LSP.SyncServer

  @moduletag :tmp_dir

  test "file URI conversion keeps filename punctuation, Unicode and literal percent escapes distinct" do
    path = "/tmp/café + #1?%23.ex"
    uri = "file:///tmp/caf%C3%A9%20+%20%231%3F%2523.ex"
    assert SyncServer.path_to_uri(path) == uri
    assert SyncServer.uri_to_path(uri) == path

    assert SyncServer.uri_to_path("untitled:work%20in%20progress") ==
             "untitled:work%20in%20progress"
  end

  # Each test runs its own SyncServer with a private ETS table, event bus, buffer registry and
  # options, so restarting it never touches the application's singleton or another test.
  setup do
    id = System.unique_integer([:positive])
    events = :"sync_server_test_events_#{id}"
    buffers = :"sync_server_test_buffers_#{id}"
    start_supervised!(Events.child_spec(name: events))
    start_supervised!({Registry, keys: :unique, name: buffers}, id: :buffer_registry)
    options = start_supervised!({Options, name: nil, events_registry: events}, id: :options)
    lsp_supervisor = :"sync_server_test_lsp_#{id}"
    start_supervised!({Minga.LSP.Supervisor, name: lsp_supervisor})

    sync = %{
      name: :"sync_server_test_#{id}",
      table: :"sync_server_test_registry_#{id}",
      events: events,
      buffers: buffers,
      options: options,
      lsp_supervisor: lsp_supervisor
    }

    start_sync_server(sync)
    %{sync: sync}
  end

  describe "event bus integration" do
    test "opening a file with no configured server does not read its content", %{
      tmp_dir: dir,
      sync: sync
    } do
      path = Path.join(dir, "no-server.txt")
      File.write!(path, "hello")
      buf = start_buffer(sync, file_path: path, filetype: :text)
      assert ServerRegistry.servers_for(BufferProcess.filetype(buf)) == []
      :ok = :sys.install(buf, {:open_reads, &observe_buffer_call/3, self()})
      assert {:ok, true} = Options.set(sync.options, :lsp_auto_start, true)

      send(
        sync.name,
        {:minga_event, :buffer_opened, %Events.BufferEvent{buffer: buf, path: path}}
      )

      sync_server(sync)
      :sys.remove(buf, :open_reads)

      assert_received {:observed_buffer_call, :filetype}
      assert_received {:observed_buffer_call, :file_path}
      refute_received {:observed_buffer_call, :text_snapshot}
    end

    test "a buffer opened only for Minga gets a document only when Minga asks for diagnostics", %{
      tmp_dir: dir,
      sync: sync
    } do
      path = Path.join(dir, "minga-only.txt")
      File.write!(path, "hello")
      buf = start_buffer(sync, file_path: path, filetype: :text)
      :ok = :sys.install(buf, {:open_reads, &observe_buffer_call/3, self()})
      assert {:ok, true} = Options.set(sync.options, :lsp_auto_start, true)

      send(
        sync.name,
        {:minga_event, :buffer_opened,
         %Events.BufferEvent{buffer: buf, path: path, author: {:minga, "task", "step"}}}
      )

      sync_server(sync)
      refute_received {:observed_buffer_call, _request}

      assert :ok = SyncServer.open_document(buf, sync.name)
      :sys.remove(buf, :open_reads)

      assert_received {:observed_buffer_call, :filetype}
      assert_received {:observed_buffer_call, :file_path}
    end

    test "buffer_closed removes clients from the registry", %{tmp_dir: dir, sync: sync} do
      path = Path.join(dir, "cleanup.txt")
      buf = start_buffer(sync, content: "hello", file_path: path)
      client = start_client()
      SyncServer.put_clients(buf, [client], sync.table)
      assert SyncServer.clients_for_buffer(buf, sync.table) == [client]

      Events.broadcast(
        :buffer_closed,
        %Events.BufferClosedEvent{buffer: buf, path: path},
        sync.events
      )

      sync_server(sync)

      assert SyncServer.clients_for_buffer(buf, sync.table) == []
    end
  end

  describe "buffer_changed event" do
    test "sends ordered incremental deltas and ignores stale bulk events", %{
      tmp_dir: dir,
      sync: sync
    } do
      path = Path.join(dir, "incremental.txt")
      File.write!(path, "hello")
      buf = start_buffer(sync, file_path: path)
      client = start_client(:incremental)
      first = EditDelta.insertion(0, {0, 0}, "x", {0, 1})
      second = EditDelta.insertion(1, {0, 1}, "y", {0, 2})
      attach_clients(sync, buf, [client])

      flush_batch(sync, buf, [
        changed_event(buf, first, EditSource.user(), 1),
        changed_event(buf, nil, EditSource.unknown(), 1),
        changed_event(buf, nil, EditSource.unknown(), 0),
        changed_event(buf, second, EditSource.user(), 2)
      ])

      assert_receive {:client_cast, ^client, {:did_change_incremental, uri, changes, ^buf, 2}},
                     1_000

      assert uri == SyncServer.path_to_uri(path)
      assert changes == [{1, {0, 0, 0, 0, "x"}}, {2, {0, 1, 0, 1, "y"}}]
      assert_receive {:client_text, ^client, ^uri, "xyhello"}
    end

    test "an agent's write the buffer adopts reaches the client as one incremental change", %{
      tmp_dir: dir,
      sync: sync
    } do
      path = Path.join(dir, "written.txt")
      File.write!(path, "one\ntwo\nthree")
      buf = start_buffer(sync, file_path: path)
      client = start_client(:incremental)
      attach_clients(sync, buf, [client])

      :ok = BufferProcess.accept_saved_content(buf, "one\nTWO\nthree")

      assert flush_to_client(sync, buf, client) == "one\nTWO\nthree"

      assert_received {:client_cast, ^client,
                       {:did_change_incremental, _uri, changes, ^buf, _rev}}

      assert [{_sequence, {1, 0, 1, 3, "TWO"}}] = changes
    end

    # The test client applies what it is sent through the client's own guard.
    # A change the client would refuse, such as an undo to a lower revision, leaves its text behind the buffer's.
    test "several undos in one debounce window all reach the client, in order", %{
      tmp_dir: dir,
      sync: sync
    } do
      path = Path.join(dir, "undo.txt")
      File.write!(path, "base\n")
      buf = start_buffer(sync, file_path: path)
      client = start_client(:incremental)
      attach_clients(sync, buf, [client])

      for text <- ["one\n", "two\n", "three\n"] do
        BufferProcess.move_to(buf, {0, 0})
        BufferProcess.insert_text(buf, text)
        BufferProcess.break_undo_coalescing(buf)
      end

      assert flush_to_client(sync, buf, client) == BufferProcess.content(buf)

      # Each undo returns the buffer to an earlier version, so the revisions of these changes go down.
      for _ <- 1..3, do: assert(:ok = BufferProcess.undo(buf))

      assert flush_to_client(sync, buf, client) == "base\n"
      assert BufferProcess.content(buf) == "base\n"

      # An edit and its undo in one window: the undo returns to the version before the edit.
      BufferProcess.insert_text(buf, "x")
      BufferProcess.break_undo_coalescing(buf)
      assert :ok = BufferProcess.undo(buf)

      assert flush_to_client(sync, buf, client) == "base\n"
    end

    test "request admission flushes the latest revision before registering the request", %{
      tmp_dir: dir,
      sync: sync
    } do
      path = Path.join(dir, "admission.txt")
      File.write!(path, "hello")
      buf = start_buffer(sync, file_path: path)
      client = start_client(:full)
      attach_clients(sync, buf, [client])

      delta = EditDelta.insertion(0, {0, 0}, "x", {0, 1})

      Events.broadcast(
        :buffer_changed,
        changed_event(buf, delta, EditSource.user(), 4),
        sync.events
      )

      assert {:ok, ref, context} =
               SyncServer.request_document(
                 buf,
                 client,
                 BufferProcess.version(buf),
                 "textDocument/hover",
                 %{"textDocument" => %{"uri" => SyncServer.path_to_uri(path)}},
                 sync.name
               )

      assert_receive {:client_cast, ^client,
                      {:did_change, _uri, ^buf, %TextSnapshot{content: "hello", version: 0}}}

      assert_receive {:client_document_request, ^client, "textDocument/hover", ^ref}
      assert context.client == client
      assert context.buffer == buf
      assert context.buffer_revision == 0
      assert context.buffer_sequence == 0
    end

    test "request through a replaced client still flushes the attached client", %{
      tmp_dir: dir,
      sync: sync
    } do
      path = Path.join(dir, "replaced.txt")
      File.write!(path, "hello")
      buf = start_buffer(sync, file_path: path)
      replaced = start_client(:full)
      attached = start_client(:full)
      attach_clients(sync, buf, [attached])

      revision = BufferProcess.version(buf)

      # Seed a pending full sync without a debounce timer that could flush independently.
      :sys.replace_state(sync.name, fn state ->
        %{state | pending_changes: Map.put(state.pending_changes, buf, {revision, :full_sync})}
      end)

      assert {:error, :client_replaced} =
               SyncServer.request_document(
                 buf,
                 replaced,
                 revision,
                 "textDocument/hover",
                 %{},
                 sync.name
               )

      assert_receive {:client_cast, ^attached,
                      {:did_change, _uri, ^buf,
                       %TextSnapshot{content: "hello", version: ^revision}}}
    end

    test "a bulk event keeps a batch in full sync after a later incremental edit", %{
      tmp_dir: dir,
      sync: sync
    } do
      path = Path.join(dir, "bulk.txt")
      File.write!(path, "hello")
      buf = start_buffer(sync, file_path: path)
      client = start_client(:incremental)
      delta = EditDelta.insertion(0, {0, 0}, "x", {0, 1})
      attach_clients(sync, buf, [client])

      flush_batch(sync, buf, [
        changed_event(buf, delta, EditSource.user(), 1),
        changed_event(buf, nil, EditSource.unknown(), 2),
        changed_event(buf, delta, EditSource.user(), 3)
      ])

      assert_receive {:client_cast, ^client, message}, 1_000

      assert {:did_change, uri, ^buf, %TextSnapshot{content: "hello", version: 0}} = message
      assert uri == SyncServer.path_to_uri(path)
    end

    test "UTF-16 and UTF-32 clients receive exact full content before request admission", %{
      tmp_dir: dir,
      sync: sync
    } do
      for encoding <- [:utf16, :utf32] do
        path = Path.join(dir, "#{encoding}-non-bmp.txt")
        File.write!(path, "😀a")
        buf = start_buffer(sync, file_path: path)
        client = start_client(:incremental, encoding)
        attach_clients(sync, buf, [client])

        :ok = BufferProcess.move_to(buf, {0, 4})
        :ok = BufferProcess.insert_text(buf, "x")
        revision = BufferProcess.version(buf)

        assert {:ok, ref, context} =
                 SyncServer.request_document(
                   buf,
                   client,
                   revision,
                   "textDocument/hover",
                   %{"textDocument" => %{"uri" => SyncServer.path_to_uri(path)}},
                   sync.name
                 )

        assert_receive {:client_cast, ^client,
                        {:did_change, uri, ^buf,
                         %TextSnapshot{content: "😀xa", version: ^revision}}}

        refute_receive {:client_cast, ^client, {:did_change_incremental, _, _, _, _}}
        assert_receive {:client_document_request, ^client, "textDocument/hover", ^ref}
        assert_received {:client_text, ^client, ^uri, "😀xa"}
        assert context.encoding == encoding
        assert context.buffer_revision == revision
      end
    end

    test "mixed clients receive one exact Unicode revision per flush", %{tmp_dir: dir, sync: sync} do
      path = Path.join(dir, "mixed.txt")
      File.write!(path, "😀é!\nz")
      buf = start_buffer(sync, file_path: path)
      full = start_client(:full)
      utf16 = start_client(:incremental, :utf16)
      utf8 = start_client(:incremental, :utf8)
      utf32 = start_client(:incremental, :utf32)
      full_sync_clients = [full, utf16, utf32]
      attach_clients(sync, buf, [full, utf16, utf8, utf32])

      :ok = BufferProcess.move_to(buf, {0, 6})
      :ok = BufferProcess.insert_text(buf, "ß")
      first_revision = BufferProcess.version(buf)
      assert BufferProcess.content(buf) == "😀éß!\nz"
      flush_buffer(sync, buf)

      assert_receive {:client_cast, ^utf8,
                      {:did_change_incremental, uri, [{_, {0, 6, 0, 6, "ß"}}], ^buf,
                       ^first_revision}},
                     1_000

      assert uri == SyncServer.path_to_uri(path)

      for client <- full_sync_clients do
        assert_receive {:client_cast, ^client,
                        {:did_change, ^uri, ^buf,
                         %TextSnapshot{content: "😀éß!\nz", version: ^first_revision}}},
                       1_000
      end

      refute_receive {:client_cast, _client, _message}, 50

      :ok = BufferProcess.move_to(buf, {1, 0})
      :ok = BufferProcess.insert_text(buf, "日本")
      second_revision = BufferProcess.version(buf)
      assert second_revision > first_revision
      flush_buffer(sync, buf)

      assert_receive {:client_cast, ^utf8,
                      {:did_change_incremental, ^uri, [{_, {1, 0, 1, 0, "日本"}}], ^buf,
                       ^second_revision}},
                     1_000

      for client <- full_sync_clients do
        assert_receive {:client_cast, ^client,
                        {:did_change, ^uri, ^buf,
                         %TextSnapshot{content: "😀éß!\n日本z", version: ^second_revision}}},
                       1_000
      end

      refute_receive {:client_cast, _client, _message}, 50

      for client <- [utf8 | full_sync_clients] do
        assert_received {:client_text, ^client, ^uri, "😀éß!\n日本z"}
      end
    end

    test "dead clients do not prevent live mixed clients from receiving changes", %{
      tmp_dir: dir,
      sync: sync
    } do
      path = Path.join(dir, "dead-clients.txt")
      File.write!(path, "naïve 😀")
      buf = start_buffer(sync, file_path: path)
      dead_full = start_client(:full)
      dead_incremental = start_client(:incremental)
      incremental = start_client(:incremental)
      utf16 = start_client(:incremental, :utf16)
      attach_clients(sync, buf, [incremental, utf16])
      Enum.each([dead_full, dead_incremental], &kill_client/1)
      SyncServer.put_clients(buf, [dead_full, dead_incremental, incremental, utf16], sync.table)

      :ok = BufferProcess.insert_text(buf, "¡")
      edit_revision = BufferProcess.version(buf)

      assert_receive {:client_cast, ^incremental,
                      {:did_change_incremental, _uri, [{_, {0, 0, 0, 0, "¡"}}], ^buf,
                       ^edit_revision}},
                     1_000

      assert_receive {:client_cast, ^utf16,
                      {:did_change, _uri, ^buf,
                       %TextSnapshot{content: "¡naïve 😀", version: ^edit_revision}}},
                     1_000

      :ok = BufferProcess.replace_content(buf, "fin ✓")
      replace_revision = BufferProcess.version(buf)

      # The replacement is one edit: the incremental client applies it, and the other takes the whole text.
      assert_receive {:client_cast, ^incremental,
                      {:did_change_incremental, uri, [{_, {0, 0, 0, 13, "fin ✓"}}], ^buf,
                       ^replace_revision}}

      assert_receive {:client_cast, ^utf16,
                      {:did_change, _uri, ^buf,
                       %TextSnapshot{content: "fin ✓", version: ^replace_revision}}}

      assert_receive {:client_text, ^incremental, ^uri, "fin ✓"}
      assert_receive {:client_text, ^utf16, ^uri, "fin ✓"}
    end

    test "a buffer closed before its flush notifies no client", %{tmp_dir: dir, sync: sync} do
      path = Path.join(dir, "closed.txt")
      File.write!(path, "hello")
      buf = start_supervised!({BufferProcess, file_path: path}, id: :closing_buffer)
      full = start_client(:full)
      incremental = start_client(:incremental)
      SyncServer.put_clients(buf, [full, incremental], sync.table)
      delta = EditDelta.insertion(0, {0, 0}, "x", {0, 1})

      server = Process.whereis(sync.name)
      1 = :erlang.trace(server, true, [:send])
      :ok = :sys.suspend(server)

      try do
        Events.broadcast(
          :buffer_changed,
          changed_event(buf, delta, EditSource.user(), 1),
          sync.events
        )

        :ok = stop_supervised!(:closing_buffer)
        send(server, {:flush_did_change, buf})
      after
        :ok = :sys.resume(server)
      end

      refute Map.has_key?(:sys.get_state(server).pending_changes, buf)
      ref = :erlang.trace_delivered(server)
      assert_receive {:trace_delivered, ^server, ^ref}
      refute_received {:trace, ^server, :send, {:"$gen_cast", _message}, ^full}
      refute_received {:trace, ^server, :send, {:"$gen_cast", _message}, ^incremental}
    end
  end

  describe "restart reconstruction" do
    test "stale ETS entries do not survive SyncServer restart", %{tmp_dir: dir, sync: sync} do
      path = Path.join(dir, "stale.txt")
      buf = start_buffer(sync, content: "hello", file_path: path)
      stale_client = start_client()
      SyncServer.put_clients(buf, [stale_client], sync.table)
      assert SyncServer.clients_for_buffer(buf, sync.table) == [stale_client]

      restart_sync_server(sync)

      assert SyncServer.clients_for_buffer(buf, sync.table) == []
    end

    test "stale pending_changes and monitors do not survive restart", %{tmp_dir: dir, sync: sync} do
      path = Path.join(dir, "pending.txt")
      buf = start_buffer(sync, content: "hello", file_path: path)
      client = start_client()
      SyncServer.put_clients(buf, [client], sync.table)
      _ref = monitor_client_in_sync_server(sync, buf, client)

      :sys.replace_state(sync.name, fn state ->
        %{state | pending_changes: Map.put(state.pending_changes, buf, {1, :full_sync})}
      end)

      restart_sync_server(sync)

      state = :sys.get_state(sync.name)
      assert state.pending_changes == %{}
      assert state.client_monitors == %{}
      assert state.debounce_timers == %{}
    end

    test "edit synchronization works after restart with reattached clients", %{
      tmp_dir: dir,
      sync: sync
    } do
      path = Path.join(dir, "sync-after-restart.txt")
      File.write!(path, "hello")
      buf = start_buffer(sync, file_path: path)
      client = start_client(:incremental)

      restart_sync_server(sync)

      # Reattach the client (simulates what reconstruction does when servers are available)
      attach_clients(sync, buf, [client])

      delta = EditDelta.insertion(0, {0, 0}, "x", {0, 1})

      flush_batch(sync, buf, [
        changed_event(buf, delta, EditSource.user(), 1)
      ])

      assert_receive {:client_cast, ^client,
                      {:did_change_incremental, uri, [{1, {0, 0, 0, 0, "x"}}], ^buf, 1}},
                     1_000

      assert_receive {:client_text, ^client, ^uri, "xhello"}
    end

    test "request_document rejects stale client identity after restart", %{
      tmp_dir: dir,
      sync: sync
    } do
      path = Path.join(dir, "stale-request.txt")
      File.write!(path, "hello")
      buf = start_buffer(sync, file_path: path)
      stale_client = start_client(:full)
      SyncServer.put_clients(buf, [stale_client], sync.table)

      restart_sync_server(sync)

      # The stale client is no longer in the reconstructed ETS
      revision = BufferProcess.version(buf)

      assert {:error, :client_replaced} =
               SyncServer.request_document(
                 buf,
                 stale_client,
                 revision,
                 "textDocument/hover",
                 %{},
                 sync.name
               )
    end
  end

  describe "client monitoring" do
    test "client DOWN removes it while survivors remain", %{tmp_dir: dir, sync: sync} do
      path = Path.join(dir, "monitor.txt")
      File.write!(path, "hello")
      buf = start_buffer(sync, file_path: path)
      doomed = start_client()
      survivor = start_client()
      SyncServer.put_clients(buf, [doomed, survivor], sync.table)
      monitor_ref = monitor_client_in_sync_server(sync, buf, doomed)

      send(sync.name, {:DOWN, monitor_ref, :process, doomed, :killed})
      sync_server(sync)

      assert SyncServer.clients_for_buffer(buf, sync.table) == [survivor]
    end
  end

  defp start_buffer(sync, opts) do
    start_supervised!({BufferProcess, [events_registry: sync.events] ++ opts},
      id: {:buffer, make_ref()}
    )
  end

  # Attaches test clients the way the sync server does: each holds the document opened with the buffer's text.
  defp attach_clients(sync, buf, clients) do
    uri = SyncServer.path_to_uri(BufferProcess.file_path(buf))
    snapshot = BufferProcess.text_snapshot(buf)
    Enum.each(clients, &send(&1, {:open, uri, buf, snapshot}))
    SyncServer.put_clients(buf, clients, sync.table)
  end

  # Flushes the buffer's pending changes and returns the text the client holds after applying what it was sent.
  defp flush_to_client(sync, buf, client) do
    flush_buffer(sync, buf)

    # One flush sends this client one change, which the client process applies and reports here.
    assert_receive {:client_text, ^client, _uri, text}, 1_000
    text
  end

  @spec flush_buffer(map(), pid()) :: term()
  defp flush_buffer(sync, buf) do
    # The buffer publishes its changes after it replies, so wait for it and then for the sync server.
    :sys.get_state(buf)
    :sys.get_state(sync.name)
    send(sync.name, {:flush_did_change, buf})
  end

  # Columns are bytes: the test client negotiates UTF-8 positions.
  defp apply_lsp_change({start_line, start_col, end_line, end_col, inserted}, text) do
    starts = [0 | text |> :binary.matches("\n") |> Enum.map(fn {at, 1} -> at + 1 end)]
    from = Enum.at(starts, start_line) + start_col
    to = Enum.at(starts, end_line) + end_col
    binary_part(text, 0, from) <> inserted <> binary_part(text, to, byte_size(text) - to)
  end

  defp changed_event(buf, delta, source, sequence) do
    %Events.BufferChangedEvent{
      sequence: sequence,
      buffer: buf,
      source: source,
      delta: delta,
      version: sequence
    }
  end

  defp flush_batch(sync, buf, events) do
    :ok = :sys.suspend(sync.name)

    try do
      Enum.each(events, &send(sync.name, {:minga_event, :buffer_changed, &1}))
      send(sync.name, {:flush_did_change, buf})
    after
      :sys.resume(sync.name)
    end
  end

  defp observe_buffer_call(parent, {:in, {:"$gen_call", _from, request}}, _state) do
    send(parent, {:observed_buffer_call, request})
    parent
  end

  defp observe_buffer_call(parent, _event, _state), do: parent

  defp start_client(sync_kind \\ :full, encoding \\ :utf8) do
    parent = self()
    pid = spawn(fn -> client_loop(parent, sync_kind, encoding, %{}) end)
    on_exit(fn -> if Process.alive?(pid), do: Process.exit(pid, :kill) end)
    pid
  end

  defp kill_client(pid) do
    ref = Process.monitor(pid)
    Process.exit(pid, :kill)
    assert_receive {:DOWN, ^ref, :process, ^pid, :killed}
  end

  # Stands in for `Minga.LSP.Client`.
  # It forwards every cast to the test as `{:client_cast, client, message}`.
  # It then applies the change through the client's own guard, `Minga.LSP.Client.OpenDocument`.
  # It reports the text it holds as `{:client_text, client, uri, text}`.
  # A change the real client would skip or refuse leaves the text where it was.
  # So a sync server that relies on a change the client drops fails here too.
  defp client_loop(parent, sync_kind, encoding, documents) do
    receive do
      {:"$gen_call", from, :sync_kind} ->
        GenServer.reply(from, sync_kind)
        client_loop(parent, sync_kind, encoding, documents)

      {:"$gen_call", from, :encoding} ->
        GenServer.reply(from, encoding)
        client_loop(parent, sync_kind, encoding, documents)

      {:"$gen_call", from,
       {:request_document, uri, buffer, snapshot, method, _params, _caller, ref}} ->
        {reply, documents} = admit_request(documents, uri, buffer, snapshot, ref, encoding)

        if match?({:ok, _ref, _context}, reply),
          do: send(parent, {:client_document_request, self(), method, ref})

        GenServer.reply(from, reply)
        client_loop(parent, sync_kind, encoding, documents)

      {:open, uri, buffer, snapshot} ->
        documents =
          Map.put(documents, uri, {OpenDocument.open(uri, buffer, snapshot), snapshot.content})

        client_loop(parent, sync_kind, encoding, documents)

      {:"$gen_cast", message} ->
        send(parent, {:client_cast, self(), message})
        documents = apply_cast(parent, documents, message)
        client_loop(parent, sync_kind, encoding, documents)

      _message ->
        client_loop(parent, sync_kind, encoding, documents)
    end
  end

  defp apply_cast(parent, documents, {:did_change, uri, buffer, snapshot}) do
    update_document(parent, documents, uri, fn doc, text ->
      case OpenDocument.full_change(doc, buffer, snapshot) do
        {:send, doc} -> {doc, snapshot.content}
        :ignore -> {doc, text}
      end
    end)
  end

  defp apply_cast(parent, documents, {:did_change_incremental, uri, changes, buffer, revision}) do
    update_document(parent, documents, uri, fn doc, text ->
      case OpenDocument.incremental_change(doc, buffer, changes, revision) do
        {:send, doc, sent} -> {doc, Enum.reduce(sent, text, &apply_lsp_change/2)}
        :ignore -> {doc, text}
        :gap -> report_gap(parent, uri, {doc, text})
      end
    end)
  end

  defp apply_cast(_parent, documents, _message), do: documents

  # The real client would read the buffer's whole text; the test client keeps its text so the test sees the gap.
  defp report_gap(parent, uri, held) do
    send(parent, {:client_gap, self(), uri})
    held
  end

  defp update_document(parent, documents, uri, fun) do
    case Map.fetch(documents, uri) do
      {:ok, {doc, text}} ->
        {doc, text} = fun.(doc, text)
        send(parent, {:client_text, self(), uri, text})
        Map.put(documents, uri, {doc, text})

      :error ->
        documents
    end
  end

  defp admit_request(documents, uri, buffer, snapshot, ref, encoding) do
    with {:ok, {doc, text}} <- Map.fetch(documents, uri),
         {:ok, doc, text} <- admit_document(doc, text, buffer, snapshot) do
      context = %Minga.LSP.DocumentContext{
        client: self(),
        buffer: buffer,
        uri: uri,
        buffer_revision: doc.buffer_revision,
        buffer_sequence: doc.buffer_sequence,
        lsp_version: doc.version,
        encoding: encoding
      }

      {{:ok, ref, context}, Map.put(documents, uri, {doc, text})}
    else
      :error -> {{:error, :unknown_document}, documents}
      {:error, _reason} = error -> {error, documents}
    end
  end

  defp admit_document(doc, text, buffer, snapshot) do
    case OpenDocument.admit(doc, buffer, snapshot) do
      {:held, doc} ->
        {:ok, doc, text}

      :behind ->
        {:send, doc} = OpenDocument.full_change(doc, buffer, snapshot)
        {:ok, doc, snapshot.content}

      {:error, _reason} = error ->
        error
    end
  end

  defp monitor_client_in_sync_server(sync, buf, client) do
    parent = self()

    :sys.replace_state(sync.name, fn state ->
      ref = Process.monitor(client)
      send(parent, {:sync_server_monitor, ref})
      entry = {buf, client, {:test_server, "/test-root"}}
      %{state | client_monitors: Map.put(state.client_monitors, ref, entry)}
    end)

    assert_receive {:sync_server_monitor, ref}
    ref
  end

  defp start_sync_server(sync) do
    start_supervised!(
      {SyncServer,
       name: sync.name,
       table: sync.table,
       events_registry: sync.events,
       buffer_registry: sync.buffers,
       options_server: sync.options,
       lsp_supervisor: sync.lsp_supervisor},
      id: :sync_server
    )
  end

  defp sync_server(sync) do
    :sys.get_state(sync.name)
    :ok
  end

  # Stops this test's SyncServer, which deletes its ETS table, and starts a fresh one that
  # reconstructs its attachments in init/1.
  defp restart_sync_server(sync) do
    :ok = stop_supervised!(:sync_server)
    start_sync_server(sync)
    sync_server(sync)
  end
end
