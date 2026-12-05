defmodule MingaEditor.Session.State do
  @moduledoc """
  Core editing context that exists regardless of presentation.

  A workspace is the editing state that gets saved/restored when
  switching tabs. It works identically whether rendered as a tab in
  the traditional editor, an extension shell surface, or running headless
  without any UI.

  This struct formalizes the `@per_tab_fields` boundary from
  `MingaEditor.State`: every field here is snapshotted per tab and
  restored on tab switch.
  """

  alias Minga.Buffer.Cursor
  alias Minga.Mode.SearchState
  alias MingaEditor.Agent.QueueSurface
  alias MingaEditor.Agent.UIState
  alias MingaEditor.Renderer.WindowObservation
  alias MingaEditor.FeatureState
  alias MingaEditor.Session.HoverObservation
  alias MingaEditor.State.Buffers
  alias MingaEditor.State.FileTree, as: FileTreeState
  alias MingaEditor.State.Mouse
  alias MingaEditor.State.Search
  alias MingaEditor.State.Tab.Context, as: TabContext
  alias MingaEditor.State.Windows
  alias MingaEditor.Viewport
  alias MingaEditor.VimState
  alias Minga.Keymap.Scope

  @typedoc "A document highlight range from the LSP server."
  @type document_highlight :: Minga.LSP.DocumentHighlight.t()

  @typedoc "A buffer position as `{line, byte_col}`."
  @type position :: {non_neg_integer(), non_neg_integer()}

  @typedoc "Transient Cmd/Ctrl-hover go-to-definition link range."
  @type cmd_hover_link :: HoverObservation.link()

  @typedoc "The pointer cell used to deduplicate Cmd/Ctrl-hover resolution."
  @type cmd_hover_cell :: position() | nil

  @type t :: %__MODULE__{
          keymap_scope: Scope.scope_name(),
          buffers: Buffers.t(),
          windows: Windows.t(),
          file_tree: FileTreeState.t(),
          mouse: Mouse.t(),
          search: Search.t(),
          editing: VimState.t(),
          feature_state: FeatureState.t(),
          document_highlights: [document_highlight()] | nil,
          hover_observation: HoverObservation.t(),
          agent_ui: UIState.t(),
          launchpad: MingaEditor.State.Launchpad.t() | nil
        }

  defstruct keymap_scope: :editor,
            buffers: %Buffers{},
            windows: %Windows{},
            file_tree: %FileTreeState{},
            mouse: %Mouse{},
            search: %Search{},
            editing: VimState.new(),
            feature_state: FeatureState.new(),
            document_highlights: nil,
            hover_observation: %HoverObservation{},
            agent_ui: UIState.new(),
            launchpad: nil

  @doc "Returns the list of field names (for snapshot/restore compatibility)."
  @spec field_names() :: [TabContext.field_name()]
  def field_names, do: TabContext.field_names()

  @doc """
  Converts a workspace into a typed tab context suitable for storing on a `MingaEditor.State.Tab` and later restoring via `restore_tab_context/2`.

  The single chokepoint for snapshots. Delegates to `TabContext.from_workspace/1` which constructs the context struct directly from the session struct (no intermediate map). The vim state is normalised so the snapshotted editing state is a valid resting state, not a transient mid-transition pair where `mode_state` belongs to the leaving mode (see `VimState.normalize/1`). Use this everywhere the editor captures `state.workspace` into a tab context.
  """
  @spec to_tab_context(t()) :: TabContext.t()
  def to_tab_context(%__MODULE__{} = ws) do
    TabContext.from_workspace(ws)
  end

  @doc "Restores a tab context into a workspace. Empty contexts are ignored by this pure helper; EditorState handles brand-new tab defaults because those need editor dimensions. Dead buffer pids are scrubbed. A restored agent pane leaves the launchpad and recovers agent routing without replacing explicit non-editor focus."
  @spec restore_tab_context(t(), TabContext.t() | TabContext.legacy()) :: t()
  def restore_tab_context(%__MODULE__{} = ws, context) when is_map(context) do
    fields = TabContext.to_workspace_map(context)

    ws =
      fields
      |> Enum.reduce(ws, fn {field, value}, acc -> Map.put(acc, field, value) end)
      # The Cmd/Ctrl-hover link is transient pointer state, not snapshotted per
      # tab. Force it off on every restore so a switch never carries a stale
      # underline (or GUI hand cursor) from the previous tab's buffer (#2630).
      |> clear_cmd_hover_link()

    ws = update_in(ws.buffers, &Buffers.scrub_dead_active/1)

    case {fields, ws.keymap_scope, active_window_struct(ws)} do
      {%{windows: _}, :editor, %{content: {:agent_chat, _}}} ->
        %{ws | keymap_scope: :agent, launchpad: nil}

      {%{windows: _}, _scope, %{content: {:agent_chat, _}}} ->
        %{ws | launchpad: nil}

      _ ->
        ws
    end
  end

  # ── Pure workspace operations ─────────────────────────────────────────────
  #
  # These are pure functions (no side effects) on SessionState. The
  # Editor workflows compose these values with process and presentation work.

  alias MingaEditor.Window
  alias MingaEditor.Window.Content

  @doc "Returns the active window struct, or nil."
  @spec active_window_struct(t()) :: Window.t() | nil
  def active_window_struct(%__MODULE__{windows: ws}), do: Windows.active_struct(ws)

  @doc "Returns the focused window viewport or the supplied terminal fallback."
  @spec current_viewport(t(), Viewport.t()) :: Viewport.t()
  def current_viewport(%__MODULE__{} = workspace, %Viewport{} = fallback) do
    case active_window_struct(workspace) do
      %Window{viewport: viewport} -> viewport
      nil -> fallback
    end
  end

  @doc "Returns true if the workspace has more than one window."
  @spec split?(t()) :: boolean()
  def split?(%__MODULE__{windows: ws}), do: Windows.split?(ws)

  @doc "Replaces one session-owned window with a concrete value."
  @spec replace_window(t(), Window.id(), Window.t()) :: t()
  def replace_window(%__MODULE__{windows: windows} = workspace, id, %Window{} = window) do
    %{workspace | windows: Windows.replace_window(windows, id, window)}
  end

  @doc """
  Records a renderer observation from an already accepted receipt.

  A viewport belongs to the exact document sequence it was rendered against.
  Frame and shell correlation has already passed; the supplied revision read
  independently fences edits that have not yet submitted a render intent.
  """
  @spec observe_window(t(), Window.id(), WindowObservation.t(), WindowObservation.revision_read()) ::
          t()
  def observe_window(
        %__MODULE__{windows: windows} = workspace,
        id,
        %WindowObservation{
          buffer: buffer,
          viewport: %Viewport{} = viewport,
          buffer_version: version,
          buffer_sequence: sequence,
          revision_handle: handle
        },
        {handle, current_sequence}
      )
      when is_pid(buffer) and is_integer(version) and version >= 0 and
             is_integer(sequence) and sequence >= 0 do
    with :fresh <- observation_sequence_classification(current_sequence, sequence),
         {:ok, %Window{content: {:buffer, ^buffer}} = window} <- Windows.fetch(windows, id) do
      replace_window(workspace, id, Window.observe_render(window, viewport, version))
    else
      _stale_or_other_buffer -> workspace
    end
  end

  def observe_window(%__MODULE__{} = workspace, _id, %WindowObservation{}, _revision),
    do: workspace

  @doc "Classifies a renderer observation against the authoritative buffer sequence."
  @spec observation_sequence_classification(non_neg_integer(), non_neg_integer()) ::
          :fresh | :stale
  def observation_sequence_classification(sequence, sequence), do: :fresh
  def observation_sequence_classification(_current, _observed), do: :stale

  @doc "Replaces every window showing a buffer with concrete values."
  @spec replace_buffer_windows(t(), pid(), %{Window.id() => Window.t()}) :: t()
  def replace_buffer_windows(%__MODULE__{windows: windows} = workspace, buffer, replacements)
      when is_pid(buffer) and is_map(replacements) do
    %{workspace | windows: Windows.replace_buffer_windows(windows, buffer, replacements)}
  end

  @doc "Retires an exact buffer from the live inventory and every pane that showed it."
  @spec retire_buffer(t(), pid()) :: t()
  def retire_buffer(%__MODULE__{buffers: buffers, windows: windows} = workspace, buffer)
      when is_pid(buffer) do
    remaining = Buffers.remove(buffers, buffer)
    windows = Windows.retire_buffer(windows, buffer, remaining.active)

    remaining =
      case Windows.active_struct(windows) do
        %Window{} = focused -> buffers_for_focused_window(remaining, focused)
        nil -> remaining
      end

    %{
      workspace
      | buffers: remaining,
        windows: windows
    }
  end

  @doc "Updates the active window viewport, when a window is active."
  @spec update_current_viewport(t(), Viewport.t()) :: t()
  def update_current_viewport(%__MODULE__{} = workspace, %Viewport{} = viewport) do
    case active_window_struct(workspace) do
      nil ->
        workspace

      %Window{id: id} = window ->
        replace_window(workspace, id, Window.set_viewport(window, viewport))
    end
  end

  @doc "Marks the active window for authoritative scroll receipt handling."
  @spec mark_authoritative_scroll(t()) :: t()
  def mark_authoritative_scroll(%__MODULE__{} = workspace) do
    case active_window_struct(workspace) do
      nil ->
        workspace

      %Window{id: id} = window ->
        replace_window(workspace, id, Window.mark_authoritative_scroll(window))
    end
  end

  @doc "Holds the active window's view until its cursor leaves `cursor` (`Window.hold_view/2`)."
  @spec hold_active_view(t(), Minga.Buffer.position()) :: t()
  def hold_active_view(%__MODULE__{} = workspace, cursor) do
    case active_window_struct(workspace) do
      nil -> workspace
      %Window{id: id} = window -> replace_window(workspace, id, Window.hold_view(window, cursor))
    end
  end

  @doc "Scrolls the agent chat window viewport when one exists."
  @spec scroll_agent_chat_window(t(), integer()) :: t()
  def scroll_agent_chat_window(%__MODULE__{} = workspace, delta) do
    case Enum.find_value(workspace.windows.map, fn
           {id, %Window{content: {:agent_chat, _}} = window} -> {id, window}
           _other -> nil
         end) do
      nil ->
        workspace

      {id, window} ->
        total_lines = UIState.TranscriptProjection.line_count(workspace.agent_ui.panel.transcript)
        updated = Window.scroll_viewport(window, delta, total_lines)
        replace_window(workspace, id, updated)
    end
  end

  @typedoc "A leaf-owned buffer selection to activate in this session."
  @type buffer_activation :: integer() | Buffers.t()

  @doc """
  Activates a buffer selection and synchronizes every session-owned observation.

  Integer selections delegate wrapping and index semantics to `Buffers`. A prepared `Buffers` value supports close, restore, and add workflows that already performed their leaf transition. By default non-buffer surfaces remain visible; `replace_window_content?: true` lets a shell intentionally replace one with the activated buffer.
  """
  @spec activate_buffer(t(), buffer_activation()) :: t()
  @spec activate_buffer(t(), buffer_activation(), keyword()) :: t()
  def activate_buffer(workspace, activation, opts \\ [])

  def activate_buffer(%__MODULE__{buffers: buffers} = workspace, index, opts)
      when is_integer(index) do
    activate_buffer(workspace, Buffers.switch_to(buffers, index), opts)
  end

  def activate_buffer(%__MODULE__{} = workspace, %Buffers{} = buffers, opts) do
    workspace = %{
      workspace
      | buffers: buffers,
        hover_observation: HoverObservation.clear(workspace.hover_observation)
    }

    synchronize_activated_window(
      workspace,
      Keyword.get(opts, :replace_window_content?, false)
    )
  end

  @doc "The original cursor of a live incremental search, before any preview moved it."
  @spec pending_search_origin(t()) :: position() | nil
  def pending_search_origin(%__MODULE__{
        editing: %{mode: :search, mode_state: %SearchState{original_cursor: origin}}
      }),
      do: origin

  def pending_search_origin(%__MODULE__{}), do: nil

  @doc "Commits a pure window-focus transition after its required buffer calls succeed."
  @spec focus_window(t(), Window.id(), Cursor.checkpoint() | nil) :: t()

  def focus_window(%__MODULE__{windows: %{active: active}} = workspace, target_id, _cursor)
      when target_id == active,
      do: workspace

  def focus_window(%__MODULE__{windows: windows} = workspace, target_id, outgoing_cursor) do
    with {:ok, old_window} <- Windows.fetch(windows, windows.active),
         {:ok, target_window} <- Windows.fetch(windows, target_id) do
      {workspace, outgoing_cursor} = cancel_departing_search(workspace, outgoing_cursor)
      windows = remember_outgoing_cursor(windows, old_window, outgoing_cursor)
      commit_focused_window(workspace, windows, target_id, target_window)
    else
      :error -> workspace
    end
  end

  @doc "Commits focus to a surviving window after the active split was removed."
  @spec focus_surviving_window(t(), Windows.t(), Window.id()) :: t()

  def focus_surviving_window(%__MODULE__{} = workspace, %Windows{} = windows, target_id) do
    case Windows.fetch(windows, target_id) do
      {:ok, target_window} ->
        {workspace, _} = cancel_departing_search(workspace, nil)
        commit_focused_window(workspace, windows, target_id, target_window)

      :error ->
        workspace
    end
  end

  @spec cancel_departing_search(t(), Cursor.checkpoint() | nil) ::
          {t(), Cursor.checkpoint() | nil}
  defp cancel_departing_search(workspace, outgoing_cursor) do
    case pending_search_origin(workspace) do
      nil ->
        {workspace, outgoing_cursor}

      origin ->
        # A search preview must not become the pane's saved cursor, including
        # when both panes share the buffer process's single physical cursor.
        cursor =
          case outgoing_cursor do
            {_preview, sequence} -> {origin, sequence}
            nil -> nil
          end

        {transition_mode(workspace, :normal), cursor}
    end
  end

  @doc "Stores the active buffer cursor in its matching active window."
  @spec remember_active_window_cursor(t(), Cursor.checkpoint()) :: t()

  def remember_active_window_cursor(
        %__MODULE__{windows: windows, buffers: %{active: buffer}} = workspace,
        cursor
      )
      when is_pid(buffer) do
    case Windows.fetch(windows, windows.active) do
      {:ok, %Window{content: {:buffer, ^buffer}}} ->
        %{
          workspace
          | windows:
              Windows.replace_window(
                windows,
                windows.active,
                Window.remember_cursor(Map.fetch!(windows.map, windows.active), cursor)
              )
        }

      _ ->
        workspace
    end
  end

  def remember_active_window_cursor(%__MODULE__{} = workspace, _cursor), do: workspace

  @spec synchronize_activated_window(t(), boolean()) :: t()
  defp synchronize_activated_window(%__MODULE__{buffers: %{active: nil}} = workspace, _replace?),
    do: workspace

  defp synchronize_activated_window(
         %__MODULE__{windows: windows, buffers: %{active: buffer}} = workspace,
         replace?
       ) do
    case Windows.fetch(windows, windows.active) do
      {:ok, %Window{content: {:buffer, ^buffer}}} ->
        normalize_buffer_surface(workspace, buffer)

      {:ok, %Window{content: {:buffer, _}}} ->
        activate_buffer_surface(workspace, windows, buffer)

      {:ok, %Window{content: {:empty, :semantic}}} ->
        activate_buffer_surface(workspace, windows, buffer)

      {:ok, %Window{}} when replace? ->
        activate_buffer_surface(workspace, windows, buffer)

      _ ->
        workspace
    end
  end

  @spec activate_buffer_surface(t(), Windows.t(), pid()) :: t()
  defp activate_buffer_surface(workspace, windows, buffer) do
    workspace = %{
      workspace
      | windows:
          Windows.replace_window(
            windows,
            windows.active,
            Window.show_buffer(Map.fetch!(windows.map, windows.active), buffer)
          )
    }

    normalize_buffer_surface(workspace, buffer)
  end

  @spec normalize_buffer_surface(t(), pid()) :: t()
  defp normalize_buffer_surface(workspace, buffer) do
    workspace
    |> set_keymap_scope(scope_for_content(Content.buffer(buffer), workspace.keymap_scope))
    |> set_launchpad(nil)
  end

  @spec remember_outgoing_cursor(Windows.t(), Window.t(), Cursor.checkpoint() | nil) ::
          Windows.t()
  defp remember_outgoing_cursor(windows, %Window{content: {:buffer, _}}, {{_, _}, _} = cursor),
    do:
      Windows.replace_window(
        windows,
        windows.active,
        Window.remember_cursor(Map.fetch!(windows.map, windows.active), cursor)
      )

  defp remember_outgoing_cursor(windows, _window, _cursor), do: windows

  @spec commit_focused_window(t(), Windows.t(), Window.id(), Window.t()) :: t()
  defp commit_focused_window(workspace, windows, target_id, target_window) do
    buffers = buffers_for_focused_window(workspace.buffers, target_window)

    workspace =
      set_keymap_scope(
        workspace,
        scope_for_content(target_window.content, workspace.keymap_scope)
      )

    %{
      workspace
      | windows: Windows.set_active(windows, target_id),
        buffers: buffers,
        launchpad: launchpad_after_focus(workspace.launchpad, target_window),
        hover_observation: HoverObservation.clear(workspace.hover_observation)
    }
  end

  @spec buffers_for_focused_window(Buffers.t(), Window.t()) :: Buffers.t()
  defp buffers_for_focused_window(buffers, %Window{content: {:buffer, buffer}})
       when is_pid(buffer) do
    selected = Buffers.switch_to_pid(buffers, buffer)
    if selected.active == buffer, do: selected, else: Buffers.set_active_override(buffers, buffer)
  end

  defp buffers_for_focused_window(buffers, %Window{}),
    do: Buffers.set_active_override(buffers, nil)

  @spec launchpad_after_focus(MingaEditor.State.Launchpad.t() | nil, Window.t()) ::
          MingaEditor.State.Launchpad.t() | nil
  defp launchpad_after_focus(launchpad, %Window{}), do: launchpad

  @doc """
  Enters the project home with no buffers open: the last buffer closed, or a start with nothing to restore.

  Clears the active buffer, switches the active window's content to the home, and snapshots the home's data (project, git, recents). The window tree is untouched: the last window stays open.
  """
  @spec enter_empty_state(t()) :: t()
  @spec enter_empty_state(t(), keyword()) :: t()
  def enter_empty_state(wspace, launchpad_opts \\ [])

  def enter_empty_state(%__MODULE__{} = wspace, launchpad_opts) do
    windows =
      Windows.replace_window(
        wspace.windows,
        wspace.windows.active,
        Window.show_empty_state(Map.fetch!(wspace.windows.map, wspace.windows.active))
      )

    %{
      wspace
      | windows: windows,
        buffers: %Buffers{},
        launchpad: MingaEditor.State.Launchpad.new(launchpad_opts)
    }
  end

  @doc """
  The live workspace of the project home when the active tab steps aside (`SPC p h`, or leaving a task).

  The tab keeps its own snapshot of buffers, windows and splits; the live workspace becomes one window showing the home, with no buffer and the editor keymap scope, so no key or command can reach a file the window is not showing.
  """
  @spec enter_home(t(), keyword()) :: t()
  def enter_home(%__MODULE__{windows: windows} = wspace, launchpad_opts) do
    window = windows.map |> Map.fetch!(windows.active) |> Window.show_empty_state()

    home_windows =
      windows
      |> Windows.set_tree(MingaEditor.WindowTree.new(window.id))
      |> Windows.set_map(%{window.id => window})
      |> Windows.set_active(window.id)

    %{
      wspace
      | windows: home_windows,
        buffers: %Buffers{},
        keymap_scope: :editor,
        launchpad: MingaEditor.State.Launchpad.new(launchpad_opts)
    }
  end

  @doc "True when the workspace is showing the zero-buffers launchpad."
  @spec empty_state?(t()) :: boolean()
  def empty_state?(%__MODULE__{launchpad: launchpad}), do: launchpad != nil

  @doc "Transitions the editing model to a new mode."
  @spec transition_mode(t(), atom(), term()) :: t()
  def transition_mode(%__MODULE__{editing: vim} = wspace, mode, mode_state \\ nil) do
    %{wspace | editing: VimState.transition(vim, mode, mode_state)}
  end

  @doc """
  Derives the keymap scope from a window's content type.

  Agent chat windows use `:agent`, launchpad windows use `:editor`, and buffer windows leave Agent scopes while preserving other scopes.
  """
  @spec scope_for_content(Content.t(), Scope.scope_name()) :: Scope.scope_name()
  def scope_for_content({:agent_chat, _pid}, _current_scope), do: :agent
  def scope_for_content({:subagent_peek, _ref}, _current_scope), do: :subagent_peek
  def scope_for_content({:empty, :semantic}, _current_scope), do: :editor

  def scope_for_content({:buffer, _pid}, scope) when scope in [:agent, :queue, :subagent_peek],
    do: :editor

  def scope_for_content({:buffer, _pid}, current_scope), do: current_scope

  @doc """
  Returns the appropriate keymap scope for the active window's content type.
  """
  @spec scope_for_active_window(t()) :: atom()
  def scope_for_active_window(%__MODULE__{windows: %{map: map, active: active_id}}) do
    case Map.get(map, active_id) do
      %{content: content} -> scope_for_content(content, :editor)
      nil -> :editor
    end
  end

  # ── Field mutation functions (Rule 2 enforcement) ──────────────────────

  @doc "Replaces the editing (VimState) sub-struct."
  @spec set_editing(t(), VimState.t()) :: t()
  def set_editing(%__MODULE__{} = wspace, vim) do
    %{wspace | editing: vim}
  end

  @doc "Starts a new tab without the previous tab's in-flight review input."
  @spec clear_keep_input(t()) :: t()
  def clear_keep_input(%__MODULE__{} = workspace),
    do: set_editing(workspace, VimState.clear_keep(workspace.editing))

  @doc "Drops in-flight review input when its exact buffer has retired."
  @spec retire_keep_input(t(), pid()) :: t()
  def retire_keep_input(%__MODULE__{} = workspace, pid),
    do: set_editing(workspace, VimState.retire_keep(workspace.editing, pid))

  @doc "Sets the keymap scope."
  @spec set_keymap_scope(t(), Scope.scope_name()) :: t()
  def set_keymap_scope(%__MODULE__{keymap_scope: :queue} = wspace, scope) when scope != :queue do
    %{wspace | keymap_scope: scope, agent_ui: UIState.blur_queue(wspace.agent_ui)}
  end

  def set_keymap_scope(%__MODULE__{} = wspace, scope) do
    %{wspace | keymap_scope: scope}
  end

  @doc "Returns FileTree UI state."
  @spec file_tree_state(t()) :: FileTreeState.t()
  def file_tree_state(%__MODULE__{file_tree: file_tree}), do: file_tree

  @doc "The project root the workspace works in (the directory it was opened on), or nil outside a project."
  @spec project_root(t()) :: String.t() | nil
  def project_root(%__MODULE__{file_tree: %{original_root: root}}) when is_binary(root), do: root
  def project_root(%__MODULE__{file_tree: %{project_root: root}}) when is_binary(root), do: root
  def project_root(%__MODULE__{}), do: nil

  @doc "Replaces the FileTree UI state."
  @spec set_file_tree(t(), FileTreeState.t()) :: t()
  def set_file_tree(%__MODULE__{} = wspace, %FileTreeState{} = file_tree) do
    %{wspace | file_tree: file_tree}
  end

  @doc "Resets FileTree UI state."
  @spec drop_file_tree(t()) :: t()
  def drop_file_tree(%__MODULE__{} = wspace) do
    %{wspace | file_tree: %FileTreeState{}}
  end

  @doc "Updates the mouse sub-struct."
  @spec set_mouse(t(), Mouse.t()) :: t()
  def set_mouse(%__MODULE__{} = wspace, mouse) do
    %{wspace | mouse: mouse}
  end

  @doc "Updates the document highlights from LSP."
  @spec set_document_highlights(t(), [document_highlight()] | nil) :: t()
  def set_document_highlights(%__MODULE__{} = wspace, highlights) do
    %{wspace | document_highlights: highlights}
  end

  @doc "Records the transient Cmd/Ctrl-hover link range."
  @spec set_cmd_hover_link(t(), cmd_hover_link()) :: t()
  def set_cmd_hover_link(%__MODULE__{} = workspace, link) do
    %{
      workspace
      | hover_observation: HoverObservation.observe_link(workspace.hover_observation, link)
    }
  end

  @doc "Records the pointer cell that produced the hover observation."
  @spec set_cmd_hover_cell(t(), cmd_hover_cell()) :: t()
  def set_cmd_hover_cell(%__MODULE__{} = workspace, cell) do
    %{
      workspace
      | hover_observation: HoverObservation.observe_cell(workspace.hover_observation, cell)
    }
  end

  @doc "Clears the complete transient Cmd/Ctrl-hover observation."
  @spec clear_cmd_hover_link(t()) :: t()
  def clear_cmd_hover_link(%__MODULE__{} = workspace) do
    %{workspace | hover_observation: HoverObservation.clear(workspace.hover_observation)}
  end

  @doc "Updates the search sub-struct."
  @spec set_search(t(), Search.t()) :: t()
  def set_search(%__MODULE__{} = wspace, search) do
    %{wspace | search: search}
  end

  @doc "Replaces the windows sub-struct."
  @spec set_windows(t(), Windows.t()) :: t()
  def set_windows(%__MODULE__{} = wspace, windows) do
    %{wspace | windows: windows}
  end

  @doc "Replaces the buffers sub-struct."
  @spec set_buffers(t(), Buffers.t()) :: t()

  def set_buffers(%__MODULE__{} = wspace, buffers) do
    %{wspace | buffers: buffers}
  end

  @doc "Returns source-owned feature state, or nil when inactive."
  @spec get_feature_state(t(), FeatureState.source(), FeatureState.feature_id()) :: term() | nil
  def get_feature_state(%__MODULE__{feature_state: feature_state}, source, feature_id) do
    FeatureState.get(feature_state, source, feature_id)
  end

  @doc "Returns source-owned feature state, or a caller-provided default when inactive."
  @spec get_feature_state(t(), FeatureState.source(), FeatureState.feature_id(), default) ::
          term() | default
        when default: var
  def get_feature_state(%__MODULE__{feature_state: feature_state}, source, feature_id, default) do
    FeatureState.get(feature_state, source, feature_id, default)
  end

  @doc "Stores source-owned feature state."
  @spec put_feature_state(t(), FeatureState.source(), FeatureState.feature_id(), term()) :: t()
  def put_feature_state(
        %__MODULE__{feature_state: feature_state} = wspace,
        source,
        feature_id,
        value
      ) do
    %{wspace | feature_state: FeatureState.put(feature_state, source, feature_id, value)}
  end

  @doc "Records a concrete source-owned feature value."
  @spec record_feature_value(
          t(),
          FeatureState.source(),
          FeatureState.feature_id(),
          term()
        ) :: t()
  def record_feature_value(
        %__MODULE__{} = wspace,
        source,
        feature_id,
        value
      ) do
    put_feature_state(wspace, source, feature_id, value)
  end

  @doc "Drops one source-owned feature state entry. Missing state is treated as inactive."
  @spec drop_feature_state(t(), FeatureState.source(), FeatureState.feature_id()) :: t()
  def drop_feature_state(%__MODULE__{feature_state: feature_state} = wspace, source, feature_id) do
    %{wspace | feature_state: FeatureState.drop(feature_state, source, feature_id)}
  end

  @doc "Drops all feature state owned by a source."
  @spec drop_feature_state_source(t(), FeatureState.source()) :: t()

  def drop_feature_state_source(%__MODULE__{feature_state: feature_state} = wspace, source) do
    %{wspace | feature_state: FeatureState.drop_source(feature_state, source)}
  end

  @doc "Drops every extension-owned feature state entry."
  @spec drop_extension_feature_state_sources(t()) :: t()

  def drop_extension_feature_state_sources(%__MODULE__{feature_state: feature_state} = wspace) do
    %{wspace | feature_state: FeatureState.drop_extension_sources(feature_state)}
  end

  @doc "Replaces the feature-state registry."
  @spec set_feature_state(t(), FeatureState.t()) :: t()
  def set_feature_state(%__MODULE__{} = wspace, %FeatureState{} = feature_state) do
    %{wspace | feature_state: feature_state}
  end

  @doc "Installs the focused conversation's presentation without changing its window."
  @spec set_agent_ui(t(), UIState.t()) :: t()
  def set_agent_ui(%__MODULE__{} = wspace, %UIState{} = agent_ui) do
    workspace = %{wspace | agent_ui: agent_ui}

    case {workspace.keymap_scope, QueueSurface.focused?(agent_ui.queue)} do
      {:agent, true} -> %{workspace | keymap_scope: :queue}
      {:queue, false} -> %{workspace | keymap_scope: scope_for_active_window(workspace)}
      _scope -> workspace
    end
  end

  @doc "Forgets a retired process when it owns the agent prompt buffer."
  @spec retire_agent_prompt_buffer(t(), pid()) :: t()
  def retire_agent_prompt_buffer(%__MODULE__{} = workspace, pid) when is_pid(pid) do
    %{workspace | agent_ui: UIState.retire_prompt_buffer(workspace.agent_ui, pid)}
  end

  @doc "Sets or clears the launchpad (zero-buffers empty state)."
  @spec set_launchpad(t(), MingaEditor.State.Launchpad.t() | nil) :: t()
  def set_launchpad(%__MODULE__{} = wspace, launchpad) do
    %{wspace | launchpad: launchpad}
  end
end
