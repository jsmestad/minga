defmodule Minga.Frontend.Adapter.GUITest do
  use ExUnit.Case, async: true

  alias Minga.Frontend.Adapter.GUI
  alias Minga.Frontend.Adapter.GUI.Caches
  alias Minga.Frontend.Adapter.GUI.WindowEncoder
  alias Minga.RenderModel
  alias Minga.RenderModel.Cursor
  alias Minga.RenderModel.UI.GutterSeparator
  alias Minga.RenderModel.UI.Theme
  alias Minga.RenderModel.Window
  alias Minga.RenderModel.Window.GutterMetrics
  alias Minga.RenderModel.Window.PaneGeometry
  alias Minga.RenderModel.Window.Row
  alias Minga.RenderModel.Window.RowDelta
  alias Minga.RenderModel.Window.RowSplice
  alias Minga.RenderModel.Window.Viewport
  alias Minga.Test.GUIWindowDecoder

  describe "encode/2" do
    test "encodes one render model into ordered metal and chrome command groups" do
      window = %Window{
        window_id: 1,
        content_kind: :buffer,
        rect: {0, 0, 80, 20},
        rows: [],
        cursor_row: 0,
        cursor_col: 0,
        cursor_shape: :block
      }

      ui = %RenderModel.UI{
        theme: %Theme{name: :test, color_slots: [{0x01, 0xFF0000}]},
        gutter_separator: %GutterSeparator{col: 4, color_rgb: 0x333333}
      }

      model = RenderModel.new([window], ui, Cursor.new(0, 0, :block), "Minga", 0x101010)
      encoded = GUI.encode(model, Caches.new())

      assert Enum.map(encoded.metal_commands, &opcode/1) == [
               WindowEncoder.opcode(),
               Minga.Protocol.Opcodes.gui_gutter_sep()
             ]

      assert Enum.map(encoded.chrome_commands, &opcode/1) == [Minga.Protocol.Opcodes.gui_theme()]
      assert encoded.metrics.window.row_bytes > 0
      assert encoded.metrics.metal_ui_bytes > 0
      assert encoded.metrics.chrome_bytes > 0
      refute Map.has_key?(Map.from_struct(encoded.caches), :last_window_fps)
      assert encoded.caches.last_window_content_fps[1] != nil
      assert encoded.caches.last_window_overlay_fps[1] != nil
      assert encoded.caches.last_gutter_separator_fp != nil
      assert encoded.caches.last_theme_fp != nil
    end

    test "sends overlay delta when only cursor fields change" do
      window = %Window{
        window_id: 1,
        content_kind: :buffer,
        rect: {0, 0, 80, 20},
        rows: [],
        cursor_row: 0,
        cursor_col: 0,
        cursor_shape: :block,
        content_epoch: 7,
        full_refresh: false
      }

      model = RenderModel.new([window], %RenderModel.UI{}, Cursor.new(0, 0, :block))
      first = GUI.encode(model, Caches.new())

      moved = %Window{
        window_id: 1,
        content_kind: :buffer,
        rect: {0, 0, 80, 20},
        rows: [],
        cursor_row: 1,
        cursor_col: 4,
        cursor_shape: :beam,
        content_epoch: 7,
        full_refresh: false
      }

      moved_model = RenderModel.new([moved], %RenderModel.UI{}, Cursor.new(1, 4, :beam))
      second = GUI.encode(moved_model, first.caches)

      assert Enum.map(first.metal_commands, &opcode/1) == [WindowEncoder.opcode()]

      assert Enum.map(second.metal_commands, &opcode/1) == [
               Minga.Protocol.Opcodes.gui_window_overlay_delta()
             ]
    end

    test "sends overlay keepalive for unchanged retained windows without metadata" do
      window = %Window{
        window_id: 1,
        content_kind: :buffer,
        rect: {0, 0, 80, 20},
        rows: [],
        cursor_row: 0,
        cursor_col: 0,
        cursor_shape: :block,
        content_epoch: 7,
        full_refresh: false
      }

      model = RenderModel.new([window], %RenderModel.UI{}, Cursor.new(0, 0, :block))
      first = GUI.encode(model, Caches.new())
      second = GUI.encode(model, first.caches)

      assert Enum.map(second.metal_commands, &opcode/1) == [
               Minga.Protocol.Opcodes.gui_window_overlay_delta()
             ]
    end

    test "focus-only identity updates never schedule a store reload in either row mode" do
      rows = [row(0, "same text", 1)]
      {:ok, no_splices} = RowDelta.new(1, 1, [])

      for window <- [window(rows), resident_window(rows)] do
        window = %{window | file_identity: split_identity()}

        %{metal_commands: [<<0x80, _::binary>>], caches: caches} =
          GUI.encode(render_model(window), Caches.new())

        caches = Caches.acknowledge_pending_window_deltas(caches)
        focused = %{window | file_identity: %{window.file_identity | focused: true}}

        focused =
          if focused.row_store_mode == :windowed,
            do: focused,
            else: %{focused | rows: [], row_delta: no_splices}

        %{metal_commands: [<<0xA2, _count, sections::binary>>], caches: first} =
          GUI.encode(render_model(focused), caches)

        assert <<7, _::binary>> = section_payload(sections, 0x0E)
        assert <<1::32, 1::32, 0::32>> = section_payload(sections, 0x0B)

        # An unacknowledged label update may be superseded; resend the current label,
        # not the document. Acknowledging it admits ordinary A0 keepalives again.
        %{metal_commands: [<<0xA2, _count, ^sections::binary>>], caches: second} =
          GUI.encode(render_model(focused), first)

        caches = Caches.acknowledge_pending_window_deltas(second)

        assert %{metal_commands: [<<0xA0, _::binary>>]} =
                 GUI.encode(render_model(focused), caches)

        cleared = %{focused | file_identity: nil}

        assert %{metal_commands: [<<0xA2, _count, clear_sections::binary>>]} =
                 GUI.encode(render_model(cleared), caches)

        assert <<0, 0::16, 0::16, 0::16>> = section_payload(clear_sections, 0x0E)
      end
    end

    test "a Review-only change is a row-free delta and its clear is explicit until acknowledged" do
      window = %{window([row(0, "same file", 1)]) | file_identity: split_identity()}
      first = GUI.encode(render_model(window), Caches.new())
      caches = Caches.acknowledge_pending_window_deltas(first.caches)
      path = "/project/lib/Ω.ex"
      source = %{path: path, ordinal: 2, total: 3}
      frame = %{title: "Review", footer: "y Keep  n Reject", keys: "y n", focused: true}
      shown = %{window | review_source: source, review_frame: frame}

      assert %{metal_commands: [<<0xA2, _, payload::binary>>], caches: caches} =
               GUI.encode(render_model(shown), caches)

      assert <<1::32, 1::32, 0::32>> = section_payload(payload, 0x0B)
      assert <<2::32, 3::32, size::16, ^path::binary>> = section_payload(payload, 0x0F)
      assert size == byte_size(path)
      assert <<3, 6::16, "Review", _::binary>> = section_payload(payload, 0x10)

      assert %{metal_commands: [<<0xA2, _, cleared::binary>>], caches: pending} =
               GUI.encode(render_model(window), caches)

      assert <<0::80>> = section_payload(cleared, 0x0F)
      assert <<0::56>> = section_payload(cleared, 0x10)

      assert %{metal_commands: [<<0xA2, _, ^cleared::binary>>]} =
               GUI.encode(render_model(window), pending)

      assert %{metal_commands: [<<0xA0, _::binary>>]} =
               GUI.encode(render_model(window), Caches.acknowledge_pending_window_deltas(pending))
    end

    test "A1 updates a changed identity and omits it once acknowledged" do
      row0 = row(0, "zero", 1)
      row1 = row(1, "one", 2)
      row2 = row(2, "two", 3)
      window = %{window([row0]) | file_identity: split_identity()}
      first = GUI.encode(render_model(window), Caches.new())
      caches = Caches.acknowledge_pending_window_deltas(first.caches)

      focused = %{
        window
        | rows: [row0, row1],
          file_identity: %{window.file_identity | focused: true}
      }

      assert %{metal_commands: [<<0xA1, _count, sections::binary>>], caches: caches} =
               GUI.encode(render_model(focused), caches)

      assert <<7, _::binary>> = section_payload(sections, 0x0E)
      caches = Caches.acknowledge_pending_window_deltas(caches)

      assert %{metal_commands: [<<0xA1, _count, sections::binary>>]} =
               GUI.encode(render_model(%{focused | rows: [row1, row2]}), caches)

      assert section_payload(sections, 0x0E) == nil
    end

    test "sends viewport delta when row order changes without mutating retained rows" do
      row0 = %Row{
        row_id: Row.stable_id(:normal, 0),
        row_type: :normal,
        buf_line: 0,
        text: "zero",
        spans: [],
        content_hash: 1
      }

      row1 = %Row{
        row_id: Row.stable_id(:normal, 1),
        row_type: :normal,
        buf_line: 1,
        text: "one",
        spans: [],
        content_hash: 2
      }

      row2 = %Row{
        row_id: Row.stable_id(:normal, 2),
        row_type: :normal,
        buf_line: 2,
        text: "two",
        spans: [],
        content_hash: 3
      }

      window = %Window{
        window_id: 1,
        content_kind: :buffer,
        rect: {0, 0, 80, 20},
        rows: [row0, row1],
        cursor_row: 0,
        cursor_col: 0,
        cursor_shape: :block,
        content_epoch: 1,
        full_refresh: false
      }

      first =
        GUI.encode(
          RenderModel.new([window], %RenderModel.UI{}, Cursor.new(0, 0, :block)),
          Caches.new()
        )

      scrolled = %{window | rows: [row1, row2], cursor_row: 1}

      second =
        GUI.encode(
          RenderModel.new([scrolled], %RenderModel.UI{}, Cursor.new(1, 0, :block)),
          first.caches
        )

      recovery =
        GUI.encode(
          RenderModel.new([scrolled], %RenderModel.UI{}, Cursor.new(1, 0, :block)),
          second.caches
        )

      assert Enum.map(second.metal_commands, &opcode/1) == [
               Minga.Protocol.Opcodes.gui_window_viewport_delta()
             ]

      assert Enum.map(recovery.metal_commands, &opcode/1) == [WindowEncoder.opcode()]
    end

    test "sends rows delta after an overlay delta when rows change, then schedules full recovery" do
      old_row = %Row{
        row_id: Row.stable_id(:normal, 0),
        row_type: :normal,
        buf_line: 0,
        text: "old",
        spans: [],
        content_hash: 1
      }

      window = %Window{
        window_id: 1,
        content_kind: :buffer,
        rect: {0, 0, 80, 20},
        rows: [old_row],
        cursor_row: 0,
        cursor_col: 0,
        cursor_shape: :block,
        content_epoch: 1,
        full_refresh: false
      }

      first =
        GUI.encode(
          RenderModel.new([window], %RenderModel.UI{}, Cursor.new(0, 0, :block)),
          Caches.new()
        )

      moved = %{window | cursor_col: 1}

      second =
        GUI.encode(
          RenderModel.new([moved], %RenderModel.UI{}, Cursor.new(0, 1, :block)),
          first.caches
        )

      new_row = %{old_row | text: "new", content_hash: 2}
      changed = %{moved | rows: [new_row]}

      third =
        GUI.encode(
          RenderModel.new([changed], %RenderModel.UI{}, Cursor.new(0, 1, :block)),
          second.caches
        )

      recovery =
        GUI.encode(
          RenderModel.new([changed], %RenderModel.UI{}, Cursor.new(0, 1, :block)),
          third.caches
        )

      assert Enum.map(second.metal_commands, &opcode/1) == [
               Minga.Protocol.Opcodes.gui_window_overlay_delta()
             ]

      assert Enum.map(third.metal_commands, &opcode/1) == [
               Minga.Protocol.Opcodes.gui_window_rows_delta()
             ]

      assert Enum.map(recovery.metal_commands, &opcode/1) == [WindowEncoder.opcode()]
      decoded = recovery.metal_commands |> hd() |> GUIWindowDecoder.decode()
      assert decoded.rows |> hd() |> Map.fetch!(:text) == "new"
    end

    test "whole-frame acknowledgements keep consecutive row edits incremental" do
      original = row(0, "original", 1)
      window = window([original])

      full = GUI.encode(render_model(window), Caches.new())
      caches = Caches.acknowledge_pending_window_deltas(full.caches)

      first_edit = %{original | text: "first edit", content_hash: 2}
      first_delta = GUI.encode(render_model(%{window | rows: [first_edit]}), caches)
      caches = Caches.acknowledge_pending_window_deltas(first_delta.caches)

      second_edit = %{first_edit | text: "second edit", content_hash: 3}
      second_delta = GUI.encode(render_model(%{window | rows: [second_edit]}), caches)

      assert Enum.map(full.metal_commands, &opcode/1) == [WindowEncoder.opcode()]

      assert Enum.map(first_delta.metal_commands, &opcode/1) == [
               Minga.Protocol.Opcodes.gui_window_rows_delta()
             ]

      assert Enum.map(second_delta.metal_commands, &opcode/1) == [
               Minga.Protocol.Opcodes.gui_window_rows_delta()
             ]
    end

    test "publishes new scroll authority even when a wrapped pane stays at the same anchor" do
      window = wrapped_window(row(0, "still here", 1))

      initial = GUI.encode(render_model(window), Caches.new())
      caches = Caches.acknowledge_pending_window_deltas(initial.caches)
      assert {:ok, empty_splices} = RowDelta.new(1, 1, [])
      jumped = %{window | scroll_seq: 1, row_delta: empty_splices}

      assert %{metal_commands: [<<0xA2, _count, sections::binary>>]} =
               GUI.encode(render_model(jumped), caches)

      assert <<_::binary-size(35), 1::32, 0::32, 0::16>> = section_payload(sections, 0x0A)
    end

    test "emits the splice for a render-equivalent resident replacement" do
      row = row(0, "  ", 1)
      window = wrapped_window(row)
      initial = GUI.encode(render_model(window), Caches.new())
      caches = Caches.acknowledge_pending_window_deltas(initial.caches)

      assert {:ok, splices} = RowDelta.new(1, 1, [RowSplice.new(0, 1, [row])])
      replaced = %{window | row_delta: splices}

      assert %{metal_commands: [<<0xA2, _count, sections::binary>>]} =
               GUI.encode(render_model(replaced), caches)

      assert <<1::32, 1::32, 1::32, 0::32, 1::32, 1::32, _::binary>> =
               section_payload(sections, 0x0B)
    end

    test "a frame whose only change is the hidden rows sends an A2 that carries them, and none when they clear" do
      window = resident_window([row(0, "zero", 1), row(1, "one", 2), row(2, "two", 3)])
      {:ok, no_splices} = RowDelta.new(3, 3, [])

      initial = GUI.encode(render_model(window), Caches.new())
      caches = Caches.acknowledge_pending_window_deltas(initial.caches)

      # Control: the same rows and the same (empty) list send no row-carrying frame.
      steady = GUI.encode(render_model(%{window | row_delta: no_splices}), caches)
      caches = Caches.acknowledge_pending_window_deltas(steady.caches)

      refute Enum.any?(steady.metal_commands, &(opcode(&1) in [0x80, 0xA1, 0xA2]))

      hidden = %{window | row_delta: no_splices, hidden_ranges: [{1, 1}]}

      assert %{metal_commands: [<<0xA2, _count, sections::binary>>], caches: caches} =
               GUI.encode(render_model(hidden), caches)

      assert section_payload(sections, 0x0D) == <<1::32, 1::32, 1::32>>
      assert <<3::32, 3::32, 0::32>> = section_payload(sections, 0x0B)

      caches = Caches.acknowledge_pending_window_deltas(caches)
      shown = %{hidden | hidden_ranges: []}

      assert %{metal_commands: [<<0xA2, _count, sections::binary>>]} =
               GUI.encode(render_model(shown), caches)

      assert section_payload(sections, 0x0D) == nil
    end

    test "acknowledged viewport delta keeps unchanged and changed windows incremental" do
      row0 = row(0, "zero", 1)
      row1 = row(1, "one", 2)
      row2 = row(2, "two", 3)
      window = window([row0, row1])

      full = GUI.encode(render_model(window), Caches.new())
      caches = Caches.acknowledge_pending_window_deltas(full.caches)

      scrolled = %{window | rows: [row1, row2], cursor_row: 1}
      viewport_delta = GUI.encode(render_model(scrolled), caches)
      caches = Caches.acknowledge_pending_window_deltas(viewport_delta.caches)

      unchanged = GUI.encode(render_model(scrolled), caches)
      caches = Caches.acknowledge_pending_window_deltas(unchanged.caches)

      changed_row = %{row2 | text: "changed", content_hash: 4}
      changed = GUI.encode(render_model(%{scrolled | rows: [row1, changed_row]}), caches)

      assert Enum.map(viewport_delta.metal_commands, &opcode/1) == [
               Minga.Protocol.Opcodes.gui_window_viewport_delta()
             ]

      refute WindowEncoder.opcode() in Enum.map(unchanged.metal_commands, &opcode/1)

      assert Enum.map(changed.metal_commands, &opcode/1) == [
               Minga.Protocol.Opcodes.gui_window_rows_delta()
             ]
    end
  end

  describe "encode_ui/2" do
    test "returns empty commands and unchanged caches for nil theme" do
      ui = %RenderModel.UI{theme: nil}
      caches = Caches.new()

      assert {[], ^caches} = GUI.encode_ui(ui, caches)
    end

    test "encodes theme when present" do
      model = %Theme{
        name: :test,
        color_slots: [{0x01, 0xFF0000}]
      }

      ui = %RenderModel.UI{theme: model}
      caches = Caches.new()

      assert {[cmd], updated_caches} = GUI.encode_ui(ui, caches)
      assert is_binary(cmd)
      assert <<0x74, _rest::binary>> = cmd
      assert updated_caches.last_theme_fp != nil
    end

    test "skips theme on second call with unchanged model" do
      model = %Theme{
        name: :test,
        color_slots: [{0x01, 0xFF0000}]
      }

      ui = %RenderModel.UI{theme: model}
      caches = Caches.new()

      {[_cmd], caches} = GUI.encode_ui(ui, caches)
      {cmds, _caches} = GUI.encode_ui(ui, caches)

      assert cmds == []
    end
  end

  defp opcode(<<opcode, _rest::binary>>), do: opcode

  defp section_payload(<<id, size::32, payload::binary-size(size), _::binary>>, id), do: payload

  defp section_payload(<<_id, size::32, _::binary-size(size), rest::binary>>, id),
    do: section_payload(rest, id)

  defp section_payload(<<>>, _id), do: nil

  defp resident_window(rows) do
    %{
      wrapped_window(hd(rows))
      | rows: rows,
        wrapped: false,
        row_store_mode: {:resident, length(rows)}
    }
  end

  defp wrapped_window(row) do
    rect = {0, 0, 80, 20}

    geometry = %PaneGeometry{
      window_id: 1,
      total_rect: rect,
      content_rect: rect,
      text_rect: rect,
      gutter_rect: {0, 0, 0, 20},
      clip_rect: rect,
      viewport: %Viewport{top: 0, left: 0, rows: 20, cols: 80, total_lines: 1},
      gutter_metrics: %GutterMetrics{line_number_width: 0, sign_col_width: 0},
      hit_regions: []
    }

    %{window([row]) | geometry: geometry, wrapped: true, row_store_mode: {:resident, 1}}
  end

  defp render_model(window),
    do: RenderModel.new([window], %RenderModel.UI{}, Cursor.new(0, 0, :block))

  defp split_identity do
    %{
      basename: "index.ex",
      directory: "apps/api/lib",
      qualifier: "api/lib",
      focused: false,
      modified: true,
      label_visible: true
    }
  end

  defp window(rows) do
    %Window{
      window_id: 1,
      content_kind: :buffer,
      rect: {0, 0, 80, 20},
      rows: rows,
      cursor_row: 0,
      cursor_col: 0,
      cursor_shape: :block,
      content_epoch: 1,
      full_refresh: false
    }
  end

  defp row(line, text, hash) do
    %Row{
      row_id: Row.stable_id(:normal, line),
      row_type: :normal,
      buf_line: line,
      text: text,
      spans: [],
      content_hash: hash
    }
  end
end
