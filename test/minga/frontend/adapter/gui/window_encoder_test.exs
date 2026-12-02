defmodule Minga.Frontend.Adapter.GUI.WindowEncoderTest do
  use ExUnit.Case, async: true

  alias Minga.Frontend.Adapter.GUI, as: AdapterGUI
  alias Minga.Frontend.Adapter.GUI.Caches
  alias Minga.Frontend.Adapter.GUI.EncodingError
  alias Minga.Frontend.Adapter.GUI.WindowEncoder
  alias Minga.Protocol.Opcodes
  alias Minga.RenderModel.Window
  alias Minga.RenderModel.Window.Annotation
  alias Minga.RenderModel.Window.Cursorline
  alias Minga.RenderModel.Window.DiagnosticRange
  alias Minga.RenderModel.Window.DocumentHighlight
  alias Minga.RenderModel.Window.Gutter
  alias Minga.RenderModel.Window.Gutter.Authorship
  alias Minga.RenderModel.Window.Gutter.ResidentRows
  alias Minga.RenderModel.Window.GutterEntry
  alias Minga.RenderModel.Window.GutterMetrics
  alias Minga.RenderModel.Window.HitRegion
  alias Minga.RenderModel.Window.IndentGuides
  alias Minga.RenderModel.Window.PaneGeometry
  alias Minga.RenderModel.Window.Row
  alias Minga.RenderModel.Window.RowDelta
  alias Minga.RenderModel.Window.RowSplice
  alias Minga.RenderModel.Window.SearchMatch
  alias Minga.RenderModel.Window.Selection
  alias Minga.RenderModel.Window.Span
  alias Minga.RenderModel.Window.ResidentSemantics

  alias Minga.RenderModel.Window.ResidentSemantics.{
    Cursor,
    DiagnosticReplace,
    GuideReplace,
    GuideRun,
    Header
  }

  alias Minga.RenderModel.Window.Viewport
  alias Minga.Test.GUIWindowDecoder
  alias Minga.Test.HeadlessPort

  defp window(opts) do
    %Window{
      window_id: Keyword.get(opts, :window_id, 1),
      content_kind: Keyword.get(opts, :content_kind, :buffer),
      file_identity: Keyword.get(opts, :file_identity),
      rect: Keyword.get(opts, :rect, {0, 0, 80, 20}),
      rows: Keyword.get(opts, :rows, []),
      cursor_row: Keyword.get(opts, :cursor_row, 0),
      cursor_col: Keyword.get(opts, :cursor_col, 0),
      cursor_shape: Keyword.get(opts, :cursor_shape, :block),
      cursor_visible: Keyword.get(opts, :cursor_visible, true),
      scroll_left: Keyword.get(opts, :scroll_left, 0),
      selection: Keyword.get(opts, :selection, nil),
      search_matches: Keyword.get(opts, :search_matches, []),
      diagnostic_ranges: Keyword.get(opts, :diagnostic_ranges, []),
      document_highlights: Keyword.get(opts, :document_highlights, []),
      annotations: Keyword.get(opts, :annotations, []),
      gutter: Keyword.get(opts, :gutter, nil),
      cursorline: Keyword.get(opts, :cursorline, nil),
      indent_guides: Keyword.get(opts, :indent_guides, nil),
      row_store_mode: Keyword.get(opts, :row_store_mode, :windowed),
      row_delta: Keyword.get(opts, :row_delta, nil),
      content_digest: Keyword.get(opts, :content_digest, nil),
      resident_semantics: Keyword.get(opts, :resident_semantics, nil),
      geometry: Keyword.get(opts, :geometry, nil),
      content_epoch: Keyword.get(opts, :content_epoch, 0),
      full_refresh: Keyword.get(opts, :full_refresh, true),
      scroll_seq: Keyword.get(opts, :scroll_seq, 0),
      horizontal_pan_ack: Keyword.get(opts, :horizontal_pan_ack, 0),
      horizontal_pan_limit: Keyword.get(opts, :horizontal_pan_limit, 0),
      accessibility_label: Keyword.get(opts, :accessibility_label, ""),
      accessibility_generation: Keyword.get(opts, :accessibility_generation, 0),
      accessibility_cursor: Keyword.get(opts, :accessibility_cursor, nil),
      accessibility_selection_ranges: Keyword.get(opts, :accessibility_selection_ranges, []),
      hidden_ranges: Keyword.get(opts, :hidden_ranges, []),
      wrapped: Keyword.get(opts, :wrapped, false)
    }
  end

  defp geometry_model do
    %PaneGeometry{
      window_id: 1,
      total_rect: {1, 2, 40, 12},
      content_rect: {2, 3, 38, 10},
      text_rect: {2, 8, 33, 10},
      gutter_rect: {2, 3, 5, 10},
      clip_rect: {2, 8, 33, 10},
      viewport: %Viewport{top: 5, left: 2, rows: 10, cols: 33, total_lines: 200},
      gutter_metrics: %GutterMetrics{line_number_width: 2, sign_col_width: 3},
      hit_regions: [
        %HitRegion{kind: :text, rect: {2, 8, 33, 10}, window_id: 1},
        %HitRegion{kind: :gutter, rect: {2, 3, 5, 10}, window_id: 1},
        %HitRegion{kind: :fold_control, rect: {2, 7, 1, 10}, window_id: 1},
        %HitRegion{kind: :divider, rect: {0, 41, 1, 20}, window_id: 1},
        %HitRegion{kind: :status_bar, rect: {23, 0, 80, 1}, window_id: 1}
      ]
    }
  end

  test "encodes overlay delta with window id, epoch, cursor, and cursorline" do
    model =
      window(
        window_id: 9,
        rect: {10, 0, 80, 20},
        cursor_row: 3,
        cursor_col: 7,
        cursor_shape: :beam,
        cursor_visible: true,
        content_epoch: 42,
        cursorline: %Cursorline{row: 12, bg_rgb: 0x112233},
        accessibility_cursor: {3, 9}
      )

    encoded = WindowEncoder.encode_overlay_delta(model)

    assert <<opcode::8, 9::16, 42::32, flags::8, 3::16, 7::16, shape::8, 2::16, 0x11::8, 0x22::8,
             0x33::8, 9::32>> = encoded

    assert opcode == Opcodes.gui_window_overlay_delta()
    assert Bitwise.band(flags, 0x01) != 0
    assert Bitwise.band(flags, 0x02) != 0
    assert shape == 1
  end

  test "encodes overlay delta without cursorline as the minimal keepalive payload" do
    encoded =
      window(window_id: 9, cursor_visible: true, content_epoch: 42, cursorline: nil)
      |> WindowEncoder.encode_overlay_delta()

    assert <<opcode::8, 9::16, 42::32, flags::8, 0::16, 0::16, 0::8, 0xFFFF_FFFF::32>> = encoded
    assert opcode == Opcodes.gui_window_overlay_delta()
    assert byte_size(encoded) == 17
    assert Bitwise.band(flags, 0x01) != 0
    assert Bitwise.band(flags, 0x02) == 0
  end

  test "sends the hover source on resident overlay updates without sending rows" do
    highlight = %DocumentHighlight{
      start_row: 2,
      start_col: 3,
      end_row: 2,
      end_col: 9,
      kind: :hover
    }

    model =
      window(
        window_id: 9,
        content_epoch: 42,
        row_store_mode: {:resident, 20},
        document_highlights: [highlight]
      )

    opcode = Opcodes.gui_window_overlay_delta()

    assert <<^opcode, 9::16, 42::32, 4, 0::16, 0::16, 0, 0xFFFF_FFFF::32, 1::16, 2::16, 3::16,
             2::16, 9::16, 4>> = WindowEncoder.encode_overlay_delta(model)

    assert <<^opcode, 9::16, 42::32, 0, 0::16, 0::16, 0, 0xFFFF_FFFF::32>> =
             WindowEncoder.encode_overlay_delta(%{model | document_highlights: []})
  end

  test "retained hover source is replaced by row deltas and cleared without touching rows" do
    port = start_supervised!({HeadlessPort, width: 80, height: 24})

    row = %Row{
      row_id: Row.stable_id(:normal, 0),
      row_type: :normal,
      buf_line: 0,
      text: "alpha",
      spans: [],
      content_hash: 1
    }

    first = %DocumentHighlight{start_row: 0, start_col: 0, end_row: 0, end_col: 3, kind: :hover}
    content = window(row_store_mode: {:resident, 1}, rows: [row], document_highlights: [first])

    assert :accepted =
             HeadlessPort.send_commands(port, [WindowEncoder.encode_window_content(content)])

    assert %{document_highlights: [%{kind: :hover, start_col: 0, end_col: 3}]} =
             HeadlessPort.window(port, 1)

    changed = %{row | text: "a beta", content_hash: 2}
    second = %{first | start_col: 2, end_col: 6}
    content = %{content | rows: [changed], document_highlights: [second]}
    {:ok, delta} = RowDelta.new(1, 1, [RowSplice.new(0, 1, [changed])])
    {packet, false} = WindowEncoder.encode_rows_delta(content, delta, %{row.row_id => 1})
    assert :accepted = HeadlessPort.send_commands(port, [packet])

    assert %{rows: [retained], document_highlights: [%{kind: :hover, start_col: 2, end_col: 6}]} =
             HeadlessPort.window(port, 1)

    assert retained.text == "a beta"
    clear = WindowEncoder.encode_overlay_delta(%{content | document_highlights: []})
    assert :accepted = HeadlessPort.send_commands(port, [clear])
    assert %{rows: [^retained], document_highlights: []} = HeadlessPort.window(port, 1)
  end

  test "encodes bounded resident diagnostic range replacements with the documented flag" do
    semantics = %ResidentSemantics{
      header: %Header{
        window_id: 2,
        content_epoch: 3,
        mode: :delta,
        base_revision: 4,
        revision: 5,
        target_row_revision: 6,
        row_count: 10,
        first_row_id: 7,
        last_row_id: 8
      },
      cursor: %Cursor{eligible: false, row: 1, col: 2},
      diagnostics:
        {:replace_ranges,
         [
           %DiagnosticReplace{
             start_row: 4,
             end_row: 5,
             diagnostics: [
               %DiagnosticRange{
                 start_row: 4,
                 start_col: 6,
                 end_row: 4,
                 end_col: 9,
                 severity: :warning
               }
             ]
           }
         ]},
      annotations: :retain,
      tab_width: 4,
      active_guide_col: 0xFFFF,
      guide_cols: [],
      row_splices: [],
      guide_replacements: [
        %GuideReplace{
          start_row: 4,
          end_row: 5,
          runs: [%GuideRun{start_row: 4, end_row: 5, level: 0}]
        }
      ]
    }

    encoded = WindowEncoder.encode_resident_semantics(semantics)

    assert <<opcode::8, payload_size::32, payload::binary-size(payload_size)>> = encoded
    assert opcode == Opcodes.gui_resident_semantics()

    assert <<1::8, 1::8, 2::16, 3::32, 4::32, 5::32, 6::32, 10::32, 7::64, 8::64, flags::8, 1::32,
             2::16, rest::binary>> = payload

    assert Bitwise.band(flags, 0x08) == 0
    assert Bitwise.band(flags, 0x40) == 0x40

    assert :binary.match(rest, <<1::16, 4::32, 5::32, 1::32, 4::32, 6::16, 4::32, 9::16, 1::8>>) !=
             :nomatch
  end

  test "encodes empty resident keyframes with zero boundary row ids" do
    semantics = %ResidentSemantics{
      header: resident_header(0, :keyframe, 0, 1, 9),
      cursor: %Cursor{eligible: false, row: 0, col: 0},
      diagnostics: {:replace, []},
      annotations: {:replace, []},
      tab_width: 4,
      active_guide_col: 0xFFFF,
      guide_cols: [],
      row_splices: [],
      guide_replacements: [%GuideReplace{start_row: 0, end_row: 0, runs: []}]
    }

    assert <<_opcode::8, _payload_size::32, 1::8, 0::8, 1::16, 9::32, 0::32, 1::32, 1::32, 0::32,
             0::64, 0::64, _rest::binary>> =
             WindowEncoder.encode_resident_semantics(semantics)
  end

  test "encodes 65,536 guide runs without truncating the run count" do
    runs =
      for row <- 0..65_535 do
        %GuideRun{start_row: row, end_row: row + 1, level: rem(row, 2)}
      end

    semantics = %ResidentSemantics{
      header: resident_header(65_536, :keyframe, 0, 1),
      cursor: %Cursor{eligible: false, row: 0, col: 0},
      diagnostics: {:replace, []},
      annotations: {:replace, []},
      tab_width: 4,
      active_guide_col: 0xFFFF,
      guide_cols: [],
      row_splices: [],
      guide_replacements: [%GuideReplace{start_row: 0, end_row: 65_536, runs: runs}]
    }

    encoded = WindowEncoder.encode_resident_semantics(semantics)

    assert <<_opcode::8, payload_size::32, payload::binary-size(payload_size)>> = encoded

    assert <<_version::8, _mode::8, _window_id::16, _content_epoch::32, _base_revision::32,
             _revision::32, _target_row_revision::32, 65_536::32, _first_row_id::64,
             _last_row_id::64, _flags::8, _cursor_row::32, _cursor_col::16, _tab_width::8,
             _active_guide_col::16, 0::16, 0::16, 1::16, 0::32, 65_536::32, 65_536::32,
             _runs::binary>> = payload
  end

  test "resident frames omit replaced viewport overlays and legacy guide metadata" do
    semantics = %ResidentSemantics{
      header: resident_header(0, :keyframe, 0, 1),
      cursor: %Cursor{eligible: false, row: 0, col: 0},
      diagnostics: {:replace, []},
      annotations: {:replace, []},
      tab_width: 4,
      active_guide_col: 0xFFFF,
      guide_cols: [],
      row_splices: [],
      guide_replacements: [%GuideReplace{start_row: 0, end_row: 0, runs: []}]
    }

    model =
      window(
        row_store_mode: {:resident, 1},
        resident_semantics: semantics,
        selection: %Selection{type: :line, start_row: 0, start_col: 0, end_row: 0, end_col: 0},
        diagnostic_ranges: [
          %DiagnosticRange{
            start_row: 0,
            start_col: 0,
            end_row: 0,
            end_col: 1,
            severity: :error
          }
        ],
        cursorline: %Cursorline{row: 0, bg_rgb: 0x112233},
        indent_guides: %IndentGuides{
          window_id: 1,
          tab_width: 4,
          guide_cols: [4],
          active_guide_col: 4,
          line_indent_levels: [1]
        }
      )

    commands = WindowEncoder.encode_frame_metadata(model)

    assert opcodes(commands) == [Opcodes.gui_resident_semantics()]

    decoded = model |> WindowEncoder.encode_window_content() |> GUIWindowDecoder.decode()
    assert decoded.selection == nil
    assert decoded.diagnostic_ranges == []
  end

  test "semantic-only resident updates retain text rows and hashes" do
    keyframe = empty_resident_semantics(:keyframe, 0, 1)
    delta = empty_resident_semantics(:delta, 1, 2)
    {:ok, empty_delta} = RowDelta.new(0, 0, [])

    first =
      window(
        row_store_mode: {:resident, 1},
        content_digest: 123,
        resident_semantics: keyframe,
        full_refresh: false
      )

    second =
      window(
        row_store_mode: {:resident, 1},
        row_delta: empty_delta,
        content_digest: 123,
        resident_semantics: delta,
        full_refresh: false,
        selection: %Selection{type: :line, start_row: 0, start_col: 0, end_row: 0, end_col: 0}
      )

    {_first_commands, caches} = AdapterGUI.encode_windows([first], Caches.new())
    {second_commands, _caches} = AdapterGUI.encode_windows([second], caches)
    emitted = opcodes(second_commands)

    assert Opcodes.gui_resident_semantics() in emitted
    refute WindowEncoder.opcode() in emitted
    refute Opcodes.gui_window_rows_delta() in emitted
    refute Opcodes.gui_window_viewport_delta() in emitted
  end

  defp empty_resident_semantics(mode, base_revision, revision) do
    %ResidentSemantics{
      header: resident_header(0, mode, base_revision, revision),
      cursor: %Cursor{eligible: false, row: 0, col: 0},
      diagnostics: if(mode == :keyframe, do: {:replace, []}, else: :retain),
      annotations: if(mode == :keyframe, do: {:replace, []}, else: :retain),
      tab_width: 4,
      active_guide_col: 0xFFFF,
      guide_cols: [],
      row_splices: [],
      guide_replacements:
        if(mode == :keyframe,
          do: [%GuideReplace{start_row: 0, end_row: 0, runs: []}],
          else: []
        )
    }
  end

  defp resident_header(row_count, mode, base_revision, revision, content_epoch \\ 1) do
    %Header{
      window_id: 1,
      content_epoch: content_epoch,
      mode: mode,
      base_revision: base_revision,
      revision: revision,
      target_row_revision: 1,
      row_count: row_count,
      first_row_id: if(row_count == 0, do: 0, else: 1),
      last_row_id: row_count
    }
  end

  defp gutter_model do
    %Gutter{
      window_id: 1,
      content_row: 2,
      content_col: 3,
      content_height: 10,
      is_active: true,
      content_width: 77,
      cursor_line: 4,
      line_number_style: :absolute,
      line_number_width: 2,
      sign_col_width: 3,
      entries: [
        %GutterEntry{
          buf_line: 4,
          display_type: :fold_open,
          sign_type: :diag_warning,
          fold_end_line: 9
        }
      ]
    }
  end

  defp opcodes(commands), do: Enum.map(commands, fn <<opcode::8, _rest::binary>> -> opcode end)

  test "encodes window content from the core window model" do
    row = %Row{
      row_id: Row.stable_id(:normal, 7),
      row_type: :normal,
      buf_line: 7,
      text: "hello",
      spans: [%Span{start_col: 0, end_col: 5, fg: 0xFF0000, bg: 0x000000, attrs: 1}],
      content_hash: 123
    }

    selection = %Selection{type: :char, start_row: 0, start_col: 1, end_row: 0, end_col: 4}

    decoded =
      window(rows: [row], selection: selection)
      |> WindowEncoder.encode_window_content()
      |> GUIWindowDecoder.decode()

    assert decoded.window_id == 1
    assert hd(decoded.rows).text == "hello"
    assert hd(decoded.rows).row_id == Row.stable_id(:normal, 7)
    assert hd(decoded.rows).buf_line == 7
    assert hd(decoded.rows).spans |> hd() |> Map.fetch!(:fg) == 0xFF0000
    assert decoded.selection.start_col == 1
  end

  test "encodes large full-window rows sections with u32 lengths" do
    text = String.duplicate("x", 70_000)

    row = %Row{
      row_id: Row.stable_id(:normal, 7),
      row_type: :normal,
      buf_line: 7,
      text: text,
      spans: [],
      content_hash: 123
    }

    encoded = WindowEncoder.encode_window_content(window(rows: [row]))

    assert <<0x80, payload_len::32, section_count::8, 0x01, header_len::32,
             _header::binary-size(header_len), 0x02, rows_len::32, _rows::binary-size(rows_len),
             _rest::binary>> = encoded

    assert payload_len > 0xFFFF
    assert section_count >= 2
    assert rows_len > 0xFFFF

    decoded = GUIWindowDecoder.decode(encoded)
    assert hd(decoded.rows).text == text
  end

  defp fold_header(line, text, source_lines) do
    %Row{
      row_id: Row.stable_id(:fold_start, line),
      row_type: :fold_start,
      buf_line: line,
      text: text,
      spans: [],
      source_lines: source_lines,
      content_hash: Row.compute_fold_hash(text, [], source_lines)
    }
  end

  defp plain_row(type, line, text) do
    %Row{
      row_id: Row.stable_id(type, line),
      row_type: type,
      buf_line: line,
      text: text,
      spans: [],
      content_hash: Row.compute_hash(text, [])
    }
  end

  describe "source-line counts (protocol version 64)" do
    test "every row carries its count after the content hash, and only a fold header's varies" do
      header = fold_header(1, "def run do", 201)

      rows = [
        plain_row(:normal, 0, "top"),
        header,
        plain_row(:virtual_line, 1, "note"),
        plain_row(:block, 1, "block"),
        plain_row(:wrap_continuation, 1, "tail")
      ]

      encoded = WindowEncoder.encode_window_content(window(rows: rows))

      fold_bytes =
        <<1, header.row_id::64, 1::32, header.content_hash::32, 201::32, 10::32, "def run do",
          0::16>>

      assert :binary.match(encoded, fold_bytes) != :nomatch

      for %Row{row_type: type} = row <- rows, type != :fold_start do
        plain_bytes =
          <<type_tag(type), row.row_id::64, row.buf_line::32, row.content_hash::32,
            Row.source_lines(row)::32, byte_size(row.text)::32, row.text::binary, 0::16>>

        assert :binary.match(encoded, plain_bytes) != :nomatch
      end

      assert [1, 201, 0, 0, 0] ==
               encoded
               |> GUIWindowDecoder.decode()
               |> Map.fetch!(:rows)
               |> Enum.map(& &1.source_lines)
    end

    test "a fold header without a count in range never reaches the wire" do
      for count <- [nil, 0, Row.max_source_lines() + 1] do
        header = %{fold_header(1, "def run do", 2) | source_lines: count}

        assert_raise FunctionClauseError, fn ->
          WindowEncoder.encode_window_content(window(rows: [header]))
        end
      end
    end

    test "a fold header whose count changed is sent whole, though its text and spans did not change" do
      before = [plain_row(:normal, 0, "top"), fold_header(1, "def run do", 4)]
      grown = fold_header(1, "def run do", 5)
      {:ok, delta} = RowDelta.new(2, 2, [RowSplice.new(1, 1, [grown])])

      {encoded, has_refs?} =
        WindowEncoder.encode_rows_delta(
          window(rows: [hd(before), grown]),
          delta,
          Map.new(before, &{&1.row_id, &1.content_hash})
        )

      refute has_refs?

      assert :binary.match(
               encoded,
               <<1, 1, grown.row_id::64, 1::32, grown.content_hash::32, 5::32>>
             ) != :nomatch
    end

    test "a fold header whose count did not change is sent by reference" do
      header = fold_header(1, "def run do", 4)
      {:ok, delta} = RowDelta.new(2, 2, [RowSplice.new(1, 1, [header])])

      {encoded, has_refs?} =
        WindowEncoder.encode_rows_delta(
          window(rows: [plain_row(:normal, 0, "top"), header]),
          delta,
          %{header.row_id => header.content_hash}
        )

      assert has_refs?
      assert :binary.match(encoded, <<0, header.row_id::64, header.content_hash::32>>) != :nomatch
    end
  end

  describe "hidden rows (protocol version 66)" do
    defp folded_store(opts) do
      rows = [
        fold_header(0, "def run do ··· 2 lines", 1),
        plain_row(:normal, 1, "hidden one"),
        plain_row(:normal, 2, "hidden two"),
        plain_row(:normal, 3, "after")
      ]

      # `opts` come first, so they override these defaults.
      window(
        opts ++
          [
            rows: rows,
            row_store_mode: {:resident, 4},
            hidden_ranges: [{1, 2}],
            full_refresh: false
          ]
      )
    end

    test "an unwrapped resident 0x80, A1 and A2 carry section 0x0D with the count and each range" do
      window = folded_store([])
      {:ok, no_splices} = RowDelta.new(4, 4, [])
      {a1, _refs?} = WindowEncoder.encode_viewport_delta(window, %{})
      {a2, _refs?} = WindowEncoder.encode_rows_delta(window, no_splices, %{})

      for encoded <- [WindowEncoder.encode_window_content(window), a1, a2] do
        assert Map.fetch!(sections(encoded), 0x0D) == <<1::32, 1::32, 2::32>>
      end

      assert GUIWindowDecoder.decode(WindowEncoder.encode_window_content(window)).hidden_ranges ==
               [{1, 2}]
    end

    test "no section is written for an empty list, a wrapped store or a windowed store" do
      for window <- [
            folded_store(hidden_ranges: []),
            folded_store(wrapped: true),
            folded_store(row_store_mode: :windowed)
          ] do
        refute Map.has_key?(sections(WindowEncoder.encode_window_content(window)), 0x0D)
      end
    end

    test "the overlay delta never carries the list" do
      assert WindowEncoder.encode_overlay_delta(folded_store([])) ==
               WindowEncoder.encode_overlay_delta(folded_store(hidden_ranges: []))
    end

    test "the headless frontend rejects hidden rows outside an unwrapped resident store" do
      for window <- [folded_store(wrapped: true), folded_store(row_store_mode: :windowed)] do
        decoded = window |> WindowEncoder.encode_window_content() |> GUIWindowDecoder.decode()

        error =
          assert_raise RuntimeError, fn ->
            HeadlessPort.validate_resident_store!(%{decoded | hidden_ranges: [{1, 2}]})
          end

        assert Exception.message(error) =~ "hidden rows outside an unwrapped resident store"
      end
    end

    test "a range that does not fit a u32 raises instead of truncating" do
      error =
        assert_raise EncodingError, fn ->
          WindowEncoder.encode_window_content(folded_store(hidden_ranges: [{0x1_0000_0000, 1}]))
        end

      assert %{field: :hidden_range_start_row, actual: 0x1_0000_0000} = error
    end
  end

  describe "pane file identity" do
    test "0x80, A1 and A2 use identical fields, including UTF-8 byte lengths" do
      identity = %{
        basename: "café.ex",
        directory: "apps/api/lib",
        qualifier: "api/lib",
        focused: true,
        modified: true,
        label_visible: true
      }

      model = window(file_identity: identity)
      {:ok, no_splices} = RowDelta.new(0, 0, [])
      {a1, false} = WindowEncoder.encode_viewport_delta(model, %{})
      {a2, false} = WindowEncoder.encode_rows_delta(model, no_splices, %{})

      for packet <- [WindowEncoder.encode_window_content(model), a1, a2] do
        assert Map.fetch!(sections(packet), 0x0E) ==
                 <<7, 8::16, "café.ex", 12::16, "apps/api/lib", 7::16, "api/lib">>
      end

      assert WindowEncoder.encode_overlay_delta(model) ==
               WindowEncoder.encode_overlay_delta(%{model | file_identity: nil})
    end

    test "full omission means no identity, while a delta can retain or clear it" do
      model = window([])
      {:ok, no_splices} = RowDelta.new(0, 0, [])

      refute Map.has_key?(sections(WindowEncoder.encode_window_content(model)), 0x0E)

      for {status, expected} <- [retain: nil, replace: <<0, 0::16, 0::16, 0::16>>] do
        {a1, false} = WindowEncoder.encode_viewport_delta(model, %{}, status)
        {a2, false} = WindowEncoder.encode_rows_delta(model, no_splices, %{}, status)
        assert Map.get(sections(a1), 0x0E) == expected
        assert Map.get(sections(a2), 0x0E) == expected
      end
    end
  end

  # Every section of a 0x80 (len32 framed) or an A1 or A2 command, by id.
  defp sections(<<0x80, size::32, payload::binary-size(size)>>), do: sections(payload, :count)
  defp sections(<<opcode, rest::binary>>) when opcode in [0xA1, 0xA2], do: sections(rest, :count)

  defp sections(<<_count, rest::binary>>, :count), do: split_sections(rest, %{})

  defp split_sections(<<>>, acc), do: acc

  defp split_sections(<<id, size::32, payload::binary-size(size), rest::binary>>, acc),
    do: split_sections(rest, Map.put(acc, id, payload))

  defp type_tag(:normal), do: 0
  defp type_tag(:virtual_line), do: 2
  defp type_tag(:block), do: 3
  defp type_tag(:wrap_continuation), do: 4

  test "one-row A2 edit in 65,536 rows emits one bounded splice entry" do
    rows =
      for line <- 0..65_535 do
        %Row{
          row_id: Row.stable_id(:normal, line),
          row_type: :normal,
          buf_line: line,
          text: "",
          spans: [],
          content_hash: line
        }
      end

    replacement = %{Enum.at(rows, 32_768) | text: "x", content_hash: 999_999}
    {:ok, delta} = RowDelta.new(65_536, 65_536, [RowSplice.new(32_768, 1, [replacement])])

    {encoded, false} =
      WindowEncoder.encode_rows_delta(
        window(rows: List.replace_at(rows, 32_768, replacement)),
        delta,
        Map.new(rows, &{&1.row_id, &1.content_hash})
      )

    assert <<0xA2, _section_count, sections::binary>> = encoded
    assert :binary.match(sections, <<0x0B>>) != :nomatch
    assert byte_size(encoded) < 256
  end

  test "encodes 65,536 rows with a u32 row count" do
    rows =
      for line <- 0..65_535 do
        %Row{
          row_id: Row.stable_id(:normal, line),
          row_type: :normal,
          buf_line: line,
          text: "",
          spans: [],
          content_hash: line
        }
      end

    assert <<0x80, _payload_len::32, _section_count::8, 0x01, header_len::32,
             _header::binary-size(header_len), 0x02, _rows_len::32, 65_536::32, _rest::binary>> =
             WindowEncoder.encode_window_content(window(rows: rows))
  end

  test "rejects an out-of-range window field before encoding any command bytes" do
    error =
      assert_raise EncodingError, fn ->
        WindowEncoder.encode_window_content(window(cursor_row: 65_536))
      end

    assert %{
             command: :gui_window_content,
             field: :cursor_row,
             actual: 65_536,
             min: 0,
             max: 65_535
           } =
             error
  end

  test "rejects an out-of-range row span count" do
    span = %Span{start_col: 0, end_col: 0, fg: 0, bg: 0, attrs: 0}

    row = %Row{
      row_id: Row.stable_id(:normal, 0),
      row_type: :normal,
      buf_line: 0,
      text: "",
      spans: List.duplicate(span, 65_536),
      content_hash: 0
    }

    error =
      assert_raise EncodingError, fn ->
        WindowEncoder.encode_window_content(window(rows: [row]))
      end

    assert %{
             command: :gui_window_content,
             field: :span_count,
             actual: 65_536,
             min: 0,
             max: 65_535
           } =
             error
  end

  test "encodes full window content overlays and cursor flags" do
    row = %Row{
      row_id: Row.stable_id(:virtual_line, 11, 4),
      row_type: :virtual_line,
      buf_line: 11,
      text: "héllo",
      spans: [
        %Span{
          start_col: 0,
          end_col: 5,
          fg: 0xAA0000,
          bg: 0x001122,
          attrs: 3,
          font_weight: 2,
          font_id: 4
        }
      ],
      content_hash: 456
    }

    decoded =
      window(
        rows: [row],
        cursor_row: 3,
        cursor_col: 9,
        cursor_shape: :underline,
        cursor_visible: false,
        scroll_left: 2,
        full_refresh: false,
        selection: %Selection{type: :block, start_row: 1, start_col: 2, end_row: 3, end_col: 7},
        search_matches: [%SearchMatch{row: 1, start_col: 0, end_col: 5, is_current: true}],
        diagnostic_ranges: [
          %DiagnosticRange{start_row: 1, start_col: 0, end_row: 1, end_col: 5, severity: :warning}
        ],
        document_highlights: [
          %DocumentHighlight{start_row: 2, start_col: 1, end_row: 2, end_col: 4, kind: :write}
        ],
        annotations: [
          %Annotation{row: 4, kind: :inline_pill, text: "hint", fg: 0x123456, bg: 0x654321}
        ]
      )
      |> WindowEncoder.encode_window_content()
      |> GUIWindowDecoder.decode()

    assert decoded.full_refresh == false
    assert decoded.cursor_visible == false
    assert decoded.cursor_row == 3
    assert decoded.cursor_col == 9
    assert decoded.cursor_shape == :underline
    assert decoded.scroll_left == 2
    assert hd(decoded.rows).row_type == :virtual_line
    assert hd(decoded.rows).row_id == Row.stable_id(:virtual_line, 11, 4)
    assert hd(decoded.rows).text == "héllo"

    assert hd(decoded.rows).spans |> hd() |> Map.take([:attrs, :font_weight, :font_id]) == %{
             attrs: 3,
             font_weight: 2,
             font_id: 4
           }

    assert decoded.selection.type == :block
    assert hd(decoded.search_matches).is_current == true
    assert hd(decoded.diagnostic_ranges).severity == :warning
    assert hd(decoded.document_highlights).kind == :write
    assert hd(decoded.annotations).text == "hint"
  end

  test "encodes content epoch, pane geometry, and derived scroll presentation metadata" do
    row = %Row{
      row_id: Row.stable_id(:normal, 7),
      row_type: :normal,
      buf_line: 7,
      text: "hello",
      spans: [],
      content_hash: 123
    }

    decoded =
      window(content_epoch: 42, geometry: geometry_model(), rows: [row])
      |> WindowEncoder.encode_window_content()
      |> GUIWindowDecoder.decode()

    assert decoded.content_epoch == 42
    assert decoded.geometry.window_id == 1
    assert decoded.geometry.total_rect == {1, 2, 40, 12}
    assert decoded.geometry.text_rect == {2, 8, 33, 10}
    assert decoded.geometry.viewport.top == 5
    assert decoded.geometry.viewport.cols == 33
    assert decoded.geometry.gutter_metrics == %{line_number_width: 2, sign_col_width: 3}

    assert decoded.scroll_presentation == %{
             window_id: 1,
             reset_required: true,
             wrapped: false,
             can_pan_horizontally: true,
             anchor_top: 5,
             anchor_left: 2,
             anchor_visual_row_offset: 0,
             visible_start_line: 7,
             visible_end_line: 8,
             overscan_start_line: 7,
             overscan_end_line: 8,
             content_epoch: 42,
             layout_generation: decoded.scroll_presentation.layout_generation,
             scroll_seq: 0,
             horizontal_pan_ack: 0,
             horizontal_pan_limit: 0
           }

    assert is_integer(decoded.scroll_presentation.layout_generation)

    assert Enum.map(decoded.geometry.hit_regions, & &1.kind) == [
             :text,
             :gutter,
             :fold_control,
             :divider,
             :status_bar
           ]
  end

  test "encodes independent authority and horizontal receipt counters" do
    row = %Row{
      row_id: Row.stable_id(:normal, 7),
      row_type: :normal,
      buf_line: 7,
      text: "hello",
      spans: [],
      content_hash: 123
    }

    decoded =
      window(
        content_epoch: 42,
        geometry: geometry_model(),
        rows: [row],
        scroll_seq: 9,
        horizontal_pan_ack: 16,
        horizontal_pan_limit: 19
      )
      |> WindowEncoder.encode_window_content()
      |> GUIWindowDecoder.decode()

    assert decoded.scroll_presentation.scroll_seq == 9
    assert decoded.scroll_presentation.horizontal_pan_ack == 16
    assert decoded.scroll_presentation.horizontal_pan_limit == 19
  end

  test "encodes distinct visible and overscan bounds for simple windows" do
    rows = [
      %Row{
        row_id: Row.stable_id(:normal, 6),
        row_type: :normal,
        buf_line: 4,
        text: "above",
        spans: [],
        content_hash: 111
      },
      %Row{
        row_id: Row.stable_id(:normal, 7),
        row_type: :normal,
        buf_line: 5,
        text: "visible",
        spans: [],
        content_hash: 222
      }
    ]

    decoded =
      window(content_epoch: 42, geometry: geometry_model(), rows: rows)
      |> WindowEncoder.encode_window_content()
      |> GUIWindowDecoder.decode()

    assert decoded.scroll_presentation.visible_start_line == 5
    assert decoded.scroll_presentation.visible_end_line == 6
    assert decoded.scroll_presentation.overscan_start_line == 4
    assert decoded.scroll_presentation.overscan_end_line == 6
  end

  test "encodes every selection type" do
    for type <- [:char, :line, :block] do
      decoded =
        window(
          selection: %Selection{type: type, start_row: 1, start_col: 2, end_row: 3, end_col: 4}
        )
        |> WindowEncoder.encode_window_content()
        |> GUIWindowDecoder.decode()

      assert decoded.selection.type == type
      assert decoded.selection.start_row == 1
      assert decoded.selection.end_col == 4
    end
  end

  test "encodes gutter, cursorline, and indent-guide opcodes from model fields" do
    model =
      window(
        gutter: gutter_model(),
        cursorline: %Cursorline{row: 6, bg_rgb: 0x112233},
        indent_guides: %IndentGuides{
          window_id: 1,
          tab_width: 2,
          active_guide_col: 2,
          guide_cols: [2, 4],
          line_indent_levels: [0, 1]
        }
      )

    commands = WindowEncoder.encode(model)
    opcodes = opcodes(commands)

    assert opcodes == [
             Opcodes.gui_window_content(),
             Opcodes.gui_gutter(),
             Opcodes.gui_indent_guides()
           ]

    decoded = commands |> hd() |> GUIWindowDecoder.decode()
    assert decoded.cursorline == %{row: 6, bg_rgb: 0x112233}
  end

  test "encodes blank gutter rows and removed diff signs" do
    gutter = %Gutter{
      window_id: 1,
      content_row: 0,
      content_col: 0,
      content_height: 1,
      is_active: true,
      content_width: 80,
      cursor_line: 0,
      line_number_style: :absolute,
      line_number_width: 2,
      sign_col_width: 3,
      entries: [%GutterEntry{buf_line: 0, display_type: :blank, sign_type: :git_removed}]
    }

    gutter_opcode = Opcodes.gui_gutter()
    commands = WindowEncoder.encode(window(gutter: gutter))

    assert <<^gutter_opcode, 3::8, 1::8, 11::16, _window::binary-size(11), 2::8, 7::16,
             _config::binary-size(7), 3::8, 12::16, 1::16, 0::32, 5::8, 9::8, 0xFFFFFFFF::32>> =
             Enum.at(commands, -1)
  end

  test "adapter re-emits per-frame gutter metadata when window content is cached" do
    model = window(gutter: gutter_model())

    {first_commands, caches} = AdapterGUI.encode_windows([model], Caches.new())
    {second_commands, _caches} = AdapterGUI.encode_windows([model], caches)

    assert opcodes(first_commands) == [Opcodes.gui_window_content(), Opcodes.gui_gutter()]
    assert opcodes(second_commands) == [Opcodes.gui_window_overlay_delta(), Opcodes.gui_gutter()]
  end

  test "Keep patches one authored region against the acknowledged resident gutter" do
    pending = {:text, 41, {5, 2}, 6}
    unrelated = {:gap, 42, {69, 0}}

    authorship =
      Authorship.new(5, {self(), 1, {5, 0}}, [{0, 69}], [pending, unrelated], :resident)

    gutter = %{
      gutter_model()
      | entries: %ResidentRows{content_epoch: 8, line_count: 70, overrides: []},
        authorship: authorship
    }

    model = window(gutter: gutter, content_epoch: 8, full_refresh: false)
    {initial, caches} = AdapterGUI.encode_windows([model], Caches.new())
    sections = gutter_sections(initial)
    assert sections[6] == <<0, 0::64, 5::64>>

    assert sections[7] ==
             <<2::16, 0, 41::64, 5::32, 2::32, 6::32, 1, 42::64, 69::32, 0::32, 69::32>>

    refute Map.has_key?(sections, 8)

    kept =
      Authorship.patch(
        authorship,
        {6, {self(), 1, {6, 0}}, [{0, 69}]},
        [{5, 6}],
        [{:kept, {5, 2}, 6}],
        []
      )

    next = %{model | gutter: %{gutter | authorship: kept}}
    {before_ack, _caches} = AdapterGUI.encode_windows([next], caches)
    assert gutter_sections(before_ack)[6] == <<0, 0::64, 6::64>>

    {changed, caches} =
      AdapterGUI.encode_windows([next], Caches.acknowledge_pending_window_deltas(caches))

    sections = gutter_sections(changed)
    assert sections[6] == <<2, 5::64, 6::64>>
    assert sections[7] == <<1::16, 2, 0::64, 5::32, 2::32, 6::32>>
    assert sections[8] == <<1::16, 0, 41::64, 5::32, 2::32, 6::32>>
    refute Opcodes.gui_window_content() in opcodes(changed)

    {retained, _caches} =
      AdapterGUI.encode_windows([next], Caches.acknowledge_pending_window_deltas(caches))

    sections = gutter_sections(retained)
    assert sections[6] == <<1, 6::64, 6::64>>
    refute Map.has_key?(sections, 7)
    refute Map.has_key?(sections, 8)
  end

  defp gutter_sections(commands) do
    opcode = Opcodes.gui_gutter()

    <<^opcode, _count, sections::binary>> =
      Enum.find(commands, &match?(<<^opcode, _::binary>>, &1))

    split_gutter_sections(sections, %{})
  end

  defp split_gutter_sections(<<>>, acc), do: acc

  defp split_gutter_sections(<<id, size::16, section::binary-size(size), rest::binary>>, acc),
    do: split_gutter_sections(rest, Map.put(acc, id, section))

  test "adapter cache reset re-emits unchanged window content after frontend recovery" do
    model = window(gutter: gutter_model(), content_epoch: 7, full_refresh: true)

    {_first_commands, caches} = AdapterGUI.encode_windows([model], Caches.new())
    {cached_commands, _caches} = AdapterGUI.encode_windows([model], caches)
    {recovered_commands, _caches} = AdapterGUI.encode_windows([model], Caches.new())

    assert opcodes(cached_commands) == [Opcodes.gui_window_overlay_delta(), Opcodes.gui_gutter()]
    assert opcodes(recovered_commands) == [Opcodes.gui_window_content(), Opcodes.gui_gutter()]

    recovered_window = recovered_commands |> hd() |> GUIWindowDecoder.decode()
    assert recovered_window.full_refresh == true
    assert recovered_window.content_epoch == 7
  end

  test "adapter emits accessibility selection moves between consecutive zero-width tabs" do
    row = %Row{
      row_id: Row.stable_id(:normal, 0),
      row_type: :normal,
      buf_line: 0,
      text: "\t\tx",
      spans: [],
      content_hash: Row.compute_hash("\t\tx", [])
    }

    display_selection =
      %Selection{type: :char, start_row: 0, start_col: 0, end_row: 0, end_col: 0}

    first =
      window(
        rows: [row],
        full_refresh: false,
        selection: display_selection,
        accessibility_selection_ranges: [{0, 0, 1}]
      )

    second = %{first | accessibility_selection_ranges: [{0, 1, 2}]}

    {first_commands, caches} = AdapterGUI.encode_windows([first], Caches.new())
    {second_commands, _caches} = AdapterGUI.encode_windows([second], caches)

    assert opcodes(first_commands) == [Opcodes.gui_window_content()]
    assert opcodes(second_commands) == [Opcodes.gui_window_viewport_delta()]
  end

  test "adapter reports per-section byte metrics from emitted commands" do
    row = %Row{
      row_id: Row.stable_id(:normal, 7),
      row_type: :normal,
      buf_line: 7,
      text: "hello",
      spans: [%Span{start_col: 0, end_col: 5, fg: 0xFF0000, bg: 0x000000, attrs: 1}],
      content_hash: 123
    }

    model =
      window(
        rows: [row],
        selection: %Selection{type: :char, start_row: 0, start_col: 1, end_row: 0, end_col: 4},
        annotations: [%Annotation{row: 0, kind: :inline_text, text: "hint", fg: 0x123456, bg: 0}],
        gutter: gutter_model(),
        cursorline: %Cursorline{row: 0, bg_rgb: 0x112233}
      )

    {commands, caches, metrics} = AdapterGUI.encode_windows_with_metrics([model], Caches.new())

    assert metrics.row_bytes > 0
    assert metrics.overlay_bytes > 0
    assert metrics.gutter_bytes > 0
    assert metrics.annotation_bytes > 0
    assert metrics.metadata_bytes > 0

    assert IO.iodata_length(commands) ==
             metrics.row_bytes + metrics.overlay_bytes + metrics.gutter_bytes +
               metrics.annotation_bytes + metrics.metadata_bytes

    {cached_commands, _caches, cached_metrics} =
      AdapterGUI.encode_windows_with_metrics([model], caches)

    assert cached_metrics.row_bytes == 0
    assert cached_metrics.overlay_bytes > 0
    assert cached_metrics.annotation_bytes == 0
    assert cached_metrics.gutter_bytes > 0

    assert IO.iodata_length(cached_commands) ==
             cached_metrics.overlay_bytes + cached_metrics.gutter_bytes +
               cached_metrics.metadata_bytes
  end

  test "rejects RGB values that do not fit the span color field" do
    row = %Row{
      row_id: Row.stable_id(:normal, 0),
      row_type: :normal,
      buf_line: 0,
      text: "x",
      spans: [%Span{start_col: 0, end_col: 1, fg: 0x1000000, bg: 0, attrs: 0}],
      content_hash: 0
    }

    error =
      assert_raise EncodingError, fn ->
        WindowEncoder.encode_window_content(window(rows: [row]))
      end

    assert %{
             command: :gui_window_content,
             field: :span_fg,
             actual: 0x1000000,
             min: 0,
             max: 0xFFFFFF
           } = error
  end

  test "rejects a late indent level that does not fit instead of clipping it" do
    guides = %IndentGuides{
      window_id: 1,
      tab_width: 2,
      active_guide_col: 2,
      guide_cols: [2, 4],
      line_indent_levels: [0, 1, 256]
    }

    error =
      assert_raise EncodingError, fn ->
        WindowEncoder.encode_frame_metadata(window(indent_guides: guides))
      end

    assert %{
             command: :gui_indent_guides,
             field: :indent_level,
             actual: 256,
             min: 0,
             max: 255
           } = error
  end

  test "adapter encodes first-class non-buffer window models" do
    model = window(content_kind: :agent_prompt, window_id: 65_534)

    {commands, _caches} = AdapterGUI.encode_windows([model], Caches.new())

    assert opcodes(commands) == [Opcodes.gui_window_content()]
    assert commands |> hd() |> GUIWindowDecoder.decode() |> Map.fetch!(:window_id) == 65_534
  end

  test "switching semantic windows retires old active gutter ownership without a keyframe" do
    old = window(gutter: gutter_model(), full_refresh: false)
    {_commands, cache} = AdapterGUI.encode_windows([old], Caches.new())

    prompt_gutter = %{
      gutter_model()
      | window_id: 65_534,
        line_number_width: 0,
        sign_col_width: 0,
        entries: []
    }

    prompt =
      window(
        content_kind: :agent_prompt,
        window_id: 65_534,
        gutter: prompt_gutter,
        full_refresh: false
      )

    {commands, cache} = AdapterGUI.encode_windows([prompt], cache)
    retired = WindowEncoder.encode_retired_gutter(Gutter.deactivate(old.gutter))
    assert hd(commands) == retired
    assert cache.last_window_gutters == %{65_534 => prompt_gutter}
    refute Map.has_key?(cache.last_window_gutters, 1)

    {commands, cache} = AdapterGUI.encode_windows([], cache)
    assert commands == [WindowEncoder.encode_retired_gutter(Gutter.deactivate(prompt_gutter))]
    assert cache.last_window_gutters == %{}
    assert {[], _cache} = AdapterGUI.encode_windows([], cache)
  end
end
