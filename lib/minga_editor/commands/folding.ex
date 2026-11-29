defmodule MingaEditor.Commands.Folding do
  @moduledoc """
  Fold commands: toggle, open, close, open all, close all.

  Operates on both per-window folds (code folds from `FoldMap`) and
  per-buffer decoration folds (from `Decorations`). Per-window folds
  take precedence when both types exist at the cursor line.
  """

  use MingaEditor.Commands.Provider

  alias Minga.Buffer
  alias Minga.Core.Decorations
  alias MingaEditor.FoldMap
  alias Minga.Editing.Fold.Range, as: FoldRange
  alias MingaEditor.State, as: EditorState
  alias MingaEditor.Window

  @type state :: EditorState.t()

  @typedoc "Fold command atoms."
  @type fold_command ::
          :fold_toggle
          | :fold_close
          | :fold_open
          | :fold_close_recursive
          | :fold_open_recursive
          | :fold_close_all
          | :fold_open_all

  @command_specs [
    {:fold_toggle, "Toggle fold at cursor (za)", true},
    {:fold_close, "Close fold at cursor (zc)", true},
    {:fold_open, "Open fold at cursor (zo)", true},
    {:fold_close_recursive, "Close folds recursively (zC)", true},
    {:fold_open_recursive, "Open folds recursively (zO)", true},
    {:fold_close_all, "Close all folds (zM)", true},
    {:fold_open_all, "Open all folds (zR)", true}
  ]

  @doc """
  Executes a fold command on the active window.

  - `:fold_toggle` — toggles the fold at the cursor line (za)
  - `:fold_close` — closes (folds) the range at the cursor line (zc)
  - `:fold_open` — opens (unfolds) the fold at the cursor line (zo)
  - `:fold_close_recursive` — closes folds recursively under the cursor (zC)
  - `:fold_open_recursive` — opens folds recursively under the cursor (zO)
  - `:fold_close_all` — closes all folds in the active window (zM)
  - `:fold_open_all` — opens all folds in the active window (zR)
  """
  @spec execute(state(), fold_command()) :: state()
  def execute(state, :fold_toggle) do
    case MingaEditor.Session.State.active_window_struct(state.workspace) do
      nil -> state
      window -> dispatch_fold_command(state, window, :toggle)
    end
  end

  def execute(state, :fold_close) do
    case MingaEditor.Session.State.active_window_struct(state.workspace) do
      nil -> state
      window -> dispatch_fold_command(state, window, :close)
    end
  end

  def execute(state, :fold_open) do
    case MingaEditor.Session.State.active_window_struct(state.workspace) do
      nil -> state
      window -> dispatch_fold_command(state, window, :open)
    end
  end

  def execute(state, :fold_close_recursive) do
    case MingaEditor.Session.State.active_window_struct(state.workspace) do
      nil -> state
      window -> dispatch_fold_command(state, window, :close_recursive)
    end
  end

  def execute(state, :fold_open_recursive) do
    case MingaEditor.Session.State.active_window_struct(state.workspace) do
      nil -> state
      window -> dispatch_fold_command(state, window, :open_recursive)
    end
  end

  def execute(state, :fold_close_all) do
    state = apply_active_window_fold(state, :fold_all)
    close_all_decoration_folds(state)
  end

  def execute(state, :fold_open_all) do
    state = apply_active_window_fold(state, :unfold_all)
    open_all_decoration_folds(state)
  end

  @doc """
  Toggles the fold at a specific buffer line in the active window.

  This is used by tests and non-windowed callers. Native GUI gutter clicks should call `execute_at_line/3` so split windows target the clicked window.
  """
  @spec execute_at_line(state(), non_neg_integer()) :: state()
  def execute_at_line(state, buffer_line) do
    case MingaEditor.Session.State.active_window_struct(state.workspace) do
      nil -> state
      window -> dispatch_fold_command_at_line(state, window, buffer_line, :toggle)
    end
  end

  @doc """
  Toggles the fold at a specific buffer line in the given window.

  The window id comes from the gutter that was clicked, and the active window is left unchanged. The cursor moves only when the clicked window is the active one and the fold closes over it: it goes to the fold's first line.
  """
  @spec execute_at_line(state(), Window.id(), non_neg_integer()) :: state()
  def execute_at_line(state, window_id, buffer_line) do
    case Map.get(state.workspace.windows.map, window_id) do
      nil -> state
      window -> dispatch_fold_command_at_line(state, window, buffer_line, :toggle)
    end
  end

  # ── Private ────────────────────────────────────────────────────────────────

  @spec apply_active_window_fold(state(), :fold_all | :unfold_all) :: state()
  defp apply_active_window_fold(%{workspace: %{windows: %{active: id}}} = state, action)
       when is_integer(id) do
    windows =
      case action do
        :fold_all -> MingaEditor.State.Windows.fold_all(state.workspace.windows, id)
        :unfold_all -> MingaEditor.State.Windows.unfold_all(state.workspace.windows, id)
      end

    reveal_cursor(
      %{state | workspace: MingaEditor.Session.State.set_windows(state.workspace, windows)},
      id
    )
  end

  defp apply_active_window_fold(state, _action), do: state

  # A fold that closes over the cursor leaves it on a line with no row. The active window's cursor is the buffer's,
  # so it moves to the fold's first line there. An inactive window keeps a stored cursor, which the window moves.
  @spec reveal_cursor(state(), Window.id()) :: state()
  defp reveal_cursor(%{workspace: %{windows: %{active: id, map: map}}} = state, id) do
    case Map.get(map, id) do
      %Window{content: {:buffer, buffer}, fold_map: fold_map} when is_pid(buffer) ->
        {line, col} = Buffer.cursor(buffer)
        shown = FoldMap.shown_line(fold_map, line)
        if shown != line, do: Buffer.move_to(buffer, {shown, col})
        state

      _other ->
        state
    end
  end

  defp reveal_cursor(state, _window_id), do: state

  # Dispatches a fold command at the cursor line. Checks both active folds
  # (already collapsed) and available fold ranges (from tree-sitter).
  # Falls back to decoration folds if no window fold range covers the line.
  @spec dispatch_fold_command(
          state(),
          Window.t(),
          :toggle | :close | :open | :close_recursive | :open_recursive
        ) :: state()
  defp dispatch_fold_command(state, %Window{content: {:buffer, buffer}} = window, action) do
    # The active window's cursor is the buffer's. The window's stored cursor is only current for an inactive window.
    {cursor_line, _col} = Buffer.cursor(buffer)
    dispatch_fold_command_at_line(state, window, cursor_line, action)
  end

  @spec dispatch_fold_command_at_line(
          state(),
          Window.t(),
          non_neg_integer(),
          :toggle | :close | :open | :close_recursive | :open_recursive
        ) :: state()
  defp dispatch_fold_command_at_line(
         state,
         %Window{content: {:buffer, buffer}} = window,
         buffer_line,
         action
       ) do
    has_active_fold = FoldMap.fold_at(window.fold_map, buffer_line) != :none
    has_available_range = Enum.any?(window.fold_ranges, &FoldRange.contains?(&1, buffer_line))

    if has_active_fold or has_available_range do
      state |> apply_window_fold(window, buffer_line, action) |> reveal_cursor(window.id)
    else
      apply_decoration_fold(state, buffer, buffer_line, action)
    end
  end

  @spec apply_window_fold(
          state(),
          Window.t(),
          non_neg_integer(),
          :toggle | :close | :open | :close_recursive | :open_recursive
        ) :: state()
  defp apply_window_fold(state, window, cursor_line, :toggle) do
    windows =
      MingaEditor.State.Windows.toggle_fold(state.workspace.windows, window.id, cursor_line)

    %{state | workspace: MingaEditor.Session.State.set_windows(state.workspace, windows)}
  end

  defp apply_window_fold(state, window, cursor_line, :close) do
    windows = MingaEditor.State.Windows.fold_at(state.workspace.windows, window.id, cursor_line)
    %{state | workspace: MingaEditor.Session.State.set_windows(state.workspace, windows)}
  end

  defp apply_window_fold(state, window, cursor_line, :open) do
    windows = MingaEditor.State.Windows.unfold_at(state.workspace.windows, window.id, cursor_line)
    %{state | workspace: MingaEditor.Session.State.set_windows(state.workspace, windows)}
  end

  defp apply_window_fold(state, window, cursor_line, :close_recursive) do
    windows =
      MingaEditor.State.Windows.fold_recursive_at(state.workspace.windows, window.id, cursor_line)

    %{state | workspace: MingaEditor.Session.State.set_windows(state.workspace, windows)}
  end

  defp apply_window_fold(state, window, cursor_line, :open_recursive) do
    windows =
      MingaEditor.State.Windows.unfold_recursive_at(
        state.workspace.windows,
        window.id,
        cursor_line
      )

    %{state | workspace: MingaEditor.Session.State.set_windows(state.workspace, windows)}
  end

  @spec apply_decoration_fold(
          state(),
          pid(),
          non_neg_integer(),
          :toggle | :close | :open | :close_recursive | :open_recursive
        ) :: state()
  defp apply_decoration_fold(state, buf, cursor_line, action) do
    decs = Buffer.decorations(buf)

    case Decorations.fold_region_at(decs, cursor_line) do
      nil -> state
      fold -> maybe_toggle_decoration(state, buf, fold, action)
    end
  catch
    :exit, _ -> state
  end

  defp maybe_toggle_decoration(state, buf, %{id: id, closed: closed}, action) do
    should_act = should_toggle?(action, closed)

    if should_act do
      Buffer.batch_decorations(buf, fn d -> Decorations.toggle_fold_region(d, id) end)
    end

    state
  end

  defp should_toggle?(:toggle, _closed), do: true
  defp should_toggle?(:close, closed), do: not closed
  defp should_toggle?(:open, closed), do: closed
  defp should_toggle?(:close_recursive, closed), do: not closed
  defp should_toggle?(:open_recursive, closed), do: closed

  @spec close_all_decoration_folds(state()) :: state()
  defp close_all_decoration_folds(state) do
    set_all_decoration_folds(state, :close)
  end

  @spec open_all_decoration_folds(state()) :: state()
  defp open_all_decoration_folds(state) do
    set_all_decoration_folds(state, :open)
  end

  defp set_all_decoration_folds(state, direction) do
    buf = state.workspace.buffers.active

    Buffer.batch_decorations(buf, fn decs ->
      Enum.reduce(decs.fold_regions, decs, fn fold, d ->
        toggle_if_needed(d, fold, direction)
      end)
    end)

    state
  catch
    :exit, _ -> state
  end

  defp toggle_if_needed(decs, fold, :close) do
    if fold.closed, do: decs, else: Decorations.toggle_fold_region(decs, fold.id)
  end

  defp toggle_if_needed(decs, fold, :open) do
    if fold.closed, do: Decorations.toggle_fold_region(decs, fold.id), else: decs
  end

  commands(@command_specs)
end
