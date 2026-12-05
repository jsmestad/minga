defmodule MingaEditor.Viewport do
  @moduledoc """
  Viewport logic for scrolling the visible region of a buffer.

  The viewport defines which lines and columns are currently visible
  in the terminal. When the cursor moves outside the viewport, it
  scrolls to keep the cursor visible.
  """

  alias Minga.Buffer
  alias Minga.Config

  @enforce_keys [:top, :left, :rows, :cols]
  defstruct [
    :top,
    :left,
    :rows,
    :cols,
    reserved: 2,
    visual_row_offset: 0,
    mixed_row_anchor: nil,
    horizontal_pan_limit: 0
  ]

  @typedoc "A decorated top row addressed independently of the source's wrap count."
  @type mixed_row_anchor :: :source_head | {:above, pos_integer()} | {:below, non_neg_integer()}

  @type scroll_anchor ::
          {line :: non_neg_integer(), continuation :: non_neg_integer(),
           left :: non_neg_integer()}

  @typedoc """
  A viewport representing the visible terminal region.

  * `top`      — first visible buffer line (0-indexed)
  * `left`     — first visible **display column** (0-indexed, in terminal columns).
                 Wide characters (CJK, emoji) occupy 2 display columns, so
                 horizontal scroll advances by display columns, not grapheme counts.
  * `rows`     — total rows in this viewport (including reserved rows)
  * `cols`     — total columns in this viewport
  * `reserved` — rows reserved for non-content elements (modeline, minibuffer).
                 Defaults to `footer_rows()` (2) for the terminal-level viewport.
                 Set to 0 for per-window viewports where Layout already excluded
                 the modeline from the content rect.
  * `visual_row_offset` — continuation offset in a plain source layout, or the numeric
    projection of the current mixed page anchor for scroll change detection.
  * `mixed_row_anchor` — stable address when the top is a decoration or a source head
    that follows decorations. `nil` means the start of the group or a source continuation.
  """
  @type t :: %__MODULE__{
          top: non_neg_integer(),
          left: non_neg_integer(),
          rows: pos_integer(),
          cols: pos_integer(),
          reserved: non_neg_integer(),
          visual_row_offset: non_neg_integer(),
          mixed_row_anchor: mixed_row_anchor() | nil,
          horizontal_pan_limit: non_neg_integer()
        }

  @doc "Creates a new viewport with the given dimensions and default reserved rows (2)."
  @spec new(pos_integer(), pos_integer()) :: t()
  def new(rows, cols) when is_integer(rows) and rows > 0 and is_integer(cols) and cols > 0 do
    %__MODULE__{top: 0, left: 0, rows: rows, cols: cols, reserved: footer_rows()}
  end

  @doc "Creates a new viewport with the given dimensions and explicit reserved rows."
  @spec new(pos_integer(), pos_integer(), non_neg_integer()) :: t()
  def new(rows, cols, reserved)
      when is_integer(rows) and rows > 0 and is_integer(cols) and cols > 0 and
             is_integer(reserved) and reserved >= 0 do
    %__MODULE__{top: 0, left: 0, rows: rows, cols: cols, reserved: reserved}
  end

  @doc """
  Gives the viewport new dimensions and keeps the place it shows.

  The top line and the horizontal position stay. The row inside the top line stays only while the width does, because a
  new width rewraps the line and the old row would name other text. The render pipeline clamps the top to the end of
  the file for the new height. Reserved rows return to the default, as for a new viewport.
  """
  @spec resize(t(), pos_integer(), pos_integer()) :: t()
  def resize(%__MODULE__{cols: cols} = vp, rows, cols)
      when is_integer(rows) and rows > 0 and is_integer(cols) and cols > 0,
      do: %{vp | rows: rows, reserved: footer_rows()}

  def resize(%__MODULE__{} = vp, rows, cols)
      when is_integer(rows) and rows > 0 and is_integer(cols) and cols > 0,
      do: %{put_top(vp, vp.top) | rows: rows, cols: cols, reserved: footer_rows()}

  @doc "Returns the committed logical line and numeric scroll offset."
  @spec vertical_anchor(t()) :: {non_neg_integer(), non_neg_integer()}
  def vertical_anchor(%__MODULE__{top: top, visual_row_offset: offset}), do: {top, offset}

  @doc "Returns the committed vertical and horizontal position used for scroll reconciliation."
  @spec scroll_anchor(t()) :: scroll_anchor()
  def scroll_anchor(%__MODULE__{top: top, visual_row_offset: offset, left: left}),
    do: {top, offset, left}

  @doc "Checks whether a display column belongs to the current horizontal slice."
  @spec includes_column?(t(), non_neg_integer(), pos_integer()) :: boolean()
  def includes_column?(%__MODULE__{left: left}, column, width),
    do: column >= left and column < left + width

  @doc "Stores a horizontal offset without changing the viewport's vertical anchor."
  @spec put_left(t(), non_neg_integer()) :: t()
  def put_left(%__MODULE__{} = viewport, left), do: %{viewport | left: left}

  @doc "Keeps a display column visible without moving the viewport vertically."
  @spec follow_column(t(), non_neg_integer(), pos_integer()) :: t()
  def follow_column(%__MODULE__{left: left} = viewport, column, width) do
    cond do
      includes_column?(viewport, column, width) -> viewport
      column < width -> put_left(viewport, 0)
      true -> put_left(viewport, adjust_left(left, column, width))
    end
  end

  @doc "Stores the rightmost horizontal pan position for the last rendered viewport."
  @spec put_horizontal_pan_limit(t(), non_neg_integer()) :: t()
  def put_horizontal_pan_limit(%__MODULE__{} = viewport, limit),
    do: %{viewport | horizontal_pan_limit: limit}

  @doc "Pans within the last visible text extent, while allowing a leftward return after it shrinks."
  @spec pan(t(), integer()) :: t()
  def pan(%__MODULE__{left: left, horizontal_pan_limit: limit} = viewport, delta) do
    next_left = min(max(left + delta, 0), max(left, limit))
    %{viewport | left: next_left}
  end

  @doc "Fits the viewport to the pane's allocated content without changing its anchor."
  @spec fit_content(t(), pos_integer(), pos_integer()) :: t()
  def fit_content(%__MODULE__{} = viewport, width, height) do
    %{viewport | rows: height, cols: width, reserved: 0}
  end

  @doc "Stores a logical top line and resets wrapped row offset."
  @spec put_top(t(), non_neg_integer()) :: t()
  def put_top(%__MODULE__{} = vp, top) when is_integer(top) and top >= 0 do
    put_source_anchor(vp, top, 0)
  end

  @doc """
  Renumbers the top line and keeps the row inside it.

  For a change that moves the top line's number without moving the line, such as a fold that opens or closes above it.
  """
  @spec renumber_top(t(), non_neg_integer()) :: t()
  def renumber_top(%__MODULE__{} = vp, top) when is_integer(top) and top >= 0,
    do: %{vp | top: top}

  @doc """
  Number of rows reserved for the footer (modeline + minibuffer).
  """
  @spec footer_rows() :: pos_integer()
  def footer_rows, do: 2

  @doc """
  Scrolls the viewport to keep the cursor visible.

  Returns a new viewport adjusted so that the cursor position `{line, col}`
  is within the visible area. `col` must be a **display column** (terminal
  columns, not grapheme count) — wide characters count as 2. Reserves footer
  rows for the modeline and minibuffer.
  """
  @spec scroll_to_cursor(t(), {non_neg_integer(), non_neg_integer()}) :: t()
  def scroll_to_cursor(%__MODULE__{} = vp, {cursor_line, cursor_col}) do
    margin =
      try do
        Config.get(:scroll_margin)
      catch
        :exit, _ -> 5
      end

    scroll_to_cursor(vp, {cursor_line, cursor_col}, margin)
  end

  @doc """
  Scrolls the viewport with a scroll margin.

  Accepts either a buffer pid (reads `scroll_margin` from the buffer's
  local options) or an explicit integer margin. The margin keeps `n`
  lines visible above and below the cursor when possible. When the file
  is shorter than `2 * margin + 1`, the margin shrinks to fit.
  """
  @spec scroll_to_cursor(t(), {non_neg_integer(), non_neg_integer()}, pid() | non_neg_integer()) ::
          t()
  def scroll_to_cursor(%__MODULE__{} = vp, {cursor_line, cursor_col}, buf) when is_pid(buf) do
    margin =
      try do
        Buffer.get_option(buf, :scroll_margin)
      catch
        :exit, _ -> 5
      end

    scroll_to_cursor(vp, {cursor_line, cursor_col}, margin)
  end

  def scroll_to_cursor(%__MODULE__{} = vp, {cursor_line, cursor_col}, margin) do
    # Reserve rows for non-content elements (modeline, minibuffer, etc.)
    visible_rows = max(vp.rows - vp.reserved, 1)
    # Clamp margin so it can't exceed half the visible area
    effective_margin = min(margin, div(visible_rows - 1, 2))

    top = adjust_top(vp.top, cursor_line, visible_rows, effective_margin)
    left = adjust_left(vp.left, cursor_col, vp.cols)

    %{put_top(vp, top) | left: left}
  end

  @doc "Stores a top logical line and clamps the visual row offset for that line."
  @spec put_top_visual(t(), non_neg_integer(), non_neg_integer(), pos_integer()) :: t()
  def put_top_visual(%__MODULE__{} = vp, top, offset, visual_row_count)
      when is_integer(top) and top >= 0 and is_integer(offset) and offset >= 0 and
             is_integer(visual_row_count) and visual_row_count > 0 do
    put_source_anchor(vp, top, min(offset, visual_row_count - 1))
  end

  @doc "Stores a mixed row address and its numeric projection in the resolved page."
  @spec put_top_mixed(t(), non_neg_integer(), mixed_row_anchor(), non_neg_integer()) :: t()
  def put_top_mixed(%__MODULE__{} = vp, top, anchor, offset) do
    %{vp | top: top, visual_row_offset: offset, mixed_row_anchor: anchor}
  end

  @doc "Projects the anchor onto a source-only layout, where decorated rows have no offset."
  @spec source_rows(t()) :: t()
  def source_rows(%__MODULE__{mixed_row_anchor: nil} = vp), do: vp
  def source_rows(%__MODULE__{} = vp), do: put_source_anchor(vp, vp.top, 0)

  defp put_source_anchor(vp, top, offset) do
    %{vp | top: top, visual_row_offset: offset, mixed_row_anchor: nil}
  end

  @doc "Returns the maximum visual row offset allowed for the rows remaining to EOF."
  @spec max_visual_row_offset(pos_integer(), pos_integer()) :: non_neg_integer()
  def max_visual_row_offset(total_visual_rows_to_eof, visible_rows)
      when is_integer(total_visual_rows_to_eof) and total_visual_rows_to_eof > 0 and
             is_integer(visible_rows) and visible_rows > 0 do
    max(total_visual_rows_to_eof - visible_rows, 0)
  end

  @doc "Clamps the current visual row offset against the rows remaining to EOF."
  @spec clamp_visual_row_offset(t(), pos_integer(), pos_integer()) :: t()
  def clamp_visual_row_offset(%__MODULE__{} = vp, total_visual_rows_to_eof, visible_rows)
      when is_integer(total_visual_rows_to_eof) and total_visual_rows_to_eof > 0 and
             is_integer(visible_rows) and visible_rows > 0 do
    %{
      vp
      | visual_row_offset:
          min(vp.visual_row_offset, max_visual_row_offset(total_visual_rows_to_eof, visible_rows))
    }
  end

  @doc "Clamps the current visual row offset against the visual row count of `top`."
  @spec clamp_visual_row_offset(t(), pos_integer()) :: t()
  def clamp_visual_row_offset(%__MODULE__{} = vp, visual_row_count)
      when is_integer(visual_row_count) and visual_row_count > 0 do
    %{vp | visual_row_offset: min(vp.visual_row_offset, visual_row_count - 1)}
  end

  @doc """
  The last top a scroll may reach in `row_count` rows: the row that carries the last line of text, at the top of the
  pane, or further down when the rows from it to the end do not fit the pane's `visible_rows`.

  Like Neovim, Zed and VS Code, a scroll may go past the end of the file until the last line of text is the top row,
  with wrap on or off. A newline at the end of the file does not add a line to scroll to
  (`Minga.Buffer.RenderSnapshot.last_text_line/1`), and a wrapped last line stops on its first screen row, so the whole
  line shows. When that line and the rows after it are taller than the pane, the scroll goes on until the last row is
  on the bottom row, so the end of the line can still be read. Both frontends stop a local scroll at the same row, so
  the BEAM's echo of a scroll never moves the view.

  `last_line_row` is the rank of the row that carries the last line of text in the pane's layout: the visible line in
  an unwrapped pane, where a closed fold is one row (`MingaEditor.FoldMap.buffer_to_visible/2`); the line's own row
  after the virtual lines above it (`MingaEditor.RenderModel.Window.RowLayout.line_rank/2`); or a wrapped line's first
  screen row. A line a closed fold hides answers with the fold's header.
  """
  @spec last_scroll_top(non_neg_integer(), non_neg_integer(), pos_integer()) :: non_neg_integer()
  def last_scroll_top(last_line_row, row_count, visible_rows)
      when is_integer(last_line_row) and last_line_row >= 0 and is_integer(row_count) and
             is_integer(visible_rows) and visible_rows > 0,
      do: max(last_line_row, row_count - visible_rows)

  @doc """
  Moves a top `delta` rows, as a scroll does, stopping at `last_top` (`last_scroll_top/3`).

  A top already past `last_top`, which following the cursor or `zt` can leave in a short pane, is not pulled back by a
  scroll down; it stays until a scroll up moves it. Both frontends apply the same rule to a committed top.
  """
  @spec scroll_top(non_neg_integer(), integer(), non_neg_integer()) :: non_neg_integer()
  def scroll_top(top, delta, last_top)
      when is_integer(top) and top >= 0 and is_integer(delta) and is_integer(last_top) and
             last_top >= 0,
      do: (top + delta) |> max(0) |> min(max(last_top, top))

  @doc """
  The top a frame keeps after following the cursor, in rows.

  Following the cursor never scrolls past the end of the file: when it moves the top down, it stops with the last row
  on the bottom row, as `G` does. A top already past that point stays, bounded only by the last row at the top: one a
  scroll put there, or one left behind when lines near the end were deleted, as in Vim and VS Code.
  """
  @spec settle_followed_top(
          non_neg_integer(),
          non_neg_integer(),
          non_neg_integer(),
          pos_integer()
        ) ::
          non_neg_integer()
  def settle_followed_top(previous, followed, row_count, visible_rows)
      when is_integer(previous) and is_integer(followed) and is_integer(row_count) and
             is_integer(visible_rows) do
    bottom_page = max(row_count - visible_rows, 0)
    top = if followed > previous, do: min(followed, max(previous, bottom_page)), else: followed
    min(top, max(row_count - 1, 0))
  end

  @doc """
  Clamps the logical `top` so the viewport never scrolls past end-of-file.

  `scroll_to_cursor` applies `scroll_margin` without knowing the buffer length,
  so at EOF it would push `top` down far enough to leave blank rows below the
  last line (and start scrolling before the last line reaches the bottom). This
  pins the last line to the bottom row instead. `total_lines` is the number of
  scrollable (visible) lines. This is the non-wrap counterpart to the wrap
  path's `follow_visual_rows/5`, which stops a followed cursor at the end of the file.
  """
  @spec clamp_top_to_eof(t(), non_neg_integer()) :: t()
  def clamp_top_to_eof(%__MODULE__{} = vp, total_lines)
      when is_integer(total_lines) and total_lines > 0 do
    max_top = max(total_lines - content_rows(vp), 0)
    %{vp | top: min(vp.top, max_top)}
  end

  def clamp_top_to_eof(%__MODULE__{} = vp, 0), do: vp

  @doc """
  Moves the top by `delta` display rows, as a wheel scroll or a page key does, and says whether the last row shows.

  Like Neovim, Zed and VS Code, a wrapped view may scroll past the end of the file until `last_top`, the row that
  carries the last line of text as a line and a row within it, is the top row: `last_scroll_top/3` for an anchor. When
  the rows from `last_top` to the end do not fit the pane, it goes on until the last row is on the bottom row. A view
  already past that point is not pulled back by a scroll down (`scroll_top/3`). Both frontends stop a local scroll at
  the same row. The boolean is true when the view shows the last visual row, which pins the window to the bottom.
  """
  @spec scroll_visual_rows(
          t(),
          integer(),
          pos_integer(),
          (non_neg_integer() -> pos_integer()),
          {non_neg_integer(), non_neg_integer()}
        ) :: {t(), boolean()}
  def scroll_visual_rows(%__MODULE__{} = vp, delta, line_count, row_count, last_top) do
    {top, offset} = anchor = visual_anchor(vp, line_count, row_count)
    shifted = shift_visual_anchor(top, offset, delta, line_count, row_count)

    # Rows past `last_top` are measured only when the scroll reaches them.
    {top, offset} =
      if delta > 0 and shifted > last_top,
        do: shifted |> min(last_visual_top(vp, last_top, line_count, row_count)) |> max(anchor),
        else: shifted

    {put_source_anchor(vp, top, offset), shows_last_row?(vp, top, offset, line_count, row_count)}
  end

  @doc """
  The last top a scroll may reach in a wrapped pane, as a line and a row within it: the first screen row of
  `last_line`, the last line of text, or further down when the rows from it to the end do not fit the pane
  (`last_scroll_top/3`). It measures only `last_line` and the lines after it.
  """
  @spec last_visual_top(
          t(),
          non_neg_integer() | {non_neg_integer(), non_neg_integer()},
          pos_integer(),
          (non_neg_integer() -> pos_integer())
        ) :: {non_neg_integer(), non_neg_integer()}
  def last_visual_top(%__MODULE__{} = vp, last_line, line_count, row_count)
      when is_integer(last_line) and last_line >= 0 and is_integer(line_count) and
             line_count > last_line,
      do: last_visual_top(vp, {last_line, 0}, line_count, row_count)

  def last_visual_top(%__MODULE__{} = vp, {line, offset}, line_count, row_count) do
    tail = row_count.(line) - offset + Enum.sum_by((line + 1)..(line_count - 1)//1, row_count)
    shift_visual_anchor(line, offset, max(tail - content_rows(vp), 0), line_count, row_count)
  end

  @doc """
  Moves the top by `delta` display rows to follow the cursor, and says whether the last row shows.

  This is `settle_followed_top/4` in display rows. Following the cursor never scrolls past the end of the file: when it
  moves the view down, it stops with the last visual row on the bottom row, as `G` does. A view already past that
  point stays where a scroll put it.

  `from` names the view the user saw. `:anchor` is the viewport's own anchor. `:above` is a view above the anchor and
  outside the measured rows, as when the anchor was moved to a cursor that jumped far down: following then always
  stops at the bottom row.
  """
  @spec follow_visual_rows(
          t(),
          integer(),
          pos_integer(),
          (non_neg_integer() -> pos_integer()),
          :anchor | :above
        ) :: {t(), boolean()}
  def follow_visual_rows(%__MODULE__{} = vp, delta, line_count, row_count, from \\ :anchor)
      when from in [:anchor, :above] do
    {top, offset} = visual_anchor(vp, line_count, row_count)
    rows = content_rows(vp)

    {followed_top, followed_offset} =
      shift_visual_anchor(top, offset, delta, line_count, row_count)

    previous_past_end? =
      from == :anchor and visual_rows_ahead(top, offset, rows, line_count, row_count) < rows and
        {top, offset} != {0, 0}

    {top, offset} =
      cond do
        from == :anchor and delta <= 0 ->
          {followed_top, followed_offset}

        previous_past_end? ->
          {top, offset}

        true ->
          {top, offset, _bottom?} =
            clamp_visual_anchor(followed_top, followed_offset, rows, line_count, row_count)

          {top, offset}
      end

    {put_source_anchor(vp, top, offset), shows_last_row?(vp, top, offset, line_count, row_count)}
  end

  @spec visual_anchor(t(), pos_integer(), (non_neg_integer() -> pos_integer())) ::
          {non_neg_integer(), non_neg_integer()}
  defp visual_anchor(vp, line_count, row_count) do
    top = min(vp.top, line_count - 1)
    {top, min(vp.visual_row_offset, row_count.(top) - 1)}
  end

  @spec shows_last_row?(
          t(),
          non_neg_integer(),
          non_neg_integer(),
          pos_integer(),
          (non_neg_integer() -> pos_integer())
        ) :: boolean()
  defp shows_last_row?(vp, top, offset, line_count, row_count) do
    rows = content_rows(vp)
    visual_rows_ahead(top, offset, rows + 1, line_count, row_count) <= rows
  end

  @spec clamp_visual_anchor(
          non_neg_integer(),
          non_neg_integer(),
          pos_integer(),
          pos_integer(),
          (non_neg_integer() -> pos_integer())
        ) :: {non_neg_integer(), non_neg_integer(), boolean()}
  defp clamp_visual_anchor(top, offset, rows, line_count, row_count) do
    remaining = visual_rows_ahead(top, offset, rows + 1, line_count, row_count)

    {top, offset} =
      shift_visual_anchor(top, offset, min(remaining - rows, 0), line_count, row_count)

    {top, offset, remaining <= rows}
  end

  @spec shift_visual_anchor(
          non_neg_integer(),
          non_neg_integer(),
          integer(),
          pos_integer(),
          (non_neg_integer() -> pos_integer())
        ) :: {non_neg_integer(), non_neg_integer()}
  defp shift_visual_anchor(line, offset, delta, _line_count, _row_count)
       when offset + delta >= 0 and delta <= 0,
       do: {line, offset + delta}

  defp shift_visual_anchor(0, _offset, delta, _line_count, _row_count) when delta < 0,
    do: {0, 0}

  defp shift_visual_anchor(line, offset, delta, line_count, row_count) when delta < 0 do
    previous = line - 1

    shift_visual_anchor(
      previous,
      row_count.(previous) - 1,
      delta + offset + 1,
      line_count,
      row_count
    )
  end

  defp shift_visual_anchor(line, offset, delta, line_count, row_count) do
    count = row_count.(line)
    target = offset + delta

    case {target < count, line + 1 < line_count} do
      {true, _} -> {line, target}
      {false, true} -> shift_visual_anchor(line + 1, 0, target - count, line_count, row_count)
      {false, false} -> {line, count - 1}
    end
  end

  @spec visual_rows_ahead(
          non_neg_integer(),
          non_neg_integer(),
          pos_integer(),
          pos_integer(),
          (non_neg_integer() -> pos_integer())
        ) :: pos_integer()
  defp visual_rows_ahead(line, offset, limit, line_count, row_count) do
    available = row_count.(line) - offset

    if available >= limit or line + 1 == line_count do
      min(available, limit)
    else
      available + visual_rows_ahead(line + 1, 0, limit - available, line_count, row_count)
    end
  end

  @doc """
  Scrolls down by one visual row when wrapping is active.

  Like a wheel scroll, it may go past the end of the file until `last_top` is the top row (`last_visual_top/4`). A top
  already there or past it stays.
  """
  @spec scroll_visual_row_down(
          t(),
          pos_integer(),
          {non_neg_integer(), non_neg_integer()},
          non_neg_integer()
        ) :: t()
  def scroll_visual_row_down(
        %__MODULE__{} = vp,
        top_line_visual_rows,
        {_line, _offset} = last_top,
        _margin
      )
      when is_integer(top_line_visual_rows) and top_line_visual_rows > 0 do
    cond do
      {vp.top, vp.visual_row_offset} >= last_top ->
        vp

      vp.visual_row_offset + 1 < top_line_visual_rows ->
        %{vp | visual_row_offset: vp.visual_row_offset + 1}

      true ->
        put_top(vp, vp.top + 1)
    end
  end

  @doc "Scrolls up by one visual row when wrapping is active."
  @spec scroll_visual_row_up(t(), pos_integer(), non_neg_integer(), non_neg_integer()) :: t()
  def scroll_visual_row_up(%__MODULE__{} = vp, previous_line_visual_rows, _total_lines, _margin)
      when is_integer(previous_line_visual_rows) and previous_line_visual_rows > 0 do
    if vp.visual_row_offset > 0 do
      %{vp | visual_row_offset: vp.visual_row_offset - 1}
    else
      new_top = max(vp.top - 1, 0)
      offset = if new_top == vp.top, do: 0, else: previous_line_visual_rows - 1
      %{put_top(vp, new_top) | visual_row_offset: offset}
    end
  end

  @doc "Scrolls to a cursor visual row within its logical line when wrapping is active."
  @spec scroll_to_cursor_visual(
          t(),
          {non_neg_integer(), non_neg_integer()},
          non_neg_integer(),
          pos_integer(),
          non_neg_integer()
        ) :: t()
  def scroll_to_cursor_visual(
        %__MODULE__{} = vp,
        {cursor_line, cursor_col},
        cursor_visual_row,
        cursor_line_visual_rows,
        margin
      )
      when is_integer(cursor_visual_row) and cursor_visual_row >= 0 and
             is_integer(cursor_line_visual_rows) and cursor_line_visual_rows > 0 do
    visible_rows = content_rows(vp)
    effective_margin = min(margin, div(visible_rows - 1, 2))

    vp
    |> adjust_top_visual(
      cursor_line,
      cursor_visual_row,
      cursor_line_visual_rows,
      visible_rows,
      effective_margin
    )
    |> Map.put(:left, adjust_left(vp.left, cursor_col, vp.cols))
  end

  @spec adjust_top_visual(
          t(),
          non_neg_integer(),
          non_neg_integer(),
          pos_integer(),
          pos_integer(),
          non_neg_integer()
        ) :: t()
  defp adjust_top_visual(
         vp,
         cursor_line,
         cursor_visual_row,
         cursor_line_visual_rows,
         _visible,
         margin
       )
       when cursor_line == vp.top and cursor_visual_row < vp.visual_row_offset + margin do
    offset = max(cursor_visual_row - margin, 0)
    put_top_visual(vp, cursor_line, offset, cursor_line_visual_rows)
  end

  defp adjust_top_visual(
         vp,
         cursor_line,
         cursor_visual_row,
         cursor_line_visual_rows,
         visible,
         margin
       )
       when cursor_line == vp.top and cursor_visual_row >= vp.visual_row_offset + visible - margin do
    offset = max(cursor_visual_row - visible + 1 + margin, 0)
    put_top_visual(vp, cursor_line, offset, cursor_line_visual_rows)
  end

  defp adjust_top_visual(
         vp,
         cursor_line,
         cursor_visual_row,
         cursor_line_visual_rows,
         _visible,
         _margin
       )
       when cursor_line < vp.top do
    put_top_visual(vp, cursor_line, cursor_visual_row, cursor_line_visual_rows)
  end

  defp adjust_top_visual(
         vp,
         cursor_line,
         _cursor_visual_row,
         _cursor_line_visual_rows,
         _visible,
         _margin
       )
       when cursor_line > vp.top do
    put_top(vp, cursor_line)
  end

  defp adjust_top_visual(
         vp,
         _cursor_line,
         _cursor_visual_row,
         cursor_line_visual_rows,
         _visible,
         _margin
       ) do
    clamp_visual_row_offset(vp, cursor_line_visual_rows)
  end

  # Cursor is above the top margin: scroll up to give margin space.
  @spec adjust_top(non_neg_integer(), non_neg_integer(), pos_integer(), non_neg_integer()) ::
          non_neg_integer()
  defp adjust_top(top, cursor_line, _visible, margin)
       when cursor_line < top + margin do
    max(cursor_line - margin, 0)
  end

  # Cursor is below the bottom margin: scroll down to give margin space.
  defp adjust_top(top, cursor_line, visible, margin)
       when cursor_line >= top + visible - margin do
    cursor_line - visible + 1 + margin
  end

  # Cursor is in the margin-safe zone: no scroll needed.
  defp adjust_top(top, _cursor_line, _visible, _margin), do: top

  # Guard against negative cursor_col (can happen with stale coordinates).
  @spec adjust_left(non_neg_integer(), integer(), pos_integer()) :: non_neg_integer()
  defp adjust_left(_left, cursor_col, _cols) when cursor_col < 0, do: 0

  # Cursor is left of the viewport: scroll left to show it.
  defp adjust_left(left, cursor_col, _cols) when cursor_col < left, do: cursor_col

  # Cursor is right of the viewport: scroll right to show it.
  defp adjust_left(left, cursor_col, cols) when cursor_col >= left + cols do
    cursor_col - cols + 1
  end

  # Cursor is visible horizontally: no scroll needed.
  defp adjust_left(left, _cursor_col, _cols), do: left

  @doc "Returns the range of visible lines as `{first_line, last_line}` (inclusive)."
  @spec visible_range(t()) :: {non_neg_integer(), non_neg_integer()}
  def visible_range(%__MODULE__{top: top, rows: rows, reserved: reserved}) do
    visible_rows = max(rows - reserved, 1)
    {top, top + visible_rows - 1}
  end

  @doc "Returns the number of content rows (total rows minus reserved)."
  @spec content_rows(t()) :: pos_integer()
  def content_rows(%__MODULE__{rows: rows, reserved: reserved}) do
    max(rows - reserved, 1)
  end

  @doc "Returns a cache key that changes for logical and visual scrolling."
  @spec cache_key(t()) :: non_neg_integer()
  def cache_key(%__MODULE__{top: top, visual_row_offset: offset}) do
    top * 1_000_000 + offset
  end

  @doc """
  Computes the gutter width for line numbers based on total line count.

  Returns `max(digits(line_count), 2) + 1` — at least 2 digits plus a
  trailing space separator. For example: 1–99 lines → 3, 100–999 → 4.
  """
  @spec gutter_width(non_neg_integer()) :: pos_integer()
  def gutter_width(line_count) when is_integer(line_count) and line_count >= 0 do
    digits = line_count |> max(1) |> Integer.digits() |> Enum.count()
    max(digits, 2) + 1
  end

  @doc """
  Returns the number of columns available for buffer content after the gutter.

  Subtracts `gutter_width(line_count)` from the viewport's total columns,
  clamped to at least 1.
  """
  @spec content_cols(t(), non_neg_integer()) :: pos_integer()
  def content_cols(%__MODULE__{cols: cols}, line_count)
      when is_integer(line_count) and line_count >= 0 do
    max(cols - gutter_width(line_count), 1)
  end

  # ── Scroll-without-cursor commands ───────────────────────────────────────

  @doc """
  Scrolls the viewport down by one line without moving the cursor.

  The cursor line is clamped to remain visible and respect scroll_margin.
  When scrolling down, the cursor is pushed away from the top edge to
  maintain the margin, matching vim's scrolloff behavior for Ctrl-E.
  Like a wheel scroll, it stops with the last line of text at the top, `last_top` (`last_scroll_top/3`).
  Returns `{updated_viewport, clamped_cursor_line}`.
  """
  @spec scroll_line_down(t(), non_neg_integer(), non_neg_integer()) ::
          {t(), non_neg_integer()}
  def scroll_line_down(%__MODULE__{} = vp, cursor_line, last_top) do
    scroll_line_down(vp, cursor_line, last_top, default_scroll_margin())
  end

  @doc """
  Scrolls the viewport down by one line with an explicit scroll margin.
  """
  @spec scroll_line_down(t(), non_neg_integer(), non_neg_integer(), non_neg_integer()) ::
          {t(), non_neg_integer()}
  def scroll_line_down(%__MODULE__{} = vp, cursor_line, last_top, margin) do
    visible = content_rows(vp)
    new_top = scroll_top(vp.top, 1, last_top)
    effective_margin = min(margin, div(visible - 1, 2))

    # Scrolling down: enforce top margin (push cursor away from top edge)
    min_cursor = new_top + effective_margin
    clamped_cursor = cursor_line |> max(new_top) |> max(min(min_cursor, new_top + visible - 1))
    {put_top(vp, new_top), clamped_cursor}
  end

  @doc """
  Scrolls the viewport up by one line without moving the cursor.

  The cursor line is clamped to remain visible and respect scroll_margin.
  When scrolling up, the cursor is pushed away from the bottom edge to
  maintain the margin, matching vim's scrolloff behavior for Ctrl-Y.
  Returns `{updated_viewport, clamped_cursor_line}`.
  """
  @spec scroll_line_up(t(), non_neg_integer(), non_neg_integer()) ::
          {t(), non_neg_integer()}
  def scroll_line_up(%__MODULE__{} = vp, cursor_line, _total_lines) do
    scroll_line_up(vp, cursor_line, 0, default_scroll_margin())
  end

  @doc """
  Scrolls the viewport up by one line with an explicit scroll margin.
  """
  @spec scroll_line_up(t(), non_neg_integer(), non_neg_integer(), non_neg_integer()) ::
          {t(), non_neg_integer()}
  def scroll_line_up(%__MODULE__{} = vp, cursor_line, _total_lines, margin) do
    new_top = max(vp.top - 1, 0)
    visible = content_rows(vp)
    effective_margin = min(margin, div(visible - 1, 2))

    # Scrolling up: enforce bottom margin (push cursor away from bottom edge)
    max_cursor = new_top + visible - 1 - effective_margin
    clamped_cursor = cursor_line |> min(new_top + visible - 1) |> min(max(max_cursor, new_top))
    {put_top(vp, new_top), clamped_cursor}
  end

  # Default scroll margin. Reads from config, falls back to 5.
  @spec default_scroll_margin() :: non_neg_integer()
  defp default_scroll_margin do
    Config.get(:scroll_margin)
  catch
    :exit, _ -> 5
  end

  @doc """
  Centers the viewport on the given cursor line (`zz` in vim).

  Like Neovim, it may scroll past the end of the file, as far as the last line at the top.
  """
  @spec center_on(t(), non_neg_integer(), non_neg_integer()) :: t()
  def center_on(%__MODULE__{} = vp, cursor_line, total_lines) do
    visible = content_rows(vp)
    target_top = cursor_line - div(visible, 2)
    new_top = min(max(target_top, 0), max(total_lines - 1, 0))
    put_top(vp, new_top)
  end

  @doc """
  Scrolls so the cursor line is at the top of the viewport (`zt` in vim).

  Respects scroll_margin by placing the cursor `margin` lines from the top. Like Neovim, it may scroll past the end
  of the file, as far as its cursor line at the top.
  """
  @spec top_on(t(), non_neg_integer(), non_neg_integer(), non_neg_integer()) :: t()
  def top_on(%__MODULE__{} = vp, cursor_line, total_lines, margin \\ 0) do
    visible = content_rows(vp)
    effective_margin = min(margin, div(visible - 1, 2))
    target_top = max(cursor_line - effective_margin, 0)
    new_top = min(target_top, max(total_lines - 1, 0))
    put_top(vp, new_top)
  end

  @doc """
  Scrolls so the cursor line is at the bottom of the viewport (`zb` in vim).

  Respects scroll_margin by placing the cursor `margin` lines from the bottom.
  """
  @spec bottom_on(t(), non_neg_integer(), non_neg_integer(), non_neg_integer()) :: t()
  def bottom_on(%__MODULE__{} = vp, cursor_line, total_lines, margin \\ 0) do
    visible = content_rows(vp)
    effective_margin = min(margin, div(visible - 1, 2))
    target_top = cursor_line - visible + 1 + effective_margin
    max_top = max(total_lines - visible, 0)
    new_top = min(max(target_top, 0), max_top)
    put_top(vp, new_top)
  end

  # ── Decoration-aware helpers ─────────────────────────────────────────────

  @doc """
  Computes how many buffer lines fit in `display_rows` screen rows,
  accounting for decorations that consume extra display rows.

  Walks forward from `cursor_line`, counting each buffer line as 1 display
  row plus any virtual lines and block decorations attached to it. Stops
  when the display row budget is exhausted. Returns the number of buffer
  lines traversed.

  When there are no decorations, this returns `display_rows` (the fast path).
  """
  @spec effective_page_lines(
          non_neg_integer(),
          pos_integer(),
          Minga.Core.Decorations.t(),
          non_neg_integer()
        ) :: pos_integer()
  def effective_page_lines(cursor_line, display_rows, decorations, total_lines) do
    alias Minga.Core.Decorations

    if not Decorations.has_block_decorations?(decorations) and
         Decorations.virtual_line_count(decorations, cursor_line, cursor_line + display_rows) == 0 do
      # Fast path: no decorations in this range, but clamp to remaining lines
      min(display_rows, max(total_lines - cursor_line, 1))
    else
      do_effective_page_lines(cursor_line, display_rows, decorations, total_lines, 0, 0)
    end
  end

  defp do_effective_page_lines(_line, display_budget, _decs, _total, buf_count, _display_used)
       when display_budget <= 0 do
    max(buf_count, 1)
  end

  defp do_effective_page_lines(line, _display_budget, _decs, total, buf_count, _display_used)
       when line >= total do
    max(buf_count, 1)
  end

  defp do_effective_page_lines(line, display_budget, decorations, total, buf_count, display_used) do
    alias Minga.Core.Decorations
    alias Minga.Core.Decorations.BlockDecoration

    # Count display rows consumed by this buffer line:
    # 1 for the line itself + virtual lines + block decorations
    virt = Decorations.virtual_line_count(decorations, line, line + 1)

    block_rows =
      decorations.block_decorations
      |> Enum.filter(fn b -> b.anchor_line == line end)
      |> Enum.reduce(0, fn b, acc -> acc + BlockDecoration.resolve_height(b, 80) end)

    rows_for_line = 1 + virt + block_rows
    new_used = display_used + rows_for_line

    if new_used > display_budget and buf_count > 0 do
      # This line would exceed the budget and we already have some lines
      max(buf_count, 1)
    else
      do_effective_page_lines(
        line + 1,
        display_budget,
        decorations,
        total,
        buf_count + 1,
        new_used
      )
    end
  end

  # ── Private helpers ────────────────────────────────────────────────────────
end
