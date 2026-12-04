defmodule MingaEditor.Handlers.FileEventHandler do
  @moduledoc """
  Owns file, file-tree, save follow-up, and Git boundary actions.

  `dispatch/2` performs state transitions first and interprets focused actions
  in list order. File-tree refresh keeps its typed `Effect.Request` scheduler
  contract, stable root identity, bounded coalescing, supervised workers, and
  terminal outcomes. Save follow-ups run in the Editor process: LSP requests
  are issued before deferred session persistence and rendering.

  File-tree or LSP failures retain their existing domain reporting policy.
  """

  alias MingaEditor.BufferFileIdentity
  alias MingaEditor.Extension.EventWorkflow
  alias MingaEditor.Extension.GitDiff
  alias MingaEditor.FileTree.Freshness, as: FileTreeFreshness
  alias MingaEditor.GitStatus.Panel, as: GitStatusPanel
  alias MingaEditor.GuiSearchWorkflow
  alias MingaEditor.HighlightSync
  alias MingaEditor.LspActions
  alias MingaEditor.Handlers.BufferRegistry
  alias MingaEditor.MessageLog
  alias MingaEditor.PickerUI
  alias MingaEditor.Shell.Runtime
  alias MingaEditor.Shell.Traditional.CodeHoverWorkflow
  alias MingaEditor.Shell.Traditional.SidebarWorkflow
  alias MingaEditor.Shell.Workflow
  alias MingaEditor.State, as: EditorState
  alias MingaEditor.State.BufferLifecycle
  alias MingaEditor.State.LSP, as: LSPState
  alias MingaEditor.UI.Highlight

  @typedoc "Effects that the file event handler may return."
  @type file_effect ::
          {:render, pos_integer()}
          | {:request_code_lens}
          | {:request_inlay_hints}
          | {:save_session_deferred}

  @doc "Applies one file/Git event and its focused actions."
  @spec dispatch(EditorState.t(), term()) :: EditorState.t()
  def dispatch(%EditorState{} = state, message) do
    {state, effects} = handle(state, message)
    apply_effects(state, effects)
  end

  @doc """
  Dispatches a file/git event to the appropriate handler.

  Returns `{state, effects}` where effects encode all side-effectful
  operations.
  """
  @spec handle(EditorState.t(), term()) :: {EditorState.t(), [file_effect()]}

  def handle(state, {:minga_event, :git_status_changed, event}) do
    handle_git_status_changed(state, event)
  end

  def handle(
        state,
        {:minga_event, :buffer_saved,
         %Minga.Events.BufferEvent{buffer: buf, author: author} = event}
      ) do
    state =
      if BufferRegistry.buffer_tracked?(state, buf),
        do: MessageLog.record_save(state, event),
        else: state

    handle_buffer_saved(state, buf, author)
  end

  def handle(
        state,
        {:minga_event, :buffer_path_changed, %Minga.Events.BufferEvent{buffer: buf, path: path}}
      ) do
    if BufferLifecycle.monitored?(state.buffer_lifecycle, buf) do
      next = BufferFileIdentity.rebind(state, buf, path)
      if next == state, do: {state, []}, else: {next, [{:render, 16}]}
    else
      {state, []}
    end
  end

  def handle(
        state,
        {:minga_event, :buffer_changed, %Minga.Events.BufferChangedEvent{buffer: buffer} = event}
      ) do
    {state, effects} = handle_buffer_changed(state, event)

    case CodeHoverWorkflow.source_edited(state, buffer, event.version) do
      {:dismissed, state} when effects == [] -> {state, [{:render, 16}]}
      {:dismissed, state} -> {state, effects}
      :unchanged -> {state, effects}
    end
  end

  def handle(
        state,
        {:minga_event, :diagnostics_updated, %Minga.Events.DiagnosticsUpdatedEvent{uri: uri}}
      ) do
    handle_diagnostics_updated(state, uri)
  end

  def handle(state, {:minga_event, :file_written, %Minga.Events.FileWrittenEvent{path: path}}) do
    handle_file_changed(state, path)
  end

  def handle(
        state,
        {:minga_event, :project_rebuilt, %Minga.Events.ProjectRebuiltEvent{root: root}}
      ) do
    handle_project_rebuilt(state, root)
  end

  def handle(
        state,
        {:minga_event, :project_rebuild_failed,
         %Minga.Events.ProjectRebuildFailedEvent{root: root}}
      ) do
    handle_project_rebuild_failed(state, root)
  end

  def handle(state, {:file_changed_on_disk, path}) when is_binary(path) do
    handle_file_changed(state, path)
  end

  def handle(state, _msg) do
    {state, []}
  end

  # ── Private helpers ──────────────────────────────────────────────────────

  @spec apply_effects(EditorState.t(), [file_effect()]) :: EditorState.t()
  defp apply_effects(state, []), do: state

  defp apply_effects(state, [effect | rest]) do
    state = apply_effect(state, effect)
    apply_effects(state, rest)
  end

  @spec apply_effect(EditorState.t(), file_effect()) :: EditorState.t()
  defp apply_effect(state, {:render, delay_ms}),
    do: MingaEditor.schedule_render(state, delay_ms)

  defp apply_effect(state, {:request_code_lens}), do: LspActions.code_lens(state)
  defp apply_effect(state, {:request_inlay_hints}), do: LspActions.inlay_hints(state)

  defp apply_effect(state, {:save_session_deferred}) do
    if state.frontend.backend != :headless, do: send(self(), :save_session)
    state
  end

  # The project home's header shows the branch and change count; it learns them when the repository reports in.
  @spec refresh_home_git(EditorState.t(), Minga.Events.GitStatusEvent.t()) :: EditorState.t()
  defp refresh_home_git(
         %{workspace: %{launchpad: %MingaEditor.State.Launchpad{} = home}} = state,
         event
       ) do
    home = MingaEditor.State.Launchpad.accept_git(home, event)
    %{state | workspace: MingaEditor.Session.State.set_launchpad(state.workspace, home)}
  end

  defp refresh_home_git(state, _event), do: state

  @spec handle_git_status_changed(EditorState.t(), Minga.Events.GitStatusEvent.t()) ::
          {EditorState.t(), [file_effect()]}
  defp handle_git_status_changed(
         state,
         %Minga.Events.GitStatusEvent{git_root: git_root, entries: entries} = event
       ) do
    state = state |> FileTreeFreshness.refresh_git_status(event) |> refresh_home_git(event)

    case SidebarWorkflow.git_status_panel(state) do
      %GitStatusPanel{git_root: ^git_root} = panel ->
        state =
          state
          |> SidebarWorkflow.refresh_git_status(GitStatusPanel.refresh(panel, event))
          |> Workflow.ensure_available()

        {runtime, workspace} =
          Runtime.route_event(
            state.shell_runtime,
            state.workspace,
            {:git_status_changed, entries}
          )

        new_state = %{state | shell_runtime: runtime, workspace: workspace}
        {new_state, [{:render, 16}]}

      _other_panel ->
        if FileTreeFreshness.open?(state) or MingaEditor.Input.EmptyState.showing_home?(state),
          do: {state, [{:render, 16}]},
          else: {state, []}
    end
  end

  @spec handle_buffer_saved(EditorState.t(), pid(), Minga.Events.BufferEvent.author()) ::
          {EditorState.t(), [file_effect()]}
  defp handle_buffer_saved(state, saved_buf, author) do
    saved_path = Minga.Buffer.file_path(saved_buf)

    new_state =
      state
      |> FileTreeFreshness.refresh_git_status_from_cache()
      |> BufferFileIdentity.rebind(saved_buf, saved_path)
      |> GitDiff.refresh_saved(saved_buf)
      |> dispatch_extension_buffer_saved(saved_buf, author)

    effects = [
      {:request_code_lens},
      {:request_inlay_hints},
      {:render, 16}
    ]

    effects =
      if state.frontend.backend != :headless do
        Enum.concat(effects, [{:save_session_deferred}])
      else
        effects
      end

    {new_state, effects}
  end

  # Extension save callbacks are for your saves, like `:after_save` hooks; a write Minga made skips them.
  @spec dispatch_extension_buffer_saved(EditorState.t(), pid(), Minga.Events.BufferEvent.author()) ::
          EditorState.t()
  defp dispatch_extension_buffer_saved(state, saved_buf, :you),
    do: EventWorkflow.dispatch(state, {:buffer_saved, saved_buf})

  defp dispatch_extension_buffer_saved(state, _saved_buf, _minga), do: state

  @spec handle_buffer_changed(EditorState.t(), Minga.Events.BufferChangedEvent.t()) ::
          {EditorState.t(), [file_effect()]}
  defp handle_buffer_changed(state, %Minga.Events.BufferChangedEvent{buffer: buffer} = event) do
    state = GuiSearchWorkflow.buffer_changed(state, event)
    state = MingaEditor.Agent.DraftWorkflow.edited(state, buffer)
    state =
      MingaEditor.Session.State.observe_buffer_change(state.workspace, buffer, event.sequence)
      |> then(&%{state | workspace: &1})
    {state, folds_moved?} = move_folds(state, event)
    {state, fold_ranges_moved?} = move_line_highlights(state, event)

    if folds_moved? or fold_ranges_moved? or redraw_shown_buffer?(state, event) or
         FileTreeFreshness.buffer_under_tree?(state, buffer) do
      {state, [{:render, 16}]}
    else
      {state, []}
    end
  end

  # Folds are stored as line numbers, so an edit that adds or removes lines has to move them. A frame follows
  # for any writer: the frame the user's own command drew may have been built before this event arrived.
  # A change with no delta (a replaced document, a batch, an undo too large to describe) moves nothing; its folds
  # wait for the next parse.
  @spec move_folds(EditorState.t(), Minga.Events.BufferChangedEvent.t()) ::
          {EditorState.t(), boolean()}
  defp move_folds(state, %Minga.Events.BufferChangedEvent{} = event) do
    windows = state.workspace.windows

    case MingaEditor.State.Windows.apply_buffer_change(windows, event) do
      {^windows, _moved?} ->
        {state, false}

      {changed, moved?} ->
        workspace = MingaEditor.Session.State.set_windows(state.workspace, changed)
        {%{state | workspace: workspace}, moved?}
    end
  end

  # The buffer's line highlights, parser fold ranges and semantic tokens follow the edit as its folds do.
  # A frame drawn before the next parse result or token response then paints the lines below the edit from their own
  # records. The edited lines keep stale records until that result. Returns whether the fold ranges of a buffer a
  # window shows moved, so the gutter's fold marks are drawn where they now are.
  @spec move_line_highlights(EditorState.t(), Minga.Events.BufferChangedEvent.t()) ::
          {EditorState.t(), boolean()}
  defp move_line_highlights(state, %Minga.Events.BufferChangedEvent{buffer: buffer} = event) do
    state = %{
      state
      | lsp: LSPState.follow_buffer_change(state.lsp, buffer, event.delta, event.sequence)
    }

    state = MingaEditor.SemanticTokenSync.buffer_changed(state, buffer, event.sequence)

    case HighlightSync.fetch_highlight(state, buffer) do
      {:ok, highlight} ->
        moved = Highlight.apply_buffer_change(highlight, event.delta, event.sequence)
        state = HighlightSync.put_highlight(state, buffer, moved)

        # Only a window draws fold marks; a hidden buffer's copy follows its edits without a frame.
        fold_ranges_moved? =
          Highlight.fold_ranges(moved) != Highlight.fold_ranges(highlight) and
            MingaEditor.State.Windows.find_by_buffer(state.workspace.windows, buffer) != nil

        {state, fold_ranges_moved?}

      :error ->
        {state, false}
    end
  end

  # The command that makes a user's edit draws it. Any other writer (command output, an agent,
  # a language server) has no command, so the window that shows the buffer needs a frame.
  @spec redraw_shown_buffer?(EditorState.t(), Minga.Events.BufferChangedEvent.t()) :: boolean()
  defp redraw_shown_buffer?(_state, %Minga.Events.BufferChangedEvent{source: :user}), do: false

  defp redraw_shown_buffer?(state, %Minga.Events.BufferChangedEvent{buffer: buffer}) do
    MingaEditor.State.Windows.find_by_buffer(state.workspace.windows, buffer) != nil
  end

  @spec handle_diagnostics_updated(EditorState.t(), String.t()) ::
          {EditorState.t(), [file_effect()]}
  defp handle_diagnostics_updated(state, uri) do
    case MingaEditor.Shell.Traditional.DiagnosticsDrawerWorkflow.refresh(state, uri) do
      {:updated, next} ->
        {next, [{:render, 16}]}

      :unchanged ->
        if FileTreeFreshness.diagnostic_uri_under_tree?(state, uri) do
          {state, [{:render, 16}]}
        else
          {state, []}
        end
    end
  end

  @spec handle_file_changed(EditorState.t(), String.t()) :: {EditorState.t(), [file_effect()]}
  defp handle_file_changed(state, path) do
    if FileTreeFreshness.path_under_tree?(state, path) do
      {FileTreeFreshness.request_refresh(state, 50), []}
    else
      {state, []}
    end
  end

  # The project's most common languages are compiled in every parser program while idle, so the first file of each
  # opens without waiting for its queries (MingaEditor.SyntaxPrewarm).
  @spec prewarm_project_languages(EditorState.t()) :: EditorState.t()
  defp prewarm_project_languages(%EditorState{effect_scheduler: nil} = state), do: state

  defp prewarm_project_languages(%EditorState{} = state) do
    request =
      MingaEditor.SyntaxPrewarm.request(
        state.interaction.project_server,
        state.parser.parser_manager
      )

    case MingaEditor.EffectScheduler.schedule(state.effect_scheduler, request) do
      {:ok, _id, _disposition} ->
        state

      {:error, reason} ->
        Minga.Log.debug(:editor, "Syntax prewarm not scheduled: #{inspect(reason)}")
        state
    end
  end

  @spec handle_project_rebuilt(EditorState.t(), String.t()) :: {EditorState.t(), [file_effect()]}
  defp handle_project_rebuilt(state, root) do
    state =
      state
      |> FileTreeFreshness.update_project_root(root)
      |> maybe_refresh_file_picker(root)
      |> prewarm_project_languages()

    {state, [{:render, 16}]}
  end

  # A failed rebuild publishes no new files, so the file tree keeps its current content.
  # An open file picker refetches so it leaves its loading state and shows the failure.
  @spec handle_project_rebuild_failed(EditorState.t(), String.t() | nil) ::
          {EditorState.t(), [file_effect()]}
  defp handle_project_rebuild_failed(state, root) do
    {maybe_refresh_file_picker(state, root), [{:render, 16}]}
  end

  @spec maybe_refresh_file_picker(EditorState.t(), String.t() | nil) :: EditorState.t()
  defp maybe_refresh_file_picker(
         %{
           shell_runtime: %{
             state: %{
               modal: {:picker, %{picker_ui: %{source: MingaEditor.UI.Picker.FileSource}}}
             }
           }
         } = state,
         _root
       ) do
    PickerUI.refresh_items(state)
  end

  defp maybe_refresh_file_picker(
         %{
           shell_runtime: %{
             state: %{
               modal:
                 {:picker,
                  %{
                    picker_ui: %{
                      source: MingaEditor.UI.Picker.FileAttachmentSource,
                      context: context
                    }
                  }}
             }
           }
         } = state,
         root
       ) do
    if MingaEditor.UI.Picker.FileAttachmentSource.refresh_inventory?(
         context,
         root,
         state.interaction.project_server
       ),
       do: PickerUI.refresh_items(state),
       else: state
  end

  defp maybe_refresh_file_picker(state, _root), do: state
end
