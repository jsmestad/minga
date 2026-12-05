defmodule MingaEditor.UI.Picker.Source do
  @moduledoc """
  Behaviour for picker sources.

  A source provides candidates for a picker and handles the select/cancel
  actions. Implementing this behaviour is all that's needed to add a new
  picker-powered feature — no changes to the editor core required.

  ## Callbacks

  - `candidates/1` — returns the list of picker items given some context
  - `on_select/2` — called when the user selects an item; returns new editor state
  - `on_cancel/1` — optionally rolls back source-specific state when cancelled; the picker restores its opening editor location itself
  - `preview?/0` — legacy live-navigation preview flag (default: false)
  - `live_preview?/0` — whether navigating the picker should temporarily run `on_select/2` for the highlighted item (default: `preview?/0` for backwards compatibility)
  - `gui_preview?/0` — whether the GUI preview pane should be shown for this source (default: false)
  - `preview/2` — optional source-provided GUI preview content for the selected item, called with the render context
  - `title/0` — the picker title shown in the separator bar
  - `complete/2`: optionally completes the highlighted item into the picker query when the user presses Tab
  - `empty/1`: optionally says what happened when nothing matches and offers the next steps as rows (`MingaEditor.UI.Picker.Empty`)

  ## Example

      defmodule MySource do
        @behaviour MingaEditor.UI.Picker.Source

        @impl true
        def title, do: "My picker"

        @impl true
        def candidates(_context),
          do: [%MingaEditor.UI.Picker.Item{id: :a, label: "item a", description: "description"}]

        @impl true
        def on_select(item, state), do: state

      end
  """

  alias Minga.Extension.CallbackInvoker
  alias Minga.Extension.ContributionCleanup
  alias Minga.Extension.InvocationContext
  alias Minga.Buffer
  alias MingaEditor.BufferActivation
  alias MingaEditor.Frontend.Emit.Context, as: EmitContext
  alias MingaEditor.Shell.Runtime
  alias MingaEditor.State, as: EditorState
  alias MingaEditor.State.Buffers
  alias MingaEditor.State.Picker, as: PickerState
  alias MingaEditor.State.Tab
  alias MingaEditor.WindowFocus
  alias MingaEditor.UI.Picker
  alias MingaEditor.UI.Picker.Context
  alias MingaEditor.UI.Picker.Empty

  @doc "Returns the display title for this picker source."
  @callback title() :: String.t()

  @doc "Returns the list of candidates to display in the picker."
  @callback candidates(Context.t()) :: [Picker.item()]

  @doc """
  Called when the user selects an item. Returns the new editor state.

  Important: this callback runs *after* the picker has been closed
  (`state.shell_runtime.state.modal` has been reset to `:none`). Any context the
  callback needs must travel with the `Picker.item()` (typically embedded
  in `Item.id`). Reading `state.shell_runtime.state.modal` here will see `:none`.
  """
  @callback on_select(Picker.item(), MingaEditor.State.t()) :: MingaEditor.State.t()

  @typedoc "Decision made before PickerUI closes a confirmed selection."
  @type selection_disposition :: :accept | {:stay_open, term()} | {:reject, String.t()}

  @doc """
  Allows a source to navigate in the current picker or reject a stale selection before close.

  `{:stay_open, {:nested, child_source, child_context}}` opens `child_source` as a child picker in the same modal. Escape in the child returns to this picker with its query and selection; selecting a child item closes both.
  """
  @callback selection_disposition(Picker.item(), term()) :: selection_disposition()

  @typedoc "Outcome of completing a highlighted item into the picker query."
  @type completion :: {:ok, term()} | {:error, String.t()}

  @doc """
  Completes the highlighted item into the picker query, keeping the picker open.

  Tab calls this callback when the source implements it. `{:ok, next_context}` installs the next source context exactly like a `{:stay_open, next_context}` selection disposition; `{:error, message}` shows the message and leaves the picker unchanged. Otherwise, Tab puts the highlighted item's text into the query.
  """
  @callback complete(Picker.item(), term()) :: completion()

  @doc "Called when the user cancels the picker. Returns the new editor state."
  @callback on_cancel(MingaEditor.State.t()) :: MingaEditor.State.t()

  @doc "Legacy live-navigation preview flag."
  @callback preview?() :: boolean()

  @doc "Whether navigating the picker should live-preview the selection."
  @callback live_preview?() :: boolean()

  @doc "Whether the GUI preview pane should be shown for this source."
  @callback gui_preview?() :: boolean()

  @typedoc "A styled preview segment: display text, 24-bit foreground color, bold flag."
  @type preview_segment :: {String.t(), non_neg_integer(), boolean()}

  @typedoc "Render context passed to `preview/2` from the GUI emit pipeline."
  @type preview_context :: EmitContext.t()

  @doc "Returns source-provided GUI preview content for an item."
  @callback preview(Picker.item(), context :: preview_context()) :: [[preview_segment()]] | nil

  @typedoc "An alternative action: display name and action identifier."
  @type action_entry :: {name :: String.t(), action_id :: term()}

  @doc """
  Returns the list of alternative actions available for a picker item.
  The first entry is conventionally the default action.
  """
  @callback actions(Picker.item()) :: [action_entry()]

  @doc """
  Executes an alternative action on a picker item.
  Called when the user runs an action from the act menu (`⌃.`).

  Like `on_select/2`, this runs *after* the picker has been closed. Any
  context required must travel with the `Picker.item()`; do not read
  `state.shell_runtime.state.modal` here.
  """
  @callback on_action(term(), Picker.item(), MingaEditor.State.t()) :: MingaEditor.State.t()

  @typedoc "Picker layout: bottom-anchored (default) or centered floating window."
  @type layout :: :bottom | :centered

  @doc """
  Returns the preferred layout for this picker source.
  Defaults to `:bottom` (Emacs-style minibuffer overlay).
  `:centered` renders inside a FloatingWindow overlay.
  """
  @callback layout() :: layout()

  @doc """
  Whether the picker should stay open after selecting an item.
  Defaults to `false` (picker closes on Enter). When `true`, the picker
  calls `on_select`, then refreshes items via `candidates/1` so the
  user can see updated state (e.g., tool install status changes).
  """
  @callback keep_open_on_select?() :: boolean()

  @doc """
  Whether selecting an item shows it in the focused window, as switching buffers does.

  Defaults to `false`. When `true`, the picker binds `⌃V` to open the highlighted item in a vertical split: the picker closes, the window splits, `on_open_split/2` (or `on_select/2` without it) shows the item in the focused window, and the other window keeps what it showed. A source whose selection opens a new tab must not set it, or the split would stay behind in the old tab.
  """
  @callback opens_in_window?() :: boolean()

  @doc """
  Whether this source fetches candidates asynchronously.
  When `true`, `PickerUI.open/3` opens the picker immediately with a
  "Searching..." indicator and fetches candidates in a background task.
  Defaults to `false` (synchronous).
  """
  @callback async?() :: boolean()

  @typedoc """
  Extra info an async source can report alongside its candidates, surfaced by the
  editor once results land (e.g. a "results truncated" status line). Sources that
  don't need it omit `async_fetch/1` and the editor uses an empty map.
  """
  @type fetch_meta :: %{
          optional(:status) => String.t(),
          optional(:project_search) =>
            {Minga.Project.Root.t(), Minga.Project.ProjectSearch.coverage()},
          optional(:model_discovery) => {pid(), :atomics.atomics_ref()},
          optional(:extension_page) => MingaEditor.UI.Picker.PublicSource.page()
        }

  @doc """
  Async candidate fetch with optional reporting metadata.

  Runs off the editor input path inside the picker's background task. Sources that
  need to report a status (e.g. project search reporting that results were capped)
  implement this and return `{:ok, items, meta}`; everything else falls back to
  `candidates/1` via `fetch/2`. Errors are returned as `{:error, message}`.
  """
  @callback async_fetch(Context.t()) ::
              {:ok, [Picker.item()], fetch_meta()} | {:error, String.t()}

  @doc """
  Enriches a bounded list of items for display.

  Filtering keeps only the top results, so a source with expensive per-item
  display work (icons, colors, two-line descriptions, status annotations) can
  return lean items from `candidates/1` and defer that work to this callback,
  which runs only on the small set actually shown. The default is identity, so
  sources that already return fully-built items need not implement it.

  Enrichment must be a pure function of the items themselves (any state a source
  needs should be stashed in `Item.meta` at `candidates/1` time), because it runs
  on every render of the visible window.
  """
  @callback enrich([Picker.item()]) :: [Picker.item()]

  @doc """
  Says what happened when nothing matches, and offers the next steps as rows.

  Called whenever the loaded picker has no result for its query, including an empty query with no candidates; returning `nil` leaves the list empty. A source that implements it opens even with no candidates. It runs on the editor process after every query edit, so it must not do I/O. Selecting a row calls `on_select/2` with an item whose id is `{:next_step, step}`.
  """
  @callback empty(Empty.request()) :: Empty.t() | nil

  @doc """
  The absolute path of the file an item stands for, so `⌃T` can pin or unpin it. `nil` for a row that is not a file.

  A source without this callback has nothing to pin.
  """
  @callback pin_path(Picker.item()) :: String.t() | nil

  @doc """
  Shows the item in the focused window of the current tab, after `⌃V` has split the window.

  A source implements it when its `on_select/2` would open the item somewhere else, such as a new tab. Without it, `⌃V` calls `on_select/2`.
  """
  @callback on_open_split(Picker.item(), MingaEditor.State.t()) :: MingaEditor.State.t()

  @optional_callbacks [
    pin_path: 1,
    on_open_split: 2,
    on_cancel: 1,
    preview?: 0,
    live_preview?: 0,
    gui_preview?: 0,
    preview: 2,
    actions: 1,
    on_action: 3,
    layout: 0,
    keep_open_on_select?: 0,
    opens_in_window?: 0,
    async?: 0,
    async_fetch: 1,
    enrich: 1,
    selection_disposition: 2,
    complete: 2,
    empty: 1
  ]

  @doc "Captures the exact buffer and pane owning the cursor when the picker opens."
  @spec capture_origin(EditorState.t()) :: PickerState.origin() | nil
  def capture_origin(
        %EditorState{workspace: %{buffers: %{active: buffer}, windows: windows}} = state
      ) do
    case Map.get(windows.map, windows.active) do
      %{content: {:buffer, ^buffer}} when is_pid(buffer) ->
        %{
          tab: active_tab_id(state),
          window: windows.active,
          buffer: buffer,
          cursor: Buffer.cursor_checkpoint(buffer)
        }

      _non_buffer_surface ->
        nil
    end
  catch
    :exit, {:noproc, {GenServer, :call, [^buffer, _, _]}} -> nil
  end

  @doc "Whether a live preview may still show content in its opening pane."
  @spec origin_focused?(EditorState.t(), PickerState.origin()) :: boolean()
  def origin_focused?(%EditorState{} = state, %{window: window} = origin) do
    state.workspace.windows.active == window and origin_available?(state, origin)
  end

  @spec origin_available?(EditorState.t(), PickerState.origin()) :: boolean()
  defp origin_available?(state, %{tab: tab, window: window, buffer: buffer}) do
    tab == active_tab_id(state) and buffer in state.workspace.buffers.list and
      Process.alive?(buffer) and
      case Map.get(state.workspace.windows.map, window) do
        %{content: {:buffer, _}} -> true
        %{content: {:empty, :semantic}} -> true
        _ -> false
      end
  end

  @doc """
  Returns to the buffer and cursor that were active when the picker opened.

  Restoring is not a jump, so it never adds to the jump list; previews only showed other places.
  """
  @spec restore_origin(EditorState.t(), PickerState.origin() | nil, keyword()) :: EditorState.t()
  def restore_origin(state, origin, opts \\ [])

  def restore_origin(%EditorState{} = state, nil, _opts), do: state

  def restore_origin(
        %EditorState{} = state,
        %{window: window, buffer: buffer, cursor: cursor} = origin,
        opts
      ) do
    cond do
      not origin_available?(state, origin) ->
        state

      state.workspace.windows.active == window and state.workspace.buffers.active == buffer and
          Buffer.cursor_checkpoint(buffer) == cursor ->
        state

      true ->
        case WindowFocus.focus_result(state, window) do
          {:ok, focused} ->
            restore_focused_origin(focused, buffer, cursor, opts)

          {:error, _reason} ->
            state
        end
    end
  catch
    :exit, {:noproc, {GenServer, :call, [^buffer, _, _]}} -> state
  end

  @spec restore_focused_origin(
          EditorState.t(),
          pid(),
          Minga.Buffer.Cursor.checkpoint(),
          keyword()
        ) ::
          EditorState.t()
  defp restore_focused_origin(state, buffer, cursor, opts) do
    Buffer.restore_cursor(buffer, cursor)

    state
    |> BufferActivation.activate(
      Buffers.switch_to_pid(state.workspace.buffers, buffer),
      Keyword.put(opts, :record_jump?, false)
    )
    |> WindowFocus.remember_active_cursor()
  catch
    :exit, {:noproc, {GenServer, :call, [^buffer, _, _]}} -> state
  end

  @spec active_tab_id(EditorState.t()) :: Tab.id() | nil
  defp active_tab_id(state) do
    case Runtime.active_tab(state.shell_runtime) do
      %Tab{id: id} -> id
      nil -> nil
    end
  end

  @doc "Returns the authoritative contribution source installed at callback invocation."
  @spec source_identity(module()) :: ContributionCleanup.contribution_source() | nil
  def source_identity(_module) do
    case InvocationContext.current_source() do
      {:ok, source} -> source
      :none -> nil
    end
  end

  @doc "Returns a validated picker title."
  @spec title(module(), ContributionCleanup.contribution_source() | nil) :: String.t()
  def title(module, source \\ nil) do
    invoke_value(module, :title, [], source, &is_binary/1, "")
  end

  @doc "Returns a validated picker candidate collection."
  @spec candidates(module(), Context.t(), ContributionCleanup.contribution_source() | nil) ::
          [Picker.item()]
  def candidates(module, context, source \\ nil) do
    invoke_value(module, :candidates, [context], source, &is_list/1, [])
  end

  @doc "Runs a validated picker selection callback."
  @spec on_select(
          module(),
          Picker.item(),
          MingaEditor.State.t(),
          ContributionCleanup.contribution_source() | nil
        ) ::
          MingaEditor.State.t()
  def on_select(module, item, state, source \\ nil) do
    invoke_state(module, :on_select, [item, state], source, state)
  end

  @doc "Returns the validated pre-close disposition for a source selection."
  @spec selection_disposition(
          module(),
          Picker.item(),
          term(),
          ContributionCleanup.contribution_source() | nil
        ) :: selection_disposition()
  def selection_disposition(module, item, context, source \\ nil) do
    if exported?(module, :selection_disposition, 2) do
      invoke_value(
        module,
        :selection_disposition,
        [item, context],
        source,
        &valid_selection_disposition?/1,
        {:reject, "Picker selection is unavailable"}
      )
    else
      :accept
    end
  end

  @doc "Returns whether a source offers next steps when nothing matches."
  @spec offers_next_steps?(module()) :: boolean()
  def offers_next_steps?(module), do: exported?(module, :empty, 1)

  @doc "Returns the source's next-step offer for a picker with nothing to show, or `nil`."
  @spec empty(module(), Empty.request(), ContributionCleanup.contribution_source() | nil) ::
          Empty.t() | nil
  def empty(module, request, source \\ nil) do
    if offers_next_steps?(module) do
      invoke_value(module, :empty, [request], source, &(is_nil(&1) or is_struct(&1, Empty)), nil)
    end
  end

  @doc "Returns whether a source has files to pin, so the picker binds `⌃T` (`pin_path/1`)."
  @spec pins?(module()) :: boolean()
  def pins?(module), do: exported?(module, :pin_path, 1)

  @doc "Returns the path `⌃T` pins for an item, or nil when the source or the row has no file to pin."
  @spec pin_path(module(), Picker.item()) :: String.t() | nil
  def pin_path(module, item) do
    if exported?(module, :pin_path, 1), do: module.pin_path(item)
  end

  @doc "Shows an item in the window `⌃V` split: the source's `on_open_split/2`, or `on_select/2` for a source without one."
  @spec on_open_split(
          module(),
          Picker.item(),
          MingaEditor.State.t(),
          ContributionCleanup.contribution_source() | nil
        ) :: MingaEditor.State.t()
  def on_open_split(module, item, state, source \\ nil) do
    if exported?(module, :on_open_split, 2),
      do: module.on_open_split(item, state),
      else: on_select(module, item, state, source)
  end

  @doc "Returns whether a source completes the highlighted item into the query."
  @spec completes?(module()) :: boolean()
  def completes?(module), do: exported?(module, :complete, 2)

  @doc "Returns the validated query completion for a highlighted item."
  @spec complete(
          module(),
          Picker.item(),
          term(),
          ContributionCleanup.contribution_source() | nil
        ) :: completion()
  def complete(module, item, context, source \\ nil) do
    if completes?(module) do
      invoke_value(
        module,
        :complete,
        [item, context],
        source,
        &valid_completion?/1,
        {:error, "Picker completion is unavailable"}
      )
    else
      {:error, "Picker source does not complete entries"}
    end
  end

  @doc "Runs a validated picker cancellation callback."
  @spec on_cancel(
          module(),
          MingaEditor.State.t(),
          ContributionCleanup.contribution_source() | nil
        ) ::
          MingaEditor.State.t()
  def on_cancel(module, state, source \\ nil) do
    if exported?(module, :on_cancel, 1) do
      invoke_state(module, :on_cancel, [state], source, state)
    else
      state
    end
  end

  @doc "Returns whether a source module should live-preview the highlighted item."
  @spec preview?(module(), ContributionCleanup.contribution_source() | nil) :: boolean()
  def preview?(module, source \\ nil) do
    if exported?(module, :preview?, 0) do
      invoke_value(module, :preview?, [], source, &is_boolean/1, false)
    else
      false
    end
  end

  @doc "Returns source-provided preview content, or nil when no preview callback exists."
  @spec preview(
          module(),
          Picker.item(),
          preview_context(),
          ContributionCleanup.contribution_source() | nil
        ) :: [[preview_segment()]] | nil
  def preview(module, item, context, source \\ nil) do
    if exported?(module, :preview, 2) do
      invoke_value(module, :preview, [item, context], source, &valid_preview?/1, nil)
    else
      nil
    end
  end

  @doc "Returns whether navigating the picker should live-preview the selection."
  @spec live_preview?(module(), ContributionCleanup.contribution_source() | nil) :: boolean()
  def live_preview?(module, source \\ nil) do
    if exported?(module, :live_preview?, 0) do
      invoke_value(module, :live_preview?, [], source, &is_boolean/1, false)
    else
      preview?(module, source)
    end
  end

  @doc "Whether the GUI preview pane should be shown for the source."
  @spec gui_preview?(module(), ContributionCleanup.contribution_source() | nil) :: boolean()
  def gui_preview?(module, source \\ nil) do
    if exported?(module, :gui_preview?, 0) do
      invoke_value(module, :gui_preview?, [], source, &is_boolean/1, false)
    else
      false
    end
  end

  @doc "Returns whether a source module supports alternative actions."
  @spec has_actions?(module()) :: boolean()
  def has_actions?(module) do
    exported?(module, :actions, 1) and exported?(module, :on_action, 3)
  end

  @doc "Returns a validated action collection, or an empty list when unsupported."
  @spec actions(module(), Picker.item(), ContributionCleanup.contribution_source() | nil) ::
          [action_entry()]
  def actions(module, item, source \\ nil) do
    if has_actions?(module) do
      invoke_value(module, :actions, [item], source, &is_list/1, [])
    else
      []
    end
  end

  @doc "Runs a validated alternative action."
  @spec on_action(
          module(),
          term(),
          Picker.item(),
          MingaEditor.State.t(),
          ContributionCleanup.contribution_source() | nil
        ) :: MingaEditor.State.t()
  def on_action(module, action, item, state, source \\ nil) do
    invoke_state(module, :on_action, [action, item, state], source, state)
  end

  @doc "Returns the validated preferred picker layout."
  @spec layout(module(), ContributionCleanup.contribution_source() | nil) :: layout()
  def layout(module, source \\ nil) do
    if exported?(module, :layout, 0) do
      invoke_value(module, :layout, [], source, &(&1 in [:bottom, :centered]), :bottom)
    else
      :bottom
    end
  end

  @doc "Returns whether the picker should stay open after selection."
  @spec keep_open_on_select?(module(), ContributionCleanup.contribution_source() | nil) ::
          boolean()
  def keep_open_on_select?(module, source \\ nil) do
    if exported?(module, :keep_open_on_select?, 0) do
      invoke_value(module, :keep_open_on_select?, [], source, &is_boolean/1, false)
    else
      false
    end
  end

  @doc "Returns whether a source's selection shows in the focused window, so `⌃V` can open it in a split."
  @spec opens_in_window?(module(), ContributionCleanup.contribution_source() | nil) :: boolean()
  def opens_in_window?(module, source \\ nil) do
    if exported?(module, :opens_in_window?, 0) do
      invoke_value(module, :opens_in_window?, [], source, &is_boolean/1, false)
    else
      false
    end
  end

  @doc "Returns whether a source fetches candidates asynchronously."
  @spec async?(module(), ContributionCleanup.contribution_source() | nil) :: boolean()
  def async?(module, source \\ nil) do
    if exported?(module, :async?, 0) do
      invoke_value(module, :async?, [], source, &is_boolean/1, false)
    else
      false
    end
  end

  @doc "Runs and validates an asynchronous candidate fetch."
  @spec fetch(module(), Context.t(), ContributionCleanup.contribution_source() | nil) ::
          {:ok, [Picker.item()], fetch_meta()} | {:error, String.t()}
  def fetch(module, context, source \\ nil) do
    if exported?(module, :async_fetch, 1) do
      invoke_value(
        module,
        :async_fetch,
        [context],
        source,
        &valid_fetch_result?/1,
        {:error, "Extension picker fetch failed"}
      )
    else
      case candidates(module, context, source) do
        items when is_list(items) -> {:ok, items, %{}}
      end
    end
  end

  @doc "Returns whether a source defers display enrichment."
  @spec enriches?(module()) :: boolean()
  def enriches?(module), do: exported?(module, :enrich, 1)

  @doc "Returns a validated enriched candidate collection."
  @spec enrich(
          module(),
          [Picker.item()],
          ContributionCleanup.contribution_source() | nil
        ) :: [Picker.item()]
  def enrich(module, items, source \\ nil) do
    if enriches?(module) do
      invoke_value(module, :enrich, [items], source, &is_list/1, items)
    else
      items
    end
  end

  @spec invoke_state(
          module(),
          atom(),
          [term()],
          ContributionCleanup.contribution_source() | nil,
          MingaEditor.State.t()
        ) :: MingaEditor.State.t()
  defp invoke_state(module, function, args, {:extension, _name} = source, original_state) do
    case CallbackInvoker.invoke(source, module, function, args, :picker_callback) do
      {:ok, %MingaEditor.State{} = state} ->
        state

      {:ok, returned} ->
        invalid_extension_value(source, module, function, returned, original_state)

      {:error, _failure} ->
        original_state
    end
  end

  defp invoke_state(module, function, args, _source, _original_state) do
    case apply(module, function, args) do
      %MingaEditor.State{} = state -> state
      returned -> raise ArgumentError, invalid_core_return(module, function, returned)
    end
  end

  @spec invoke_value(
          module(),
          atom(),
          [term()],
          ContributionCleanup.contribution_source() | nil,
          (term() -> boolean()),
          result
        ) :: result
        when result: var
  defp invoke_value(module, function, args, {:extension, _name} = source, validator, fallback) do
    case CallbackInvoker.invoke(source, module, function, args, :picker_callback) do
      {:ok, returned} ->
        validate_extension_value(source, module, function, returned, validator, fallback)

      {:error, _failure} ->
        fallback
    end
  end

  defp invoke_value(module, function, args, _source, validator, _fallback) do
    returned = apply(module, function, args)

    if validator.(returned) do
      returned
    else
      raise ArgumentError, invalid_core_return(module, function, returned)
    end
  end

  @spec validate_extension_value(
          CallbackInvoker.source(),
          module(),
          atom(),
          term(),
          (term() -> boolean()),
          result
        ) :: result
        when result: var
  defp validate_extension_value(source, module, function, returned, validator, fallback) do
    if validator.(returned) do
      returned
    else
      invalid_extension_value(source, module, function, returned, fallback)
    end
  end

  @spec invalid_extension_value(CallbackInvoker.source(), module(), atom(), term(), result) ::
          result
        when result: var
  defp invalid_extension_value(source, module, function, returned, fallback) do
    _failure = CallbackInvoker.invalid_return(source, module, function, returned)
    fallback
  end

  @spec invalid_core_return(module(), atom(), term()) :: String.t()
  defp invalid_core_return(module, function, returned) do
    "core picker callback #{inspect(module)}.#{function} returned invalid value: #{inspect(returned, limit: 20)}"
  end

  @spec valid_preview?(term()) :: boolean()
  defp valid_preview?(nil), do: true
  defp valid_preview?(lines) when is_list(lines), do: Enum.all?(lines, &valid_preview_line?/1)
  defp valid_preview?(_returned), do: false

  @spec valid_preview_line?(term()) :: boolean()
  defp valid_preview_line?(line) when is_list(line),
    do: Enum.all?(line, &valid_preview_segment?/1)

  defp valid_preview_line?(_line), do: false

  @spec valid_preview_segment?(term()) :: boolean()
  defp valid_preview_segment?({text, color, bold?}),
    do: is_binary(text) and is_integer(color) and is_boolean(bold?)

  defp valid_preview_segment?(_segment), do: false

  @spec valid_fetch_result?(term()) :: boolean()
  defp valid_fetch_result?({:ok, items, meta}) when is_list(items) and is_map(meta) do
    case Map.get(meta, :status) do
      nil -> true
      status -> is_binary(status)
    end
  end

  defp valid_fetch_result?({:error, message}), do: is_binary(message)
  defp valid_fetch_result?(_result), do: false

  @spec valid_completion?(term()) :: boolean()
  defp valid_completion?({:ok, _context}), do: true
  defp valid_completion?({:error, message}), do: is_binary(message)
  defp valid_completion?(_completion), do: false

  @spec valid_selection_disposition?(term()) :: boolean()
  defp valid_selection_disposition?(:accept), do: true
  defp valid_selection_disposition?({:stay_open, _context}), do: true
  defp valid_selection_disposition?({:reject, message}), do: is_binary(message)
  defp valid_selection_disposition?(_disposition), do: false

  @spec exported?(module(), atom(), non_neg_integer()) :: boolean()
  defp exported?(module, function, arity) do
    Code.ensure_loaded?(module) and function_exported?(module, function, arity)
  end
end
