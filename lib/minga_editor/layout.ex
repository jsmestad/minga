defmodule MingaEditor.Layout do
  @moduledoc """
  Single source of truth for all screen rectangles.

  `Layout.compute/1` takes editor state and produces a struct of named
  rectangles for every UI element. The renderer never computes its own
  coordinates; it receives pre-computed rectangles and draws into them.

  ## Rectangle format

  All rectangles are `{row, col, width, height}` tuples matching the
  existing `WindowTree.rect()` type. The origin is the top-left corner
  of the allocated area.

  ## Regions vs Overlays

  **Regions** are non-overlapping areas that tile the screen: file tree,
  editor area, agent panel, status bar, minibuffer. They participate in
  the non-overlap invariant.

  **Overlays** float over regions: picker, which-key popup, completion
  menu. They have positioning rects but don't participate in the tiling
  constraint.
  """

  alias Minga.Buffer
  alias MingaEditor.State, as: EditorState
  alias MingaEditor.RenderPipeline.Input, as: RenderInput
  alias MingaEditor.Window
  alias MingaEditor.WindowTree

  # Minimum total window width before a sidebar is carved out.
  @sidebar_threshold 80
  # Preferred sidebar column count (capped at 1/3 of window width).
  @sidebar_preferred_width 28

  # ── Types ──────────────────────────────────────────────────────────────────

  @typedoc "A screen rectangle: {row, col, width, height}."
  @type rect :: {non_neg_integer(), non_neg_integer(), pos_integer(), pos_integer()}

  @typedoc """
  Layout for a single editor window, with sub-rects for each chrome element.

  - `total` — the full window rect (from WindowTree.layout)
  - `content` — the text area within the window
  - `sidebar` — optional info panel (agent chat dashboard)
  """
  @type window_layout :: %{
          total: rect(),
          content: rect(),
          sidebar: rect() | nil
        }

  @typedoc "A horizontal separator between split panes: {row, col, width, filename}."
  @type horizontal_separator :: {non_neg_integer(), non_neg_integer(), pos_integer(), String.t()}

  @typedoc "Complete layout for one frame."
  @type t :: %__MODULE__{
          terminal: rect(),
          tab_bar: rect() | nil,
          file_tree: rect() | nil,
          editor_area: rect(),
          window_layouts: %{Window.id() => window_layout()},
          horizontal_separators: [horizontal_separator()],
          agent_panel: rect() | nil,
          status_bar: rect() | nil,
          edit_timeline: rect() | nil,
          tasks_drawer: rect() | nil,
          diagnostics_drawer: rect() | nil,
          minibuffer: rect()
        }

  @enforce_keys [:terminal, :editor_area, :minibuffer]
  defstruct [
    :terminal,
    :editor_area,
    :minibuffer,
    tab_bar: nil,
    file_tree: nil,
    window_layouts: %{},
    horizontal_separators: [],
    agent_panel: nil,
    status_bar: nil,
    edit_timeline: nil,
    tasks_drawer: nil,
    diagnostics_drawer: nil
  ]

  # ── Public API ─────────────────────────────────────────────────────────────

  @doc """
  Returns the cached layout from state, or computes it fresh.

  Prefer this over `compute/1` when you have a state that might already
  have a cached layout. The cache is invalidated on resize, file tree
  toggle, and agent panel toggle.
  """
  @spec get(EditorState.t() | map()) :: t()
  def get(%EditorState{} = state) do
    state = MingaEditor.Shell.Workflow.ensure_available(state)

    case state.render.layout do
      %__MODULE__{} = cached -> cached
      _other -> MingaEditor.Shell.Runtime.module(state.shell_runtime).compute_layout(state)
    end
  end

  def get(%RenderInput{layout: %__MODULE__{} = cached}), do: cached

  def get(%RenderInput{intent: %{frame: %{shell: shell}}} = input) when is_atom(shell),
    do: shell.compute_layout(input)

  @doc """
  Recomputes the layout and resizes every window to its rectangle.

  Call after replacing the window tree (a split, a close or a restored session), so each window's viewport matches the space it now has.
  """
  @spec fit_windows(EditorState.t()) :: EditorState.t()
  def fit_windows(%EditorState{workspace: %{windows: %{tree: nil}}} = state), do: state

  def fit_windows(%EditorState{} = state) do
    state = put(state)

    Enum.reduce(get(state).window_layouts, state, fn {id, window_layout}, acc ->
      {_row, _col, width, height} = window_layout.total
      windows = MingaEditor.State.Windows.resize(acc.workspace.windows, id, height, width)
      %{acc | workspace: MingaEditor.Session.State.set_windows(acc.workspace, windows)}
    end)
  end

  @doc """
  Computes the layout and stores it in state for reuse within the same frame.

  Call this once at the start of a render cycle or event handler, then
  read `state.layout` downstream.
  """
  @spec put(EditorState.t() | map()) :: map()
  def put(%EditorState{} = state) do
    state = MingaEditor.Shell.Workflow.ensure_available(state)
    layout = MingaEditor.Shell.Runtime.module(state.shell_runtime).compute_layout(state)

    %{state | render: MingaEditor.State.Render.cache_layout(state.render, layout, nil)}
  end

  def put(%RenderInput{intent: %{frame: %{shell: shell}}} = input) when is_atom(shell) do
    shell.compute_layout(input)
    |> then(&RenderInput.with_layout(input, &1))
    |> RenderInput.refresh_focus_tree()
  end

  @doc """
  Invalidates the cached layout. Call when layout-affecting state changes
  (viewport resize, file tree toggle, agent panel toggle, window split/close).
  """
  @spec invalidate(EditorState.t()) :: EditorState.t()
  def invalidate(%EditorState{} = state),
    do: %{state | render: MingaEditor.State.Render.invalidate_layout(state.render)}

  @doc """
  Computes the complete layout for the current frame.

  Delegates to the shell's `compute_layout` callback, which dispatches
  to the appropriate TUI or GUI layout module.
  """
  @spec compute(EditorState.t() | map()) :: t()
  def compute(%EditorState{} = state) do
    state = MingaEditor.Shell.Workflow.ensure_available(state)
    MingaEditor.Shell.Runtime.module(state.shell_runtime).compute_layout(state)
  end

  def compute(%RenderInput{intent: %{frame: %{shell: shell}}} = input) when is_atom(shell),
    do: shell.compute_layout(input)

  # ── Shared helpers (used by Layout.GUI) ────────────────────────────────────

  @doc """
  Computes window layouts and horizontal separator positions simultaneously.

  Horizontal splits steal 1 row from the top window for a separator bar.
  The separator shows the lower window's buffer filename.

  Returns `{window_layouts_map, horizontal_separators_list}`.
  """
  @spec compute_window_layouts_with_separators(WindowTree.t(), rect(), map()) ::
          {%{Window.id() => window_layout()}, [horizontal_separator()]}
  def compute_window_layouts_with_separators(tree, editor_area, window_map) do
    {layout_pairs, separators} = layout_with_separators(tree, editor_area, window_map)

    window_layouts =
      Map.new(layout_pairs, fn {win_id, rect} -> {win_id, subdivide_window(rect)} end)

    {window_layouts, separators}
  end

  # Recursively computes window rects and separator positions.
  # Horizontal splits steal 1 row from the top child for the separator.
  @spec layout_with_separators(WindowTree.t(), rect(), map()) ::
          {[{Window.id(), rect()}], [horizontal_separator()]}
  defp layout_with_separators({:leaf, id}, rect, _window_map) do
    {[{id, rect}], []}
  end

  defp layout_with_separators(
         {:split, :vertical, left, right, size},
         {row, col, width, height},
         window_map
       ) do
    usable = width - 1
    left_width = WindowTree.clamp_size(size, usable)
    right_width = max(usable - left_width, 1)
    separator_col = col + left_width

    {left_layouts, left_seps} =
      layout_with_separators(left, {row, col, left_width, height}, window_map)

    {right_layouts, right_seps} =
      layout_with_separators(right, {row, separator_col + 1, right_width, height}, window_map)

    {left_layouts ++ right_layouts, left_seps ++ right_seps}
  end

  defp layout_with_separators(
         {:split, :horizontal, top, bottom, size},
         {row, col, width, height},
         window_map
       ) do
    top_height = WindowTree.clamp_size(size, height)
    # Steal 1 row from the top child for the separator. Floor at 0 (not 1) so
    # degenerate tiny terminals don't get a negative or inflated top height.
    adjusted_top_height = max(top_height - 1, 0)
    sep_row = row + adjusted_top_height
    bottom_height = max(height - top_height, 1)

    {top_layouts, top_seps} =
      layout_with_separators(top, {row, col, width, adjusted_top_height}, window_map)

    {bottom_layouts, bottom_seps} =
      layout_with_separators(bottom, {row + top_height, col, width, bottom_height}, window_map)

    # The separator label is the lower window's buffer filename.
    bottom_name = first_window_filename(bottom, window_map)
    separator = {sep_row, col, width, bottom_name}

    {top_layouts ++ bottom_layouts, [separator | top_seps] ++ bottom_seps}
  end

  # Returns the display filename of the first (top-left) leaf in a subtree.
  # Uses Buffer.display_name/1 which handles named buffers (e.g. *Messages*)
  # and the [RO] suffix in a single round-trip.
  @spec first_window_filename(WindowTree.t(), map()) :: String.t()
  defp first_window_filename({:leaf, id}, window_map) do
    with %{content: content} <- Map.get(window_map, id),
         buf when is_pid(buf) <- Window.Content.buffer_pid(content) do
      Buffer.display_name(buf)
    else
      _ -> "[no file]"
    end
  catch
    :exit, _ -> "[no file]"
  end

  defp first_window_filename({:split, _, left, _right, _size}, window_map) do
    first_window_filename(left, window_map)
  end

  @doc false
  @spec subdivide_window(rect()) :: window_layout()
  def subdivide_window({_, _, _, _} = rect) do
    %{total: rect, content: rect, sidebar: nil}
  end

  @doc """
  Splits a window layout's content rect to carve out a sidebar.

  Returns the layout with `content` narrowed and `sidebar` set to
  the right-hand info panel rect. Only applied when the content width
  exceeds `@sidebar_threshold`.
  """
  @spec add_sidebar(window_layout()) :: window_layout()
  def add_sidebar(%{content: {row, col, width, height}} = layout)
      when width > @sidebar_threshold do
    sw = min(@sidebar_preferred_width, div(width, 3))
    chat_w = width - sw - 1
    sidebar_col = col + chat_w + 1

    %{layout | content: {row, col, chat_w, height}, sidebar: {row, sidebar_col, sw, height}}
  end

  def add_sidebar(layout), do: layout

  # ── Queries ────────────────────────────────────────────────────────────────

  @doc "Returns the window layout for the active window, or nil."
  @spec active_window_layout(t(), EditorState.t() | RenderInput.t()) :: window_layout() | nil
  def active_window_layout(%__MODULE__{window_layouts: wl}, %RenderInput{windows: windows}) do
    Map.get(wl, windows.active)
  end

  def active_window_layout(%__MODULE__{window_layouts: wl}, state) do
    Map.get(wl, state.workspace.windows.active)
  end

  @doc """
  Returns the content width for the active window.

  This is useful for computing gutter width and wrap maps before rendering.
  """
  @spec active_content_width(t(), EditorState.t()) :: pos_integer()
  def active_content_width(layout, state) do
    case active_window_layout(layout, state) do
      %{content: {_r, _c, w, _h}} -> w
      nil -> layout.editor_area |> elem(2)
    end
  end

  @doc """
  Returns the content height (visible rows) for the active window.
  """
  @spec active_content_height(t(), EditorState.t()) :: pos_integer()
  def active_content_height(layout, state) do
    case active_window_layout(layout, state) do
      %{content: {_r, _c, _w, h}} -> h
      nil -> layout.editor_area |> elem(3)
    end
  end
end
