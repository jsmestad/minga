defmodule Minga.Frontend.Adapter.GUI.WindowEncoder do
  @moduledoc """
  Binary protocol encoder for the `gui_window_content` opcode (0x80).

  Encodes a `RenderWindow` struct into the wire format for GUI frontends.
  This replaces draw_text commands for buffer windows, sending pre-resolved
  semantic data that Swift renders directly via CoreText.

  ## Wire Format

  ```
  opcode:               u8 = 0x80
  window_id:            u16
  flags:                u8       (bit 0 = full_refresh, bit 1 = cursor_visible)
  cursor_row:           u16      (display row, fold/wrap adjusted)
  cursor_col:           u16      (display col, virtual text adjusted)
  cursor_shape:         u8
  scroll_left:          u16      (horizontal scroll offset in display cols)
  visible_row_count:    u32

  per visible row:
    row_type:           u8       (0=normal, 1=fold_start, 2=virtual_line,
                                  3=block, 4=wrap_continuation)
    row_id:             u64      (stable retained-render identity)
    buf_line:           u32
    content_hash:       u32      (covers text, spans and a fold header's source_lines)
    source_lines:       u32      (the source lines the row stands for; fixed by row_type except for fold_start)
    text_len:           u32
    text:               [text_len]  UTF-8
    span_count:         u16
    per span:
      start_col:        u16
      end_col:          u16
      fg:               u24
      bg:               u24
      attrs:            u8
      font_weight:      u8
      font_id:          u8

  selection_type:       u8       0=none, 1=char, 2=line, 3=block
  if != 0: start_row(u16), start_col(u16), end_row(u16), end_col(u16)

  match_count:          u16
  per match: row(u16), start_col(u16), end_col(u16), is_current(u8)

  diag_range_count:     u16
  per range: start_row(u16), start_col(u16), end_row(u16), end_col(u16),
             severity(u8)

  highlight_count:      u16
  per highlight: start_row(u16), start_col(u16), end_row(u16), end_col(u16),
                 kind(u8)
  Kind: 1=text, 2=read, 3=write

  annotation_count:     u16
  per annotation:
    row:                u16      (display row)
    kind:               u8       (0=inline_pill, 1=inline_text, 2=gutter_icon)
    fg:                 u24
    bg:                 u24
    text_len:           u16
    text:               [text_len] UTF-8
  ```
  """

  import Bitwise

  alias Minga.RenderModel.Window, as: RenderWindow
  alias Minga.RenderModel.Window.Annotation
  alias Minga.RenderModel.Window.Cursorline
  alias Minga.RenderModel.Window.DiagnosticRange
  alias Minga.RenderModel.Window.DocumentHighlight
  alias Minga.RenderModel.Window.Gutter
  alias Minga.RenderModel.Window.Gutter.Authorship
  alias Minga.RenderModel.Window.GutterEntry
  alias Minga.RenderModel.Window.HitRegion
  alias Minga.RenderModel.Window.IndentGuides
  alias Minga.RenderModel.Window.PaneGeometry
  alias Minga.RenderModel.Window.Row
  alias Minga.RenderModel.Window.RowDelta
  alias Minga.RenderModel.Window.RowSplice
  alias Minga.RenderModel.Window.ResidentSemantics

  alias Minga.RenderModel.Window.ResidentSemantics.{
    AnnotationReplace,
    DiagnosticReplace,
    GuideReplace,
    GuideRun
  }

  alias Minga.RenderModel.Window.ScrollPresentation
  alias Minga.RenderModel.Window.SearchMatch
  alias Minga.RenderModel.Window.Selection
  alias Minga.RenderModel.Window.Span
  alias Minga.Frontend.Adapter.GUI.Wire.Writer
  alias Minga.Protocol.Opcodes

  @op_gui_window_content Opcodes.gui_window_content()
  @op_gui_window_overlay_delta Opcodes.gui_window_overlay_delta()
  @op_gui_window_viewport_delta Opcodes.gui_window_viewport_delta()
  @op_gui_window_rows_delta Opcodes.gui_window_rows_delta()
  @op_gui_gutter Opcodes.gui_gutter()
  @op_gui_indent_guides Opcodes.gui_indent_guides()
  @op_gui_text_presentation Opcodes.gui_text_presentation()
  @op_gui_resident_semantics Opcodes.gui_resident_semantics()

  # Sectioned format section IDs
  @section_wc_header 0x01
  @section_wc_rows 0x02
  @section_wc_selection 0x03
  @section_wc_search 0x04
  @section_wc_diagnostics 0x05
  @section_wc_highlights 0x06
  @section_wc_annotations 0x07
  @section_wc_geometry 0x08
  @section_wc_cursorline 0x09
  @section_wc_scroll_presentation 0x0A
  @section_wc_row_splices 0x0B
  @section_wc_accessibility 0x0C
  @section_wc_hidden_rows 0x0D
  @section_wc_file_identity 0x0E
  @section_wc_review_source 0x0F
  @section_wc_review_frame 0x10

  @section_gutter_window 0x01
  @section_gutter_config 0x02
  @section_gutter_entries 0x03
  @section_gutter_resident 0x04
  @section_gutter_overrides 0x05
  @section_gutter_authorship 0x06
  @section_gutter_authorship_added 0x07
  @section_gutter_authorship_removed 0x08
  @section_gutter_cursor_diagnostic 0x09
  @section_gutter_diagnostic_overview 0x0A
  @section_gutter_diagnostic_overview_marks 0x0B
  @section_gutter_review_marks 0x0C
  # A mark is line(4) + severity(1); a chunk holds as many as fit after its u16 count.
  @overview_marks_per_chunk div(65_535 - 2, 5)
  @authored_regions_per_section div(65_535 - 2, 21)
  @no_fold_range 0xFFFF_FFFF

  @typedoc "Per-section byte metrics for encoded window content."
  @type metrics :: %{
          row_bytes: non_neg_integer(),
          overlay_bytes: non_neg_integer(),
          gutter_bytes: non_neg_integer(),
          annotation_bytes: non_neg_integer(),
          metadata_bytes: non_neg_integer()
        }

  @typep file_identity_update :: :if_present | :retain | :replace

  @doc """
  Encodes a `RenderWindow` into the 0x80 wire format (len32 sectioned).

  Returns a single binary suitable for sending via `MingaEditor.Frontend.send_commands/2`.
  """
  @spec encode(RenderWindow.t()) :: [binary()]
  def encode(%RenderWindow{} = window) do
    [encode_window_content(window)] ++ encode_frame_metadata(window)
  end

  @doc "Encodes transient overlays for a retained GUI window."
  @spec encode_overlay_delta(RenderWindow.t()) :: binary()
  def encode_overlay_delta(%RenderWindow{row_store_mode: {:resident, _count}} = window) do
    encode_overlay_delta_payload(window, false, nil, nil, window.document_highlights)
  end

  def encode_overlay_delta(%RenderWindow{} = window) do
    encode_overlay_delta_payload(
      window,
      Map.get(window, :cursor_visible, true),
      window.cursorline,
      window.accessibility_cursor,
      []
    )
  end

  defp encode_overlay_delta_payload(
         window,
         cursor_visible,
         cursorline_model,
         accessibility_cursor,
         highlights
       ) do
    command = :gui_window_overlay_delta
    cursorline = encode_cursorline_section(cursorline_model, window.rect, command)
    highlight_payload = if highlights != [], do: encode_document_highlights(highlights, command)

    flags =
      if(cursor_visible, do: 0x01, else: 0x00) |||
        if(cursorline != nil, do: 0x02, else: 0x00) |||
        if(highlight_payload != nil, do: 0x04, else: 0x00)

    command
    |> Writer.new()
    |> Writer.append(<<@op_gui_window_overlay_delta>>)
    |> Writer.uint16(:window_id, window.window_id)
    |> Writer.uint32(:content_epoch, window.content_epoch)
    |> Writer.uint8(:flags, flags)
    |> Writer.uint16(:cursor_row, window.cursor_row)
    |> Writer.uint16(:cursor_col, window.cursor_col)
    |> Writer.uint8(:cursor_shape, encode_cursor_shape(window.cursor_shape))
    |> Writer.append(cursorline || [])
    |> Writer.uint32(
      :accessibility_cursor_utf16,
      case accessibility_cursor do
        {_row, utf16} -> utf16
        nil -> 0xFFFF_FFFF
      end
    )
    |> Writer.append(highlight_payload || [])
    |> Writer.finish()
  end

  @doc "Encodes a retained viewport delta with ordered ref-or-full row entries."
  @spec encode_viewport_delta(
          RenderWindow.t(),
          %{non_neg_integer() => non_neg_integer()},
          file_identity_update()
        ) :: {binary(), boolean()}
  def encode_viewport_delta(%RenderWindow{} = window, previous_hashes, identity \\ :if_present)
      when is_map(previous_hashes) do
    encode_rows_snapshot_delta(@op_gui_window_viewport_delta, window, previous_hashes, identity)
  end

  @doc "Encodes a validated A2 row-splice plan using retained refs where hashes match."
  @spec encode_rows_delta(
          RenderWindow.t(),
          RowDelta.t(),
          %{non_neg_integer() => non_neg_integer()},
          file_identity_update()
        ) :: {binary(), boolean()}
  def encode_rows_delta(
        %RenderWindow{} = window,
        %RowDelta{} = delta,
        previous_hashes,
        identity \\ :if_present
      )
      when is_map(previous_hashes) do
    :ok = validate_row_delta!(delta)
    encode_row_splices_delta(window, delta, previous_hashes, identity)
  end

  @doc "Encodes per-frame window metadata that the GUI clears and rebuilds every batch."
  @spec encode_frame_metadata(RenderWindow.t()) :: [binary()]
  def encode_frame_metadata(%RenderWindow{} = window) do
    authorship = if window.gutter, do: window.gutter.authorship
    update = Authorship.update(nil, authorship)
    {commands, _metrics} = encode_frame_metadata_with_metrics(window, false, update)
    commands
  end

  @doc """
  Encodes per-frame window metadata with byte metrics.

  Without an `overview` update the gutter carries its whole diagnostic overview.
  """
  @spec encode_frame_metadata_with_metrics(
          RenderWindow.t(),
          boolean(),
          Authorship.update(),
          overview_update() | nil
        ) ::
          {[binary()], metrics()}
  def encode_frame_metadata_with_metrics(
        %RenderWindow{} = window,
        retain_gutter?,
        authorship,
        overview \\ nil
      ) do
    overview = overview || overview_snapshot(window.gutter)
    gutter = encode_gutter(window.gutter, retain_gutter?, authorship, overview)

    text_presentation =
      case encode_text_presentation(window) do
        nil -> []
        command -> [command]
      end

    metadata =
      text_presentation ++
        encode_legacy_cursorline(window) ++
        encode_legacy_indent_guides(window) ++
        encode_resident_semantics_command(window.resident_semantics)

    {gutter ++ metadata,
     empty_metrics()
     |> Map.put(:gutter_bytes, IO.iodata_length(gutter))
     |> Map.put(:metadata_bytes, IO.iodata_length(metadata))}
  end

  @doc "Encodes the immutable text-presentation identity used by frontend pointer events."
  @spec encode_text_presentation(RenderWindow.t()) :: binary() | nil
  def encode_text_presentation(
        %RenderWindow{
          content_kind: kind,
          text_presentation_id: presentation_id
        } = window
      )
      when kind in [:buffer, :agent_prompt] and presentation_id > 0 do
    :gui_text_presentation
    |> Writer.new()
    |> Writer.append(<<@op_gui_text_presentation>>)
    |> Writer.uint16(:window_id, window.window_id)
    |> Writer.uint64(:presentation_id, presentation_id)
    |> Writer.finish()
  end

  def encode_text_presentation(%RenderWindow{}), do: nil

  @spec encode_legacy_indent_guides(RenderWindow.t()) :: [binary()]
  defp encode_legacy_indent_guides(%RenderWindow{row_store_mode: {:resident, _count}}), do: []

  defp encode_legacy_indent_guides(%RenderWindow{indent_guides: guides}),
    do: encode_indent_guides(guides)

  @spec encode_legacy_cursorline(RenderWindow.t()) :: [binary()]
  defp encode_legacy_cursorline(%RenderWindow{row_store_mode: {:resident, _count}}), do: []

  defp encode_legacy_cursorline(%RenderWindow{cursorline: cursorline}),
    do: encode_cursorline(cursorline)

  @doc "Encodes the atomic resident semantic model paired with this frame's retained rows."
  @spec encode_resident_semantics(ResidentSemantics.t()) :: binary()
  def encode_resident_semantics(%ResidentSemantics{} = semantics) do
    command = :gui_resident_semantics
    flags = resident_semantic_flags(semantics)
    header = semantics.header

    payload =
      command
      |> Writer.new()
      |> Writer.uint8(:version, 1)
      |> Writer.uint8(:mode, if(header.mode == :keyframe, do: 0, else: 1))
      |> Writer.uint16(:window_id, header.window_id)
      |> Writer.uint32(:content_epoch, header.content_epoch)
      |> Writer.uint32(:base_revision, header.base_revision)
      |> Writer.uint32(:result_revision, header.revision)
      |> Writer.uint32(:target_row_revision, header.target_row_revision)
      |> Writer.uint32(:row_count, header.row_count)
      |> Writer.uint64(:first_row_id, header.first_row_id)
      |> Writer.uint64(:last_row_id, header.last_row_id)
      |> Writer.uint8(:flags, flags)
      |> Writer.uint32(:cursor_row, semantics.cursor.row)
      |> Writer.uint16(:cursor_col, semantics.cursor.col)
      |> Writer.append(encode_resident_cursorline(semantics.cursorline, command))
      |> Writer.append(encode_resident_selection(semantics.selection, command))
      |> Writer.uint8(:guide_tab_width, semantics.tab_width)
      |> Writer.uint16(:active_guide_col, semantics.active_guide_col)
      |> Writer.uint16(:guide_col_count, length(semantics.guide_cols))
      |> Writer.append(
        Enum.map(semantics.guide_cols, fn col ->
          command |> Writer.new() |> Writer.uint16(:guide_col, col) |> Writer.finish()
        end)
      )
      |> Writer.uint16(:row_splice_count, length(semantics.row_splices))
      |> Writer.append(Enum.map(semantics.row_splices, &encode_resident_row_splice(&1, command)))
      |> Writer.uint16(:guide_replace_count, length(semantics.guide_replacements))
      |> Writer.append(
        Enum.map(semantics.guide_replacements, &encode_guide_replacement(&1, command))
      )
      |> Writer.append(encode_resident_diagnostics(semantics.diagnostics, command))
      |> Writer.append(encode_resident_annotations(semantics.annotations, command))
      |> Writer.finish()

    command
    |> Writer.new()
    |> Writer.append(<<@op_gui_resident_semantics>>)
    |> Writer.payload32(:payload, payload)
    |> Writer.finish()
  end

  @spec encode_resident_semantics_command(ResidentSemantics.t() | nil) :: [binary()]
  defp encode_resident_semantics_command(nil), do: []

  defp encode_resident_semantics_command(%ResidentSemantics{} = semantics),
    do: [encode_resident_semantics(semantics)]

  @spec resident_semantic_flags(ResidentSemantics.t()) :: non_neg_integer()
  defp resident_semantic_flags(semantics) do
    if(semantics.cursor.eligible, do: 0x01, else: 0) |||
      if(semantics.cursorline != nil, do: 0x02, else: 0) |||
      if(semantics.selection != nil, do: 0x04, else: 0) |||
      case semantics.diagnostics do
        {:replace, _diagnostics} -> 0x08
        {:replace_ranges, _replacements} -> 0x40
        :retain -> 0
      end |||
      case semantics.annotations do
        {:replace, _annotations} -> 0x10
        {:replace_ranges, _replacements} -> 0x20
        :retain -> 0
      end
  end

  defp encode_resident_cursorline(nil, _command), do: []

  defp encode_resident_cursorline(cursorline, command) do
    command
    |> Writer.new()
    |> Writer.uint32(:cursorline_row, cursorline.row)
    |> Writer.rgb24(:cursorline_bg, cursorline.bg_rgb)
    |> Writer.finish()
  end

  defp encode_resident_selection(nil, _command), do: []

  defp encode_resident_selection(selection, command) do
    command
    |> Writer.new()
    |> Writer.uint8(:selection_type, if(selection.type == :char, do: 1, else: 2))
    |> Writer.uint32(:selection_start_row, selection.start_row)
    |> Writer.uint16(:selection_start_col, selection.start_col)
    |> Writer.uint32(:selection_end_row, selection.end_row)
    |> Writer.uint16(:selection_end_col, selection.end_col)
    |> Writer.finish()
  end

  defp encode_resident_row_splice(splice, command) do
    command
    |> Writer.new()
    |> Writer.uint32(:row_splice_start, splice.start_row)
    |> Writer.uint32(:row_splice_delete_count, splice.delete_count)
    |> Writer.uint32(:row_splice_insert_count, splice.insert_count)
    |> Writer.finish()
  end

  defp encode_guide_replacement(%GuideReplace{} = replacement, command) do
    command
    |> Writer.new()
    |> Writer.uint32(:guide_replace_start, replacement.start_row)
    |> Writer.uint32(:guide_replace_end, replacement.end_row)
    |> Writer.uint32(:guide_run_count, length(replacement.runs))
    |> Writer.append(Enum.map(replacement.runs, &encode_guide_run(&1, command)))
    |> Writer.finish()
  end

  defp encode_guide_run(%GuideRun{} = run, command) do
    command
    |> Writer.new()
    |> Writer.uint32(:guide_run_start, run.start_row)
    |> Writer.uint32(:guide_run_end, run.end_row)
    |> Writer.uint16(:guide_run_level, run.level)
    |> Writer.finish()
  end

  defp encode_resident_diagnostics(:retain, _command), do: []

  defp encode_resident_diagnostics({:replace, diagnostics}, command) do
    command
    |> Writer.new()
    |> Writer.uint32(:diagnostic_count, length(diagnostics))
    |> Writer.append(Enum.map(diagnostics, &encode_resident_diagnostic(&1, command)))
    |> Writer.finish()
  end

  defp encode_resident_diagnostics({:replace_ranges, replacements}, command) do
    command
    |> Writer.new()
    |> Writer.uint16(:diagnostic_replace_count, length(replacements))
    |> Writer.append(Enum.map(replacements, &encode_diagnostic_replacement(&1, command)))
    |> Writer.finish()
  end

  defp encode_diagnostic_replacement(%DiagnosticReplace{} = replacement, command) do
    command
    |> Writer.new()
    |> Writer.uint32(:diagnostic_replace_start, replacement.start_row)
    |> Writer.uint32(:diagnostic_replace_end, replacement.end_row)
    |> Writer.uint32(:diagnostic_count, length(replacement.diagnostics))
    |> Writer.append(Enum.map(replacement.diagnostics, &encode_resident_diagnostic(&1, command)))
    |> Writer.finish()
  end

  defp encode_resident_diagnostic(diagnostic, command) do
    command
    |> Writer.new()
    |> Writer.uint32(:diagnostic_start_row, diagnostic.start_row)
    |> Writer.uint16(:diagnostic_start_col, diagnostic.start_col)
    |> Writer.uint32(:diagnostic_end_row, diagnostic.end_row)
    |> Writer.uint16(:diagnostic_end_col, diagnostic.end_col)
    |> Writer.uint8(:diagnostic_severity, encode_severity(diagnostic.severity))
    |> Writer.finish()
  end

  defp encode_resident_annotations(:retain, _command), do: []

  defp encode_resident_annotations({:replace, annotations}, command) do
    command
    |> Writer.new()
    |> Writer.uint32(:annotation_count, length(annotations))
    |> Writer.append(Enum.map(annotations, &encode_resident_annotation(&1, command)))
    |> Writer.finish()
  end

  defp encode_resident_annotations({:replace_ranges, replacements}, command) do
    command
    |> Writer.new()
    |> Writer.uint16(:annotation_replace_count, length(replacements))
    |> Writer.append(Enum.map(replacements, &encode_annotation_replacement(&1, command)))
    |> Writer.finish()
  end

  defp encode_annotation_replacement(%AnnotationReplace{} = replacement, command) do
    command
    |> Writer.new()
    |> Writer.uint32(:annotation_replace_start, replacement.start_row)
    |> Writer.uint32(:annotation_replace_end, replacement.end_row)
    |> Writer.uint32(:annotation_count, length(replacement.annotations))
    |> Writer.append(Enum.map(replacement.annotations, &encode_resident_annotation(&1, command)))
    |> Writer.finish()
  end

  defp encode_resident_annotation(%Annotation{} = annotation, command) do
    command
    |> Writer.new()
    |> Writer.uint32(:annotation_row, annotation.row)
    |> Writer.uint8(:annotation_kind, encode_annotation_kind(annotation.kind))
    |> Writer.rgb24(:annotation_fg, annotation.fg)
    |> Writer.rgb24(:annotation_bg, annotation.bg)
    |> Writer.string16(:annotation_text, annotation.text)
    |> Writer.finish()
  end

  @spec encode_window_content(RenderWindow.t()) :: binary()
  def encode_window_content(%RenderWindow{} = sw) do
    {binary, _metrics} = encode_window_content_with_metrics(sw)
    binary
  end

  @doc "Encodes window content with per-section byte metrics."
  @spec encode_window_content_with_metrics(RenderWindow.t()) :: {binary(), metrics()}
  def encode_window_content_with_metrics(%RenderWindow{} = sw) do
    command = :gui_window_content
    # Bits 2 and 3 mark a resident store; bit 3 adds the wrapped presentation rules.
    flags =
      if(sw.full_refresh, do: 1, else: 0) |||
        if(legacy_cursor_visible?(sw), do: 0x02, else: 0) |||
        resident_row_flags(sw)

    header_payload =
      command
      |> Writer.new()
      |> Writer.uint16(:window_id, sw.window_id)
      |> Writer.uint8(:flags, flags)
      |> Writer.uint16(:cursor_row, legacy_cursor_row(sw))
      |> Writer.uint16(:cursor_col, legacy_cursor_col(sw))
      |> Writer.uint8(:cursor_shape, encode_cursor_shape(sw.cursor_shape))
      |> Writer.uint16(:scroll_left, sw.scroll_left)
      |> Writer.uint32(:content_epoch, sw.content_epoch)
      |> Writer.finish()

    rows_payload =
      command
      |> Writer.new()
      |> Writer.uint32(:row_count, Enum.count(sw.rows))
      |> Writer.append(encode_rows(sw.rows, command))
      |> Writer.finish()

    header_section = encode_section(command, @section_wc_header, header_payload)
    rows_section = encode_section(command, @section_wc_rows, rows_payload)
    overlay = overlay_sections(sw, command)

    accessibility = accessibility_sections(sw, command)
    hidden_rows = hidden_rows_sections(sw, command)
    pane_labels = pane_label_sections(sw, :if_present, command)

    sections =
      [header_section, rows_section | overlay.sections] ++
        overlay.geometry ++
        overlay.cursorline ++
        overlay.scroll_presentation ++
        accessibility ++
        hidden_rows ++
        pane_labels

    sections_payload =
      command
      |> Writer.new()
      |> Writer.uint8(:section_count, Enum.count(sections))
      |> Writer.append(sections)
      |> Writer.finish()

    binary =
      command
      |> Writer.new()
      |> Writer.append(<<@op_gui_window_content>>)
      |> Writer.payload32(:payload, sections_payload)
      |> Writer.finish()

    metrics = %{
      row_bytes: byte_size(rows_section),
      overlay_bytes:
        byte_size(overlay.selection) + byte_size(overlay.search) +
          byte_size(overlay.diagnostics) + byte_size(overlay.highlights),
      gutter_bytes: 0,
      annotation_bytes: byte_size(overlay.annotations),
      metadata_bytes:
        6 + byte_size(header_section) + IO.iodata_length(overlay.geometry) +
          IO.iodata_length(overlay.cursorline) + IO.iodata_length(overlay.scroll_presentation) +
          IO.iodata_length(accessibility) + IO.iodata_length(hidden_rows) +
          IO.iodata_length(pane_labels)
    }

    {binary, metrics}
  end

  @spec encode_rows_snapshot_delta(
          non_neg_integer(),
          RenderWindow.t(),
          map(),
          file_identity_update()
        ) :: {binary(), boolean()}
  defp encode_rows_snapshot_delta(opcode, %RenderWindow{} = sw, previous_hashes, identity) do
    command = delta_command(opcode)
    {row_entries, has_refs?} = encode_delta_row_entries(sw.rows, previous_hashes, command)

    rows_payload =
      command
      |> Writer.new()
      |> Writer.uint32(:row_count, Enum.count(sw.rows))
      |> Writer.append(row_entries)
      |> Writer.finish()

    sections = delta_sections(sw, @section_wc_rows, rows_payload, command, identity)

    binary =
      command
      |> Writer.new()
      |> Writer.append(<<opcode>>)
      |> Writer.uint8(:section_count, Enum.count(sections))
      |> Writer.append(sections)
      |> Writer.finish()

    {binary, has_refs?}
  end

  @spec encode_row_splices_delta(RenderWindow.t(), RowDelta.t(), map(), file_identity_update()) ::
          {binary(), boolean()}
  defp encode_row_splices_delta(
         %RenderWindow{} = sw,
         %RowDelta{} = delta,
         previous_hashes,
         identity
       ) do
    command = :gui_window_rows_delta

    {splice_entries, has_refs?} =
      Enum.map_reduce(delta.splices, false, fn %RowSplice{} = splice, has_refs? ->
        {insert_entries, splice_has_refs?} =
          encode_delta_row_entries(splice.insert_rows, previous_hashes, command)

        encoded =
          command
          |> Writer.new()
          |> Writer.uint32(:start_index, splice.start_index)
          |> Writer.uint32(:delete_count, splice.delete_count)
          |> Writer.uint32(:insert_count, RowSplice.insert_count(splice))
          |> Writer.append(insert_entries)
          |> Writer.finish()

        {[encoded], has_refs? or splice_has_refs?}
      end)

    splices_payload =
      command
      |> Writer.new()
      |> Writer.uint32(:base_row_count, delta.base_row_count)
      |> Writer.uint32(:result_row_count, delta.result_row_count)
      |> Writer.uint32(:splice_count, length(delta.splices))
      |> Writer.append(splice_entries)
      |> Writer.finish()

    sections = delta_sections(sw, @section_wc_row_splices, splices_payload, command, identity)

    binary =
      command
      |> Writer.new()
      |> Writer.append(<<@op_gui_window_rows_delta>>)
      |> Writer.uint8(:section_count, length(sections))
      |> Writer.append(sections)
      |> Writer.finish()

    {binary, has_refs?}
  end

  @spec validate_row_delta!(RowDelta.t()) :: :ok
  defp validate_row_delta!(%RowDelta{} = delta) do
    case RowDelta.validate(delta) do
      :ok -> :ok
      {:error, reason} -> raise ArgumentError, "invalid row splice plan: #{reason}"
    end
  end

  @spec resident_row_flags(RenderWindow.t()) :: non_neg_integer()
  defp resident_row_flags(%RenderWindow{row_store_mode: :windowed}), do: 0
  defp resident_row_flags(%RenderWindow{wrapped: true}), do: 0x08
  defp resident_row_flags(%RenderWindow{}), do: 0x04

  @spec delta_sections(
          RenderWindow.t(),
          non_neg_integer(),
          binary(),
          atom(),
          file_identity_update()
        ) :: [binary()]
  defp delta_sections(%RenderWindow{} = sw, row_section_id, rows_payload, command, identity) do
    flags = if Map.get(sw, :cursor_visible, true), do: 0x01, else: 0x00

    header_payload =
      command
      |> Writer.new()
      |> Writer.uint16(:window_id, sw.window_id)
      |> Writer.uint32(:content_epoch, sw.content_epoch)
      |> Writer.uint8(:flags, flags)
      |> Writer.uint16(:cursor_row, sw.cursor_row)
      |> Writer.uint16(:cursor_col, sw.cursor_col)
      |> Writer.uint8(:cursor_shape, encode_cursor_shape(sw.cursor_shape))
      |> Writer.uint16(:scroll_left, sw.scroll_left)
      |> Writer.finish()

    header_section = encode_section(command, @section_wc_header, header_payload)
    rows_section = encode_section(command, row_section_id, rows_payload)
    overlay = overlay_sections(sw, command)

    accessibility =
      accessibility_sections(
        sw.accessibility_label,
        sw.accessibility_generation,
        sw.accessibility_cursor,
        sw.accessibility_selection_ranges,
        command
      )

    [header_section, rows_section | overlay.sections] ++
      overlay.geometry ++
      overlay.cursorline ++
      overlay.scroll_presentation ++
      accessibility ++
      hidden_rows_sections(sw, command) ++
      pane_label_sections(sw, identity, command)
  end

  # Section 0x0D: the store rows closed folds hide, only for an unwrapped resident store (header flag 0x04).
  # An empty list writes no section, which a frontend reads as no hidden rows.
  @spec hidden_rows_sections(RenderWindow.t(), atom()) :: [binary()]
  defp hidden_rows_sections(
         %RenderWindow{
           row_store_mode: {:resident, _count},
           wrapped: false,
           hidden_ranges: [_ | _]
         } =
           sw,
         command
       ) do
    payload =
      command
      |> Writer.new()
      |> Writer.uint32(:hidden_range_count, length(sw.hidden_ranges))
      |> Writer.append(Enum.map(sw.hidden_ranges, &encode_hidden_range(&1, command)))
      |> Writer.finish()

    [encode_section(command, @section_wc_hidden_rows, payload)]
  end

  defp hidden_rows_sections(%RenderWindow{}, _command), do: []

  @spec file_identity_sections(RenderWindow.t(), file_identity_update(), atom()) :: [binary()]
  defp file_identity_sections(%RenderWindow{file_identity: nil}, :if_present, _command), do: []

  # An omitted section retains identity in a delta, so clearing a previous identity is explicit.
  defp file_identity_sections(%RenderWindow{file_identity: nil}, :replace, command) do
    [encode_section(command, @section_wc_file_identity, <<0, 0::16, 0::16, 0::16>>)]
  end

  defp file_identity_sections(%RenderWindow{file_identity: identity}, _update, command) do
    flags =
      if(identity.focused, do: 0x01, else: 0) |||
        if(identity.modified, do: 0x02, else: 0) |||
        if(identity.label_visible, do: 0x04, else: 0)

    payload =
      command
      |> Writer.new()
      |> Writer.uint8(:file_identity_flags, flags)
      |> Writer.string16(:file_identity_basename, identity.basename)
      |> Writer.string16(:file_identity_directory, identity.directory)
      |> Writer.string16(:file_identity_qualifier, identity.qualifier)
      |> Writer.finish()

    [encode_section(command, @section_wc_file_identity, payload)]
  end

  @spec pane_label_sections(RenderWindow.t(), file_identity_update(), atom()) :: [binary()]
  defp pane_label_sections(_window, :retain, _command), do: []

  defp pane_label_sections(window, update, command) do
    file_identity_sections(window, update, command) ++
      review_source_sections(window.review_source, update, command) ++
      review_frame_sections(window.review_frame, update, command)
  end

  @spec review_source_sections(RenderWindow.review_source() | nil, file_identity_update(), atom()) ::
          [binary()]
  defp review_source_sections(nil, :if_present, _command), do: []

  defp review_source_sections(nil, :replace, command),
    do: [encode_section(command, @section_wc_review_source, <<0::32, 0::32, 0::16>>)]

  defp review_source_sections(%{ordinal: ordinal, total: total, path: path}, _update, command) do
    payload =
      command
      |> Writer.new()
      |> Writer.uint32(:review_source_ordinal, ordinal)
      |> Writer.uint32(:review_source_total, total)
      |> Writer.string16(:review_source_path, path)
      |> Writer.finish()

    [encode_section(command, @section_wc_review_source, payload)]
  end

  @spec review_frame_sections(RenderWindow.review_frame() | nil, file_identity_update(), atom()) ::
          [binary()]
  defp review_frame_sections(nil, :if_present, _command), do: []

  defp review_frame_sections(nil, :replace, command),
    do: [encode_section(command, @section_wc_review_frame, <<0, 0::16, 0::16, 0::16>>)]

  defp review_frame_sections(
         %{title: title, footer: footer, keys: keys, focused: focused},
         _,
         command
       ) do
    payload =
      command
      |> Writer.new()
      |> Writer.uint8(:review_frame_flags, if(focused, do: 0x03, else: 0x01))
      |> Writer.string16(:review_frame_title, title)
      |> Writer.string16(:review_frame_footer, footer)
      |> Writer.string16(:review_frame_keys, keys)
      |> Writer.finish()

    [encode_section(command, @section_wc_review_frame, payload)]
  end

  @spec encode_hidden_range(RenderWindow.hidden_range(), atom()) :: binary()
  defp encode_hidden_range({start_row, row_count}, command) do
    command
    |> Writer.new()
    |> Writer.uint32(:hidden_range_start_row, start_row)
    |> Writer.uint32(:hidden_range_row_count, row_count)
    |> Writer.finish()
  end

  @spec encode_delta_row_entries([Row.t()], map(), atom()) :: {iodata(), boolean()}
  defp encode_delta_row_entries(rows, previous_hashes, command) do
    Enum.map_reduce(rows, false, fn %Row{} = row, has_refs? ->
      if Map.get(previous_hashes, row.row_id) == row.content_hash do
        entry =
          command
          |> Writer.new()
          |> Writer.uint8(:row_entry_type, 0)
          |> Writer.uint64(:row_id, row.row_id)
          |> Writer.uint32(:content_hash, row.content_hash)
          |> Writer.finish()

        {[entry], true}
      else
        {[<<1>>, encode_row(row, command)], has_refs?}
      end
    end)
  end

  defp overlay_sections(%RenderWindow{row_store_mode: {:resident, _count}} = sw, command) do
    section_encoder = fn section_id, payload -> encode_section(command, section_id, payload) end
    geometry = geometry_sections(encode_geometry(sw.geometry, command), section_encoder)

    scroll_presentation =
      scroll_presentation_sections(
        encode_scroll_presentation(ScrollPresentation.from_window(sw), command),
        section_encoder
      )

    highlights =
      case sw.document_highlights do
        [] ->
          <<>>

        ranges ->
          section_encoder.(@section_wc_highlights, encode_document_highlights(ranges, command))
      end

    %{
      sections: if(highlights == <<>>, do: [], else: [highlights]),
      selection: <<>>,
      search: <<>>,
      diagnostics: <<>>,
      highlights: highlights,
      annotations: <<>>,
      geometry: geometry,
      cursorline: [],
      scroll_presentation: scroll_presentation
    }
  end

  defp overlay_sections(%RenderWindow{} = sw, command) do
    section_encoder = fn section_id, payload -> encode_section(command, section_id, payload) end
    selection = section_encoder.(@section_wc_selection, encode_selection(sw.selection, command))

    search =
      section_encoder.(@section_wc_search, encode_search_matches(sw.search_matches, command))

    diagnostics =
      section_encoder.(
        @section_wc_diagnostics,
        encode_diagnostic_ranges(sw.diagnostic_ranges, command)
      )

    highlights =
      section_encoder.(
        @section_wc_highlights,
        encode_document_highlights(sw.document_highlights, command)
      )

    annotations =
      section_encoder.(@section_wc_annotations, encode_annotations(sw.annotations, command))

    geometry = geometry_sections(encode_geometry(sw.geometry, command), section_encoder)

    cursorline =
      cursorline_sections(
        encode_cursorline_section(sw.cursorline, sw.rect, command),
        section_encoder
      )

    scroll_presentation =
      scroll_presentation_sections(
        encode_scroll_presentation(ScrollPresentation.from_window(sw), command),
        section_encoder
      )

    %{
      sections: [selection, search, diagnostics, highlights, annotations],
      selection: selection,
      search: search,
      diagnostics: diagnostics,
      highlights: highlights,
      annotations: annotations,
      geometry: geometry,
      cursorline: cursorline,
      scroll_presentation: scroll_presentation
    }
  end

  defp legacy_cursor_visible?(%RenderWindow{row_store_mode: {:resident, _count}}), do: false

  defp legacy_cursor_visible?(%RenderWindow{} = window),
    do: Map.get(window, :cursor_visible, true)

  defp legacy_cursor_row(%RenderWindow{row_store_mode: {:resident, _count}}), do: 0
  defp legacy_cursor_row(%RenderWindow{cursor_row: row}), do: row

  defp legacy_cursor_col(%RenderWindow{row_store_mode: {:resident, _count}}), do: 0
  defp legacy_cursor_col(%RenderWindow{cursor_col: col}), do: col

  @spec empty_metrics() :: metrics()
  defp empty_metrics do
    %{row_bytes: 0, overlay_bytes: 0, gutter_bytes: 0, annotation_bytes: 0, metadata_bytes: 0}
  end

  @spec encode_section(atom(), non_neg_integer(), binary()) :: binary()
  defp encode_section(command, section_id, payload) do
    command
    |> Writer.new()
    |> Writer.uint8(:section_id, section_id)
    |> Writer.payload32(:section_payload, payload)
    |> Writer.finish()
  end

  @spec geometry_sections(binary() | nil, function()) :: [binary()]
  defp geometry_sections(nil, _section_encoder), do: []

  defp geometry_sections(payload, section_encoder),
    do: [section_encoder.(@section_wc_geometry, payload)]

  @spec cursorline_sections(binary() | nil, function()) :: [binary()]
  defp cursorline_sections(nil, _section_encoder), do: []

  defp cursorline_sections(payload, section_encoder),
    do: [section_encoder.(@section_wc_cursorline, payload)]

  @spec scroll_presentation_sections(binary() | nil, function()) :: [binary()]
  defp scroll_presentation_sections(nil, _section_encoder), do: []

  defp scroll_presentation_sections(payload, section_encoder),
    do: [section_encoder.(@section_wc_scroll_presentation, payload)]

  @spec accessibility_sections(
          String.t(),
          non_neg_integer(),
          {non_neg_integer(), non_neg_integer()} | nil,
          [{non_neg_integer(), non_neg_integer(), non_neg_integer()}],
          atom()
        ) :: [binary()]
  defp accessibility_sections(label, generation, cursor, selection_ranges, command) do
    {cursor_row, cursor_utf16} = cursor || {0xFFFF, 0xFFFF_FFFF}

    payload =
      command
      |> Writer.new()
      |> Writer.uint64(:accessibility_generation, generation)
      |> Writer.uint16(:accessibility_cursor_row, cursor_row)
      |> Writer.uint32(:accessibility_cursor_utf16, cursor_utf16)
      |> Writer.uint16(:accessibility_selection_count, Enum.count(selection_ranges))
      |> Writer.append(encode_accessibility_ranges(selection_ranges, command))
      |> Writer.string16(:accessibility_label, label)
      |> Writer.finish()

    [encode_section(command, @section_wc_accessibility, payload)]
  end

  defp accessibility_sections(
         %RenderWindow{row_store_mode: {:resident, _count}} = window,
         command
       ) do
    accessibility_sections(
      window.accessibility_label,
      window.accessibility_generation,
      nil,
      [],
      command
    )
  end

  defp accessibility_sections(%RenderWindow{} = window, command) do
    accessibility_sections(
      window.accessibility_label,
      window.accessibility_generation,
      window.accessibility_cursor,
      window.accessibility_selection_ranges,
      command
    )
  end

  @spec encode_accessibility_ranges(
          [{non_neg_integer(), non_neg_integer(), non_neg_integer()}],
          atom()
        ) :: binary()
  defp encode_accessibility_ranges(ranges, command) do
    ranges
    |> Enum.reduce(Writer.new(command), fn {row, start_utf16, end_utf16}, writer ->
      writer
      |> Writer.uint16(:accessibility_selection_row, row)
      |> Writer.uint32(:accessibility_selection_start_utf16, start_utf16)
      |> Writer.uint32(:accessibility_selection_end_utf16, end_utf16)
    end)
    |> Writer.finish()
  end

  @spec encode_geometry(PaneGeometry.t() | nil, atom()) :: binary() | nil
  defp encode_geometry(nil, _command), do: nil

  defp encode_geometry(%PaneGeometry{} = geometry, command) do
    command
    |> Writer.new()
    |> Writer.uint16(:geometry_window_id, geometry.window_id)
    |> Writer.append(encode_rect(geometry.total_rect, command))
    |> Writer.append(encode_rect(geometry.content_rect, command))
    |> Writer.append(encode_rect(geometry.text_rect, command))
    |> Writer.append(encode_rect(geometry.gutter_rect, command))
    |> Writer.append(encode_rect(geometry.clip_rect, command))
    |> Writer.uint32(:viewport_top, geometry.viewport.top)
    |> Writer.uint16(:viewport_left, geometry.viewport.left)
    |> Writer.uint16(:viewport_rows, geometry.viewport.rows)
    |> Writer.uint16(:viewport_cols, geometry.viewport.cols)
    |> Writer.uint32(:viewport_total_lines, geometry.viewport.total_lines)
    |> Writer.uint32(:viewport_visual_row_offset, geometry.viewport.visual_row_offset)
    |> Writer.uint32(:viewport_total_visual_rows, geometry.viewport.total_visual_rows)
    |> Writer.uint16(:gutter_line_number_width, geometry.gutter_metrics.line_number_width)
    |> Writer.uint16(:gutter_sign_col_width, geometry.gutter_metrics.sign_col_width)
    |> Writer.uint8(:hit_region_count, Enum.count(geometry.hit_regions))
    |> Writer.append(encode_hit_regions(geometry.hit_regions, command))
    |> Writer.finish()
  end

  @spec encode_scroll_presentation(ScrollPresentation.t() | nil, atom()) :: binary() | nil
  defp encode_scroll_presentation(nil, _command), do: nil

  defp encode_scroll_presentation(%ScrollPresentation{} = presentation, command) do
    flags =
      if(presentation.reset_required, do: 0x01, else: 0) |||
        if(presentation.wrapped, do: 0x02, else: 0) |||
        if(presentation.can_pan_horizontally, do: 0x04, else: 0)

    command
    |> Writer.new()
    |> Writer.uint16(:scroll_window_id, presentation.window_id)
    |> Writer.uint8(:scroll_flags, flags)
    |> Writer.uint32(:anchor_top, presentation.anchor_top)
    |> Writer.uint16(:anchor_left, presentation.anchor_left)
    |> Writer.uint16(:anchor_visual_row_offset, presentation.anchor_visual_row_offset)
    |> Writer.uint32(:visible_start_line, presentation.visible_start_line)
    |> Writer.uint32(:visible_end_line, presentation.visible_end_line)
    |> Writer.uint32(:overscan_start_line, presentation.overscan_start_line)
    |> Writer.uint32(:overscan_end_line, presentation.overscan_end_line)
    |> Writer.uint32(:scroll_content_epoch, presentation.content_epoch)
    |> Writer.uint32(:layout_generation, presentation.layout_generation)
    |> Writer.uint32(:scroll_seq, presentation.scroll_seq)
    |> Writer.uint32(:horizontal_pan_ack, presentation.horizontal_pan_ack)
    |> Writer.uint16(:horizontal_pan_limit, presentation.horizontal_pan_limit)
    |> Writer.finish()
  end

  @spec encode_rect(PaneGeometry.rect(), atom()) :: binary()
  defp encode_rect({row, col, width, height}, command) do
    command
    |> Writer.new()
    |> Writer.uint16(:rect_row, row)
    |> Writer.uint16(:rect_col, col)
    |> Writer.uint16(:rect_width, width)
    |> Writer.uint16(:rect_height, height)
    |> Writer.finish()
  end

  @spec encode_hit_regions([HitRegion.t()], atom()) :: iodata()
  defp encode_hit_regions(hit_regions, command) do
    Enum.map(hit_regions, fn %HitRegion{} = region ->
      command
      |> Writer.new()
      |> Writer.uint8(:hit_region_kind, encode_hit_kind(region.kind))
      |> Writer.append(encode_rect(region.rect, command))
      |> Writer.uint16(:hit_region_window_id, region.window_id)
      |> Writer.finish()
    end)
  end

  @spec encode_hit_kind(HitRegion.kind()) :: non_neg_integer()
  defp encode_hit_kind(:text), do: 1
  defp encode_hit_kind(:gutter), do: 2
  defp encode_hit_kind(:fold_control), do: 3
  defp encode_hit_kind(:modeline), do: 4
  defp encode_hit_kind(:divider), do: 5
  defp encode_hit_kind(:status_bar), do: 6
  defp encode_hit_kind(:file_label), do: 7

  @doc """
  Returns the opcode constant for gui_window_content.
  """
  @spec opcode() :: non_neg_integer()
  def opcode, do: @op_gui_window_content

  # ── Rows ─────────────────────────────────────────────────────────────────

  @spec encode_rows([Row.t()], atom()) :: iodata()
  defp encode_rows(rows, command), do: Enum.map(rows, &encode_row(&1, command))

  @spec encode_row(Row.t(), atom()) :: binary()
  defp encode_row(%Row{} = row, command) do
    command
    |> Writer.new()
    |> Writer.uint8(:row_type, encode_row_type(row.row_type))
    |> Writer.uint64(:row_id, row.row_id)
    |> Writer.uint32(:buf_line, row.buf_line)
    |> Writer.uint32(:content_hash, row.content_hash)
    # `Row.source_lines/1` owns the count and raises on a fold header without one in range.
    |> Writer.uint32(:source_lines, Row.source_lines(row))
    |> Writer.string32(:row_text, row.text)
    |> Writer.uint16(:span_count, Enum.count(row.spans))
    |> Writer.append(Enum.map(row.spans, &encode_span(&1, command)))
    |> Writer.finish()
  end

  @spec encode_row_type(Row.row_type()) :: non_neg_integer()
  defp encode_row_type(:normal), do: 0
  defp encode_row_type(:fold_start), do: 1
  defp encode_row_type(:virtual_line), do: 2
  defp encode_row_type(:block), do: 3
  defp encode_row_type(:wrap_continuation), do: 4

  # ── Spans ────────────────────────────────────────────────────────────────

  @spec encode_span(Span.t(), atom()) :: binary()
  defp encode_span(%Span{} = span, command) do
    Writer.style_span(
      command,
      span.start_col,
      span.end_col,
      span.fg,
      span.bg,
      span.attrs,
      span.font_weight,
      span.font_id
    )
  end

  # ── Selection ────────────────────────────────────────────────────────────

  @spec encode_selection(Selection.t() | nil, atom()) :: binary()
  defp encode_selection(nil, _command), do: <<0>>

  defp encode_selection(%Selection{} = sel, command) do
    command
    |> Writer.new()
    |> Writer.uint8(:selection_type, encode_selection_type(sel.type))
    |> Writer.uint16(:selection_start_row, sel.start_row)
    |> Writer.uint16(:selection_start_col, sel.start_col)
    |> Writer.uint16(:selection_end_row, sel.end_row)
    |> Writer.uint16(:selection_end_col, sel.end_col)
    |> Writer.finish()
  end

  @spec encode_selection_type(Selection.selection_type()) :: non_neg_integer()
  defp encode_selection_type(:char), do: 1
  defp encode_selection_type(:line), do: 2
  defp encode_selection_type(:block), do: 3

  # ── Search matches ──────────────────────────────────────────────────────

  @spec encode_search_matches([SearchMatch.t()], atom()) :: binary()
  defp encode_search_matches(matches, command) do
    command
    |> Writer.new()
    |> Writer.uint16(:search_match_count, Enum.count(matches))
    |> Writer.append(Enum.map(matches, &encode_search_match(&1, command)))
    |> Writer.finish()
  end

  @spec encode_search_match(SearchMatch.t(), atom()) :: binary()
  defp encode_search_match(%SearchMatch{} = match, command) do
    command
    |> Writer.new()
    |> Writer.uint16(:search_match_row, match.row)
    |> Writer.uint16(:search_match_start_col, match.start_col)
    |> Writer.uint16(:search_match_end_col, match.end_col)
    |> Writer.uint8(:search_match_current, if(match.is_current, do: 1, else: 0))
    |> Writer.finish()
  end

  # ── Diagnostic ranges ──────────────────────────────────────────────────

  @spec encode_diagnostic_ranges([DiagnosticRange.t()], atom()) :: binary()
  defp encode_diagnostic_ranges(ranges, command) do
    command
    |> Writer.new()
    |> Writer.uint16(:diagnostic_range_count, Enum.count(ranges))
    |> Writer.append(Enum.map(ranges, &encode_diagnostic_range(&1, command)))
    |> Writer.finish()
  end

  @spec encode_diagnostic_range(DiagnosticRange.t(), atom()) :: binary()
  defp encode_diagnostic_range(%DiagnosticRange{} = diagnostic, command) do
    command
    |> Writer.new()
    |> Writer.uint16(:diagnostic_start_row, diagnostic.start_row)
    |> Writer.uint16(:diagnostic_start_col, diagnostic.start_col)
    |> Writer.uint16(:diagnostic_end_row, diagnostic.end_row)
    |> Writer.uint16(:diagnostic_end_col, diagnostic.end_col)
    |> Writer.uint8(:diagnostic_severity, encode_severity(diagnostic.severity))
    |> Writer.finish()
  end

  @spec encode_severity(atom()) :: non_neg_integer()
  defp encode_severity(:error), do: 0
  defp encode_severity(:warning), do: 1
  defp encode_severity(:info), do: 2
  defp encode_severity(:hint), do: 3

  # ── Document highlights ─────────────────────────────────────────────────

  @spec encode_document_highlights([DocumentHighlight.t()], atom()) :: binary()
  defp encode_document_highlights(highlights, command) do
    command
    |> Writer.new()
    |> Writer.uint16(:document_highlight_count, Enum.count(highlights))
    |> Writer.append(Enum.map(highlights, &encode_document_highlight(&1, command)))
    |> Writer.finish()
  end

  @spec encode_document_highlight(DocumentHighlight.t(), atom()) :: binary()
  defp encode_document_highlight(%DocumentHighlight{} = highlight, command) do
    command
    |> Writer.new()
    |> Writer.uint16(:highlight_start_row, highlight.start_row)
    |> Writer.uint16(:highlight_start_col, highlight.start_col)
    |> Writer.uint16(:highlight_end_row, highlight.end_row)
    |> Writer.uint16(:highlight_end_col, highlight.end_col)
    |> Writer.uint8(:highlight_kind, encode_highlight_kind(highlight.kind))
    |> Writer.finish()
  end

  @spec encode_highlight_kind(DocumentHighlight.kind()) :: non_neg_integer()
  defp encode_highlight_kind(:text), do: 1
  defp encode_highlight_kind(:read), do: 2
  defp encode_highlight_kind(:write), do: 3
  defp encode_highlight_kind(:hover), do: 4

  # ── Line annotations ─────────────────────────────────────────────────────

  @spec encode_annotations([Annotation.t()], atom()) :: binary()
  defp encode_annotations(annotations, command) do
    command
    |> Writer.new()
    |> Writer.uint16(:annotation_count, Enum.count(annotations))
    |> Writer.append(Enum.map(annotations, &encode_annotation(&1, command)))
    |> Writer.finish()
  end

  @spec encode_annotation(Annotation.t(), atom()) :: binary()
  defp encode_annotation(%Annotation{} = annotation, command) do
    command
    |> Writer.new()
    |> Writer.uint16(:annotation_row, annotation.row)
    |> Writer.uint8(:annotation_kind, encode_annotation_kind(annotation.kind))
    |> Writer.rgb24(:annotation_fg, annotation.fg)
    |> Writer.rgb24(:annotation_bg, annotation.bg)
    |> Writer.string16(:annotation_text, annotation.text)
    |> Writer.finish()
  end

  @spec encode_annotation_kind(Minga.Core.Decorations.LineAnnotation.kind()) ::
          non_neg_integer()
  defp encode_annotation_kind(:inline_pill), do: 0
  defp encode_annotation_kind(:inline_text), do: 1
  defp encode_annotation_kind(:gutter_icon), do: 2

  # ── Gutter ──────────────────────────────────────────────────────────────

  @typedoc """
  How a gutter command carries the window's diagnostic overview: not at all (the window has none), as a retained revision the frontend already committed, or whole.
  """
  @type overview_update ::
          :absent
          | {:retain, pos_integer()}
          | {:snapshot, pos_integer(), [{non_neg_integer(), :error | :warning | :info | :hint}]}

  @doc "The overview update that sends a gutter's whole overview, with no retained state to rely on."
  @spec overview_snapshot(Gutter.t() | nil) :: overview_update()
  def overview_snapshot(%Gutter{diagnostic_overview: {revision, marks}}),
    do: {:snapshot, revision, marks}

  def overview_snapshot(_gutter), do: :absent

  @doc "Encodes ownership retirement for a previously committed gutter. A retired window shows no overview."
  @spec encode_retired_gutter(Gutter.t()) :: binary()
  def encode_retired_gutter(%Gutter{} = gutter),
    do: encode_gutter_binary(gutter, false, :absent, :absent)

  @spec encode_gutter(Gutter.t() | nil, boolean(), Authorship.update(), overview_update()) ::
          [binary()]
  defp encode_gutter(nil, _retain?, _authorship, _overview), do: []

  defp encode_gutter(%Gutter{} = gutter, retain?, authorship, overview),
    do: [encode_gutter_binary(gutter, retain?, authorship, overview)]

  @spec encode_gutter_binary(Gutter.t(), boolean(), Authorship.update(), overview_update()) ::
          binary()
  defp encode_gutter_binary(%Gutter{} = gutter, retain?, authorship, overview) do
    command = :gui_gutter

    window_payload =
      command
      |> Writer.new()
      |> Writer.uint16(:window_id, gutter.window_id)
      |> Writer.uint16(:content_row, gutter.content_row)
      |> Writer.uint16(:content_col, gutter.content_col)
      |> Writer.uint16(:content_height, gutter.content_height)
      |> Writer.uint8(:is_active, if(gutter.is_active, do: 1, else: 0))
      |> Writer.uint16(:content_width, gutter.content_width)
      |> Writer.finish()

    config_payload =
      command
      |> Writer.new()
      |> Writer.uint32(:cursor_line, gutter.cursor_line)
      |> Writer.uint8(:line_number_style, encode_line_number_style(gutter.line_number_style))
      |> Writer.uint8(:line_number_width, gutter.line_number_width)
      |> Writer.uint8(:sign_col_width, gutter.sign_col_width)
      |> Writer.finish()

    sections =
      [
        encode_gutter_section(@section_gutter_window, window_payload),
        encode_gutter_section(@section_gutter_config, config_payload)
      ] ++
        gutter_entry_sections(gutter.entries, retain?) ++
        authorship_sections(authorship) ++
        gutter_cursor_diagnostic(gutter.cursor_diagnostic) ++
        diagnostic_overview_sections(overview) ++
        review_mark_sections(gutter.review_marks)

    command
    |> Writer.new()
    |> Writer.append(<<@op_gui_gutter>>)
    |> Writer.uint8(:section_count, Enum.count(sections))
    |> Writer.append(sections)
    |> Writer.finish()
  end

  @spec review_mark_sections(map()) :: [binary()]
  defp review_mark_sections(marks) do
    marks
    |> Enum.sort()
    |> Enum.chunk_every(div(65_535 - 2, 9))
    |> Enum.map(fn chunk ->
      payload =
        :gui_gutter
        |> Writer.new()
        |> Writer.uint16(:review_mark_count, length(chunk))
        |> Writer.append(Enum.map(chunk, &encode_review_mark/1))
        |> Writer.finish()

      encode_gutter_section(@section_gutter_review_marks, payload)
    end)
  end

  @spec encode_review_mark({Row.row_id(), :removed | :added}) :: binary()
  defp encode_review_mark({id, kind}) do
    :gui_gutter
    |> Writer.new()
    |> Writer.uint64(:review_row_id, id)
    |> Writer.uint8(:review_mark_kind, if(kind == :removed, do: 1, else: 2))
    |> Writer.finish()
  end

  @spec gutter_cursor_diagnostic(String.t() | nil) :: [binary()]
  defp gutter_cursor_diagnostic(nil), do: []

  defp gutter_cursor_diagnostic(message) do
    payload =
      :gui_gutter
      |> Writer.new()
      |> Writer.uint16(:cursor_diagnostic_length, byte_size(message), 4096)
      |> Writer.append(message)
      |> Writer.to_iodata()

    [encode_gutter_section(@section_gutter_cursor_diagnostic, payload)]
  end

  @spec diagnostic_overview_sections(overview_update()) :: [binary()]
  defp diagnostic_overview_sections(:absent), do: []

  defp diagnostic_overview_sections({:retain, revision}),
    do: [diagnostic_overview_header(revision, true)]

  defp diagnostic_overview_sections({:snapshot, revision, marks}) do
    chunks =
      marks
      |> Enum.chunk_every(@overview_marks_per_chunk)
      |> Enum.map(fn chunk ->
        payload =
          :gui_gutter
          |> Writer.new()
          |> Writer.uint16(:overview_mark_count, length(chunk))
          |> Writer.append(Enum.map(chunk, &encode_overview_mark/1))
          |> Writer.finish()

        encode_gutter_section(@section_gutter_diagnostic_overview_marks, payload)
      end)

    [diagnostic_overview_header(revision, false) | chunks]
  end

  @spec diagnostic_overview_header(pos_integer(), boolean()) :: binary()
  defp diagnostic_overview_header(revision, retain?) do
    payload =
      :gui_gutter
      |> Writer.new()
      |> Writer.uint64(:overview_revision, revision)
      |> Writer.uint8(:overview_retain, if(retain?, do: 1, else: 0))
      |> Writer.finish()

    encode_gutter_section(@section_gutter_diagnostic_overview, payload)
  end

  @spec encode_overview_mark({non_neg_integer(), :error | :warning | :info | :hint}) :: binary()
  defp encode_overview_mark({line, severity}) do
    :gui_gutter
    |> Writer.new()
    |> Writer.uint32(:overview_line, line)
    |> Writer.uint8(:overview_severity, encode_overview_severity(severity))
    |> Writer.finish()
  end

  @spec encode_overview_severity(:error | :warning | :info | :hint) :: 0..3
  defp encode_overview_severity(:error), do: 0
  defp encode_overview_severity(:warning), do: 1
  defp encode_overview_severity(:info), do: 2
  defp encode_overview_severity(:hint), do: 3

  @spec gutter_entry_sections([GutterEntry.t()] | Gutter.ResidentRows.t(), boolean()) :: [
          binary()
        ]
  defp gutter_entry_sections(%Gutter.ResidentRows{} = rows, retain?) do
    header =
      :gui_gutter
      |> Writer.new()
      |> Writer.uint32(:content_epoch, rows.content_epoch)
      |> Writer.uint32(:line_count, rows.line_count)
      |> Writer.uint8(:retain_overrides, if(retain?, do: 1, else: 0))
      |> Writer.finish()

    overrides = if retain?, do: [], else: gutter_override_chunks(rows.overrides)
    [encode_gutter_section(@section_gutter_resident, header) | overrides]
  end

  defp gutter_entry_sections(entries, _retain?),
    do: [gutter_entries_section(@section_gutter_entries, entries)]

  @spec gutter_override_chunks([GutterEntry.t()]) :: [binary()]
  defp gutter_override_chunks([]), do: [gutter_entries_section(@section_gutter_overrides, [])]

  defp gutter_override_chunks(entries) do
    entries
    |> Enum.map(&encode_gutter_entry/1)
    |> Enum.chunk_while({[], 2}, &gutter_entry_chunk/2, &finish_gutter_entry_chunk/1)
    |> Enum.map(fn encoded ->
      payload =
        :gui_gutter
        |> Writer.new()
        |> Writer.uint16(:entry_count, length(encoded))
        |> Writer.append(encoded)
        |> Writer.finish()

      encode_gutter_section(@section_gutter_overrides, payload)
    end)
  end

  @spec gutter_entry_chunk(binary(), {[binary()], non_neg_integer()}) :: tuple()
  defp gutter_entry_chunk(entry, {entries, size}) when size + byte_size(entry) <= 65_535,
    do: {:cont, {[entry | entries], size + byte_size(entry)}}

  defp gutter_entry_chunk(entry, {entries, _size}),
    do: {:cont, Enum.reverse(entries), {[entry], 2 + byte_size(entry)}}

  @spec finish_gutter_entry_chunk({[binary()], non_neg_integer()}) :: tuple()
  defp finish_gutter_entry_chunk({entries, _size}),
    do: {:cont, Enum.reverse(entries), {[], 2}}

  @spec gutter_entries_section(non_neg_integer(), [GutterEntry.t()]) :: binary()
  defp gutter_entries_section(section, entries) do
    payload =
      :gui_gutter
      |> Writer.new()
      |> Writer.uint16(:entry_count, length(entries))
      |> Writer.append(Enum.map(entries, &encode_gutter_entry/1))
      |> Writer.finish()

    encode_gutter_section(section, payload)
  end

  @spec authorship_sections(Authorship.update()) :: [binary()]
  defp authorship_sections(:absent), do: []

  defp authorship_sections({:snapshot, revision, regions}) do
    [
      authorship_header(0, 0, revision)
      | authored_region_sections(@section_gutter_authorship_added, regions)
    ]
  end

  defp authorship_sections({:retain, revision}), do: [authorship_header(1, revision, revision)]

  defp authorship_sections({:patch, base, revision, added, removed}) do
    [
      authorship_header(2, base, revision)
      | authored_region_sections(@section_gutter_authorship_added, added) ++
          authored_region_sections(@section_gutter_authorship_removed, removed)
    ]
  end

  @spec authorship_header(0..2, non_neg_integer(), pos_integer()) :: binary()
  defp authorship_header(kind, base, revision) do
    payload =
      :gui_gutter
      |> Writer.new()
      |> Writer.uint8(:authorship_kind, kind)
      |> Writer.uint64(:authorship_base, base)
      |> Writer.uint64(:authorship_revision, revision)
      |> Writer.finish()

    encode_gutter_section(@section_gutter_authorship, payload)
  end

  @spec authored_region_sections(non_neg_integer(), [Authorship.region()]) :: [binary()]
  defp authored_region_sections(section, regions) do
    regions
    |> Enum.chunk_every(@authored_regions_per_section)
    |> Enum.map(fn chunk ->
      writer = :gui_gutter |> Writer.new() |> Writer.uint16(:authored_region_count, length(chunk))
      payload = chunk |> Enum.reduce(writer, &encode_authored_region(&2, &1)) |> Writer.finish()
      encode_gutter_section(section, payload)
    end)
  end

  @spec encode_authored_region(Writer.t(), Authorship.region()) :: Writer.t()
  defp encode_authored_region(writer, {:text, unit, {line, column}, last}),
    do: write_authored_region(writer, 0, unit, line, column, last)

  defp encode_authored_region(writer, {:gap, unit, {line, column}}),
    do: write_authored_region(writer, 1, unit, line, column, line)

  defp encode_authored_region(writer, {:kept, {line, column}, last}),
    do: write_authored_region(writer, 2, 0, line, column, last)

  defp encode_authored_region(writer, {:you, {line, column}, last}),
    do: write_authored_region(writer, 3, 0, line, column, last)

  defp encode_authored_region(writer, {:shared, {line, column}, last}),
    do: write_authored_region(writer, 4, 0, line, column, last)

  @spec write_authored_region(
          Writer.t(),
          0..4,
          non_neg_integer(),
          non_neg_integer(),
          non_neg_integer(),
          non_neg_integer()
        ) :: Writer.t()
  defp write_authored_region(writer, role, unit, line, column, last) do
    writer
    |> Writer.uint8(:authored_role, role)
    |> Writer.uint64(:review_unit, unit)
    |> Writer.uint32(:authored_first_line, line)
    |> Writer.uint32(:authored_first_column, column)
    |> Writer.uint32(:authored_last_line, last)
  end

  @spec encode_gutter_section(non_neg_integer(), iodata()) :: binary()
  defp encode_gutter_section(section_id, payload) do
    :gui_gutter
    |> Writer.new()
    |> Writer.uint8(:section_id, section_id)
    |> Writer.payload16(:section_payload, payload)
    |> Writer.finish()
  end

  @spec encode_gutter_entry(GutterEntry.t()) :: binary()
  defp encode_gutter_entry(%GutterEntry{} = entry) do
    writer =
      :gui_gutter
      |> Writer.new()
      |> Writer.uint32(:buf_line, entry.buf_line)
      |> Writer.uint8(:display_type, encode_display_type(entry.display_type))
      |> Writer.uint8(:sign_type, encode_sign_type(entry.sign_type))
      |> Writer.uint32(:fold_end_line, entry.fold_end_line || @no_fold_range)

    encode_gutter_annotation(writer, entry)
  end

  @spec encode_gutter_annotation(Writer.t(), GutterEntry.t()) :: binary()
  defp encode_gutter_annotation(writer, %GutterEntry{sign_type: :annotation} = entry) do
    writer
    |> Writer.rgb24(:annotation_fg, entry.sign_fg || 0)
    |> Writer.string8(:annotation_text, entry.sign_text || "")
    |> Writer.finish()
  end

  defp encode_gutter_annotation(writer, %GutterEntry{}), do: Writer.finish(writer)

  @spec encode_line_number_style(Gutter.line_number_style()) :: non_neg_integer()
  defp encode_line_number_style(:hybrid), do: 0
  defp encode_line_number_style(:absolute), do: 1
  defp encode_line_number_style(:relative), do: 2
  defp encode_line_number_style(:none), do: 3

  @spec encode_display_type(GutterEntry.display_type()) :: non_neg_integer()
  defp encode_display_type(:normal), do: 0
  defp encode_display_type(:fold_start), do: 1
  defp encode_display_type(:fold_continuation), do: 2
  defp encode_display_type(:wrap_continuation), do: 3
  defp encode_display_type(:fold_open), do: 4
  defp encode_display_type(:blank), do: 5

  @spec encode_sign_type(GutterEntry.sign_type()) :: non_neg_integer()
  defp encode_sign_type(:none), do: 0
  defp encode_sign_type(:git_added), do: 1
  defp encode_sign_type(:git_modified), do: 2
  defp encode_sign_type(:git_deleted), do: 3
  defp encode_sign_type(:annotation), do: 8
  defp encode_sign_type(:git_removed), do: 9

  # ── Cursorline ─────────────────────────────────────────────────────────

  @spec encode_cursorline(Cursorline.t() | nil) :: [binary()]
  defp encode_cursorline(_cursorline), do: []

  @spec encode_cursorline_section(Cursorline.t() | nil, RenderWindow.rect(), atom()) ::
          binary() | nil
  defp encode_cursorline_section(nil, _rect, _command), do: nil
  defp encode_cursorline_section(%Cursorline{bg_rgb: 0}, _rect, _command), do: nil
  defp encode_cursorline_section(%Cursorline{row: 0xFFFF}, _rect, _command), do: nil

  defp encode_cursorline_section(
         %Cursorline{row: row, bg_rgb: bg_rgb},
         {rect_row, _col, _width, height},
         command
       ) do
    # Cursorline rows are window-relative on the wire, so geometry clipping is intentional.
    local_row = clip_cursorline_row(row - rect_row, height)

    command
    |> Writer.new()
    |> Writer.uint16(:cursorline_row, local_row)
    |> Writer.rgb24(:cursorline_bg, bg_rgb)
    |> Writer.finish()
  end

  @spec clip_cursorline_row(integer(), integer()) :: non_neg_integer()
  defp clip_cursorline_row(_local_row, height) when height <= 0, do: 0
  defp clip_cursorline_row(local_row, _height) when local_row < 0, do: 0
  defp clip_cursorline_row(local_row, height) when local_row >= height, do: height - 1
  defp clip_cursorline_row(local_row, _height), do: local_row

  # ── Indent guides ──────────────────────────────────────────────────────

  @spec encode_indent_guides(IndentGuides.t() | nil) :: [binary()]
  defp encode_indent_guides(nil), do: []

  defp encode_indent_guides(%IndentGuides{guide_cols: []} = guides) do
    command = :gui_indent_guides

    payload =
      command
      |> Writer.new()
      |> Writer.uint16(:window_id, guides.window_id)
      |> Writer.uint8(:tab_width, guides.tab_width)
      |> Writer.uint16(:active_guide_col, guides.active_guide_col)
      |> Writer.uint8(:guide_count, 0)
      |> Writer.finish()

    [
      command
      |> Writer.new()
      |> Writer.append(<<@op_gui_indent_guides>>)
      |> Writer.payload16(:payload, payload)
      |> Writer.finish()
    ]
  end

  defp encode_indent_guides(%IndentGuides{} = guides) do
    command = :gui_indent_guides

    payload =
      command
      |> Writer.new()
      |> Writer.uint16(:window_id, guides.window_id)
      |> Writer.uint8(:tab_width, guides.tab_width)
      |> Writer.uint16(:active_guide_col, guides.active_guide_col)
      |> Writer.uint8(:guide_count, Enum.count(guides.guide_cols))
      |> Writer.append(encode_guide_cols(guides.guide_cols))
      |> Writer.uint16(:line_count, Enum.count(guides.line_indent_levels))
      |> Writer.append(encode_indent_levels(guides.line_indent_levels))
      |> Writer.finish()

    encoded =
      command
      |> Writer.new()
      |> Writer.append(<<@op_gui_indent_guides>>)
      |> Writer.payload16(:payload, payload)
      |> Writer.finish()

    [encoded]
  end

  @spec encode_guide_cols([non_neg_integer()]) :: binary()
  defp encode_guide_cols(cols) do
    Enum.reduce(cols, Writer.new(:gui_indent_guides), fn col, writer ->
      Writer.uint16(writer, :guide_col, col)
    end)
    |> Writer.finish()
  end

  @spec encode_indent_levels([non_neg_integer()]) :: binary()
  defp encode_indent_levels(levels) do
    Enum.reduce(levels, Writer.new(:gui_indent_guides), fn level, writer ->
      Writer.uint8(writer, :indent_level, level)
    end)
    |> Writer.finish()
  end

  # ── Cursor shape ────────────────────────────────────────────────────────

  @spec encode_cursor_shape(RenderWindow.cursor_shape()) :: non_neg_integer()
  defp encode_cursor_shape(:block), do: 0
  defp encode_cursor_shape(:beam), do: 1
  defp encode_cursor_shape(:underline), do: 2

  @spec delta_command(non_neg_integer()) :: atom()
  defp delta_command(@op_gui_window_viewport_delta), do: :gui_window_viewport_delta
end
