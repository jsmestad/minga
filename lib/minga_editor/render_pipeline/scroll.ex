defmodule MingaEditor.RenderPipeline.Scroll do
  @moduledoc """
  Stage 3: Scroll.

  Applies the pre-fetched per-window scroll snapshots to the render input without reaching across process boundaries. Buffer GenServer reads happen before the staged pipeline in `MingaEditor.RenderPipeline.BufferPrefetch`; this stage is a pure handoff that preserves the documented seven-stage render contract.
  """

  alias MingaEditor.FoldMap.VisibleLines
  alias MingaEditor.Layout
  alias MingaEditor.RenderPipeline.Input
  alias MingaEditor.Viewport
  alias MingaEditor.Renderer.RenderWindow, as: Window

  defmodule WindowScroll do
    @moduledoc """
    Per-window data consumed by the pure scroll and content stages.

    Bundles the viewport, buffer snapshot, cursor positions, gutter dimensions, buffer options, and pre-fetched signs for one window. Downstream render stages consume this struct instead of making GenServer calls.

    `row_layout` is the frame's `MingaEditor.RenderModel.Window.RowLayout` for an unwrapped window with no block decoration: which rows each line shows. The scroll stage admits residence, anchors the top and follows the cursor in its rows, and the builder lays the resident store out from the same value. It is nil for a wrapped window and for one that shows a block decoration.

    `follow_resident_column?` carries the scroll-follow decision until the resident row supplies the cursor's composed display column.

    `fold_closers` holds the text of the closing lines of the closed window folds whose headers the frame composes, by line, when the frame's own source does not hold them. A header shows the word its fold's last line closes it with (`MingaEditor.RenderModel.Window.FoldSummary.closer/2`).
    """

    alias MingaEditor.DisplayMap
    alias MingaEditor.FoldMap.VisibleLines
    alias MingaEditor.Layout
    alias MingaEditor.Viewport
    alias MingaEditor.Renderer.RenderWindow, as: Window

    @enforce_keys [
      :window,
      :win_layout,
      :is_active,
      :viewport,
      :cursor_line,
      :cursor_byte_col,
      :cursor_col,
      :first_line,
      :lines,
      :snapshot,
      :gutter_w,
      :content_w,
      :has_sign_column,
      :preview_matches,
      :line_number_style,
      :wrap_on,
      :width_oracle
    ]

    defstruct [
      {:extra_sources, []},
      :window,
      :win_layout,
      :is_active,
      :viewport,
      :cursor_line,
      :cursor_byte_col,
      :cursor_col,
      :first_line,
      :lines,
      :snapshot,
      :decorations,
      :gutter_w,
      :content_w,
      :has_sign_column,
      :preview_matches,
      :line_number_style,
      :wrap_on,
      :width_oracle,
      git_signs: %{},
      visible_line_map: nil,
      total_visual_rows: nil,
      visible_row_start_index: 0,
      content_epoch: 0,
      full_refresh: true,
      full_residence: false,
      follow_resident_column?: false,
      scroll_seq: 0,
      line_identity: nil,
      row_layout: nil,
      fold_closers: %{}
    ]

    @type t :: %__MODULE__{
            window: Window.t(),
            win_layout: Layout.window_layout(),
            is_active: boolean(),
            viewport: Viewport.t(),
            cursor_line: non_neg_integer(),
            cursor_byte_col: non_neg_integer(),
            cursor_col: non_neg_integer(),
            first_line: non_neg_integer(),
            lines: [String.t()],
            extra_sources: [Minga.Buffer.RenderSnapshot.extra_range()],
            snapshot: Minga.Buffer.RenderSnapshot.t(),
            decorations: Minga.Core.Decorations.t() | nil,
            gutter_w: non_neg_integer(),
            content_w: pos_integer(),
            has_sign_column: boolean(),
            preview_matches: list(),
            line_number_style: atom(),
            wrap_on: boolean(),
            width_oracle: Minga.Core.WidthOracle.t(),
            git_signs: %{non_neg_integer() => atom()},
            visible_line_map:
              [VisibleLines.line_entry()] | [DisplayMap.entry()] | DisplayMap.t() | nil,
            total_visual_rows: non_neg_integer() | nil,
            visible_row_start_index: non_neg_integer(),
            content_epoch: non_neg_integer(),
            full_refresh: boolean(),
            full_residence: boolean(),
            follow_resident_column?: boolean(),
            scroll_seq: non_neg_integer(),
            line_identity: Minga.RenderModel.Window.LineIdentity.t() | nil,
            row_layout: MingaEditor.RenderModel.Window.RowLayout.t() | nil,
            fold_closers: %{non_neg_integer() => String.t()}
          }
  end

  @typedoc "Render pipeline input."
  @type state :: Input.t()

  @doc """
  Returns the pre-fetched window scroll data for Stage 3.

  `prefetched_scrolls` is produced before the staged pipeline starts, so this function performs no GenServer calls.
  """
  @spec scroll_windows(state(), Layout.t(), %{Window.id() => WindowScroll.t()}) ::
          {%{Window.id() => WindowScroll.t()}, state()}
  def scroll_windows(%Input{} = input, _layout, prefetched_scrolls)
      when is_map(prefetched_scrolls) do
    {prefetched_scrolls, input}
  end
end
