defmodule MingaEditor.Layout.GUI do
  @moduledoc """
  Shared layout for semantic frontends.

  Native chrome sits outside the reported content grid, so subtracting it here would count it twice.
  Terminal chrome shares the reported grid.
  The terminal timeline has a fixed lifetime and row budget so background writes cannot displace the composer or footer controls.
  """

  alias MingaEditor.Frontend.Capabilities
  alias MingaEditor.Layout
  alias MingaEditor.State, as: EditorState
  alias MingaEditor.RenderPipeline.Input, as: RenderInput
  alias MingaEditor.MinibufferData
  alias MingaEditor.Shell.Traditional.Drawers
  alias MingaEditor.Shell.Traditional.State, as: ShellState
  alias MingaEditor.Shell.Traditional.TaskReviewWorkflow
  alias MingaEditor.Window
  alias MingaEditor.Window.Content

  @timeline_rows 3
  @drawer_share 0.4
  @drawer_min_rows 4
  @diagnostics_min_rows 5
  @editor_min_rows 3

  @doc "Whether the frontend has enough room to present and operate the Diagnostics split."
  @spec diagnostics_available?(EditorState.t()) :: boolean()
  def diagnostics_available?(%EditorState{} = state) do
    if Capabilities.gui?(capabilities(state)) do
      true
    else
      height = terminal_editor_height(state)
      available = height - timeline_rows(height, windows(state))
      available >= @editor_min_rows + @diagnostics_min_rows
    end
  end

  @doc """
  Computes content, timeline and minibuffer rectangles from the reported row grid.

  Native GUI rows already exclude native chrome, including the timeline.
  Use them unchanged and anchor the virtual minibuffer below the grid for focus routing.
  Terminal rows describe the full screen.
  Reserve one status row, a second row for a visible minibuffer, and a fixed three-row Agent timeline while an Agent body is active.
  File count never changes that reservation.

  Labelled buffer panes reserve their first row within the allocated editor area.
  """
  @spec compute(EditorState.t() | RenderInput.t()) :: Layout.t()
  def compute(state) do
    vp = terminal_viewport(state)
    terminal = {0, 0, vp.cols, vp.rows}
    windows = windows(state)

    native_gui? = Capabilities.gui?(capabilities(state))

    {editor_height, minibuffer} =
      if native_gui? do
        # Native minibuffer chrome lives outside the content grid; the reported
        # rows already exclude it, so the editor claims the whole viewport and
        # the minibuffer rect sits on the row directly below the content.
        {vp.rows, {vp.rows, 0, vp.cols, 1}}
      else
        # Terminal chrome owns one status row and an additional row for a visible minibuffer.
        {terminal_editor_height(state), {vp.rows - 1, 0, vp.cols, 1}}
      end

    {editor_height, edit_timeline} =
      reserve_timeline(editor_height, vp.cols, native_gui?, windows)

    drawer_kind = drawer_kind(state)

    {editor_height, drawer} =
      reserve_drawer(editor_height, vp.cols, native_gui?, drawer_kind)

    editor_area = {0, 0, vp.cols, editor_height}

    # All windows are no-modeline; the global SwiftUI status bar handles status display.
    # Window content is laid out only in the rows left above dedicated chrome.

    {window_layouts, horizontal_separators} =
      if MingaEditor.State.Windows.split?(windows) do
        Layout.compute_window_layouts_with_separators(windows.tree, editor_area)
      else
        {%{windows.active => Layout.subdivide_window(editor_area)}, []}
      end

    window_layouts = reserve_file_labels(window_layouts, windows.map)
    frames = review_frames(state)

    window_layouts =
      Enum.reduce(frames, window_layouts, fn
        {id, {title, _, _}}, layouts when title != "" and is_map_key(layouts, id) ->
          Map.update!(layouts, id, &Map.put(&1, :review_text, true))

        _source, layouts ->
          layouts
      end)

    window_layouts =
      if capabilities(state).frontend_type == :tui,
        do: reserve_review_frames(window_layouts, frames),
        else: window_layouts

    %Layout{
      terminal: terminal,
      tab_bar: nil,
      file_tree: nil,
      editor_area: editor_area,
      window_layouts: window_layouts,
      horizontal_separators: horizontal_separators,
      agent_panel: nil,
      status_bar: nil,
      edit_timeline: edit_timeline,
      tasks_drawer: if(drawer_kind == :tasks, do: drawer),
      diagnostics_drawer: if(drawer_kind == :diagnostics, do: drawer),
      quickfix_drawer: if(drawer_kind == :quickfix, do: drawer),
      output_drawer: if(match?({:output, _}, drawer_kind), do: drawer),
      minibuffer: minibuffer
    }
  end

  @spec reserve_file_labels(%{Window.id() => Layout.window_layout()}, map()) ::
          %{Window.id() => Layout.window_layout()}
  defp reserve_file_labels(layouts, _windows) when map_size(layouts) < 2, do: layouts

  defp reserve_file_labels(layouts, windows) do
    # Headered drawers are separate surfaces, not leaves in the editor split tree.
    # Keep at least one document row in a pane squeezed by a very short grid.
    eligible =
      for {id, %{total: {_row, _col, width, height}}} <- layouts,
          width > 0 and height > 1,
          match?(%{content: {:buffer, pid}} when is_pid(pid), Map.get(windows, id)),
          do: id

    case eligible do
      [_, _ | _] ->
        Enum.reduce(eligible, layouts, fn id, acc ->
          Map.update!(acc, id, &Layout.reserve_file_label/1)
        end)

      _ ->
        layouts
    end
  end

  @spec review_frames(EditorState.t() | RenderInput.t()) ::
          %{optional(Window.id()) => TaskReviewWorkflow.frame_labels()}
  defp review_frames(%EditorState{workspace: workspace}),
    do: TaskReviewWorkflow.frame_labels(workspace)

  defp review_frames(%RenderInput{workspace: workspace}), do: workspace.review_frames

  @spec reserve_review_frames(%{Window.id() => Layout.window_layout()}, map()) ::
          %{Window.id() => Layout.window_layout()}
  defp reserve_review_frames(layouts, frames) do
    Enum.reduce(frames, layouts, fn {id, _}, acc ->
      case acc do
        %{^id => %{total: {row, col, width, height}} = pane} when width >= 4 and height >= 3 ->
          framed =
            Map.merge(pane, %{
              review_frame: true,
              content: {row + 1, col + 1, width - 2, height - 2},
              file_label: {row, col + 1, width - 2, 1}
            })

          Map.put(acc, id, framed)

        _unfitted ->
          acc
      end
    end)
  end

  @spec terminal_editor_height(EditorState.t() | RenderInput.t()) :: pos_integer()
  defp terminal_editor_height(state) do
    rows = terminal_viewport(state).rows
    max(rows - MinibufferData.terminal_footer_rows(state, rows), 1)
  end

  @spec reserve_timeline(non_neg_integer(), pos_integer(), boolean(), map()) ::
          {non_neg_integer(), Layout.rect() | nil}
  defp reserve_timeline(height, _cols, true, _windows), do: {height, nil}

  defp reserve_timeline(height, cols, false, windows) do
    rows = timeline_rows(height, windows)
    remaining = height - rows
    {remaining, timeline_rect(remaining, cols, rows)}
  end

  @spec timeline_rows(non_neg_integer(), map()) :: non_neg_integer()
  defp timeline_rows(height, windows) do
    case Map.get(windows.map, windows.active) do
      %{content: content} ->
        if Content.agent_chat?(content), do: min(@timeline_rows, max(height - 1, 0)), else: 0

      _absent ->
        0
    end
  end

  # A drawer is a real split along the bottom (docs/design/surfaces.md "Drawers"): the terminal gives it 40% of the rows
  # above the footer, at least a header, two rows and a hint border, and never the editor's last three rows.
  # Native drawers sit outside the reported grid.
  @typep drawer_geometry :: Drawers.kind() | {:output, 10..60} | nil

  @spec reserve_drawer(non_neg_integer(), pos_integer(), boolean(), drawer_geometry()) ::
          {non_neg_integer(), Layout.rect() | nil}
  defp reserve_drawer(height, _cols, true, _drawer), do: {height, nil}

  defp reserve_drawer(height, _cols, false, :diagnostics)
       when height < @editor_min_rows + @diagnostics_min_rows,
       do: {height, nil}

  defp reserve_drawer(height, cols, false, kind) when kind in [:tasks, :diagnostics, :quickfix] do
    minimum = if kind == :diagnostics, do: @diagnostics_min_rows, else: @drawer_min_rows

    rows =
      (height * @drawer_share)
      |> round()
      |> max(minimum)
      |> min(height - @editor_min_rows)

    if rows > 0,
      do: {height - rows, {height - rows, 0, cols, rows}},
      else: {height, nil}
  end

  defp reserve_drawer(height, cols, false, {:output, percent}) do
    rows = height |> Kernel.*(percent) |> div(100) |> max(@drawer_min_rows)
    rows = min(rows, height - @editor_min_rows)

    if rows > 0,
      do: {height - rows, {height - rows, 0, cols, rows}},
      else: {height, nil}
  end

  defp reserve_drawer(height, _cols, false, _drawer), do: {height, nil}

  @spec drawer_kind(EditorState.t() | RenderInput.t()) :: drawer_geometry()
  defp drawer_kind(%EditorState{shell_runtime: %{state: %ShellState{} = shell}}),
    do: drawer_geometry(shell)

  defp drawer_kind(%RenderInput{intent: %{frame: %{shell_state: %ShellState{} = shell}}}),
    do: drawer_geometry(shell)

  defp drawer_kind(_state), do: nil

  @spec drawer_geometry(ShellState.t()) :: drawer_geometry()
  defp drawer_geometry(shell) do
    case Drawers.top(ShellState.drawers(shell)) do
      :output -> {:output, shell.output.height_percent}
      kind -> kind
    end
  end

  @spec timeline_rect(non_neg_integer(), pos_integer(), non_neg_integer()) :: Layout.rect() | nil
  defp timeline_rect(_row, _cols, 0), do: nil
  defp timeline_rect(row, cols, rows), do: {row, 0, cols, rows}

  @spec terminal_viewport(EditorState.t() | RenderInput.t()) :: MingaEditor.Viewport.t()
  defp terminal_viewport(%EditorState{frontend: %{terminal_viewport: viewport}}), do: viewport

  defp terminal_viewport(%RenderInput{intent: %{frame: %{terminal_viewport: viewport}}}),
    do: viewport

  @spec capabilities(EditorState.t() | RenderInput.t()) :: Capabilities.t()
  defp capabilities(%EditorState{frontend: %{capabilities: %Capabilities{} = caps}}), do: caps

  defp capabilities(%RenderInput{intent: %{frame: %{capabilities: %Capabilities{} = caps}}}),
    do: caps

  defp windows(%EditorState{workspace: %{windows: windows}}), do: windows
  defp windows(%RenderInput{windows: windows}), do: windows
end
