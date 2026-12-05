defmodule MingaEditor.Commands.Lsp do
  @moduledoc """
  LSP management commands: info, restart, stop, start.

  Provides user-facing commands for inspecting and controlling
  language server instances attached to the current buffer.
  """

  use MingaEditor.Commands.Provider

  alias Minga.Buffer
  alias MingaEditor.HoverPopup
  alias MingaEditor.LspActions
  alias MingaEditor.PickerUI
  alias MingaEditor.Shell.Traditional.CodeHoverWorkflow
  alias MingaEditor.Shell.Traditional.NoticeWorkflow
  alias MingaEditor.State, as: EditorState
  alias MingaEditor.State.LSP, as: LSPState
  alias Minga.LSP.Client
  alias Minga.LSP.RootDetector
  alias Minga.LSP.ServerRegistry
  alias Minga.LSP.Supervisor, as: LSPSupervisor
  alias Minga.LSP.SyncServer
  alias Minga.Tool.Manager, as: ToolManager
  alias Minga.Tool.Recipe
  alias Minga.Tool.Recipe.Registry, as: RecipeRegistry
  alias MingaEditor.UI.Picker.LspRecoverySource
  alias MingaEditor.UI.Picker.WorkspaceSymbolSource

  @type state :: EditorState.t()

  @command_specs [
    {:lsp_info, "Show LSP server status", false},
    {:lsp_restart, "Restart LSP server", false},
    {:lsp_stop, "Stop LSP server", true},
    {:lsp_start, "Start LSP server", true}
  ]

  @doc "Shows LSP server status in the minibuffer."
  @spec execute(state(), :lsp_info | :lsp_restart | :lsp_stop | :lsp_start) :: state()
  def execute(state, :lsp_info) do
    case LSPState.failed_servers(state.lsp) do
      [] ->
        case LSPSupervisor.all_clients() do
          [] -> NoticeWorkflow.publish(state, "No language servers running")
          clients -> show_info(state, build_lsp_info_markdown(clients))
        end

      failures ->
        show_info(state, build_failure_markdown(failures))
    end
  end

  def execute(state, :lsp_restart) do
    failed =
      for {{name, "file://" <> _ = uri}, _reason} <- LSPState.failed_servers(state.lsp),
          do: {name, SyncServer.uri_to_path(uri)}

    case failed do
      [] -> restart_active_clients(state)
      [key] -> recover(state, key)
      [_ | _] -> restart_failed_client(state, failed)
    end
  end

  def execute(%{workspace: %{buffers: %{active: nil}}} = state, :lsp_stop) do
    MingaEditor.Shell.Traditional.NoticeWorkflow.publish(state, "No active buffer")
  end

  def execute(state, :lsp_stop) do
    keys = Enum.uniq(client_keys_for_active(state) ++ configured_active_keys(state))

    case keys do
      [] ->
        MingaEditor.Shell.Traditional.NoticeWorkflow.publish(
          state,
          "No LSP server for this buffer"
        )

      client_keys ->
        SyncServer.stop_clients(client_keys, state.extension_surfaces.events_registry)
        NoticeWorkflow.publish(state, "Stopping #{server_names(client_keys)}")
    end
  end

  def execute(%{workspace: %{buffers: %{active: nil}}} = state, :lsp_start) do
    MingaEditor.Shell.Traditional.NoticeWorkflow.publish(state, "No active buffer")
  end

  def execute(state, :lsp_start) do
    buf = state.workspace.buffers.active
    filetype = Buffer.filetype(buf)
    configs = ServerRegistry.available_servers_for(filetype)

    case configs do
      [] ->
        MingaEditor.Shell.Traditional.NoticeWorkflow.publish(
          state,
          "No LSP server available for #{filetype}"
        )

      configs ->
        start_clients_for_document(state, buf, configs)
    end
  end

  @doc "Retries only the failed instance offered to the user."
  @spec recover(state(), {atom(), String.t()}) :: state()
  def recover(state, {name, root} = key) do
    instance = {name, SyncServer.path_to_uri(root)}

    if LSPState.failed_server?(state.lsp, instance) do
      SyncServer.retry_client(key)
      NoticeWorkflow.publish(state, "Restart requested for #{name}")
    else
      state
    end
  end

  @spec restart_failed_client(state(), [{atom(), String.t()}]) :: state()
  defp restart_failed_client(state, failed) do
    case active_failed_keys(state) do
      [key] -> recover(state, key)
      _ambiguous -> PickerUI.open(state, LspRecoverySource, %{instances: Enum.sort(failed)})
    end
  end

  @spec restart_active_clients(state()) :: state()
  defp restart_active_clients(%{workspace: %{buffers: %{active: nil}}} = state) do
    NoticeWorkflow.publish(state, "No active buffer")
  end

  defp restart_active_clients(state) do
    case client_keys_for_active(state) do
      [] ->
        NoticeWorkflow.publish(state, "No LSP server for this buffer")

      client_keys ->
        Enum.each(client_keys, &SyncServer.restart_client/1)
        NoticeWorkflow.publish(state, "Restarting #{server_names(client_keys)}")
    end
  end

  @spec start_clients_for_document(state(), pid(), [ServerRegistry.server_config()]) :: state()
  defp start_clients_for_document(state, buffer, configs) do
    case local_file_path(buffer) do
      nil ->
        NoticeWorkflow.publish(state, "No local file for a language server")

      path ->
        keys = configured_client_keys(path, configs)
        Enum.each(keys, &SyncServer.retry_client/1)
        NoticeWorkflow.publish(state, "Starting #{server_names(keys)}")
    end
  end

  @spec client_keys_for_active(state()) :: [{atom(), String.t()}]
  defp client_keys_for_active(%{workspace: %{buffers: %{active: buf}}}) do
    buf
    |> SyncServer.clients_for_buffer()
    |> Enum.flat_map(&client_key/1)
  end

  @spec active_failed_keys(state()) :: [{atom(), String.t()}]
  defp active_failed_keys(%{lsp: %{status: :error}} = state) do
    state
    |> configured_active_keys()
    |> Enum.filter(fn {name, root} ->
      LSPState.failed_server?(state.lsp, {name, SyncServer.path_to_uri(root)})
    end)
  end

  defp active_failed_keys(_state), do: []

  @spec configured_active_keys(state()) :: [{atom(), String.t()}]
  defp configured_active_keys(%{workspace: %{buffers: %{active: buffer}}})
       when is_pid(buffer) do
    case local_file_path(buffer) do
      nil -> []
      path -> configured_client_keys(path, ServerRegistry.servers_for(Buffer.filetype(buffer)))
    end
  end

  defp configured_active_keys(_state), do: []

  @spec local_file_path(pid()) :: String.t() | nil
  defp local_file_path(buffer) do
    if Buffer.storage(buffer) == :local, do: Buffer.file_path(buffer)
  end

  @spec configured_client_keys(String.t(), [ServerRegistry.server_config()]) ::
          [{atom(), String.t()}]
  defp configured_client_keys(path, configs) do
    for config <- configs, do: {config.name, RootDetector.find_root(path, config.root_markers)}
  end

  @spec client_key(pid()) :: [{atom(), String.t()}]
  defp client_key(pid) do
    [Client.server_key(pid)]
  catch
    :exit, _ -> []
  end

  @spec server_names([{atom(), String.t()}]) :: String.t()
  defp server_names(keys),
    do: Enum.map_join(keys, ", ", fn {name, _root} -> Atom.to_string(name) end)

  @spec build_lsp_info_markdown([pid()]) :: String.t()
  defp build_lsp_info_markdown(clients) do
    header = "# LSP Servers\n\n"

    rows =
      Enum.map_join(clients, "\n\n", fn pid ->
        info = gather_client_info(pid)
        tool_info = tool_info_for_server(info.name)

        """
        **#{info.name}** `#{info.status}`
        - Root: `#{info.root}`
        - Encoding: #{info.encoding}
        - Uptime: #{info.uptime}#{tool_info}\
        """
      end)

    header <> rows
  end

  @spec build_failure_markdown([{LSPState.server_instance(), term()}]) :: String.t()
  defp build_failure_markdown(failures) do
    rows =
      failures
      |> Enum.sort()
      |> Enum.map_join("\n\n", fn {{name, uri}, reason} ->
        root = if uri, do: SyncServer.uri_to_path(uri), else: "Unknown"
        detail = inspect(reason, limit: 4, printable_limit: 160)
        "**#{name}** `failed`\n- Root: `#{root}`\n- Failure: `#{detail}`"
      end)

    "# LSP Servers\n\n" <> rows
  end

  @spec show_info(state(), String.t()) :: state()
  defp show_info(state, markdown) do
    vp = state.frontend.terminal_viewport

    popup =
      MingaEditor.HoverPopup.Builder.new(markdown, div(vp.rows, 2), div(vp.cols, 4),
        theme: state.appearance.theme
      )

    MingaEditor.Shell.Traditional.HoverPopupWorkflow.show(state, HoverPopup.focus(popup))
  end

  # Returns a markdown snippet with tool manager info for a server,
  # or empty string if the server isn't managed by Minga.
  @spec tool_info_for_server(atom()) :: String.t()
  defp tool_info_for_server(server_name) do
    command = Atom.to_string(server_name)

    case RecipeRegistry.for_command(command) do
      nil -> ""
      recipe -> format_tool_info(recipe)
    end
  end

  @spec format_tool_info(Recipe.t()) :: String.t()
  defp format_tool_info(recipe) do
    case ToolManager.get_installation(recipe.name) do
      nil ->
        "\n- Tool: not managed (system install)"

      inst ->
        update_info = check_update_info(recipe, inst.version)
        "\n- Tool: managed by Minga (v#{inst.version})#{update_info}"
    end
  end

  # Returns cached update info from the last Tool Manager update check.
  # Reads the Manager's ETS cache directly; the Editor never waits for a registry.
  @spec check_update_info(Recipe.t(), String.t()) :: String.t()
  defp check_update_info(recipe, installed_version) do
    case ToolManager.available_update(recipe.name) do
      {^installed_version, latest} -> ", update available: v#{latest}"
      _no_update -> ""
    end
  end

  @spec gather_client_info(pid()) :: map()
  defp gather_client_info(pid) do
    name = Client.server_name(pid)
    status = Client.status(pid)
    encoding = Client.encoding(pid)
    root = Client.root_path(pid)
    uptime = pid |> Client.started_at() |> format_uptime()
    %{name: name, status: status, encoding: encoding, root: root, uptime: uptime}
  catch
    :exit, _ -> %{name: "unknown", status: :dead, encoding: "?", root: "?", uptime: "?"}
  end

  @spec format_uptime(integer() | nil) :: String.t()
  defp format_uptime(nil), do: "unknown"

  defp format_uptime(started_at) do
    (System.monotonic_time(:second) - started_at) |> format_elapsed()
  end

  @spec format_elapsed(integer()) :: String.t()
  defp format_elapsed(s) when s < 60, do: "#{s}s"
  defp format_elapsed(s) when s < 3600, do: "#{div(s, 60)}m #{rem(s, 60)}s"
  defp format_elapsed(s), do: "#{div(s, 3600)}h #{div(rem(s, 3600), 60)}m"

  commands(@command_specs)

  command(:goto_definition, "Go to definition",
    requires_buffer: true,
    execute: &LspActions.goto_definition/1
  )

  command(:hover, "Hover documentation",
    requires_buffer: true,
    execute: &CodeHoverWorkflow.open_cursor/1
  )

  command(:peek_definition, "Peek definition",
    requires_buffer: true,
    execute: &LspActions.peek_definition/1
  )

  command(:find_references, "Find all references",
    requires_buffer: true,
    execute: &LspActions.find_references/1
  )

  command(:code_action, "Code actions", requires_buffer: true, execute: &LspActions.code_action/1)

  command(:rename_symbol, "Rename symbol",
    requires_buffer: true,
    execute: &LspActions.prepare_rename/1
  )

  command(:goto_type_definition, "Go to type definition",
    requires_buffer: true,
    execute: &LspActions.goto_type_definition/1
  )

  command(:goto_implementation, "Go to implementation",
    requires_buffer: true,
    execute: &LspActions.goto_implementation/1
  )

  command(:document_symbols, "Document symbols",
    requires_buffer: true,
    execute: &MingaEditor.UI.Picker.SymbolSource.open/1
  )

  command(:selection_expand, "Smart selection expand",
    requires_buffer: true,
    execute: &LspActions.selection_expand/1
  )

  command(:selection_shrink, "Smart selection shrink",
    requires_buffer: true,
    execute: &LspActions.selection_shrink/1
  )

  command(:call_hierarchy, "Call hierarchy (incoming)",
    requires_buffer: true,
    execute: &LspActions.prepare_call_hierarchy/1
  )

  command(:call_hierarchy_outgoing, "Call hierarchy (outgoing)",
    requires_buffer: true,
    execute: &LspActions.prepare_outgoing_call_hierarchy/1
  )

  command(:workspace_symbols, "Search workspace symbols",
    requires_buffer: true,
    execute: fn state -> PickerUI.open(state, WorkspaceSymbolSource) end
  )
end
