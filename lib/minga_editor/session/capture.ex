defmodule MingaEditor.Session.Capture do
  @moduledoc """
  Builds a `Minga.Session.Snapshot` from editor state: what the window holds right now.

  File leaves keep cursor and scroll. Conversation leaves retain session
  identity and their optional launcher in the saved layout. Scratch, child
  peeks and Home are not restorable leaves.
  """

  alias Minga.Buffer
  alias Minga.Session.BufferEntry
  alias Minga.Session.Layout
  alias Minga.Session.Pane
  alias Minga.Session.Snapshot
  alias MingaEditor.Handlers.BufferRegistry
  alias MingaEditor.State, as: EditorState
  alias MingaEditor.State.Buffers
  alias MingaEditor.State.{Conversation, Conversations}
  alias MingaEditor.State.Tab
  alias MingaEditor.State.TabBar
  alias MingaEditor.State.Windows
  alias MingaEditor.Window

  @doc "Captures the editor's restorable window state."
  @spec snapshot(EditorState.t()) :: Snapshot.t()
  def snapshot(%EditorState{workspace: workspace} = state) do
    inventory = BufferRegistry.buffer_inventory(state)
    paths = buffer_paths(inventory)
    {windows, active_buffer} = presented(state)
    indices = saved_pane_indices(windows, paths, state)
    layout = layout(windows, paths, state, indices)

    %Snapshot{
      version: Snapshot.current_version(),
      project_root: MingaEditor.Session.State.project_root(workspace),
      buffers: inventory |> Enum.map(&entry(&1, paths)) |> Enum.reject(&is_nil/1),
      active_file: Map.get(paths, active_buffer),
      layout: layout,
      active_pane: Map.get(indices, windows.active, 0),
      pins: MingaEditor.State.Pins.paths(EditorState.pins(state)),
      clean_shutdown: false
    }
  end

  # While the project home shows, the tab that stepped aside for it holds the windows to restore.
  @spec presented(EditorState.t()) :: {MingaEditor.State.Windows.t(), pid() | nil}
  defp presented(%EditorState{workspace: workspace} = state) do
    case home_from(state) do
      %Tab{context: %{windows: %Windows{} = windows, buffers: %Buffers{active: active}}} ->
        {windows, active}

      _live ->
        {workspace.windows, workspace.buffers.active}
    end
  end

  @spec home_from(EditorState.t()) :: Tab.t() | nil
  defp home_from(%EditorState{shell_runtime: %{state: %{tab_bar: %TabBar{} = tab_bar}}}),
    do: TabBar.stepped_aside(tab_bar)

  defp home_from(_state), do: nil

  @spec buffer_paths([pid()]) :: %{pid() => String.t()}
  defp buffer_paths(pids) do
    for pid <- pids, path = Buffer.file_path(pid), is_binary(path), into: %{}, do: {pid, path}
  end

  @spec entry(pid(), %{pid() => String.t()}) :: BufferEntry.t() | nil
  defp entry(pid, paths) do
    case Map.fetch(paths, pid) do
      {:ok, path} ->
        {line, col} = cursor(pid)
        %BufferEntry{file: path, cursor_line: line, cursor_col: col}

      :error ->
        nil
    end
  end

  @spec layout(Windows.t(), %{pid() => String.t()}, EditorState.t(), map()) :: Layout.t() | nil
  defp layout(%{tree: nil}, _paths, _state, _indices), do: nil

  defp layout(%{tree: tree, map: map, active: active}, paths, state, indices) do
    Layout.build(tree, fn id ->
      window = Map.get(map, id)

      launcher =
        with %Window{launched_from: source} when is_integer(source) <- window,
             %Window{content: {:buffer, _}, popup_meta: nil} <- Map.get(map, source) do
          Map.get(indices, source)
        else
          _unsaved -> nil
        end

      pane(window, paths, id == active, state, launcher)
    end)
  end

  @spec pane(
          Window.t() | nil,
          %{pid() => String.t()},
          boolean(),
          EditorState.t(),
          non_neg_integer() | nil
        ) :: Pane.t() | nil
  defp pane(%Window{content: {:agent_chat, id}}, _paths, _active?, state, launcher)
       when is_binary(id) do
    case Conversations.fetch(state, id) do
      {:ok, %Conversation{remote_session: %{server_name: server, last_seen_event_id: cursor}}} ->
        %Pane{
          session_id: id,
          server_name: server,
          last_seen_event_id: cursor,
          launcher_pane: launcher
        }

      {:ok, %Conversation{}} ->
        %Pane{session_id: id, launcher_pane: launcher}

      :error ->
        nil
    end
  end

  defp pane(window, paths, active?, _state, _launcher) do
    case file_path(window, paths) do
      nil ->
        nil

      path ->
        {line, col} = pane_cursor(window, active?)
        %Pane{file: path, cursor_line: line, cursor_col: col, top: window.viewport.top}
    end
  end

  @spec file_path(Window.t() | nil, %{pid() => String.t()}) :: String.t() | nil
  defp file_path(%Window{content: {:buffer, pid}}, paths), do: Map.get(paths, pid)
  defp file_path(_window, _paths), do: nil

  # The focused window's cursor lives in its buffer; other windows keep their own.
  @spec pane_cursor(Window.t(), boolean()) :: {non_neg_integer(), non_neg_integer()}
  defp pane_cursor(%Window{content: {:buffer, pid}}, true), do: cursor(pid)
  defp pane_cursor(%Window{cursor: cursor}, false), do: cursor

  # Indices refer to the saved leaves, not transient windows omitted by Layout.build/2.
  @spec saved_pane_indices(Windows.t(), %{pid() => String.t()}, EditorState.t()) ::
          %{Window.id() => non_neg_integer()}
  defp saved_pane_indices(%{tree: nil}, _paths, _state), do: %{}

  defp saved_pane_indices(%{tree: tree, map: map}, paths, state) do
    tree
    |> MingaEditor.WindowTree.leaves()
    |> Enum.filter(fn id ->
      case Map.get(map, id) do
        %Window{content: {:agent_chat, session_id}} ->
          match?({:ok, _}, Conversations.fetch(state, session_id))

        window ->
          file_path(window, paths) != nil
      end
    end)
    |> Enum.with_index()
    |> Map.new()
  end

  @spec cursor(pid()) :: {non_neg_integer(), non_neg_integer()}
  defp cursor(pid) do
    Buffer.cursor(pid)
  catch
    # Race window: the buffer may exit between listing and this call.
    :exit, _ -> {0, 0}
  end
end
