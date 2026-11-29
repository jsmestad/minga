defmodule Minga.Test.GUIWindowDecoder do
  @moduledoc """
  Test-only decoder for the gui_window_content (0x80) wire format.

  Parses an encoded binary back into a map so tests can do round-trip
  assertions without fragile byte-offset pattern matching. The decoder
  must consume the entire binary (ending with `<<>>`) to catch encoder
  bugs that emit extra or missing bytes.
  """

  import Bitwise

  @doc "Decodes an 0x80 binary back into a map for test assertions."
  @spec decode(binary()) :: map()
  def decode(<<0x80, payload_len::32, payload::binary-size(payload_len)>>) do
    <<section_count::8, rest::binary>> = payload

    result = %{
      window_id: 0,
      full_refresh: true,
      cursor_visible: true,
      sequential_rows: false,
      wrapped_rows: false,
      cursor_row: 0,
      cursor_col: 0,
      cursor_shape: :block,
      scroll_left: 0,
      content_epoch: 0,
      rows: [],
      selection: nil,
      search_matches: [],
      diagnostic_ranges: [],
      document_highlights: [],
      annotations: [],
      geometry: nil,
      cursorline: nil,
      scroll_presentation: nil
    }

    {result, <<>>} = decode_sections(rest, section_count, result)
    result
  end

  defp decode_sections(rest, 0, result), do: {result, rest}

  defp decode_sections(
         <<section_id::8, section_len::32, payload::binary-size(section_len), rest::binary>>,
         remaining,
         result
       ) do
    result = decode_section(section_id, payload, result)
    decode_sections(rest, remaining - 1, result)
  end

  defp decode_section(0x01, payload, result) do
    <<window_id::16, flags::8, cursor_row::16, cursor_col::16, cursor_shape::8, scroll_left::16,
      rest::binary>> = payload

    %{
      result
      | window_id: window_id,
        full_refresh: (flags &&& 1) == 1,
        cursor_visible: (flags &&& 2) == 2,
        sequential_rows: (flags &&& 4) == 4,
        wrapped_rows: (flags &&& 8) == 8,
        cursor_row: cursor_row,
        cursor_col: cursor_col,
        cursor_shape: decode_cursor_shape(cursor_shape),
        scroll_left: scroll_left,
        content_epoch: decode_content_epoch(rest)
    }
  end

  defp decode_section(0x02, <<row_count::32, rest::binary>>, result) do
    {rows, <<>>} = decode_rows(rest, row_count, [])
    %{result | rows: rows}
  end

  defp decode_section(0x03, payload, result) do
    {selection, <<>>} = decode_selection(payload)
    %{result | selection: selection}
  end

  defp decode_section(0x04, payload, result) do
    {search_matches, <<>>} = decode_search_matches(payload)
    %{result | search_matches: search_matches}
  end

  defp decode_section(0x05, payload, result) do
    {diagnostic_ranges, <<>>} = decode_diagnostic_ranges(payload)
    %{result | diagnostic_ranges: diagnostic_ranges}
  end

  defp decode_section(0x06, payload, result) do
    %{result | document_highlights: decode_document_highlights(payload)}
  end

  defp decode_section(0x07, payload, result) do
    {annotations, <<>>} = decode_annotations(payload)
    %{result | annotations: annotations}
  end

  defp decode_section(0x08, payload, result) do
    {geometry, <<>>} = decode_geometry(payload)
    %{result | geometry: geometry}
  end

  defp decode_section(0x09, <<row::16, r::8, g::8, b::8>>, result) do
    %{result | cursorline: %{row: row, bg_rgb: r <<< 16 ||| g <<< 8 ||| b}}
  end

  defp decode_section(0x0A, payload, result) do
    {scroll_presentation, <<>>} = decode_scroll_presentation(payload)
    %{result | scroll_presentation: scroll_presentation}
  end

  defp decode_section(_unknown, _payload, result), do: result

  defp decode_content_epoch(<<content_epoch::32, _rest::binary>>), do: content_epoch
  defp decode_content_epoch(_rest), do: 0

  defp decode_scroll_presentation(
         <<window_id::16, flags::8, anchor_top::32, anchor_left::16, anchor_visual_row_offset::16,
           visible_start_line::32, visible_end_line::32, overscan_start_line::32,
           overscan_end_line::32, content_epoch::32, layout_generation::32, scroll_seq::32,
           horizontal_pan_ack::32, horizontal_pan_limit::16, rest::binary>>
       ) do
    scroll_presentation = %{
      window_id: window_id,
      reset_required: (flags &&& 0x01) == 0x01,
      wrapped: (flags &&& 0x02) == 0x02,
      can_pan_horizontally: (flags &&& 0x04) == 0x04,
      anchor_top: anchor_top,
      anchor_left: anchor_left,
      anchor_visual_row_offset: anchor_visual_row_offset,
      visible_start_line: visible_start_line,
      visible_end_line: visible_end_line,
      overscan_start_line: overscan_start_line,
      overscan_end_line: overscan_end_line,
      content_epoch: content_epoch,
      layout_generation: layout_generation,
      scroll_seq: scroll_seq,
      horizontal_pan_ack: horizontal_pan_ack,
      horizontal_pan_limit: horizontal_pan_limit
    }

    {scroll_presentation, rest}
  end

  defp decode_geometry(
         <<window_id::16, total::binary-size(8), content::binary-size(8), text::binary-size(8),
           gutter::binary-size(8), clip::binary-size(8), viewport_top::32, viewport_left::16,
           viewport_rows::16, viewport_cols::16, total_lines::32, visual_row_offset::32,
           total_visual_rows::32, line_number_width::16, sign_col_width::16, hit_count::8,
           rest::binary>>
       ) do
    {hit_regions, rest} = decode_hit_regions(rest, hit_count, [])

    geometry = %{
      window_id: window_id,
      total_rect: decode_rect(total),
      content_rect: decode_rect(content),
      text_rect: decode_rect(text),
      gutter_rect: decode_rect(gutter),
      clip_rect: decode_rect(clip),
      viewport: %{
        top: viewport_top,
        left: viewport_left,
        rows: viewport_rows,
        cols: viewport_cols,
        total_lines: total_lines,
        visual_row_offset: visual_row_offset,
        total_visual_rows: total_visual_rows
      },
      gutter_metrics: %{line_number_width: line_number_width, sign_col_width: sign_col_width},
      hit_regions: hit_regions
    }

    {geometry, rest}
  end

  defp decode_rect(<<row::16, col::16, width::16, height::16>>), do: {row, col, width, height}

  defp decode_hit_regions(rest, 0, acc), do: {Enum.reverse(acc), rest}

  defp decode_hit_regions(
         <<kind::8, rect::binary-size(8), window_id::16, rest::binary>>,
         remaining,
         acc
       ) do
    region = %{kind: decode_hit_kind(kind), rect: decode_rect(rect), window_id: window_id}
    decode_hit_regions(rest, remaining - 1, [region | acc])
  end

  defp decode_hit_kind(1), do: :text
  defp decode_hit_kind(2), do: :gutter
  defp decode_hit_kind(3), do: :fold_control
  defp decode_hit_kind(4), do: :modeline
  defp decode_hit_kind(5), do: :divider
  defp decode_hit_kind(6), do: :status_bar

  # ── Rows ─────────────────────────────────────────────────────────────────

  defp decode_rows(rest, 0, acc), do: {Enum.reverse(acc), rest}

  # A fold header carries the number of source lines it stands for; every other row type implies its own.
  defp decode_rows(
         <<1::8, row_id::64, buf_line::32, content_hash::32, source_lines::32, text_len::32,
           text::binary-size(text_len), span_count::16, rest::binary>>,
         remaining,
         acc
       ) do
    {spans, rest} = decode_spans(rest, span_count, [])

    row = %{
      row_type: :fold_start,
      row_id: row_id,
      buf_line: buf_line,
      content_hash: content_hash,
      source_lines: source_lines,
      text: text,
      spans: spans
    }

    decode_rows(rest, remaining - 1, [row | acc])
  end

  defp decode_rows(
         <<row_type::8, row_id::64, buf_line::32, content_hash::32, text_len::32,
           text::binary-size(text_len), span_count::16, rest::binary>>,
         remaining,
         acc
       ) do
    {spans, rest} = decode_spans(rest, span_count, [])
    row_type = decode_row_type(row_type)

    row = %{
      row_type: row_type,
      row_id: row_id,
      buf_line: buf_line,
      content_hash: content_hash,
      source_lines: if(row_type == :normal, do: 1, else: 0),
      text: text,
      spans: spans
    }

    decode_rows(rest, remaining - 1, [row | acc])
  end

  defp decode_row_type(0), do: :normal
  defp decode_row_type(1), do: :fold_start
  defp decode_row_type(2), do: :virtual_line
  defp decode_row_type(3), do: :block
  defp decode_row_type(4), do: :wrap_continuation

  # ── Spans ────────────────────────────────────────────────────────────────

  defp decode_spans(rest, 0, acc), do: {Enum.reverse(acc), rest}

  defp decode_spans(
         <<start_col::16, end_col::16, fg_r::8, fg_g::8, fg_b::8, bg_r::8, bg_g::8, bg_b::8,
           attrs::8, font_weight::8, font_id::8, rest::binary>>,
         remaining,
         acc
       ) do
    span = %{
      start_col: start_col,
      end_col: end_col,
      fg: fg_r <<< 16 ||| fg_g <<< 8 ||| fg_b,
      bg: bg_r <<< 16 ||| bg_g <<< 8 ||| bg_b,
      attrs: attrs,
      font_weight: font_weight,
      font_id: font_id
    }

    decode_spans(rest, remaining - 1, [span | acc])
  end

  # ── Selection ────────────────────────────────────────────────────────────

  defp decode_selection(<<0::8, rest::binary>>), do: {nil, rest}

  defp decode_selection(
         <<type::8, start_row::16, start_col::16, end_row::16, end_col::16, rest::binary>>
       ) do
    sel = %{
      type: decode_selection_type(type),
      start_row: start_row,
      start_col: start_col,
      end_row: end_row,
      end_col: end_col
    }

    {sel, rest}
  end

  defp decode_selection_type(1), do: :char
  defp decode_selection_type(2), do: :line
  defp decode_selection_type(3), do: :block

  # ── Search matches ──────────────────────────────────────────────────────

  defp decode_search_matches(<<count::16, rest::binary>>) do
    decode_search_match_entries(rest, count, [])
  end

  defp decode_search_match_entries(rest, 0, acc), do: {Enum.reverse(acc), rest}

  defp decode_search_match_entries(
         <<row::16, start_col::16, end_col::16, is_current::8, rest::binary>>,
         remaining,
         acc
       ) do
    match = %{
      row: row,
      start_col: start_col,
      end_col: end_col,
      is_current: is_current == 1
    }

    decode_search_match_entries(rest, remaining - 1, [match | acc])
  end

  # ── Diagnostic ranges ──────────────────────────────────────────────────

  defp decode_diagnostic_ranges(<<count::16, rest::binary>>) do
    decode_diag_entries(rest, count, [])
  end

  defp decode_diag_entries(rest, 0, acc), do: {Enum.reverse(acc), rest}

  defp decode_diag_entries(
         <<start_row::16, start_col::16, end_row::16, end_col::16, severity::8, rest::binary>>,
         remaining,
         acc
       ) do
    diag = %{
      start_row: start_row,
      start_col: start_col,
      end_row: end_row,
      end_col: end_col,
      severity: decode_severity(severity)
    }

    decode_diag_entries(rest, remaining - 1, [diag | acc])
  end

  defp decode_severity(0), do: :error
  defp decode_severity(1), do: :warning
  defp decode_severity(2), do: :info
  defp decode_severity(3), do: :hint

  # ── Document highlights ─────────────────────────────────────────────────

  @doc "Decodes the document-highlight payload shared by the full and delta formats."
  @spec decode_document_highlights(binary()) :: [map()]
  def decode_document_highlights(<<count::16, rest::binary>>) do
    {highlights, <<>>} = decode_highlight_entries(rest, count, [])
    highlights
  end

  defp decode_highlight_entries(rest, 0, acc), do: {Enum.reverse(acc), rest}

  defp decode_highlight_entries(
         <<start_row::16, start_col::16, end_row::16, end_col::16, kind::8, rest::binary>>,
         remaining,
         acc
       ) do
    highlight = %{
      start_row: start_row,
      start_col: start_col,
      end_row: end_row,
      end_col: end_col,
      kind: decode_highlight_kind(kind)
    }

    decode_highlight_entries(rest, remaining - 1, [highlight | acc])
  end

  defp decode_highlight_kind(1), do: :text
  defp decode_highlight_kind(2), do: :read
  defp decode_highlight_kind(3), do: :write
  defp decode_highlight_kind(4), do: :hover

  # ── Line annotations ─────────────────────────────────────────────────────

  defp decode_annotations(<<count::16, rest::binary>>) do
    decode_annotation_entries(rest, count, [])
  end

  defp decode_annotation_entries(rest, 0, acc), do: {Enum.reverse(acc), rest}

  defp decode_annotation_entries(
         <<row::16, kind::8, fg_r::8, fg_g::8, fg_b::8, bg_r::8, bg_g::8, bg_b::8, text_len::16,
           text::binary-size(text_len), rest::binary>>,
         remaining,
         acc
       ) do
    annotation = %{
      row: row,
      kind: decode_annotation_kind(kind),
      fg: fg_r <<< 16 ||| fg_g <<< 8 ||| fg_b,
      bg: bg_r <<< 16 ||| bg_g <<< 8 ||| bg_b,
      text: text
    }

    decode_annotation_entries(rest, remaining - 1, [annotation | acc])
  end

  defp decode_annotation_kind(0), do: :inline_pill
  defp decode_annotation_kind(1), do: :inline_text
  defp decode_annotation_kind(2), do: :gutter_icon

  # ── Cursor shape ────────────────────────────────────────────────────────

  defp decode_cursor_shape(0), do: :block
  defp decode_cursor_shape(1), do: :beam
  defp decode_cursor_shape(2), do: :underline
end
