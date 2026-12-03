defmodule MingaEditor.PickerUI do
  @moduledoc """
  Picker orchestration and modal state: open, key handling, close, and refresh.

  This is the live picker state layer used by the command palette, file finder,
  buffer list, LSP actions, and agent pickers. All functions are pure
  `state → state` or `state → {state, action}` transformations; the GenServer
  dispatches any returned action tuple.

  The modal `picker_ui` state these functions produce is read directly by the
  semantic render-model builder (`RenderModel.UI.PickerBuilder`), which emits the
  `gui_picker` command consumed by the GUI and Go TUI frontends. This module no
  longer renders the picker itself; the cell-grid renderer that previously lived
  here was deleted with the rest of the cell paradigm.

  ## Action tuples

  `handle_key/3` may return `{state, {:execute_command, cmd}}` when the user
  confirms a selection that triggers a command (e.g. command palette → `:save`).
  The caller (`Editor`) is responsible for dispatching that action.
  """

  alias Minga.Editing.LineEdit
  alias MingaEditor.Effect.Request
  alias MingaEditor.EffectScheduler
  alias MingaEditor.State, as: EditorState
  alias MingaEditor.Extension.Picker.Source, as: PublicContract
  alias MingaEditor.Handlers.BufferRegistry
  alias MingaEditor.ResultListWorkflow
  alias MingaEditor.Shell.Traditional.ActMenu
  alias MingaEditor.Shell.Traditional.ActMenuWorkflow
  alias MingaEditor.Shell.Traditional.ModalWorkflow
  alias MingaEditor.Shell.Traditional.NoticeWorkflow
  alias MingaEditor.State.ModalOverlay.Picker, as: PickerPayload
  alias MingaEditor.State.Picker, as: PickerState
  alias MingaEditor.State.Picker.Extension, as: ExtensionPicker
  alias MingaEditor.State.Picker.ActivationOffer
  alias MingaEditor.State.BufferLifecycle
  alias MingaEditor.State.Buffers
  alias MingaEditor.UI.Picker
  alias MingaEditor.UI.Picker.BufferAllSource
  alias MingaEditor.UI.Picker.BufferSource
  alias MingaEditor.UI.Picker.Candidate
  alias MingaEditor.UI.Picker.AgentRetainedOutputSource
  alias MingaEditor.UI.Picker.Context
  alias MingaEditor.UI.Picker.AgentModelSource
  alias MingaEditor.UI.Picker.DirectorySource
  alias MingaEditor.UI.Picker.FetchEffect
  alias MingaEditor.UI.Picker.FileAttachmentSource
  alias MingaEditor.UI.Picker.FileSource
  alias MingaEditor.UI.Picker.FilesystemCandidate
  alias MingaEditor.UI.Picker.FilesystemContext
  alias MingaEditor.UI.Picker.FilesystemQuery
  alias MingaEditor.UI.Picker.FindFileSession
  alias MingaEditor.UI.Picker.Item
  alias MingaEditor.UI.Picker.LocationSource
  alias MingaEditor.UI.Picker.MatchEffect
  alias MingaEditor.UI.Picker.ProjectSearchSource
  alias MingaEditor.UI.Picker.ProjectFileCandidate
  alias MingaEditor.UI.Picker.RecentFileSource
  alias MingaEditor.UI.Picker.SwitcherSource
  alias MingaEditor.UI.Picker.PublicSource
  alias MingaEditor.UI.Picker.Source
  alias MingaEditor.UI.Picker.TodoSearchSource
  alias MingaEditor.UI.Picker.WorkspaceSymbolSource

  @typedoc "Internal editor state."
  @type state :: EditorState.t()

  @typedoc "Action the GenServer should dispatch after handle_key/3."
  @type action :: {:execute_command, term()}

  @typedoc "Normalized asynchronous candidate result returned by a picker effect."
  @type fetch_result ::
          {:ok, [Picker.item()], [MingaEditor.UI.Picker.Candidate.t()], Source.fetch_meta()}
          | {:error, String.t()}

  @typep source_target :: PickerState.source_target()
  @typep source_transition :: PickerState.source_transition()

  # Mode-switching prefix map: first character → source module.
  # When a prefix character is typed as the first query char in a switchable
  # source (file picker, recent files), the picker swaps to the mapped source
  # and strips the prefix from the fuzzy query.
  # Git log no longer uses a single-letter switch, so fuzzy search input like
  # "fix" stays in the query instead of changing picker modes.
  @file_mode_prefixes %{
    ">" => MingaEditor.UI.Picker.CommandSource,
    "#" => MingaEditor.UI.Picker.ProjectSearchSource,
    "@" => MingaEditor.UI.Picker.BufferSource
  }

  @mode_prefixes %{
    MingaEditor.UI.Picker.FileSource => @file_mode_prefixes,
    MingaEditor.UI.Picker.RecentFileSource => @file_mode_prefixes
  }

  @doc """
  Opens the picker for the given source module.

  An optional context map can be passed; it is threaded into the
  `Context` struct passed to `candidates/1` so sources can use it to
  build items. Sources that need the context inside `on_select/2` must
  embed it in each `Item.id` at candidate-build time, because the picker
  is closed (modal reset to `:none`) before `on_select/2` runs. See
  `OptionScopeSource` for the canonical pattern.
  """
  @spec open(state(), module(), map() | nil) :: state()
  def open(state, source_module, context \\ nil) do
    state = cancel_current_fetch(state)
    callback_source = Source.source_identity(source_module)

    if Source.async?(source_module, callback_source) do
      open_async(state, source_module, context)
    else
      open_sync(state, source_module, context, callback_source)
    end
  end

  @doc "Opens the extension-owned picker and starts its first result page."
  @spec open_extension(state(), module(), PublicSource.owner(), term()) :: state()
  def open_extension(state, source, owner, args) do
    case PublicSource.presentation(owner, source) do
      {:ok, title, preview?, live_file_preview?} ->
        state = prepare_picker_open(state)

        origin =
          if live_file_preview? and is_integer(picker_restore_index(state)),
            do: state.workspace.buffers.active

        extension = ExtensionPicker.new(args, preview?, origin)
        max_vis = max(state.frontend.terminal_viewport.rows - 3, 5)
        picker = Picker.new([], title: title, max_visible: max_vis, results: :all)
        picker_state = PickerState.extension_loading(picker, source, owner, extension)
        state = ModalWorkflow.open(state, {:picker, PickerPayload.new(picker_state)})

        case state.shell_runtime.state.modal do
          {:picker, %PickerPayload{picker_ui: ^picker_state}} ->
            schedule_extension_page(state, picker_state, :start)

          _modal ->
            state
        end

      {:error, message} ->
        NoticeWorkflow.publish(state, message)
    end
  end

  @spec schedule_extension_page(state(), PickerState.t(), PublicContract.page_request()) ::
          state()
  defp schedule_extension_page(state, %PickerState{extension: extension} = picker_state, page) do
    {loading, revision} = PickerState.begin_fetch(picker_state, page)
    state = update_picker(state, fn _current -> loading end)

    request =
      FetchEffect.request(
        loading.source,
        loading.callback_source,
        {:page, extension.args, page},
        revision
      )

    schedule_fetch(state, request, loading.source, revision)
  end

  @spec prepare_picker_open(state()) :: state()
  defp prepare_picker_open(state) do
    state |> restore_live_origin() |> cancel_current_preview() |> cancel_current_fetch()
  end

  @spec open_sync(state(), module(), map() | nil, PickerState.callback_source()) :: state()
  defp open_sync(state, source_module, context, callback_source) do
    ctx = Context.from_editor_state(state, context)
    items = Source.candidates(source_module, ctx, callback_source)

    # A source with next steps opens even when empty, so the picker can say what to do; others stay closed.
    if items == [] and not Source.offers_next_steps?(source_module) do
      state
    else
      state = prepare_picker_open(state)
      open_with_items(state, source_module, items, context, callback_source)
    end
  end

  @spec open_async(state(), module(), map() | nil) :: state()
  defp open_async(state, source_module, context) do
    {new_state, revision} = open_loading(state, source_module, context)
    schedule_current_fetch(new_state, source_module, revision)
  end

  @spec schedule_current_fetch(state(), module(), reference()) :: state()
  defp schedule_current_fetch(state, source_module, revision) do
    picker_state = picker_state(state)

    request =
      FetchEffect.request(
        source_module,
        picker_state.callback_source,
        Context.from_editor_state(state),
        revision
      )

    schedule_fetch(state, request, source_module, revision)
  end

  @doc "Opens an async picker in its loading state without starting a fetch."
  @spec open_loading(state(), module(), map() | nil) :: {state(), reference()}
  def open_loading(state, source_module, context \\ nil) do
    state = prepare_picker_open(state)
    max_vis = max(state.frontend.terminal_viewport.rows - 3, 5)
    callback_source = Source.source_identity(source_module)

    source_context = Context.from_editor_state(state, context)

    picker =
      Picker.new([], title: Source.title(source_module, callback_source), max_visible: max_vis)
      |> filter_initial_query(source_module, context)

    new_state = clear_whichkey(state)
    layout = MingaEditor.UI.Picker.Source.layout(source_module, callback_source)

    picker_state =
      PickerState.loading(
        picker,
        source_module,
        callback_source,
        picker_restore_index(state),
        state.appearance.theme,
        context,
        layout
      )
      |> PickerState.remember_origin_cursor(picker_restore_cursor(state))

    {picker_state, revision} =
      PickerState.begin_fetch(picker_state, fetch_identity(source_module, source_context))

    new_state =
      MingaEditor.Shell.Traditional.ModalWorkflow.open(
        new_state,
        {:picker, PickerPayload.new(picker_state)}
      )

    {new_state, revision}
  end

  @spec schedule_fetch(state(), Request.t(), module(), reference()) :: state()
  defp schedule_fetch(%{effect_scheduler: nil} = state, _request, source, revision) do
    fetch_admission_failure(state, source, revision, :scheduler_unavailable)
  end

  defp schedule_fetch(state, request, source, revision) do
    case EffectScheduler.schedule(state.effect_scheduler, request) do
      {:ok, _request_id, _disposition} -> state
      {:error, reason} -> fetch_admission_failure(state, source, revision, reason)
    end
  catch
    :exit, reason -> fetch_admission_failure(state, source, revision, reason)
  end

  @spec fetch_admission_failure(state(), module(), reference(), term()) :: state()
  defp fetch_admission_failure(state, source, revision, reason) do
    message = "Picker fetch not scheduled: #{inspect(reason)}"
    identity = picker_state(state).fetch_identity
    {:ok, state} = apply_fetch_result(state, source, revision, identity, {:error, message})
    state
  end

  @spec picker_state(state()) :: PickerState.t()
  defp picker_state(%{shell_runtime: %{state: %{modal: {:picker, %PickerPayload{} = payload}}}}),
    do: payload.picker_ui

  @doc "Applies a scheduler-owned candidate result when its picker revision is live."
  @spec apply_fetch_result(state(), module(), reference(), fetch_result()) ::
          {:ok, state()} | :stale
  def apply_fetch_result(state, source_module, revision, {:ok, items, candidates, meta}) do
    apply_fetch_result(state, source_module, revision, nil, {:ok, items, candidates, meta})
  end

  def apply_fetch_result(state, source_module, revision, {:error, reason}) do
    apply_fetch_result(state, source_module, revision, nil, {:error, reason})
  end

  @doc "Applies a fetch result guarded by both scheduler revision and source identity."
  @spec apply_fetch_result(state(), module(), reference(), term() | nil, fetch_result()) ::
          {:ok, state()} | :stale
  def apply_fetch_result(
        state,
        source_module,
        revision,
        fetch_identity,
        {:ok, _items, _candidates, meta} = result
      ) do
    case live_fetch(state, source_module, revision, fetch_identity, meta) do
      {:ok, payload} ->
        {:ok, items, candidates, meta} = project_fetch_result(source_module, state, result)
        picker_state = payload.picker_ui

        new_picker_state =
          picker_state |> commit_fetch(items, candidates, meta) |> offer_fallback_when_empty()

        new_state =
          state
          |> MingaEditor.Shell.Traditional.ModalWorkflow.transition(
            {:picker, PickerPayload.put_picker_ui(payload, new_picker_state)}
          )
          |> maybe_request_extension_preview()
          |> apply_fetch_status(meta)
          |> after_fetch(source_module)

        {:ok, new_state}

      :stale ->
        :stale
    end
  end

  def apply_fetch_result(state, source_module, revision, fetch_identity, {:error, reason}) do
    case live_fetch(state, source_module, revision, fetch_identity, nil) do
      {:ok, payload} ->
        picker_state = payload.picker_ui

        new_picker_state =
          picker_state
          |> PickerState.fail_fetch(reason)
          |> maybe_invalidate_extension_fetch()

        {:ok,
         MingaEditor.Shell.Traditional.ModalWorkflow.transition(
           state,
           {:picker, PickerPayload.put_picker_ui(payload, new_picker_state)}
         )}

      :stale ->
        :stale
    end
  end

  @spec maybe_invalidate_extension_fetch(PickerState.t()) :: PickerState.t()
  defp maybe_invalidate_extension_fetch(%PickerState{extension: %ExtensionPicker{}} = ps),
    do: PickerState.invalidate_fetch(ps)

  defp maybe_invalidate_extension_fetch(ps), do: ps

  @spec commit_fetch(PickerState.t(), [Item.t()], [Picker.Candidate.t()], Source.fetch_meta()) ::
          PickerState.t()
  defp commit_fetch(
         %PickerState{extension: %ExtensionPicker{}} = ps,
         items,
         candidates,
         %{extension_page: page}
       ) do
    PickerState.commit_extension_page(ps, items, candidates, page)
  end

  defp commit_fetch(ps, items, candidates, %{project_search: result}) do
    ps
    |> PickerState.put_context(Map.put(ps.context || %{}, :project_search, result))
    |> PickerState.complete_fetch(Picker.put_candidates(ps.picker, items, candidates))
  end

  defp commit_fetch(ps, items, candidates, _meta) do
    PickerState.complete_fetch(ps, Picker.put_candidates(ps.picker, items, candidates))
  end

  @spec project_fetch_result(module(), state(), fetch_result()) :: fetch_result()
  defp project_fetch_result(AgentModelSource, state, result) do
    AgentModelSource.for_publication(
      result,
      MingaEditor.Shell.Runtime.active_session(state.shell_runtime)
    )
  end

  defp project_fetch_result(_source, _state, result), do: result

  # A route status change that arrived while this fetch ran may postdate the rows it read.
  @spec after_fetch(state(), module()) :: state()
  defp after_fetch(state, AgentModelSource), do: AgentModelSource.relist_after_fetch(state)
  defp after_fetch(state, _source), do: state

  @spec live_fetch(state(), module(), reference(), term() | nil, Source.fetch_meta() | nil) ::
          {:ok, PickerPayload.t()} | :stale
  defp live_fetch(
         %{shell_runtime: %{state: %{modal: modal}}} = state,
         source_module,
         revision,
         fetch_identity,
         meta
       ) do
    case modal do
      {:picker, %PickerPayload{picker_ui: %{source: ^source_module} = picker_ui} = payload} ->
        if PickerState.current_fetch?(picker_ui, revision, fetch_identity) and
             current_source_fetch?(state, picker_ui, fetch_identity, meta),
           do: {:ok, payload},
           else: :stale

      _ ->
        :stale
    end
  end

  defp live_fetch(_state, _source_module, _revision, _fetch_identity, _meta), do: :stale

  @spec current_source_fetch?(state(), PickerState.t(), term() | nil, Source.fetch_meta() | nil) ::
          boolean()
  defp current_source_fetch?(state, %{source: source}, fetch_identity, meta)
       when source in [FileSource, FileAttachmentSource],
       do: FileSource.current_fetch?(fetch_identity, meta, state.interaction.project_server)

  defp current_source_fetch?(state, %{source: SwitcherSource}, fetch_identity, meta),
    do: SwitcherSource.current_fetch?(fetch_identity, meta, state.interaction.project_server)

  defp current_source_fetch?(
         state,
         %{source: AgentRetainedOutputSource, context: context},
         _identity,
         _meta
       ),
       do: AgentRetainedOutputSource.current_fetch?(state, context)

  defp current_source_fetch?(_state, _picker, _fetch_identity, _meta), do: true

  defp apply_fetch_status(state, %{status: status}) when is_binary(status) do
    MingaEditor.Shell.Traditional.NoticeWorkflow.publish(state, status)
  end

  defp apply_fetch_status(state, _meta), do: state

  @spec open_with_items(
          state(),
          module(),
          [Picker.item()],
          map() | nil,
          PickerState.callback_source()
        ) :: state()
  defp open_with_items(state, source_module, items, context, callback_source) do
    max_vis = max(state.frontend.terminal_viewport.rows - 3, 5)

    picker =
      Picker.new(items,
        title: Source.title(source_module, callback_source),
        max_visible: max_vis,
        results: picker_results(source_module)
      )

    new_state = clear_whichkey(state)
    layout = MingaEditor.UI.Picker.Source.layout(source_module, callback_source)

    picker_state =
      %PickerState{
        picker: picker,
        source: source_module,
        callback_source: callback_source,
        restore: picker_restore_index(state),
        restore_theme: state.appearance.theme,
        context: context,
        layout: layout
      }
      |> PickerState.begin_query_session()
      |> PickerState.remember_origin_cursor(picker_restore_cursor(state))
      |> offer_fallback_when_empty()

    MingaEditor.Shell.Traditional.ModalWorkflow.open(
      new_state,
      {:picker, PickerPayload.new(picker_state)}
    )
  end

  @spec picker_results(module()) :: :bounded | :all
  defp picker_results(MingaEditor.UI.Picker.CommandHelpSource), do: :all
  defp picker_results(_source), do: :bounded

  @spec clear_whichkey(state()) :: state()
  defp clear_whichkey(state),
    do: MingaEditor.Shell.Traditional.WhichKeyWorkflow.dismiss(state)

  @doc """
  Records how many result rows the frontend's picker list shows.

  The report counts only when it names the open picker. A report from a picker that has closed or been replaced is dropped.
  """
  @spec report_fit(state(), non_neg_integer(), pos_integer()) :: state()
  def report_fit(
        %{
          shell_runtime: %{
            state: %{modal: {:picker, %{picker_ui: %PickerState{} = picker_state}}}
          }
        } =
          state,
        generation,
        rows
      )
      when is_integer(rows) and rows > 0 do
    if PickerState.shown_as?(picker_state, generation) do
      EditorState.report_picker_rows(state, rows)
    else
      state
    end
  end

  def report_fit(state, _generation, _rows), do: state

  @doc "Replaces the native picker's complete query when the correlated edit is current."
  @spec replace_query(state(), non_neg_integer(), non_neg_integer(), String.t()) :: state()
  def replace_query(
        %{
          shell_runtime: %{
            state: %{
              modal:
                {:picker,
                 %{
                   picker_ui: %PickerState{picker: %Picker{}} = picker_state
                 }}
            }
          }
        } = state,
        generation,
        edit_seq,
        query
      )
      when is_binary(query) do
    # A picker with nothing to filter takes no text, so a late native edit changes nothing.
    if PickerState.current_query_edit?(picker_state, generation, edit_seq) and
         not PickerState.list_keys?(picker_state) do
      replace_current_query(state, picker_state, query, edit_seq)
    else
      state
    end
  end

  def replace_query(state, _generation, _edit_seq, _query), do: state

  @doc "Appends decoded paste text to the current picker query."
  @spec append_query(state(), String.t()) :: state()
  def append_query(state, ""), do: state

  def append_query(
        %{
          shell_runtime: %{
            state: %{
              modal:
                {:picker,
                 %{
                   picker_ui:
                     %PickerState{
                       picker: %Picker{} = picker,
                       acknowledged_query_edit_seq: edit_seq
                     } = picker_state
                 }}
            }
          }
        } = state,
        text
      ) do
    # A picker with nothing to filter takes no text, pasted or typed.
    if Picker.list_keys?(picker) do
      state
    else
      query = PickerState.mode_prefix(picker_state) <> picker.query <> text
      replace_current_query(state, picker_state, query, edit_seq + 1)
    end
  end

  def append_query(state, _text), do: state

  @spec replace_current_query(state(), PickerState.t(), String.t(), non_neg_integer()) ::
          state()
  defp replace_current_query(
         state,
         %PickerState{source: DirectorySource, context: %FilesystemContext{} = context} =
           picker_state,
         query,
         edit_seq
       ) do
    update_filesystem_query(state, picker_state, context, query, edit_seq)
  end

  defp replace_current_query(
         state,
         %PickerState{
           source: FileSource,
           context: %{find_file_session: %FindFileSession{} = session}
         } = picker_state,
         query,
         edit_seq
       ) do
    if FilesystemQuery.explicit_path_intent?(query) do
      switch_to_directory_query(
        state,
        picker_state,
        FilesystemQuery.parse(session, query),
        edit_seq
      )
    else
      replace_project_query(state, picker_state, query, edit_seq)
    end
  end

  defp replace_current_query(
         state,
         %PickerState{source: WorkspaceSymbolSource} = picker_state,
         query,
         edit_seq
       ) do
    requery_server_filtered(state, picker_state, query, edit_seq)
  end

  defp replace_current_query(
         state,
         %PickerState{
           picker: %Picker{} = picker,
           source_switch: {:switched, _original_source, mode_prefix}
         },
         query,
         edit_seq
       ) do
    normalized_query = String.replace_prefix(query, mode_prefix, "")
    install_query_edit(state, picker, normalized_query, edit_seq)
  end

  defp replace_current_query(
         state,
         %PickerState{picker: %Picker{} = picker} = picker_state,
         query,
         edit_seq
       ) do
    case String.next_grapheme(query) do
      {prefix, remaining_query} ->
        case maybe_switch_mode(state, picker_state, prefix) do
          {:switched, new_state} ->
            install_switched_query_edit(new_state, remaining_query, edit_seq)

          :no_switch ->
            install_query_edit(state, picker, query, edit_seq)
        end

      nil ->
        install_query_edit(state, picker, query, edit_seq)
    end
  end

  # The language server filters workspace symbols, so every query edit starts a new fetch for that query.
  # The local match query stays empty so the picker never hides a row the server returned.
  # Starting the fetch stops the superseded one, and the query tags the fetch so a late result is stale.
  @spec requery_server_filtered(state(), PickerState.t(), String.t(), non_neg_integer()) ::
          state()
  defp requery_server_filtered(
         state,
         %PickerState{picker: picker, source: source, callback_source: callback_source} =
           picker_state,
         query,
         edit_seq
       ) do
    state = cancel_current_fetch(state)
    picker = picker |> Picker.replace_items([]) |> Picker.filter_with_match_query(query, "")

    {loading_picker_state, revision} =
      picker_state
      |> PickerState.accept_query_edit(picker, edit_seq)
      |> PickerState.begin_fetch(query)

    loading_state = update_picker(state, fn _current -> loading_picker_state end)
    context = Context.from_editor_state(loading_state)
    request = FetchEffect.request(source, callback_source, context, revision)
    schedule_fetch(loading_state, request, source, revision)
  end

  @spec replace_project_query(state(), PickerState.t(), String.t(), non_neg_integer()) :: state()
  defp replace_project_query(state, %PickerState{picker: picker} = picker_state, query, edit_seq) do
    case String.next_grapheme(query) do
      {prefix, remaining_query} ->
        case maybe_switch_mode(state, picker_state, prefix) do
          {:switched, new_state} ->
            install_switched_query_edit(new_state, remaining_query, edit_seq)

          :no_switch ->
            install_query_edit(state, picker, query, edit_seq)
        end

      nil ->
        install_query_edit(state, picker, query, edit_seq)
    end
  end

  @spec update_filesystem_query(
          state(),
          PickerState.t(),
          FilesystemContext.t(),
          String.t(),
          non_neg_integer()
        ) :: state()
  defp update_filesystem_query(state, picker_state, context, query, edit_seq) do
    session = context.query.session

    if FindFileSession.project_backed?(session) and
         not FilesystemQuery.explicit_path_intent?(query) do
      restore_project_query(state, picker_state, session, query, edit_seq)
    else
      next_query = filesystem_query(session, query)

      if listing_reusable?(picker_state, next_query) do
        reuse_directory_listing(state, picker_state, next_query, edit_seq)
      else
        switch_to_directory_query(state, picker_state, next_query, edit_seq)
      end
    end
  end

  @spec filesystem_query(FindFileSession.t(), String.t()) :: FilesystemQuery.t()
  defp filesystem_query(%FindFileSession{project_root: nil} = session, ""),
    do: FilesystemQuery.initial(session)

  defp filesystem_query(%FindFileSession{} = session, query),
    do: FilesystemQuery.parse(session, query)

  @spec reuse_directory_listing(
          state(),
          PickerState.t(),
          FilesystemQuery.t(),
          non_neg_integer()
        ) :: state()
  defp reuse_directory_listing(
         state,
         %PickerState{picker: picker} = picker_state,
         next_query,
         edit_seq
       ) do
    rebound = rebind_directory_listing(picker, next_query)
    next_context = FilesystemContext.new(next_query)

    update_picker(state, fn _current ->
      picker_state
      |> PickerState.put_context(next_context)
      |> PickerState.accept_query_edit(rebound, edit_seq)
      |> PickerState.invalidate_fetch()
    end)
  end

  @spec listing_reusable?(PickerState.t(), FilesystemQuery.t()) :: boolean()
  defp listing_reusable?(
         %PickerState{load_status: :ready, context: %FilesystemContext{query: current}},
         next_query
       ),
       do: FilesystemQuery.same_directory?(current, next_query)

  defp listing_reusable?(%PickerState{}, _next_query), do: false

  @spec rebind_directory_listing(Picker.t(), FilesystemQuery.t()) :: Picker.t()
  defp rebind_directory_listing(picker, query) do
    picker
    |> Picker.replace_items(DirectorySource.rebind(picker.items, query))
    |> Picker.filter_with_match_query(query.text, FilesystemQuery.filter_text(query))
  end

  @spec switch_to_directory_query(
          state(),
          PickerState.t(),
          FilesystemQuery.t(),
          non_neg_integer()
        ) :: state()
  defp switch_to_directory_query(state, picker_state, query, edit_seq) do
    state = cancel_current_fetch(state)
    callback_source = Source.source_identity(DirectorySource)
    target = {DirectorySource, callback_source, Source.layout(DirectorySource, callback_source)}
    picker = empty_query_picker(state, DirectorySource, callback_source, query)
    context = FilesystemContext.new(query)

    loading =
      picker_state
      |> PickerState.retarget_with_context(picker, target, context)
      |> PickerState.accept_query_edit(picker, edit_seq)
      |> PickerState.begin_fetch(query.identity)

    {loading_picker_state, revision} = loading
    loading_state = update_picker(state, fn _current -> loading_picker_state end)

    request =
      FetchEffect.request(
        DirectorySource,
        callback_source,
        Context.from_editor_state(loading_state),
        revision
      )

    schedule_fetch(loading_state, request, DirectorySource, revision)
  end

  @spec restore_project_query(
          state(),
          PickerState.t(),
          FindFileSession.t(),
          String.t(),
          non_neg_integer()
        ) :: state()
  defp restore_project_query(state, picker_state, session, query, edit_seq) do
    state = cancel_current_fetch(state)
    callback_source = Source.source_identity(FileSource)
    target = {FileSource, callback_source, Source.layout(FileSource, callback_source)}
    picker = empty_query_picker(state, FileSource, callback_source, query)
    context = FindFileSession.project_context(session)

    {loading_picker_state, revision} =
      picker_state
      |> PickerState.retarget_with_context(picker, target, context)
      |> PickerState.accept_query_edit(picker, edit_seq)
      |> PickerState.begin_fetch()

    loading_state = update_picker(state, fn _current -> loading_picker_state end)

    request =
      FetchEffect.request(
        FileSource,
        callback_source,
        Context.from_editor_state(loading_state),
        revision
      )

    schedule_fetch(loading_state, request, FileSource, revision)
  end

  @spec empty_query_picker(
          state(),
          module(),
          PickerState.callback_source(),
          String.t() | FilesystemQuery.t()
        ) ::
          Picker.t()
  defp empty_query_picker(state, source, callback_source, query) do
    max_vis = max(state.frontend.terminal_viewport.rows - 3, 5)

    picker = Picker.new([], title: Source.title(source, callback_source), max_visible: max_vis)
    filter_empty_picker(picker, query)
  end

  @spec filter_empty_picker(Picker.t(), String.t() | FilesystemQuery.t()) :: Picker.t()
  defp filter_empty_picker(picker, %FilesystemQuery{} = query) do
    Picker.filter_with_match_query(picker, query.text, FilesystemQuery.filter_text(query))
  end

  defp filter_empty_picker(picker, query) when is_binary(query), do: Picker.filter(picker, query)

  @spec install_switched_query_edit(state(), String.t(), non_neg_integer()) :: state()
  defp install_switched_query_edit(state, "", edit_seq),
    do: acknowledge_query_edit(state, edit_seq)

  defp install_switched_query_edit(
         %{
           shell_runtime: %{
             state: %{modal: {:picker, %{picker_ui: %PickerState{picker: %Picker{} = picker}}}}
           }
         } = state,
         query,
         edit_seq
       ) do
    install_query_edit(state, picker, query, edit_seq)
  end

  @spec install_query_edit(state(), Picker.t(), String.t(), non_neg_integer()) :: state()
  defp install_query_edit(state, picker, query, edit_seq) do
    filtered = Picker.filter(picker, query)

    state =
      update_picker(state, fn ps ->
        PickerState.accept_query_edit(ps, picker_fallback(ps, filtered), edit_seq)
      end)

    maybe_preview_selection(state)
  end

  @spec acknowledge_query_edit(state(), non_neg_integer()) :: state()
  defp acknowledge_query_edit(state, edit_seq) do
    update_picker(state, fn picker_state ->
      PickerState.accept_query_edit(picker_state, picker_state.picker, edit_seq)
    end)
  end

  @doc """
  Handles a key event while the picker is open.

  The key resolves through the `:picker` keymap scope (`Minga.Keymap.Scope.Picker`) first; a bound key runs its picker command. Any other key edits the query: printable keys insert, backspace and `⌃H` delete, `⌃W` deletes a word and `⌃U` clears the query. While the act menu is open, the same commands move through and run its actions, and typing does nothing.

  Returns either `state` or `{state, action}` when the caller must dispatch
  a command (e.g. command-palette selection).
  """
  @spec handle_key(state(), non_neg_integer(), non_neg_integer()) ::
          state() | {state(), action()}
  def handle_key(
        %{shell_runtime: %{state: %{modal: {:picker, %PickerPayload{picker_ui: picker_state}}}}} =
          state,
        codepoint,
        mods
      ) do
    case PickerState.resolve_key(
           picker_state,
           {codepoint, mods},
           state.interaction.keymap_server
         ) do
      {:command, command} -> run_command(state, picker_state, command)
      _unbound -> unbound_key(state, picker_state, codepoint, mods)
    end
  end

  def handle_key(state, _cp, _mods), do: state

  # A picker with nothing to filter takes no text, so a key it does not bind does nothing.
  @spec unbound_key(state(), PickerState.t(), non_neg_integer(), non_neg_integer()) ::
          state() | {state(), action()}
  defp unbound_key(state, picker_state, codepoint, mods) do
    if PickerState.list_keys?(picker_state),
      do: state,
      else: edit_query(state, picker_state, codepoint, mods)
  end

  @doc "Returns the keymap context for the open picker: `⌃V` is bound only when its source shows the selection in the focused window."
  @spec picker_keymap_context(state(), PickerState.t()) :: keyword()
  def picker_keymap_context(state, %PickerState{} = picker_state),
    do: PickerState.keymap_context(picker_state, state.interaction.keymap_server)

  # ── Picker commands ─────────────────────────────────────────────────────────

  @typedoc "A command bound in the `:picker` keymap scope."
  @type picker_command ::
          :picker_next
          | :picker_prev
          | :picker_select
          | :picker_cancel
          | :picker_complete
          | :picker_page_down
          | :picker_page_up
          | :picker_act_menu
          | :picker_open_split
          | :picker_quickfix
          | :picker_toggle_pin

  @spec run_command(state(), PickerState.t(), picker_command() | atom()) ::
          state() | {state(), action()}

  defp run_command(state, %PickerState{}, :picker_cancel), do: cancel_picker(state)

  defp run_command(
         state,
         %PickerState{picker: picker, source: source, callback_source: callback_source},
         :picker_select
       ) do
    case Picker.selected_item(picker) do
      nil -> state |> restore_picker_origin() |> close()
      item -> select_item(state, item, source, callback_source)
    end
  end

  defp run_command(state, %PickerState{picker: picker}, :picker_next),
    do: move_selection(state, Picker.move_down(picker))

  defp run_command(state, %PickerState{picker: picker}, :picker_prev),
    do: move_selection(state, Picker.move_up(picker))

  defp run_command(state, %PickerState{picker: picker}, :picker_page_down),
    do: move_selection(state, Picker.page_down(picker, page_rows(state)))

  defp run_command(state, %PickerState{picker: picker}, :picker_page_up),
    do: move_selection(state, Picker.page_up(picker, page_rows(state)))

  # Empty states and derived rows are actions, not suggestions to complete.
  defp run_command(
         state,
         %PickerState{picker: %Picker{match_count: 0}},
         :picker_complete
       ),
       do: state

  defp run_command(state, %PickerState{picker: %Picker{}, source: source} = ps, :picker_complete) do
    if Source.completes?(source),
      do: complete_selected_item(state),
      else: complete_selected_query(state, ps)
  end

  defp run_command(state, %PickerState{activation_offer: offer} = ps, :picker_act_menu) do
    case selected_offer(ps) do
      {id, _, _} -> open_act_menu(state, offer.generation, id)
      nil -> state
    end
  end

  defp run_command(state, %PickerState{} = ps, :picker_quickfix),
    do: send_matches_to_quickfix(state, ps)

  defp run_command(
         state,
         %PickerState{picker: picker, source: source, callback_source: callback_source},
         :picker_open_split
       ) do
    case Picker.selected_item(picker) do
      nil ->
        state

      %Item{id: {:next_step, _step}} = item ->
        select_item(state, item, source, callback_source)

      item ->
        open_in_split(state, item, source, callback_source)
    end
  end

  # `⌃T` pins or unpins the highlighted file and keeps the picker open, so the row shows its new place at once.
  defp run_command(state, %PickerState{picker: picker, source: source}, :picker_toggle_pin) do
    with %Item{} = item <- Picker.selected_item(picker),
         path when is_binary(path) <- Source.pin_path(source, item) do
      state |> MingaEditor.PinWorkflow.toggle(path) |> refresh_items()
    else
      _no_file_row -> state
    end
  end

  # A user override may bind a picker key to a command this scope does not run.
  defp run_command(state, %PickerState{}, _command), do: state

  @spec selected_offer(PickerState.t()) :: {pos_integer(), non_neg_integer(), Item.t()} | nil
  defp selected_offer(%PickerState{picker: picker, activation_offer: offer}) do
    Enum.find(ActivationOffer.offered_items(offer), fn {_id, index, _item} ->
      index == picker.selected
    end)
  end

  @spec send_matches_to_quickfix(state(), PickerState.t()) :: state()
  defp send_matches_to_quickfix(state, %PickerState{load_status: :ready} = ps) do
    with {id, _index, %Item{} = item} <- selected_offer(ps),
         {kind, _, _} = batch when kind in [:project_files, :directory_files, :locations] <-
           match_offer(ps, item),
         source =
           {ps.activation_offer.generation, id, ps.acknowledged_query_edit_seq, item, batch},
         {:pending, next, effect} <- act_on_item(state, source, {:matches, :quickfix}),
         :ok <- MatchEffect.start(next, effect) do
      next
    else
      {:error, :picker_action_unavailable} ->
        NoticeWorkflow.publish(state, "Could not send the matches to Quickfix")

      {:error, :choice_not_found} ->
        stale_activation(state)

      _unavailable ->
        NoticeWorkflow.publish(state, "No file locations to send to Quickfix")
    end
  end

  defp send_matches_to_quickfix(state, %PickerState{load_status: :loading}),
    do:
      NoticeWorkflow.publish(
        state,
        "Wait for the current matches before sending them to Quickfix"
      )

  defp send_matches_to_quickfix(state, %PickerState{}), do: state

  # A page is the rows the frontend reported it shows, never a count derived here.
  @spec page_rows(state()) :: pos_integer()
  defp page_rows(state), do: EditorState.picker_page_rows(state)

  @spec move_selection(state(), Picker.t()) :: state()
  defp move_selection(state, new_picker) do
    state
    |> update_picker(&PickerState.update_picker(&1, new_picker))
    |> maybe_preview_selection()
  end

  # Opens the item in a vertical split.
  # The picker closes and the window splits.
  # The source then shows the item in the focused window, and the other window keeps what it showed.
  # A selection the source keeps open or rejects behaves as it does on Enter.
  @spec open_in_split(state(), Picker.item(), module(), PickerState.callback_source()) ::
          state() | {state(), action()}
  defp open_in_split(state, item, source, callback_source) do
    context = selection_context(state, source)

    case Source.selection_disposition(source, item, context, callback_source) do
      :accept ->
        state
        |> restore_picker_origin()
        |> close()
        |> MingaEditor.Commands.Movement.execute(:split_vertical)
        |> then(&Source.on_open_split(source, item, &1, callback_source))

      _stay_open_or_reject ->
        select_single_item(state, item, source, callback_source)
    end
  end

  # ── Query editing ───────────────────────────────────────────────────────────

  @spec edit_query(state(), PickerState.t(), non_neg_integer(), non_neg_integer()) :: state()
  defp edit_query(state, %PickerState{} = picker_state, cp, _mods) when cp in [8, 127],
    do: delete_backward(state, picker_state)

  defp edit_query(state, %PickerState{} = picker_state, codepoint, 0)
       when codepoint >= 32 and codepoint <= 0x10FFFF do
    case printable_char(codepoint) do
      nil -> state
      char -> type_printable_char(state, picker_state, char)
    end
  end

  defp edit_query(state, %PickerState{} = picker_state, codepoint, mods) do
    case LineEdit.edit_for_key({codepoint, mods}) do
      :delete_backward ->
        delete_backward(state, picker_state)

      edit when edit in [:delete_word_backward, :delete_to_start] ->
        line_edit(state, picker_state, edit)

      # The query has no cursor of its own, so ⌃A and ⌃E have nothing to move.
      _no_query_edit ->
        state
    end
  end

  @spec printable_char(non_neg_integer()) :: String.t() | nil
  defp printable_char(codepoint) do
    <<codepoint::utf8>>
  rescue
    ArgumentError -> nil
  end

  # Backspace returns to the original source when it empties a switched picker.
  # Sources whose query drives a fetch take the edit through replace_current_query.
  @spec delete_backward(state(), PickerState.t()) :: state()
  defp delete_backward(
         state,
         %PickerState{
           picker: %Picker{} = picker,
           source: source,
           acknowledged_query_edit_seq: edit_seq
         } = picker_state
       )
       when source in [DirectorySource, WorkspaceSymbolSource] do
    next_query = String.slice(picker.query, 0, max(String.length(picker.query) - 1, 0))
    replace_current_query(state, picker_state, next_query, edit_seq + 1)
  end

  defp delete_backward(state, %PickerState{picker: %Picker{} = picker} = picker_state) do
    case {Picker.backspace(picker), picker_state.source_switch} do
      {%Picker{query: ""}, {:switched, _original_source, _prefix}} ->
        switch_back_to_original(state)

      {%Picker{} = new_picker, _source_switch} ->
        state =
          update_picker(state, &PickerState.update_picker(&1, picker_fallback(&1, new_picker)))

        maybe_preview_selection(state)
    end
  end

  defp delete_backward(state, %PickerState{}), do: state

  # ⌃W and ⌃U edit the query after any mode prefix, so a switched source stays switched.
  @spec line_edit(state(), PickerState.t(), LineEdit.edit()) :: state()
  defp line_edit(
         state,
         %PickerState{picker: %Picker{query: query}, acknowledged_query_edit_seq: edit_seq} =
           picker_state,
         edit
       ) do
    {next_query, _cursor} = LineEdit.apply(edit, query, String.length(query))

    case next_query do
      ^query ->
        state

      _changed ->
        query = PickerState.mode_prefix(picker_state) <> next_query
        replace_current_query(state, picker_state, query, edit_seq + 1)
    end
  end

  defp line_edit(state, %PickerState{}, _edit), do: state

  @doc "Activates an item resolved by `MingaEditor.Target` in the same editor snapshot."
  @spec activate_item(state(), non_neg_integer(), Item.t()) :: state() | {state(), action()}
  def activate_item(state, index, %Item{} = item) do
    select_resolved_item(state, picker_state(state), index, item)
  end

  @spec select_resolved_item(state(), PickerState.t(), non_neg_integer(), Item.t()) ::
          state() | {state(), action()}
  defp select_resolved_item(state, picker_state, index, item) do
    selected_picker = Picker.select_index(picker_state.picker, index)
    state = install_picker(state, PickerState.update_picker(picker_state, selected_picker))
    select_item(state, item, picker_state.source, picker_state.callback_source)
  end

  @type act_source ::
          {non_neg_integer(), pos_integer(), non_neg_integer(), Item.t(),
           MatchEffect.offer() | nil}

  @type menu_action :: :default | {:source, term()} | {:matches, MatchEffect.action()}
  @type action_result ::
          {:ok, state()} | {:pending, state(), MatchEffect.t()} | {:error, :choice_not_found}

  @doc "Opens on the exact item offered by this picker, including an item under the pointer."
  @spec open_act_menu(state(), non_neg_integer(), pos_integer()) :: state()
  def open_act_menu(
        %{shell_runtime: %{state: %{modal: {:picker, %PickerPayload{picker_ui: ps}}}}} = state,
        generation,
        id
      ) do
    case PickerState.resolve_item_activation(ps, generation, id) do
      {:ok, _index, %Item{id: {:next_step, _step}}} ->
        state

      {:ok, _index, %Item{} = item} ->
        {lead, choices} = menu_choices(ps, item)
        batch = match_offer(ps, item)
        source = {generation, id, ps.acknowledged_query_edit_seq, item, batch}

        menu =
          ActMenu.new(
            item.label,
            :neutral,
            nil,
            {:picker, source},
            lead,
            choices ++ match_choices(batch)
          )

        ActMenuWorkflow.replace(state, menu)

      :error ->
        stale_activation(state)
    end
  end

  def open_act_menu(state, _generation, _id), do: state

  @doc "Runs an action only on the still-current item and query captured by the menu."
  @spec act_on_item(state(), act_source(), menu_action()) :: action_result()
  def act_on_item(state, source, action) do
    case live_menu_source(state, source) do
      {:ok, ps, index, item} -> perform_menu_action(state, ps, index, item, source, action)
      :stale -> {:error, :choice_not_found}
    end
  end

  @spec live_menu_source(state(), act_source()) ::
          {:ok, PickerState.t(), non_neg_integer(), Item.t()} | :stale
  defp live_menu_source(state, {generation, id, query_edit_seq, item, batch}) do
    target = %MingaEditor.Target{
      surface: :picker,
      intent: :resolve,
      generation: generation,
      item_id: <<id::32>>
    }

    with {:ok, {:picker_item, index, ^item}} <- MingaEditor.Target.resolve(state, target),
         %PickerState{acknowledged_query_edit_seq: ^query_edit_seq} = ps <- picker_state(state),
         :ok <- live_match_query(ps, batch) do
      {:ok, ps, index, item}
    else
      _stale -> :stale
    end
  end

  @spec live_match_query(PickerState.t(), MatchEffect.offer() | nil) :: :ok | :stale
  defp live_match_query(_ps, nil), do: :ok

  defp live_match_query(
         %PickerState{picker: %Picker{query: query, match_query: matched_query}},
         {_, %Picker{query: query, match_query: matched_query}, _count}
       ),
       do: :ok

  defp live_match_query(_ps, _offer), do: :stale

  @spec perform_menu_action(
          state(),
          PickerState.t(),
          non_neg_integer(),
          Item.t(),
          act_source(),
          menu_action()
        ) :: action_result()
  defp perform_menu_action(state, ps, index, item, _source, :default) do
    case select_resolved_item(state, ps, index, item) do
      {next, {:execute_command, command}} -> {:ok, MingaEditor.dispatch_command(next, command)}
      next -> {:ok, next}
    end
  end

  defp perform_menu_action(state, ps, _index, item, _source, {:source, action}) do
    actions = current_item_actions(ps, item)

    case Enum.find(actions, fn {_label, id} -> id == action end) do
      nil -> {:error, :choice_not_found}
      _current -> {:ok, run_source_action(state, ps, action, item)}
    end
  end

  defp perform_menu_action(
         state,
         %PickerState{load_status: load_status},
         _index,
         item,
         {_, _, _, _, {kind, _, _count}} = source,
         {:matches, action}
       )
       when action != :quickfix or load_status == :ready do
    case current_match_context(state, item, kind) do
      :ok -> {:pending, state, MatchEffect.new(source, action)}
      :stale -> {:error, :choice_not_found}
    end
  end

  defp perform_menu_action(_state, _ps, _index, _item, _source, {:matches, _action}),
    do: {:error, :choice_not_found}

  @doc "Applies a background match result only to the live picker session that requested it."
  @spec finish_match_action(
          state(),
          act_source(),
          MatchEffect.action(),
          MatchEffect.result(),
          MingaEditor.Effect.Outcome.t()
        ) ::
          ResultListWorkflow.applied() | {:pending_open, state()} | :stale
  def finish_match_action(state, source, action, value, outcome) do
    if current_match_offer?(state, source) do
      apply_match_action(state |> restore_picker_origin() |> close(), action, value, outcome)
    else
      :stale
    end
  end

  @doc "Tests whether the exact picker offer can still receive a terminal outcome."
  @spec current_match_offer?(state(), act_source()) :: boolean()
  def current_match_offer?(state, {_, _, _, item, {kind, _, _count}} = source) do
    case live_menu_source(state, source) do
      {:ok, _, _, ^item} -> current_match_context(state, item, kind) == :ok
      _stale -> false
    end
  end

  @spec apply_match_action(
          state(),
          MatchEffect.action(),
          MatchEffect.result(),
          MingaEditor.Effect.Outcome.t()
        ) ::
          ResultListWorkflow.applied() | {:pending_open, state()}
  defp apply_match_action(state, :export, {:result_list, list, content}, _outcome),
    do: ResultListWorkflow.export(state, list, content)

  defp apply_match_action(state, :quickfix, {:result_list, list, nil}, _outcome),
    do: {ResultListWorkflow.send_to_quickfix(state, list), :ok}

  defp apply_match_action(state, :open, {:result_list, list, nil}, outcome),
    do: {:pending_open, ResultListWorkflow.open_all(state, list, outcome)}

  defp apply_match_action(state, :close_buffers, {:close_buffers, items}, _outcome),
    do: BufferSource.close_matches(items, state)

  @spec match_offer(PickerState.t(), Item.t()) :: MatchEffect.offer() | nil
  defp match_offer(%PickerState{picker: %Picker{match_count: 0}}, _item), do: nil

  defp match_offer(%PickerState{source: source, picker: picker}, %Item{
         id: %ProjectFileCandidate{}
       })
       when source in [FileSource, RecentFileSource],
       do: {:project_files, picker, picker.match_count}

  defp match_offer(%PickerState{source: DirectorySource, picker: picker}, _item) do
    case Picker.count_matching(picker, &match?(%Item{id: %FilesystemCandidate{kind: :file}}, &1)) do
      0 -> nil
      count -> {:directory_files, picker, count}
    end
  end

  defp match_offer(%PickerState{source: source, picker: picker}, _item)
       when source in [
              ProjectSearchSource,
              LocationSource,
              TodoSearchSource,
              WorkspaceSymbolSource
            ],
       do: {:locations, picker, picker.match_count}

  defp match_offer(%PickerState{source: source, picker: picker}, _item)
       when source in [BufferSource, BufferAllSource],
       do: {:buffers, picker, picker.match_count}

  defp match_offer(_ps, _item), do: nil

  @spec match_choices(MatchEffect.offer() | nil) :: [ActMenu.choice()]
  defp match_choices(nil), do: []

  defp match_choices({:buffers, _picker, count}) do
    [
      {"Matches", "X", "Close #{count} matching buffers", "", "", true,
       {:picker, {:matches, :close_buffers}}}
    ]
  end

  defp match_choices({kind, _picker, count}) do
    [
      {"Matches", "A", "Open all #{count} matches", "", "", false, {:picker, {:matches, :open}}},
      {"Matches", "E", "Export #{count} to a buffer", "", "", false,
       {:picker, {:matches, :export}}}
    ] ++ quickfix_choice(kind)
  end

  @spec quickfix_choice(MatchEffect.kind()) :: [ActMenu.choice()]
  defp quickfix_choice(kind) when kind in [:project_files, :directory_files] do
    [
      {"Matches", "Q", "Send matches to Quickfix", "", "", false,
       {:picker, {:matches, :quickfix}}}
    ]
  end

  defp quickfix_choice(_kind), do: []

  @spec current_match_context(state(), Item.t(), MatchEffect.kind()) :: :ok | :stale
  defp current_match_context(
         state,
         %Item{id: %ProjectFileCandidate{} = candidate},
         :project_files
       ) do
    if FileSource.current_candidate?(candidate, state.interaction.project_server),
      do: :ok,
      else: :stale
  end

  defp current_match_context(
         state,
         %Item{id: %FilesystemCandidate{} = candidate},
         :directory_files
       ) do
    %PickerState{context: %FilesystemContext{} = context} = picker_state(state)
    if DirectorySource.current_candidate?(candidate, context), do: :ok, else: :stale
  end

  defp current_match_context(_state, _item, _kind), do: :ok

  @spec menu_choices(PickerState.t(), Item.t()) :: {[ActMenu.choice()], [ActMenu.choice()]}
  defp menu_choices(ps, item) do
    case current_item_actions(ps, item) do
      [] ->
        # A source's ordinary selection can discard data or uninstall a tool.
        {[],
         [
           {"This item", "x", "Choose this item", "", "Runs this picker’s normal selection", true,
            {:picker, :default}}
         ]}

      actions ->
        project_source_actions(actions)
    end
  end

  @spec project_source_actions([Source.action_entry()]) ::
          {[ActMenu.choice()], [ActMenu.choice()]}
  defp project_source_actions(actions) do
    {lead, rest} =
      case Enum.split_while(actions, fn {_label, id} -> destructive_picker_action?(id) end) do
        {prefix, [{label, id} | suffix]} ->
          {[{"This item", "↩", label, "↩", "", false, {:picker, {:source, id}}}],
           prefix ++ suffix}

        {destructive, []} ->
          {[], destructive}
      end

    choices =
      rest
      |> Enum.with_index(?a)
      |> Enum.map(fn {{label, id}, cp} ->
        key = if cp <= ?z, do: <<cp>>, else: ""

        {"This item", key, label, "", "", destructive_picker_action?(id),
         {:picker, {:source, id}}}
      end)

    {lead, choices}
  end

  @spec destructive_picker_action?(term()) :: boolean()
  defp destructive_picker_action?(id), do: id in [:delete, :discard, :remove, :kill, :uninstall]

  @spec stale_activation(state()) :: state()
  defp stale_activation(state) do
    state
    |> MingaEditor.Shell.Traditional.NoticeWorkflow.publish(
      "Picker choice changed; select it again"
    )
    |> EditorState.reset_frontend_render_state()
  end

  @spec run_source_action(state(), PickerState.t(), term(), Item.t()) :: state()
  defp run_source_action(
         state,
         %PickerState{source: DirectorySource, callback_source: owner},
         :open,
         item
       ) do
    select_single_item(state, item, DirectorySource, owner)
  end

  defp run_source_action(
         state,
         %PickerState{
           source: source,
           callback_source: owner,
           extension: %ExtensionPicker{args: args}
         },
         action,
         %Item{meta: %{extension_item: public_item}}
       ) do
    PublicSource.on_action(owner, source, close(state), action, public_item, args)
  end

  defp run_source_action(state, %PickerState{extension: %ExtensionPicker{}}, _action, _item),
    do: state

  defp run_source_action(
         state,
         %PickerState{source: source, callback_source: owner},
         action,
         item
       ) do
    next = state |> restore_picker_origin() |> close()
    Source.on_action(source, action, item, next, owner)
  end

  @spec type_printable_char(EditorState.t(), PickerState.t(), String.t()) :: EditorState.t()
  defp type_printable_char(
         state,
         %PickerState{
           picker: picker,
           source: source,
           acknowledged_query_edit_seq: edit_seq
         } = picker_state,
         char
       )
       when source in [DirectorySource, FileSource, WorkspaceSymbolSource] do
    query = PickerState.mode_prefix(picker_state) <> picker.query <> char
    replace_current_query(state, picker_state, query, edit_seq + 1)
  end

  defp type_printable_char(state, %PickerState{picker: picker} = picker_state, char) do
    case maybe_switch_mode(state, picker_state, char) do
      {:switched, new_state} ->
        new_state

      :no_switch ->
        new_picker = Picker.type_char(picker, char)

        state =
          update_picker(state, &PickerState.update_picker(&1, picker_fallback(&1, new_picker)))

        maybe_preview_selection(state)
    end
  end

  @spec offer_fallback_when_empty(PickerState.t()) :: PickerState.t()
  defp offer_fallback_when_empty(%PickerState{picker: picker} = state) do
    case picker_fallback(state, picker) do
      ^picker -> state
      updated -> PickerState.update_picker(state, updated)
    end
  end

  @spec picker_fallback(PickerState.t(), Picker.t()) :: Picker.t()
  defp picker_fallback(
         %PickerState{extension: %ExtensionPicker{args: args, page: :done}, load_status: :ready} =
           state,
         %Picker{query: query, filtered: []} = picker
       )
       when query != "" do
    item = PublicSource.fallback(state.callback_source, state.source, query, args)
    Picker.offer_fallback(picker, item)
  end

  defp picker_fallback(
         %PickerState{extension: nil, load_status: :ready, source: source} = state,
         %Picker{filtered: []} = picker
       )
       when is_atom(source) and not is_nil(source) do
    request = %{query: picker.query, total: length(picker.items), context: state.context}

    case Source.empty(source, request, state.callback_source) do
      nil -> picker
      empty -> Picker.offer_empty(picker, empty)
    end
  end

  defp picker_fallback(_state, picker), do: picker

  @spec select_item(
          EditorState.t(),
          Picker.item(),
          module(),
          PickerState.callback_source()
        ) :: EditorState.t() | {EditorState.t(), {:execute_command, atom()}}
  defp select_item(
         %{
           shell_runtime: %{
             state: %{modal: {:picker, %{picker_ui: %{extension: %ExtensionPicker{}}}}}
           }
         } = state,
         item,
         _source,
         _callback_source
       ),
       do: select_extension_item(state, item)

  defp select_item(state, item, source, callback_source),
    do: select_single_item(state, item, source, callback_source)

  @doc "Loads a continuation page or activates the selected extension item."
  @spec select_extension_item(state(), Item.t()) :: state()
  def select_extension_item(state, %Item{id: {:extension_more, _ref} = id}) do
    case picker_state(state) do
      %PickerState{load_status: :loading} ->
        state

      %PickerState{extension: %ExtensionPicker{page: {:more, cursor}}, picker: picker} = ps ->
        case Enum.find_index(picker.filtered, &(&1.id == id)) do
          nil ->
            state

          index ->
            ps = PickerState.update_picker(ps, Picker.select_index(picker, index))
            schedule_extension_page(state, ps, {:continue, cursor})
        end

      %PickerState{} ->
        state
    end
  end

  def select_extension_item(state, %Item{meta: %{extension_item: item}}) do
    %PickerState{source: source, callback_source: owner, extension: %ExtensionPicker{args: args}} =
      picker_state(state)

    PublicSource.on_select(owner, source, close(state), item, args)
  end

  @spec current_item_actions(PickerState.t(), Item.t()) :: [Source.action_entry()]
  defp current_item_actions(
         %PickerState{
           source: source,
           callback_source: owner,
           extension: %ExtensionPicker{args: args}
         },
         %Item{meta: %{extension_item: public_item}}
       ) do
    PublicSource.actions(owner, source, public_item, args)
  end

  defp current_item_actions(%PickerState{extension: %ExtensionPicker{}}, _item), do: []

  defp current_item_actions(
         %PickerState{source: source, callback_source: owner},
         item
       ) do
    Source.actions(source, item, owner)
  end

  @spec complete_selected_item(EditorState.t()) :: EditorState.t()
  defp complete_selected_item(state) do
    %PickerState{
      picker: picker,
      source: source,
      callback_source: callback_source,
      context: context
    } =
      picker_state(state)

    case Picker.selected_item(picker) do
      nil ->
        state

      item ->
        case Source.complete(source, item, context, callback_source) do
          {:ok, next_context} -> stay_open_selection(state, source, next_context)
          {:error, message} -> NoticeWorkflow.publish(state, message)
        end
    end
  end

  @spec complete_selected_query(state(), PickerState.t()) :: state()
  defp complete_selected_query(state, %PickerState{picker: picker, source: source}) do
    case Picker.selected_item(picker) do
      nil ->
        state

      item ->
        completed = Picker.complete(picker, completion_text(item, source), item)

        update_picker(state, &PickerState.complete_query(&1, completed))
    end
  end

  @spec completion_text(Item.t(), module()) :: String.t()
  defp completion_text(%Item{id: %ProjectFileCandidate{path: path}}, source)
       when source in [FileSource, RecentFileSource, SwitcherSource],
       do: path

  defp completion_text(item, _source), do: Candidate.label_text(item)

  @spec select_single_item(
          EditorState.t(),
          Picker.item(),
          module(),
          PickerState.callback_source()
        ) :: EditorState.t() | {EditorState.t(), {:execute_command, atom()}}
  defp select_single_item(state, item, source, callback_source) do
    context = selection_context(state, source)

    case Source.selection_disposition(source, item, context, callback_source) do
      :accept ->
        if Picker.Source.keep_open_on_select?(source, callback_source) do
          new_state = Source.on_select(source, item, state, callback_source)
          refresh_items(new_state)
        else
          run_select_and_close(state, item, source, callback_source)
        end

      {:stay_open, next_context} ->
        stay_open_selection(state, source, next_context)

      {:reject, message} ->
        MingaEditor.Shell.Traditional.NoticeWorkflow.publish(state, message)
    end
  end

  @spec selection_context(state(), module()) :: term()
  defp selection_context(state, source)
       when source in [FileSource, FileAttachmentSource, RecentFileSource, SwitcherSource],
       do: state.interaction.project_server

  defp selection_context(state, _source), do: picker_state(state).context

  @spec stay_open_selection(EditorState.t(), module(), term()) :: EditorState.t()
  defp stay_open_selection(
         state,
         DirectorySource,
         %FilesystemContext{query: query} = next_context
       ) do
    picker_state = picker_state(state)

    if listing_reusable?(picker_state, query) do
      update_picker(state, fn _current ->
        picker_state
        |> PickerState.put_context(next_context)
        |> PickerState.update_picker(rebind_directory_listing(picker_state.picker, query))
        |> PickerState.invalidate_fetch()
      end)
    else
      switch_to_directory_query(
        state,
        picker_state,
        query,
        picker_state.acknowledged_query_edit_seq
      )
    end
  end

  defp stay_open_selection(state, AgentRetainedOutputSource, %Item{} = item),
    do: AgentRetainedOutputSource.on_select(item, state)

  defp stay_open_selection(state, _source, {:nested, child_source, child_context})
       when is_atom(child_source),
       do: open_nested(state, child_source, child_context)

  defp stay_open_selection(state, _source, _context) do
    MingaEditor.Shell.Traditional.NoticeWorkflow.publish(
      state,
      "Picker source cannot keep this selection open"
    )
  end

  @doc "Reads another retained range without replacing the committed page until it succeeds."
  @spec reload_retained_output(state(), map()) :: state()
  def reload_retained_output(state, context) do
    state = cancel_current_fetch(state)
    picker_state = picker_state(state)
    picker = picker_state.picker |> Picker.filter("") |> Picker.select_index(0)

    {loading, revision} =
      picker_state
      |> PickerState.update_picker(picker)
      |> PickerState.put_context(context)
      |> PickerState.begin_fetch()

    state
    |> update_picker(fn _current -> loading end)
    |> schedule_current_fetch(AgentRetainedOutputSource, revision)
  end

  @spec run_select_and_close(
          EditorState.t(),
          Picker.item(),
          module(),
          PickerState.callback_source()
        ) :: EditorState.t() | {EditorState.t(), {:execute_command, atom()}}
  defp run_select_and_close(state, item, DirectorySource, _callback_source) do
    case DirectorySource.open(item, state) do
      {:ok, new_state} ->
        close(new_state)

      {:error, new_state, message} ->
        update_picker(new_state, &PickerState.fail_fetch(&1, message))
    end
  end

  defp run_select_and_close(state, item, source, callback_source) do
    new_state = state |> restore_picker_origin() |> close()
    new_state = Source.on_select(source, item, new_state, callback_source)

    case Map.get(new_state, :pending_command) do
      nil ->
        new_state

      cmd ->
        record_command_execution(source, cmd)
        {Map.delete(new_state, :pending_command), {:execute_command, cmd}}
    end
  end

  @spec record_command_execution(module(), term()) :: :ok
  defp record_command_execution(MingaEditor.UI.Picker.CommandSource, command_name)
       when is_atom(command_name) do
    Minga.Project.record_command(command_name)
  catch
    :exit, _ -> :ok
  end

  defp record_command_execution(_source, _command_name), do: :ok

  @spec cancel_current_fetch(state()) :: state()
  defp cancel_current_fetch(
         %{
           effect_scheduler: scheduler,
           shell_runtime: %{state: %{modal: {:picker, %{picker_ui: %{source: source}}}}}
         } = state
       )
       when is_atom(source) do
    _result = EffectScheduler.cancel_resource(scheduler, {:picker_fetch, source})
    state
  end

  defp cancel_current_fetch(state), do: state

  @spec cancel_current_preview(state()) :: state()
  defp cancel_current_preview(
         %{
           effect_scheduler: scheduler,
           shell_runtime: %{
             state: %{
               modal:
                 {:picker,
                  %{
                    picker_ui: %{
                      source: source,
                      extension: %ExtensionPicker{preview: {:pending, _, _}}
                    }
                  }}
             }
           }
         } = state
       ) do
    _result = EffectScheduler.cancel_resource(scheduler, {:picker_preview, source})
    state
  end

  defp cancel_current_preview(state), do: state

  @spec cancel_picker(state()) :: state()
  defp cancel_picker(state) do
    case picker_state(state) do
      %PickerState{extension: %ExtensionPicker{}} ->
        close(state)

      %PickerState{parent: %PickerState{}} ->
        return_to_parent(state)

      %PickerState{source: source, callback_source: owner} ->
        close(Source.on_cancel(source, state, owner))
    end
  end

  # A child picker replaces its parent in the same modal; the parent keeps its rows, query, and
  # selection. A parent whose fetch was in flight fetches again when the child returns to it; a
  # settled parent runs its source's after-fetch hook, which lists rows again only for a change that
  # arrived while the child was open.
  @spec open_nested(state(), module(), map() | nil) :: state()
  defp open_nested(state, source, context) do
    state = state |> cancel_current_preview() |> cancel_current_fetch()
    callback_source = Source.source_identity(source)
    target = {source, callback_source, Source.layout(source, callback_source)}
    max_vis = max(state.frontend.terminal_viewport.rows - 3, 5)
    title = Source.title(source, callback_source)

    if Source.async?(source, callback_source) do
      picker = Picker.new([], title: title, max_visible: max_vis)
      state = update_picker(state, &PickerState.nest(&1, picker, target, context))
      source_context = Context.from_editor_state(state)

      {loading, revision} =
        state |> picker_state() |> PickerState.begin_fetch(fetch_identity(source, source_context))

      state
      |> update_picker(fn _child -> loading end)
      |> schedule_current_fetch(source, revision)
    else
      items =
        Source.candidates(source, Context.from_editor_state(state, context), callback_source)

      picker = Picker.new(items, title: title, max_visible: max_vis)
      update_picker(state, &PickerState.nest(&1, picker, target, context))
    end
  end

  @spec return_to_parent(state()) :: state()
  defp return_to_parent(state) do
    state = state |> cancel_current_preview() |> cancel_current_fetch()
    parent = state |> picker_state() |> PickerState.return_to_parent()
    state = update_picker(state, fn _child -> parent end)

    case parent do
      %PickerState{load_status: :loading, source: source, callback_source: callback_source} ->
        refresh_async_items(state, source, callback_source)

      %PickerState{source: source} ->
        after_fetch(state, source)
    end
  end

  @doc "Closes the picker and resets picker-related state."
  @spec close(state()) :: state()
  def close(state) do
    state
    |> restore_live_origin()
    |> cancel_current_preview()
    |> cancel_current_fetch()
    |> dismiss()
  end

  @doc "Removes a live picker owned by a finalized contribution source."
  @spec remove_source(state(), PickerState.callback_source()) :: state()
  def remove_source(
        %{shell_runtime: %{state: %{modal: {:picker, %{picker_ui: %PickerState{} = picker}}}}} =
          state,
        source
      ) do
    if PickerState.owned_by?(picker, source) do
      state |> restore_live_origin() |> dismiss()
    else
      state
    end
  end

  def remove_source(state, _source), do: state

  @spec dismiss(state()) :: state()
  defp dismiss(state) do
    state = %{
      state
      | buffer_lifecycle: BufferLifecycle.expect_buffer(state.buffer_lifecycle, :open)
    }

    MingaEditor.Shell.Traditional.ModalWorkflow.dismiss(state)
  end

  @doc """
  Refreshes the picker items from the source while preserving the query
  and selection. A synchronous source keeps the selection position; an
  asynchronous source keeps the selected item when its result lands. Used by
  keep-open pickers (e.g., tool manager) and live sources to update item status.
  """
  @spec refresh_items(state()) :: state()
  def refresh_items(
        %{shell_runtime: %{state: %{modal: {:picker, %{picker_ui: %{picker: nil}}}}}} = state
      ),
      do: state

  def refresh_items(
        %{
          shell_runtime: %{
            state: %{modal: {:picker, %{picker_ui: %{extension: %ExtensionPicker{}}}}}
          }
        } = state
      ),
      do: state

  def refresh_items(
        %{
          shell_runtime: %{
            state: %{
              modal:
                {:picker,
                 %{
                   picker_ui: %{
                     picker: picker,
                     source: source,
                     callback_source: callback_source
                   }
                 }}
            }
          }
        } = state
      ) do
    if Source.async?(source, callback_source) do
      refresh_async_items(state, source, callback_source)
    else
      ctx = Context.from_editor_state(state)
      refreshed = Picker.replace_items(picker, Source.candidates(source, ctx, callback_source))
      update_picker(state, &PickerState.update_picker(&1, refreshed))
    end
  end

  @spec refresh_async_items(state(), module(), PickerState.callback_source()) :: state()
  defp refresh_async_items(state, source, callback_source) do
    state = cancel_current_fetch(state)
    current = picker_state(state)
    context = Context.from_editor_state(state)
    {loading, revision} = PickerState.begin_refresh(current, fetch_identity(source, context))
    loading_state = update_picker(state, fn _current -> loading end)
    request = FetchEffect.request(source, callback_source, context, revision)
    schedule_fetch(loading_state, request, source, revision)
  end

  @doc """
  Applies `fun` to the current PickerState inside the modal and writes back
  via MingaEditor.Shell.Traditional.ModalWorkflow.transition, keeping the modal sum type and consistency
  check in sync.

  Public so that `Input.Picker` (mouse handler) can update scroll position
  without going through the full key-handling path.
  """
  @spec update_picker(state(), (PickerState.t() -> PickerState.t())) :: state()
  def update_picker(state, fun) do
    state
    |> install_picker(fun.(picker_state(state)))
    |> maybe_request_extension_preview()
  end

  @spec install_picker(state(), PickerState.t()) :: state()
  defp install_picker(state, new_pui) do
    {:picker, payload} = state.shell_runtime.state.modal

    MingaEditor.Shell.Traditional.ModalWorkflow.transition(
      state,
      {:picker, PickerPayload.put_picker_ui(payload, new_pui)}
    )
  end

  # ── Mode switching ──────────────────────────────────────────────────────────

  # Check whether the first character in an empty query retargets the picker.
  @spec maybe_switch_mode(state(), PickerState.t(), String.t()) ::
          {:switched, state()} | :no_switch
  defp maybe_switch_mode(
         state,
         %PickerState{picker: %Picker{query: ""}, source: source},
         char
       ) do
    case @mode_prefixes do
      %{^source => %{^char => target_source}} ->
        {:switched, switch_to_source(state, target_source, char)}

      _prefixes ->
        :no_switch
    end
  end

  defp maybe_switch_mode(_state, %PickerState{}, _char), do: :no_switch

  @spec switch_to_source(state(), module(), String.t()) :: state()
  defp switch_to_source(state, new_source, prefix) do
    current = picker_state(state)
    switch_source(state, current, new_source, {:switch, prefix})
  end

  @spec switch_back_to_original(state()) :: state()
  defp switch_back_to_original(state) do
    %PickerState{source_switch: {:switched, original_source, _prefix}} =
      current =
      picker_state(state)

    switch_source(state, current, original_source, :restore)
  end

  @spec switch_source(state(), PickerState.t(), module(), source_transition()) :: state()
  defp switch_source(state, current, source, transition) do
    callback_source = Source.source_identity(source)
    target = {source, callback_source, Source.layout(source, callback_source)}

    if Source.async?(source, callback_source) do
      switch_async_source(state, current, target, transition)
    else
      switch_sync_source(state, current, target, transition)
    end
  end

  @spec switch_async_source(state(), PickerState.t(), source_target(), source_transition()) ::
          state()
  defp switch_async_source(
         state,
         current,
         {source, callback_source, _layout} = target,
         transition
       ) do
    state = cancel_current_fetch(state)
    max_vis = max(state.frontend.terminal_viewport.rows - 3, 5)
    picker = Picker.new([], title: Source.title(source, callback_source), max_visible: max_vis)
    switched = PickerState.retarget(current, picker, target, transition)
    {loading, revision} = PickerState.begin_fetch(switched)
    loading_state = update_picker(state, fn _current -> loading end)

    request =
      FetchEffect.request(
        source,
        callback_source,
        Context.from_editor_state(loading_state),
        revision
      )

    schedule_fetch(loading_state, request, source, revision)
  end

  @spec switch_sync_source(state(), PickerState.t(), source_target(), source_transition()) ::
          state()
  defp switch_sync_source(state, current, {source, callback_source, _layout} = target, transition) do
    state = cancel_current_fetch(state)
    items = Source.candidates(source, Context.from_editor_state(state), callback_source)
    max_vis = max(state.frontend.terminal_viewport.rows - 3, 5)
    picker = Picker.new(items, title: Source.title(source, callback_source), max_visible: max_vis)
    switched = PickerState.retarget(current, picker, target, transition)

    update_picker(state, fn _current -> switched end)
  end

  # ── Private helpers ──────────────────────────────────────────────────────────

  @spec picker_restore_index(state()) :: non_neg_integer() | nil
  defp picker_restore_index(state) do
    buffer = state.workspace.buffers.active
    windows = state.workspace.windows

    case Map.get(windows.map, windows.active) do
      %{content: {:buffer, ^buffer}} when is_pid(buffer) -> state.workspace.buffers.active_index
      _non_buffer_surface -> nil
    end
  end

  # The origin cursor goes with the origin buffer: previews in the same buffer move it.
  @spec picker_restore_cursor(state()) :: Minga.Buffer.position() | nil
  defp picker_restore_cursor(state) do
    case {picker_restore_index(state), state.workspace.buffers.active} do
      {idx, buffer} when is_integer(idx) and is_pid(buffer) -> Minga.Buffer.cursor(buffer)
      _no_origin -> nil
    end
  end

  # Restores the buffer that was active when the picker opened before promoting a preview.
  # Preview leaves the tab bar unchanged, so the outgoing tab must be snapshotted from
  # the original buffer, not the preview buffer currently shown in the window.
  @spec restore_picker_origin(state()) :: state()
  defp restore_picker_origin(
         %{
           shell_runtime: %{
             state: %{modal: {:picker, %{picker_ui: %{extension: %ExtensionPicker{}}}}}
           }
         } = state
       ),
       do: restore_live_origin(state)

  defp restore_picker_origin(
         %{shell_runtime: %{state: %{modal: {:picker, %{picker_ui: picker_ui}}}}} = state
       )
       when is_integer(picker_ui.restore) do
    Source.restore_origin(state, picker_ui.restore, picker_ui.restore_cursor)
  end

  defp restore_picker_origin(state), do: state

  @spec restore_live_origin(state()) :: state()
  defp restore_live_origin(
         %{shell_runtime: %{state: %{modal: {:picker, payload}}}, workspace: %{buffers: buffers}} =
           state
       ) do
    case payload.picker_ui do
      %PickerState{extension: %ExtensionPicker{live_origin: pid}}
      when is_pid(pid) and pid != buffers.active ->
        case Buffers.switch_to_pid(buffers, pid) do
          ^buffers -> state
          origin -> MingaEditor.BufferActivation.activate(state, origin, notify_shell?: false)
        end

      _picker ->
        state
    end
  end

  defp restore_live_origin(state), do: state

  @spec maybe_request_extension_preview(state()) :: state()
  defp maybe_request_extension_preview(
         %{shell_runtime: %{state: %{modal: {:picker, %PickerPayload{picker_ui: ps}}}}} = state
       ) do
    case ps do
      %PickerState{extension: %ExtensionPicker{preview?: true}, picker: picker} ->
        request_extension_preview(state, ps, Picker.selected_item(picker))

      _picker ->
        state
    end
  end

  @spec request_extension_preview(state(), PickerState.t(), Item.t() | nil) :: state()
  defp request_extension_preview(state, ps, %Item{meta: %{extension_item: item}}) do
    id = item.id

    case ps.extension.preview do
      {:pending, _revision, ^id} ->
        state

      {:resolved, ^id, _result} ->
        state

      _previous ->
        revision = make_ref()

        request =
          FetchEffect.request(
            ps.source,
            ps.callback_source,
            {:preview, item, ps.extension.args},
            revision
          )

        state =
          install_picker(state, PickerState.put_extension_preview(ps, {:pending, revision, id}))

        case submit_preview(state.effect_scheduler, request) do
          :ok ->
            state

          {:error, reason} ->
            message = "Picker preview not scheduled: #{inspect(reason)}"

            install_picker(
              restore_live_origin(state),
              PickerState.put_extension_preview(ps, {:resolved, id, {:error, message}})
            )
        end
    end
  end

  defp request_extension_preview(state, %PickerState{extension: %{preview: nil}}, _no_item),
    do: state

  defp request_extension_preview(state, ps, _no_item) do
    state
    |> cancel_current_preview()
    |> restore_live_origin()
    |> install_picker(PickerState.put_extension_preview(ps, nil))
  end

  @spec submit_preview(pid() | nil, Request.t()) :: :ok | {:error, term()}
  defp submit_preview(nil, _request), do: {:error, :scheduler_unavailable}

  defp submit_preview(scheduler, request) do
    case EffectScheduler.schedule(scheduler, request) do
      {:ok, _id, _disposition} -> :ok
      {:error, _reason} = error -> error
    end
  catch
    :exit, reason -> {:error, reason}
  end

  @doc "Installs a preview only while its source, selection, and generation are current."
  @spec apply_preview_result(
          state(),
          module(),
          PickerState.callback_source(),
          reference(),
          term(),
          PublicSource.preview_result()
        ) :: {:ok, state()} | :stale
  def apply_preview_result(
        %{shell_runtime: %{state: %{modal: {:picker, %PickerPayload{picker_ui: ps}}}}} = state,
        source,
        owner,
        revision,
        id,
        result
      ) do
    case ps do
      %PickerState{
        source: ^source,
        callback_source: ^owner,
        extension: %ExtensionPicker{preview: {:pending, ^revision, ^id}, live_origin: origin},
        picker: picker
      } ->
        if Picker.selected_id(picker) == {:extension_item, id} do
          state =
            install_picker(state, PickerState.put_extension_preview(ps, {:resolved, id, result}))

          {:ok, preview_file_live(state, origin, result)}
        else
          :stale
        end

      _picker ->
        :stale
    end
  end

  def apply_preview_result(_state, _source, _owner, _revision, _id, _result), do: :stale

  @spec preview_file_live(state(), pid() | nil, PublicSource.preview_result()) :: state()
  defp preview_file_live(state, origin, {:file, path, _lines}) when is_pid(origin) do
    preview_state = %{
      state
      | buffer_lifecycle: BufferLifecycle.expect_buffer(state.buffer_lifecycle, :preview)
    }

    case BufferRegistry.open_or_activate_path(preview_state, path, existing_target: :buffer) do
      {:ok, new_state, _pid, _status} -> new_state
      {:error, _reason} -> restore_live_origin(state)
    end
  end

  defp preview_file_live(state, _origin, _result), do: restore_live_origin(state)

  # Live preview: temporarily apply the source's on_select for the highlighted item.
  # Sets buffer_add_context to :preview so add_buffer calls inside on_select update
  # the current tab in-place instead of creating a new tab.
  @spec maybe_preview_selection(state()) :: state()
  defp maybe_preview_selection(
         %{
           shell_runtime: %{
             state: %{modal: {:picker, %{picker_ui: %{extension: %ExtensionPicker{}}}}}
           }
         } = state
       ),
       do: state

  defp maybe_preview_selection(
         %{
           shell_runtime: %{
             state: %{
               modal:
                 {:picker,
                  %{
                    picker_ui: %{
                      picker: picker,
                      source: source,
                      callback_source: callback_source
                    }
                  }}
             }
           }
         } = state
       ) do
    # Next-step rows are actions, so moving onto one never runs it.
    if Picker.Source.live_preview?(source, callback_source) and
         not Picker.offering_next_steps?(picker) do
      case Picker.selected_item(picker) do
        nil ->
          state

        item ->
          state = %{
            state
            | buffer_lifecycle: BufferLifecycle.expect_buffer(state.buffer_lifecycle, :preview)
          }

          Source.on_select(source, item, state, callback_source)
      end
    else
      state
    end
  end

  @spec initial_query(module(), term()) :: String.t()
  defp initial_query(DirectorySource, %FilesystemContext{query: query}), do: query.text

  # A caller can open a picker already narrowed, for example the file finder at a subdirectory (#4057).
  defp initial_query(_source, %{initial_query: query}) when is_binary(query), do: query
  defp initial_query(_source, _context), do: ""

  @spec filter_initial_query(Picker.t(), module(), term()) :: Picker.t()
  defp filter_initial_query(picker, DirectorySource, %FilesystemContext{query: query}) do
    Picker.filter_with_match_query(picker, query.text, FilesystemQuery.filter_text(query))
  end

  defp filter_initial_query(picker, source, context) do
    Picker.filter(picker, initial_query(source, context))
  end

  @spec fetch_identity(module(), Context.t()) :: term() | nil
  defp fetch_identity(
         DirectorySource,
         %Context{picker_ui: %{context: %FilesystemContext{query: query}}}
       ),
       do: query.identity

  defp fetch_identity(MingaEditor.UI.Picker.FileAttachmentSource, %Context{} = context),
    do: MingaEditor.UI.Picker.FileAttachmentSource.fetch_identity(context)

  defp fetch_identity(FileSource, %Context{} = context), do: FileSource.fetch_identity(context)

  defp fetch_identity(SwitcherSource, %Context{} = context),
    do: SwitcherSource.fetch_identity(context)

  defp fetch_identity(WorkspaceSymbolSource, %Context{} = context),
    do: WorkspaceSymbolSource.fetch_identity(context)

  defp fetch_identity(_source, %Context{}), do: nil
end
