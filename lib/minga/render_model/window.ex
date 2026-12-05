defmodule Minga.RenderModel.Window do
  @moduledoc """
  Canonical visible model for one buffer-like window.

  The Content stage builds this model from current-frame data. Frontend adapters encode it for GUI or composite it into cells for TUI proof-of-concept paths. The struct is pure data and lives in core so products can produce window content without importing `MingaEditor`.

  `contiguous_rows` is a BEAM-internal hint (never encoded on the wire): it is true only for the non-wrapped, non-folded sequential path, where `rows` are consecutive `:normal` buffer lines. It lets `ScrollPresentation` derive the resident line range by arithmetic instead of folding over every row.

  `content_digest` is a BEAM-internal, never-encoded incremental fingerprint of the row set (`Minga.RenderModel.Window.ContentDigest`), set only on the full-document residence path. When present, the GUI adapter's content frame-emit gate uses it instead of hashing the whole `rows` list, so an edit-frame gate is O(changed rows) rather than O(document). It is `nil` off the residence path, where the adapter keeps hashing `rows` directly.

  `row_store_mode` describes the complete row-store extent independently of this frame's payload. `{:resident, row_count}` is a complete document in visual-row order; `wrapped` selects the grouped source-line projection. When `row_delta` is present, `rows` contains only inserted payloads and can be empty. `:windowed` carries a dense viewport row set.

  `hidden_ranges` lists the rows of an unwrapped resident store that closed folds hide, as `{start_row, row_count}` store indices, ascending. The store holds a row for every line; frontends draw, scroll and hit-test only the rows outside these ranges (docs/GUI_PROTOCOL.md, "Resident source lines"). It is `[]` for every other window.

  `scroll_seq` is the monotonic scroll-authority sequence (#2661) encoded onto `ScrollPresentation`. It advances when the committed viewport top changes for a reason other than an echoed frontend scroll report, or when an authoritative viewport-jump command explicitly marked the window even though the top was unchanged (#2652); see `MingaEditor.Window.settle_scroll_seq/1`. Frontends discard their local offset on any increase, so a BEAM-initiated jump racing a local scroll is distinguished from the frontend's own reported delta being reflected back.
  """

  alias __MODULE__.{
    Annotation,
    Cursorline,
    DiagnosticRange,
    DocumentHighlight,
    Gutter,
    IndentGuides,
    PaneGeometry,
    Row,
    SearchMatch,
    Selection
  }

  @typedoc "A run of store rows a closed fold hides: the store index of the first and how many."
  @type hidden_range :: {start_row :: non_neg_integer(), row_count :: pos_integer()}

  @type content_kind :: :buffer | :agent_chat | :agent_review | :agent_prompt | :empty
  @type cursor_shape :: :block | :beam | :underline
  @type rect ::
          {row :: non_neg_integer(), col :: non_neg_integer(), width :: non_neg_integer(),
           height :: non_neg_integer()}

  @typedoc "The name of a buffer pane, with the shortest qualifier that distinguishes it."
  @type file_identity :: %{
          basename: String.t(),
          directory: String.t(),
          qualifier: String.t(),
          focused: boolean(),
          modified: boolean(),
          label_visible: boolean()
        }

  @typedoc "The exact selected Review change in this source file."
  @type review_source :: %{path: Path.t(), ordinal: pos_integer(), total: pos_integer()}

  @typedoc "Terminal Review chrome, placed outside the editor's text rectangle."
  @type review_frame :: %{
          title: String.t(),
          footer: String.t(),
          keys: String.t(),
          focused: boolean()
        }

  @enforce_keys [:window_id, :content_kind, :rect, :rows, :cursor_row, :cursor_col, :cursor_shape]
  defstruct window_id: 0,
            text_presentation_id: 0,
            content_kind: :buffer,
            accessibility_label: "",
            file_identity: nil,
            review_source: nil,
            review_frame: nil,
            accessibility_generation: 0,
            accessibility_cursor: nil,
            accessibility_selection_ranges: [],
            rect: {0, 0, 0, 0},
            rows: [],
            cursor_row: 0,
            cursor_col: 0,
            cursor_shape: :block,
            cursor_visible: true,
            scroll_left: 0,
            selection: nil,
            search_matches: [],
            diagnostic_ranges: [],
            document_highlights: [],
            annotations: [],
            gutter: nil,
            cursorline: nil,
            indent_guides: nil,
            geometry: nil,
            content_epoch: 0,
            full_refresh: true,
            contiguous_rows: false,
            wrapped: false,
            content_digest: nil,
            row_delta: nil,
            row_store_mode: :windowed,
            hidden_ranges: [],
            resident_semantics: nil,
            scroll_seq: 0,
            horizontal_pan_ack: 0,
            horizontal_pan_limit: 0

  @type t :: %__MODULE__{
          window_id: pos_integer(),
          text_presentation_id: non_neg_integer(),
          content_kind: content_kind(),
          accessibility_label: String.t(),
          file_identity: file_identity() | nil,
          review_source: review_source() | nil,
          review_frame: review_frame() | nil,
          accessibility_generation: non_neg_integer(),
          accessibility_cursor: {non_neg_integer(), non_neg_integer()} | nil,
          accessibility_selection_ranges: [
            {non_neg_integer(), non_neg_integer(), non_neg_integer()}
          ],
          rect: rect(),
          rows: [Row.t()],
          cursor_row: non_neg_integer(),
          cursor_col: non_neg_integer(),
          cursor_shape: cursor_shape(),
          cursor_visible: boolean(),
          scroll_left: non_neg_integer(),
          selection: Selection.t() | nil,
          search_matches: [SearchMatch.t()],
          diagnostic_ranges: [DiagnosticRange.t()],
          document_highlights: [DocumentHighlight.t()],
          annotations: [Annotation.t()],
          gutter: Gutter.t() | nil,
          cursorline: Cursorline.t() | nil,
          indent_guides: IndentGuides.t() | nil,
          geometry: PaneGeometry.t() | nil,
          content_epoch: non_neg_integer(),
          full_refresh: boolean(),
          contiguous_rows: boolean(),
          wrapped: boolean(),
          content_digest: Minga.RenderModel.Window.ContentDigest.t() | nil,
          row_delta: Minga.RenderModel.Window.RowDelta.t() | nil,
          row_store_mode: :windowed | {:resident, non_neg_integer()},
          hidden_ranges: [hidden_range()],
          resident_semantics: Minga.RenderModel.Window.ResidentSemantics.t() | nil,
          scroll_seq: non_neg_integer(),
          horizontal_pan_ack: non_neg_integer(),
          horizontal_pan_limit: non_neg_integer()
        }
end
