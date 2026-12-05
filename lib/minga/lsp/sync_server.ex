defmodule Minga.LSP.SyncServer do
  @moduledoc """
  Manages LSP document synchronization by subscribing to the event bus.

  Owns the mapping of buffer pids to LSP client pids and handles the
  LSP document lifecycle protocol (didOpen, didChange, didSave, didClose)
  independently of the Editor GenServer.

  Maintains an ETS table (`Minga.LSP.SyncServer.Registry`) mapping
  buffer pids to their attached LSP client pids. Consumers like
  `CompletionTrigger` and `LspActions` look up
  clients via `clients_for_buffer/1` (direct ETS read, no GenServer
  call needed).

  Monitors all registered LSP client PIDs. If a client crashes outside
  the event bus path, the `:DOWN` handler removes stale ETS entries so
  they don't accumulate.
  When `Minga.LSP.Supervisor` has already replaced the client for the same server and root, for example after a framing-limit failure, the handler attaches the buffer to the replacement with its current content.

  ## Desired and derived state

  The open buffers in the buffer registry and their filetypes are the desired attachments, except a buffer opened only for Minga's edits (ADR-0012, decision 8), which gets a document only when Minga asks for diagnostics on its file (`open_document/2`).
  The ETS table, client monitors, and debounce timers are derived from them and from the running clients, so a restarted SyncServer rebuilds all three in `init/1`.
  A client that already holds a document reconciles the reopen itself and does not send a second didOpen.

  ## Event subscriptions

  | Event              | Action                                           |
  |--------------------|--------------------------------------------------|
  | `:buffer_opened`   | Detect filetype, start LSP clients, send didOpen; skipped for a buffer opened only for Minga |
  | `:buffer_saved`    | Send didSave to attached clients                   |
  | `:buffer_closed`   | Send didClose, remove tracking                     |
  | `:buffer_changed`  | Debounce and send didChange to attached clients    |
  """

  use GenServer

  alias Minga.Buffer
  alias Minga.Buffer.ChangeLog
  alias Minga.Buffer.EditDelta
  alias Minga.Buffer.TextSnapshot
  alias Minga.Config.Options
  alias Minga.Events
  alias Minga.Events.ToolMissingEvent
  alias Minga.LSP.Client
  alias Minga.LSP.RootDetector
  alias Minga.LSP.ServerRegistry
  alias Minga.LSP.Supervisor, as: LSPSupervisor
  alias Minga.Tool.Recipe.Registry, as: RecipeRegistry

  @registry_table __MODULE__.Registry
  @debounce_ms 150

  @typedoc """
  Accumulated deltas per buffer, newest first, each with the change sequence it advances the buffer to.

  `:full_sync` means a change without a delta invalidated them, so the next flush sends the buffer's whole text.
  """
  @type delta_accumulator :: [{ChangeLog.sequence(), EditDelta.t()}] | :full_sync
  @typep pending_change :: {non_neg_integer(), delta_accumulator()}

  @typedoc "The server name and project root that identify a client across replacements."
  @type client_key :: {atom(), String.t()}

  @typedoc "Internal state."
  @type state :: %{
          debounce_timers: %{pid() => reference()},
          client_monitors: %{
            reference() => {buffer_pid :: pid(), client_pid :: pid(), client_key()}
          },
          pending_tool_buffers: %{String.t() => [pid()]},
          pending_changes: %{pid() => pending_change()},
          pending_sequences: %{pid() => ChangeLog.sequence()},
          events_registry: Events.registry(),
          table: atom(),
          buffer_registry: atom(),
          options_server: GenServer.server(),
          lsp_supervisor: GenServer.server(),
          servers_for: (atom() -> [ServerRegistry.server_config()])
        }

  # ── Client API ─────────────────────────────────────────────────────────

  @doc "Starts the LSP sync server."
  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts \\ []) do
    {name, _opts} = Keyword.pop(opts, :name, __MODULE__)
    GenServer.start_link(__MODULE__, opts, name: name)
  end

  @doc """
  Returns the LSP client pids attached to a buffer.

  Direct ETS read with `:read_concurrency`. Safe to call from any
  process without blocking.
  """
  @spec clients_for_buffer(pid(), atom()) :: [pid()]
  def clients_for_buffer(buffer_pid, table \\ @registry_table) when is_pid(buffer_pid) do
    case :ets.lookup(table, buffer_pid) do
      [{^buffer_pid, clients}] -> clients
      [] -> []
    end
  rescue
    ArgumentError -> []
  end

  @doc "The ETS table name used for buffer-to-client registration."
  @spec registry_table() :: atom()
  def registry_table, do: @registry_table

  @doc "Inserts a buffer-to-clients mapping into the sync registry."
  @spec put_clients(pid(), [pid()], atom()) :: true
  def put_clients(buffer_pid, clients, table \\ @registry_table)
      when is_pid(buffer_pid) and is_list(clients) do
    :ets.insert(table, {buffer_pid, clients})
  end

  @doc "Removes a buffer entry from the sync registry."
  @spec remove_buffer(pid(), atom()) :: true
  def remove_buffer(buffer_pid, table \\ @registry_table) when is_pid(buffer_pid) do
    :ets.delete(table, buffer_pid)
  end

  @doc """
  Reattaches open buffers to their language servers after client restart.

  This clears stale client monitors and ETS entries for the given buffers, then
  runs the same document-open path used for `:buffer_opened` events. It is used
  after system wake, when LSP clients may have been restarted while buffers stay
  open in the editor.
  """
  @spec resync_buffers([pid()], GenServer.server()) :: :ok
  def resync_buffers(buffer_pids, server \\ __MODULE__) when is_list(buffer_pids) do
    GenServer.cast(server, {:resync_buffers, buffer_pids})
  end

  @doc "Retries one captured server and reattaches its open local documents."
  @spec retry_client(client_key(), GenServer.server()) :: :ok
  def retry_client({_name, _root} = key, server \\ __MODULE__),
    do: GenServer.cast(server, {:retry_client, key})

  @doc "Restarts one running client on the same lane as targeted recovery and stop."
  @spec restart_client(client_key(), GenServer.server()) :: :ok
  def restart_client({_name, _root} = key, server \\ __MODULE__),
    do: GenServer.cast(server, {:restart_client, key})

  @doc "Stops captured clients after earlier starts or retries, then publishes their stopped state."
  @spec stop_clients([client_key()], Events.registry(), GenServer.server()) :: :ok
  def stop_clients(keys, events_registry, server \\ __MODULE__) when is_list(keys) do
    GenServer.cast(server, {:stop_clients, keys, events_registry})
  end

  @doc "Confirms a failed instance's recovery only after reattaching its open documents."
  @spec reconcile_recovery(client_key(), reference(), GenServer.server()) :: :ok
  def reconcile_recovery({_name, _root} = key, ref, server \\ __MODULE__) when is_reference(ref),
    do: GenServer.cast(server, {:reconcile_recovery, key, ref})

  @doc """
  Flushes one document's pending synchronization and asks its producing Client to admit an asynchronous request against `expected_revision`.

  The buffer's text is read together with its change sequence. Change events the buffer published before that read can still be queued here; they are flushed to the client after the request, and the client skips them because the text it was sent already contains them.
  """
  @spec request_document(
          pid(),
          pid(),
          non_neg_integer(),
          String.t(),
          map(),
          GenServer.server()
        ) :: {:ok, reference(), Minga.LSP.DocumentContext.t()} | {:error, atom()}
  def request_document(buffer, client, expected_revision, method, params, server \\ __MODULE__)
      when is_pid(buffer) and is_pid(client) and is_integer(expected_revision) and
             expected_revision >= 0 and is_binary(method) and is_map(params) do
    GenServer.call(
      server,
      {:request_document, buffer, client, expected_revision, method, params}
    )
  end

  @doc """
  Opens `buffer`'s document with its language servers if it has none yet, and returns once they are attached.

  A buffer opened only for Minga's edits gets no document when it opens (ADR-0012, decision 8). Minga calls this when it asks for diagnostics on that file. A buffer that already has a document is left as it is.
  """
  @spec open_document(pid(), GenServer.server()) :: :ok
  def open_document(buffer, server \\ __MODULE__) when is_pid(buffer),
    do: GenServer.call(server, {:open_document, buffer})

  # ── GenServer callbacks ────────────────────────────────────────────────

  @impl true
  @spec init(keyword()) :: {:ok, state()}
  def init(opts) do
    table = Keyword.get(opts, :table, @registry_table)

    :ets.new(table, [
      :named_table,
      :public,
      :set,
      read_concurrency: true
    ])

    events_registry = Keyword.get(opts, :events_registry, Events.default_registry())

    Events.subscribe(:buffer_opened, events_registry)
    Events.subscribe(:buffer_saved, events_registry)
    Events.subscribe(:buffer_closed, events_registry)
    Events.subscribe(:buffer_changed, events_registry)
    Events.subscribe(:tool_install_complete, events_registry)
    Events.subscribe(:file_written, events_registry)

    state = %{
      debounce_timers: %{},
      client_monitors: %{},
      pending_tool_buffers: %{},
      pending_changes: %{},
      pending_sequences: %{},
      events_registry: events_registry,
      table: table,
      buffer_registry: Keyword.get(opts, :buffer_registry, Minga.Buffer.Registry),
      options_server: Keyword.get(opts, :options_server, Options),
      lsp_supervisor: Keyword.get(opts, :lsp_supervisor, LSPSupervisor),
      servers_for: Keyword.get(opts, :servers_for, &ServerRegistry.servers_for/1)
    }

    state = reconstruct_attachments(state)

    {:ok, state}
  end

  # Enumerates all open buffers from the Buffer.Registry and re-runs the
  # document-open path for each one, rebuilding the ETS projection with
  # current client identities and monitors. Called during init so a restarted
  # SyncServer reconnects LSP features without the user reopening files.
  @spec reconstruct_attachments(state()) :: state()
  defp reconstruct_attachments(state) do
    state =
      state.buffer_registry
      |> Registry.select([{{:_, :"$1", :_}, [], [:"$1"]}])
      |> Enum.filter(&attachable_after_restart?/1)
      |> Enum.reduce(state, &do_buffer_open(&2, &1))

    count = :ets.info(state.table, :size)

    if count > 0 do
      Minga.Log.info(:lsp, "SyncServer reconstructed #{count} buffer attachment(s) after restart")
    end

    state
  end

  # A buffer opened only for Minga's edits had no document before the restart unless Minga asked for diagnostics,
  # which it asks for again when it needs them.
  @spec attachable_after_restart?(pid()) :: boolean()
  defp attachable_after_restart?(buffer) do
    Process.alive?(buffer) and not Buffer.minga_only?(buffer)
  catch
    :exit, _ -> false
  end

  @impl true
  @spec handle_call(term(), GenServer.from(), state()) :: {:reply, term(), state()}
  def handle_call({:open_document, buffer}, _from, state) do
    if clients_for_buffer(buffer, state.table) == [] do
      {:reply, :ok, do_buffer_open(state, buffer)}
    else
      {:reply, :ok, state}
    end
  end

  def handle_call(
        {:request_document, buffer, client, expected_revision, method, params},
        {response_to, _tag},
        state
      ) do
    state = flush_did_change(state, buffer)

    reply =
      with :ok <- require_attached_client(state, buffer, client),
           %TextSnapshot{file_path: path, version: ^expected_revision} = snapshot
           when is_binary(path) <- safe_text_snapshot(buffer) do
        Client.request_document(
          client,
          path_to_uri(path),
          buffer,
          snapshot,
          method,
          params,
          response_to
        )
      else
        {:error, :client_replaced} = error -> error
        %TextSnapshot{file_path: nil} -> {:error, :unknown_document}
        :stale -> {:error, :stale_document}
        %TextSnapshot{} -> {:error, :stale_document}
      end

    {:reply, reply, state}
  catch
    :exit, _ -> {:reply, {:error, :client_unavailable}, state}
  end

  @spec require_attached_client(state(), pid(), pid()) :: :ok | {:error, :client_replaced}
  defp require_attached_client(state, buffer, client) do
    if client in clients_for_buffer(buffer, state.table),
      do: :ok,
      else: {:error, :client_replaced}
  end

  @impl true
  @spec handle_cast(term(), state()) :: {:noreply, state()}
  def handle_cast({:resync_buffers, buffer_pids}, state) when is_list(buffer_pids) do
    state =
      buffer_pids
      |> Enum.uniq()
      |> Enum.reduce(state, fn buffer_pid, acc -> resync_buffer(acc, buffer_pid) end)

    {:noreply, state}
  end

  def handle_cast({:retry_client, {name, root} = key}, state) do
    documents = recovery_documents(state, key)

    state =
      with %Minga.LSP.ServerConfig{} = config <- recovery_config(documents, name),
           {:ok, client} <-
             LSPSupervisor.ensure_client(state.lsp_supervisor, config, root,
               events_registry: state.events_registry
             ) do
        attach_recovered_documents(state, documents, client, key)
      else
        nil -> report_retry_failure(state, key, :no_config)
        {:error, :not_available} -> report_retry_failure(state, key, :not_available)
        {:error, _reported} -> state
      end

    {:noreply, state}
  end

  def handle_cast({:restart_client, key}, state) do
    state =
      case LSPSupervisor.restart_client(state.lsp_supervisor, key) do
        {:ok, client} ->
          attach_recovered_documents(state, recovery_documents(state, key), client, key)

        {:error, reason} ->
          report_retry_failure(state, key, reason)
      end

    {:noreply, state}
  end

  def handle_cast({:stop_clients, keys, events_registry}, state) do
    Enum.each(keys, fn key ->
      case LSPSupervisor.stop_client(state.lsp_supervisor, key) do
        result when result in [:ok, {:error, :not_found}] ->
          Events.LspStatusEvent.publish(key, :stopped, events_registry)
      end
    end)

    {:noreply, state}
  end

  def handle_cast({:reconcile_recovery, key, ref}, state) do
    case LSPSupervisor.find_client(state.lsp_supervisor, key) do
      {:ok, client} ->
        documents = recovery_documents(state, key)

        state = attach_recovered_documents(state, documents, client, key)

        confirm_recovered_client(state, key, client, ref, documents)
        {:noreply, state}

      :not_found ->
        {:noreply, state}
    end
  end

  def handle_cast(_msg, state), do: {:noreply, state}

  @impl true
  @spec handle_info(term(), state()) :: {:noreply, state()}
  def handle_info(
        {:minga_event, :buffer_changed,
         %Events.BufferChangedEvent{buffer: buf, delta: delta, version: version} = event},
        state
      ) do
    if clients_for_buffer(buf, state.table) == [] do
      {:noreply, state}
    else
      revision = event_revision(buf, version)
      state = accumulate_delta(state, buf, delta, {event.sequence, revision})
      {:noreply, schedule_did_change(state, buf)}
    end
  end

  # A buffer opened only for Minga's edits gets no document until Minga asks for diagnostics (ADR-0012, decision 8).
  def handle_info({:minga_event, :buffer_opened, %Events.BufferEvent{author: author}}, state)
      when author != :you,
      do: {:noreply, state}

  def handle_info(
        {:minga_event, :buffer_opened, %Events.BufferEvent{buffer: buf, path: _path}},
        state
      ) do
    state = do_buffer_open(state, buf)
    {:noreply, state}
  end

  def handle_info({:minga_event, :buffer_saved, %Events.BufferEvent{buffer: buf}}, state) do
    do_buffer_save(state, buf)
    {:noreply, state}
  end

  def handle_info(
        {:minga_event, :file_written,
         %Events.FileWrittenEvent{path: path, change_type: change_type}},
        state
      ) do
    notify_file_watchers(state.lsp_supervisor, path, change_type)
    {:noreply, state}
  end

  def handle_info({:minga_event, :buffer_closed, %Events.BufferClosedEvent{buffer: buf}}, state) do
    state = do_buffer_close(state, buf)
    {:noreply, state}
  end

  def handle_info({:flush_did_change, buffer_pid}, state) do
    state = flush_did_change(state, buffer_pid)
    {:noreply, state}
  end

  # After a tool install completes, re-trigger buffer open for any open buffers
  # that need the newly installed tool. This auto-starts the LSP server.
  def handle_info({:minga_event, :tool_install_complete, %{name: tool_name}}, state) do
    state = retry_buffers_for_tool(state, tool_name)
    {:noreply, state}
  end

  def handle_info({:DOWN, ref, :process, pid, _reason}, state) do
    state = handle_client_down(state, ref, pid)
    {:noreply, state}
  end

  def handle_info(_msg, state), do: {:noreply, state}

  # ── Private: buffer lifecycle ──────────────────────────────────────────

  @spec do_buffer_open(state(), pid()) :: state()
  @spec resync_buffer(state(), pid() | term()) :: state()
  defp resync_buffer(state, buffer_pid) when is_pid(buffer_pid) do
    state = demonitor_clients_for_buffer(state, buffer_pid)
    state = cancel_debounce(state, buffer_pid)

    state = %{
      state
      | pending_changes: Map.delete(state.pending_changes, buffer_pid),
        pending_sequences: Map.delete(state.pending_sequences, buffer_pid)
    }

    :ets.delete(state.table, buffer_pid)
    do_buffer_open(state, buffer_pid)
  end

  defp resync_buffer(state, _buffer_pid), do: state

  defp do_buffer_open(state, buffer_pid) do
    if remote_buffer?(buffer_pid) do
      state
    else
      open_local_buffer(state, buffer_pid)
    end
  end

  @spec open_local_buffer(state(), pid()) :: state()
  defp open_local_buffer(state, buffer_pid) do
    if lsp_auto_start?(state.options_server) do
      do_open_local_buffer(state, buffer_pid)
    else
      state
    end
  end

  @spec do_open_local_buffer(state(), pid()) :: state()
  defp do_open_local_buffer(state, buffer_pid) do
    filetype = Buffer.filetype(buffer_pid)
    file_path = Buffer.file_path(buffer_pid)

    case file_path do
      nil ->
        state

      path ->
        configs = state.servers_for.(filetype)
        open_configured_buffer(state, buffer_pid, path, filetype, configs)
    end
  rescue
    exception ->
      Minga.Log.warning(
        :lsp,
        "LSP buffer open failed: " <> Exception.format(:error, exception, __STACKTRACE__)
      )

      state
  catch
    :exit, reason ->
      Minga.Log.warning(:lsp, "LSP buffer open exited: #{inspect(reason)}")
      state
  end

  @spec open_configured_buffer(state(), pid(), String.t(), atom(), [
          ServerRegistry.server_config()
        ]) ::
          state()
  defp open_configured_buffer(state, _buffer_pid, _path, _filetype, []), do: state

  defp open_configured_buffer(state, buffer_pid, path, filetype, configs) do
    uri = path_to_uri(path)
    snapshot = Buffer.text_snapshot(buffer_pid)
    language_id = to_string(filetype)

    client_opts = [events_registry: state.events_registry]

    results =
      Enum.map(configs, fn config ->
        root = RootDetector.find_root(path, config.root_markers)

        {config, root,
         LSPSupervisor.ensure_client(state.lsp_supervisor, config, root, client_opts)}
      end)

    state = track_missing_tools(state, results, buffer_pid)

    clients =
      for {config, root, {:ok, pid}} <- results, do: {pid, {config.name, root}}

    case clients do
      [] ->
        state

      [_ | _] ->
        # The clients are registered before they open the document.
        # A client publishes each synced document.
        # A subscriber looks up the buffer's clients when that event arrives.
        :ets.insert(state.table, {buffer_pid, Enum.map(clients, &elem(&1, 0))})

        Enum.each(clients, fn {pid, _key} ->
          Client.did_open(pid, uri, language_id, buffer_pid, snapshot)
        end)

        state
        |> demonitor_clients_for_buffer(buffer_pid)
        |> monitor_clients(buffer_pid, clients)
    end
  end

  @spec lsp_auto_start?(GenServer.server()) :: boolean()
  defp lsp_auto_start?(options_server) do
    Options.get(options_server, :lsp_auto_start)
  catch
    :exit, _ -> true
  end

  @spec remote_buffer?(pid()) :: boolean()
  defp remote_buffer?(buffer_pid) do
    case Buffer.storage(buffer_pid) do
      {:remote, _node, _path} -> true
      _ -> false
    end
  catch
    :exit, _ -> false
  end

  @spec do_buffer_save(state(), pid()) :: :ok
  defp do_buffer_save(state, buffer_pid) do
    clients = clients_for_buffer(buffer_pid, state.table)
    notify_clients(clients, buffer_pid, &Client.did_save/2)
  catch
    :exit, _ -> :ok
  end

  @spec do_buffer_close(state(), pid()) :: state()
  defp do_buffer_close(state, buffer_pid) do
    clients = clients_for_buffer(buffer_pid, state.table)
    notify_clients(clients, buffer_pid, &Client.did_close/2)

    :ets.delete(state.table, buffer_pid)
    state = demonitor_clients_for_buffer(state, buffer_pid)

    state = %{
      state
      | pending_changes: Map.delete(state.pending_changes, buffer_pid),
        pending_sequences: Map.delete(state.pending_sequences, buffer_pid)
    }

    cancel_debounce(state, buffer_pid)
  catch
    :exit, _ -> state
  end

  # ── Private: missing tool detection ──────────────────────────────────────

  # Broadcasts :tool_missing for failed configs that have a recipe, and
  # tracks the buffer pid per command so we can retry after install.
  @spec track_missing_tools(state(), [{map(), String.t(), term()}], pid()) :: state()
  defp track_missing_tools(state, results, buffer_pid) do
    results
    |> Enum.filter(&failed_with_recipe?/1)
    |> Enum.reduce(state, fn {config, _root, _result}, acc ->
      Events.broadcast(
        :tool_missing,
        %ToolMissingEvent{command: config.command},
        state.events_registry
      )

      track_buffer_for_command(acc, config.command, buffer_pid)
    end)
  end

  @spec failed_with_recipe?({map(), String.t(), term()}) :: boolean()
  defp failed_with_recipe?({config, _root, {:error, :not_available}}),
    do: RecipeRegistry.for_command(config.command) != nil

  defp failed_with_recipe?(_), do: false

  @spec track_buffer_for_command(state(), String.t(), pid()) :: state()
  defp track_buffer_for_command(state, command, buffer_pid) do
    existing = Map.get(state.pending_tool_buffers, command, [])

    if buffer_pid in existing do
      state
    else
      updated = Map.put(state.pending_tool_buffers, command, [buffer_pid | existing])
      %{state | pending_tool_buffers: updated}
    end
  end

  # Re-trigger buffer open for buffers that were waiting on this tool.
  @spec retry_buffers_for_tool(state(), atom()) :: state()
  defp retry_buffers_for_tool(state, tool_name) do
    recipe = RecipeRegistry.get(tool_name)

    if recipe do
      # Collect all buffer pids that were waiting on any command this tool provides
      {buffer_pids, remaining_pending} =
        Enum.reduce(recipe.provides, {[], state.pending_tool_buffers}, fn cmd, {pids, pending} ->
          {Map.get(pending, cmd, []) ++ pids, Map.delete(pending, cmd)}
        end)

      state = %{state | pending_tool_buffers: remaining_pending}

      buffer_pids
      |> Enum.uniq()
      |> Enum.reduce(state, fn buf_pid, acc ->
        do_buffer_open(acc, buf_pid)
      end)
    else
      state
    end
  end

  # ── Private: client monitoring ─────────────────────────────────────────

  @spec monitor_clients(state(), pid(), [{pid(), client_key()}]) :: state()
  defp monitor_clients(state, buffer_pid, clients) do
    new_monitors =
      Enum.reduce(clients, state.client_monitors, fn {client_pid, client_key}, acc ->
        ref = Process.monitor(client_pid)
        Map.put(acc, ref, {buffer_pid, client_pid, client_key})
      end)

    %{state | client_monitors: new_monitors}
  end

  @spec demonitor_clients_for_buffer(state(), pid()) :: state()
  defp demonitor_clients_for_buffer(state, buffer_pid) do
    {to_remove, to_keep} =
      Map.split_with(state.client_monitors, fn {_ref, {buf_pid, _client_pid, _client_key}} ->
        buf_pid == buffer_pid
      end)

    Enum.each(to_remove, fn {ref, _} ->
      Process.demonitor(ref, [:flush])
    end)

    %{state | client_monitors: to_keep}
  end

  @spec handle_client_down(state(), reference(), pid()) :: state()
  defp handle_client_down(state, ref, client_pid) do
    case Map.pop(state.client_monitors, ref) do
      {nil, _monitors} ->
        state

      {{buffer_pid, ^client_pid, client_key}, remaining_monitors} ->
        state = %{state | client_monitors: remaining_monitors}
        remove_client_from_buffer(state.table, buffer_pid, client_pid)
        reattach_replacement(state, buffer_pid, client_pid, client_key)

      {_other, _monitors} ->
        # ref found but pid mismatch; shouldn't happen, but don't crash
        state
    end
  end

  # The client supervisor restarts a client that stopped abnormally, for example on a framing-limit failure.
  # On one node that restart is normally done before this lookup is served, but Erlang does not guarantee it.
  # A missed replacement leaves the buffer detached until the next open, resync, or SyncServer restart.
  # Only an existing replacement is used, because starting a client here would undo a deliberate client stop.
  @spec reattach_replacement(state(), pid(), pid(), client_key()) :: state()
  defp reattach_replacement(state, buffer_pid, down_client, client_key) do
    case LSPSupervisor.find_client(state.lsp_supervisor, client_key) do
      {:ok, replacement} when replacement != down_client ->
        attach_replacement(state, buffer_pid, replacement, client_key)

      _not_replaced ->
        state
    end
  catch
    :exit, _ -> state
  end

  @spec recovery_config([{pid(), ServerRegistry.server_config()}], atom()) ::
          ServerRegistry.server_config() | nil
  defp recovery_config([{_buffer, config} | _], _name), do: config
  defp recovery_config([], name), do: ServerRegistry.find_config(name)

  @spec recovery_documents(state(), client_key()) :: [{pid(), ServerRegistry.server_config()}]
  defp recovery_documents(state, key) do
    state.buffer_registry
    |> Registry.select([{{:_, :"$1", :_}, [], [:"$1"]}])
    |> Enum.flat_map(fn buffer -> recovery_document(state, buffer, key) end)
  end

  @spec attach_recovered_documents(
          state(),
          [{pid(), ServerRegistry.server_config()}],
          pid(),
          client_key()
        ) :: state()
  defp attach_recovered_documents(state, documents, client, key) do
    Enum.reduce(documents, state, fn {buffer, _config}, acc ->
      attach_recovered_document(acc, buffer, client, key)
    end)
  end

  @spec confirm_recovered_client(
          state(),
          client_key(),
          pid(),
          reference(),
          [{pid(), ServerRegistry.server_config()}]
        ) :: :ok
  defp confirm_recovered_client(state, key, client, ref, documents) do
    # The status call follows every didOpen cast from this process, so queued opens have been written before we confirm.
    attached? =
      Enum.all?(documents, fn {buffer, _config} ->
        not Process.alive?(buffer) or client in clients_for_buffer(buffer, state.table)
      end)

    if attached? and Client.status(client) == :ready do
      Events.LspStatusEvent.publish(key, :ready, state.events_registry, nil, ref)
    end

    :ok
  catch
    :exit, _ -> :ok
  end

  @spec recovery_document(state(), pid(), client_key()) :: [
          {pid(), ServerRegistry.server_config()}
        ]
  defp recovery_document(state, buffer, {name, root}) do
    with path when is_binary(path) <- safe_file_path(buffer),
         false <- remote_buffer?(buffer),
         %Minga.LSP.ServerConfig{} = config <-
           Enum.find(state.servers_for.(Buffer.filetype(buffer)), &(&1.name == name)),
         ^root <- RootDetector.find_root(path, config.root_markers) do
      [{buffer, config}]
    else
      _not_configured -> []
    end
  catch
    :exit, _ -> []
  end

  @spec attach_recovered_document(state(), pid(), pid(), client_key()) :: state()
  defp attach_recovered_document(state, buffer, client, key) do
    attach_replacement(state, buffer, client, key)
  catch
    :exit, _ -> state
  end

  @spec report_retry_failure(state(), client_key(), term()) :: state()
  defp report_retry_failure(state, key, reason) do
    Events.LspStatusEvent.publish(key, :crashed, state.events_registry, {:start_failed, reason})
    state
  end

  @spec attach_replacement(state(), pid(), pid(), client_key()) :: state()
  defp attach_replacement(state, buffer_pid, replacement, client_key) do
    clients = clients_for_buffer(buffer_pid, state.table)

    if replacement in clients do
      state
    else
      open_for_replacement(state, buffer_pid, clients, replacement, client_key)
    end
  end

  @spec open_for_replacement(state(), pid(), [pid()], pid(), client_key()) :: state()
  defp open_for_replacement(state, buffer_pid, clients, replacement, client_key) do
    case Buffer.file_path(buffer_pid) do
      nil ->
        state

      path ->
        # The snapshot already contains queued edits, so they must not reach the replacement again.
        # Flushing first still delivers them to surviving clients and leaves an empty queue.
        state = state |> cancel_debounce(buffer_pid) |> flush_did_change(buffer_pid)
        language_id = buffer_pid |> Buffer.filetype() |> to_string()
        snapshot = Buffer.text_snapshot(buffer_pid)
        uri = path_to_uri(path)
        # Registered before the open, which the replacement publishes as a synced document.
        :ets.insert(state.table, {buffer_pid, clients ++ [replacement]})
        Client.did_open(replacement, uri, language_id, buffer_pid, snapshot)
        monitor_clients(state, buffer_pid, [{replacement, client_key}])
    end
  end

  @spec remove_client_from_buffer(atom(), pid(), pid()) :: :ok
  defp remove_client_from_buffer(table, buffer_pid, client_pid) do
    case :ets.lookup(table, buffer_pid) do
      [{^buffer_pid, clients}] ->
        remaining = List.delete(clients, client_pid)

        case remaining do
          [] -> :ets.delete(table, buffer_pid)
          _ -> :ets.insert(table, {buffer_pid, remaining})
        end

        :ok

      [] ->
        :ok
    end
  end

  # ── Private: didChange debouncing ──────────────────────────────────────

  @spec schedule_did_change(state(), pid()) :: state()
  defp schedule_did_change(state, buffer_pid) do
    clients = clients_for_buffer(buffer_pid, state.table)

    case clients do
      [] ->
        state

      _ ->
        state = cancel_debounce(state, buffer_pid)

        timer =
          Process.send_after(
            self(),
            {:flush_did_change, buffer_pid},
            @debounce_ms
          )

        %{state | debounce_timers: Map.put(state.debounce_timers, buffer_pid, timer)}
    end
  end

  @spec flush_did_change(state(), pid()) :: state()
  defp flush_did_change(state, buffer_pid) do
    {change, pending_changes} = Map.pop(state.pending_changes, buffer_pid)

    case change do
      nil ->
        :ok

      {revision, deltas} ->
        clients = clients_for_buffer(buffer_pid, state.table)
        notify_clients_change(clients, buffer_pid, ordered_deltas(deltas), revision)
    end

    %{
      state
      | debounce_timers: Map.delete(state.debounce_timers, buffer_pid),
        pending_changes: pending_changes
    }
  end

  @spec cancel_debounce(state(), pid()) :: state()
  defp cancel_debounce(state, buffer_pid) do
    case Map.get(state.debounce_timers, buffer_pid) do
      nil ->
        state

      timer ->
        Process.cancel_timer(timer)
        %{state | debounce_timers: Map.delete(state.debounce_timers, buffer_pid)}
    end
  end

  # ── Private: delta accumulation ──────────────────────────────────────

  # Accumulates a delta for a buffer with the change sequence it advances the buffer to.
  # A nil delta (a bulk operation) marks the buffer as needing full sync by setting the value to :full_sync.
  #
  # A change is stale when its change sequence is not newer than the last one accumulated. The sequence only
  # grows. The revision does not: an undo can return the buffer to an earlier version, and its change is as new as
  # any other.
  # The client compares each delta's sequence with the text it already holds.
  # So a delta flushed here after a request sent the whole text is skipped there.
  @spec accumulate_delta(
          state(),
          pid(),
          EditDelta.t() | nil,
          {ChangeLog.sequence(), non_neg_integer()}
        ) :: state()
  defp accumulate_delta(state, buffer_pid, delta, {sequence, revision}) do
    pending = Map.get(state.pending_changes, buffer_pid)

    case state.pending_sequences do
      %{^buffer_pid => accumulated} when pending != nil and sequence <= accumulated ->
        state

      sequences ->
        change = {revision, accumulate_deltas(pending, delta, sequence)}

        %{
          state
          | pending_changes: Map.put(state.pending_changes, buffer_pid, change),
            pending_sequences: Map.put(sequences, buffer_pid, sequence)
        }
    end
  end

  @spec accumulate_deltas(pending_change() | nil, EditDelta.t() | nil, ChangeLog.sequence()) ::
          delta_accumulator()
  defp accumulate_deltas(_previous, nil, _sequence), do: :full_sync
  defp accumulate_deltas({_revision, :full_sync}, _delta, _sequence), do: :full_sync
  defp accumulate_deltas({_revision, deltas}, delta, sequence), do: [{sequence, delta} | deltas]
  defp accumulate_deltas(nil, delta, sequence), do: [{sequence, delta}]

  @spec ordered_deltas(delta_accumulator()) :: [{ChangeLog.sequence(), EditDelta.t()}]
  defp ordered_deltas(:full_sync), do: []
  defp ordered_deltas(deltas), do: Enum.reverse(deltas)

  # ── Private: file watcher notifications ───────────────────────────────

  @spec notify_file_watchers(
          GenServer.server(),
          String.t(),
          Minga.Events.FileWrittenEvent.change_type()
        ) :: :ok
  defp notify_file_watchers(lsp_supervisor, path, change_type) do
    changes = [{path, change_type}]

    lsp_supervisor
    |> LSPSupervisor.all_clients()
    |> Enum.each(fn client_pid ->
      try do
        Client.notify_file_changes(client_pid, changes)
      catch
        :exit, _ -> :ok
      end
    end)
  end

  # ── Private: LSP notification helpers ──────────────────────────────────

  @spec notify_clients([pid()], pid(), (pid(), String.t() -> :ok)) :: :ok
  defp notify_clients([], _buffer_pid, _fun), do: :ok

  defp notify_clients(clients, buffer_pid, fun) do
    uri = buffer_uri(buffer_pid)
    if uri, do: send_to_alive_clients(clients, fn c -> fun.(c, uri) end)
    :ok
  end

  # Full-sync clients share the first successful text snapshot per buffer flush.
  # Failed reads remain uncached so later clients can retry.
  @typep change_notification :: %{
           uri: String.t(),
           buffer: pid(),
           deltas: [{ChangeLog.sequence(), EditDelta.t()}],
           revision: non_neg_integer(),
           snapshot: TextSnapshot.t() | nil
         }

  @spec notify_clients_change(
          [pid()],
          pid(),
          [{ChangeLog.sequence(), EditDelta.t()}],
          non_neg_integer()
        ) :: :ok
  defp notify_clients_change([], _buffer_pid, _deltas, _revision), do: :ok

  defp notify_clients_change(clients, buffer_pid, deltas, revision) do
    with uri when is_binary(uri) <- buffer_uri(buffer_pid) do
      notification = %{
        uri: uri,
        buffer: buffer_pid,
        deltas: deltas,
        revision: revision,
        snapshot: nil
      }

      Enum.reduce(clients, notification, &send_change/2)
    end

    :ok
  catch
    :exit, _ -> :ok
  end

  # Send incremental changes when supported and deltas are available; otherwise fall back to full sync.
  # An exit skips only this client and keeps the notification unchanged, like `send_to_alive_clients/2`.
  @spec send_change(pid(), change_notification()) :: change_notification()
  defp send_change(client, notification) do
    sync_kind =
      try do
        Client.sync_kind(client)
      catch
        :exit, _ -> :full
      end

    encoding =
      try do
        Client.encoding(client)
      catch
        :exit, _ -> :unknown
      end

    case {sync_kind, encoding, notification.deltas} do
      {:incremental, :utf8, [_ | _] = deltas} ->
        changes =
          Enum.map(deltas, fn {sequence, delta} -> {sequence, delta_to_lsp_change(delta)} end)

        Client.did_change_incremental(
          client,
          notification.uri,
          changes,
          notification.buffer,
          notification.revision
        )

        notification

      _ ->
        notification = acquire_change_snapshot(notification)
        Client.did_change(client, notification.uri, notification.buffer, notification.snapshot)
        notification
    end
  catch
    :exit, _ -> notification
  end

  # A read that exits leaves the snapshot unset, so the next full-sync client retries the read.
  @spec acquire_change_snapshot(change_notification()) :: change_notification()
  defp acquire_change_snapshot(%{snapshot: nil} = notification) do
    %{notification | snapshot: Buffer.text_snapshot(notification.buffer)}
  end

  defp acquire_change_snapshot(notification), do: notification

  @spec delta_to_lsp_change(EditDelta.t()) ::
          {non_neg_integer(), non_neg_integer(), non_neg_integer(), non_neg_integer(), String.t()}
  defp delta_to_lsp_change(delta) do
    {sl, sc} = delta.start_position
    {el, ec} = delta.old_end_position
    {sl, sc, el, ec, delta.inserted_text}
  end

  @doc """
  Returns the document URI language servers know `buffer_pid` by, or `nil` for a buffer without a file.

  The URI is built from the name the buffer was opened with, so a buffer opened through a symlink is known by the link path, not the path the link names. Every request about an open buffer must use this URI.
  """
  @spec buffer_uri(pid()) :: String.t() | nil
  def buffer_uri(buffer_pid) when is_pid(buffer_pid) do
    case Buffer.file_path(buffer_pid) do
      nil -> nil
      path -> path_to_uri(path)
    end
  end

  @spec event_revision(pid(), non_neg_integer() | nil) :: non_neg_integer()
  defp event_revision(_buffer_pid, version) when is_integer(version) and version >= 0, do: version
  defp event_revision(buffer_pid, _version), do: Buffer.version(buffer_pid)

  @spec safe_file_path(pid()) :: String.t() | nil
  defp safe_file_path(buffer) do
    Buffer.file_path(buffer)
  catch
    :exit, _ -> nil
  end

  @spec safe_text_snapshot(pid()) :: TextSnapshot.t() | :stale
  defp safe_text_snapshot(buffer) do
    Buffer.text_snapshot(buffer)
  catch
    :exit, _ -> :stale
  end

  @spec send_to_alive_clients([pid()], (pid() -> term())) :: :ok
  defp send_to_alive_clients(clients, fun) do
    Enum.each(clients, fn client ->
      try do
        fun.(client)
      catch
        :exit, _ -> :ok
      end
    end)
  end

  @doc """
  Converts a file system path to a `file://` URI.
  """
  @spec path_to_uri(String.t()) :: String.t()
  def path_to_uri(path) when is_binary(path) do
    # Preserve path separators and legal path characters, never a literal percent escape, query or fragment.
    encoded =
      URI.encode(Path.expand(path), &(URI.char_unreserved?(&1) or &1 in ~c"/:@!$&'()*+,;="))

    "file://" <> encoded
  end

  @doc """
  Converts a `file://` URI back to a file system path.
  """
  @spec uri_to_path(String.t()) :: String.t()
  def uri_to_path("file://" <> path), do: URI.decode(path)
  def uri_to_path(uri), do: uri
end
