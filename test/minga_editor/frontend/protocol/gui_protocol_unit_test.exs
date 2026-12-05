defmodule MingaEditor.Frontend.Protocol.GUIProtocolUnitTest do
  @moduledoc """
  BEAM-side encoding tests for GUI protocol commands.
  No Swift harness needed; asserts on binary structure directly.
  """
  use ExUnit.Case, async: true

  alias Minga.Frontend.Adapter.GUI.WindowEncoder
  alias Minga.RenderModel.Window
  alias Minga.RenderModel.Window.IndentGuides
  alias Minga.Protocol.Opcodes
  alias MingaEditor.Frontend.Protocol.GUI, as: ProtocolGUI

  describe "decode_gui_action for gutter fold actions" do
    test "decodes fold toggle at line" do
      assert {:ok, {:fold_toggle_at_line, 7, 91, 42}} ==
               ProtocolGUI.decode_gui_action(0x41, <<7::16, 91::64, 42::32>>)

      assert :error == ProtocolGUI.decode_gui_action(0x41, <<42::32>>)
      assert :error == ProtocolGUI.decode_gui_action(0x41, <<7::16, 42::32>>)
    end
  end

  test "Tasks click, key and contextual menu carry the issued offer without changing row identity" do
    drawer = Opcodes.gui_action_tasks_drawer_action()
    menu = Opcodes.gui_action_act_menu_target()
    offer = 0x1020_3040_5060_7080

    assert {:ok, {:tasks_drawer_action, {:click, "t3", "y"}, {^offer, true}}} =
             ProtocolGUI.decode_gui_action(drawer, <<2, offer::64, 2, "t3", 1, "y">>)

    assert {:ok, {:tasks_drawer_action, {:key, ?a, 4}, {^offer, true}}} =
             ProtocolGUI.decode_gui_action(drawer, <<3, offer::64, ?a::32, 4>>)

    assert {:ok, {:tasks_drawer_action, {:key, ?=, 0}, {^offer, false}}} =
             ProtocolGUI.decode_gui_action(drawer, <<1, offer::64, ?=::32, 0>>)

    assert {:ok, {:act_menu_target, {:task, "t3", ^offer}}} =
             ProtocolGUI.decode_gui_action(menu, <<4, 2::16, "t3", offer::64>>)

    assert :error == ProtocolGUI.decode_gui_action(drawer, <<2, "t3", 1, "y">>)
    assert :error == ProtocolGUI.decode_gui_action(menu, <<4, 2::16, "t3">>)
  end

  test "Tasks menu filter text has its own exact offer and preserves combining characters" do
    action = Opcodes.gui_action_act_menu_action()

    assert {:ok, {:act_menu_filter_text, 42, "y\u0301"}} =
             ProtocolGUI.decode_gui_action(action, <<42::64, 0xFF, 3::32, "y\u0301">>)

    assert :error == ProtocolGUI.decode_gui_action(action, <<42::64, 0xFF, 3::32, "y">>)
    assert :error == ProtocolGUI.decode_gui_action(action, <<42::64, 0xFF, 1::32, 0xFF>>)
  end

  describe "decode_gui_action for which-key clicks" do
    test "decodes a row press with the panel path and the raw key, and a breadcrumb back" do
      press = Opcodes.gui_action_which_key_press()
      back = Opcodes.gui_action_which_key_back()

      assert {:ok, {:which_key_press, "SPC a", ?q, 0}} ==
               ProtocolGUI.decode_gui_action(press, <<5::16, "SPC a", ?q::32, 0::8>>)

      assert {:ok, {:which_key_back, "SPC"}} ==
               ProtocolGUI.decode_gui_action(back, <<3::16, "SPC">>)

      assert :error == ProtocolGUI.decode_gui_action(press, <<5::16, "SPC a", ?q::32>>)
      assert :error == ProtocolGUI.decode_gui_action(back, <<9::16, "SPC">>)
    end
  end

  describe "decode_gui_action for accessibility pane focus" do
    test "decodes an exact window identifier" do
      assert {:ok, {:focus_window, 513, 9_223_372_036_854_775_000}} ==
               ProtocolGUI.decode_gui_action(0x64, <<513::16, 9_223_372_036_854_775_000::64>>)

      assert :error == ProtocolGUI.decode_gui_action(0x64, <<2>>)
      assert :error == ProtocolGUI.decode_gui_action(0x64, <<0::16, 1::64, 1>>)
    end
  end

  test "scroll targets the observed window generation rather than the active window" do
    assert {:ok, {:scroll_to_line, 7, 91, 42}} ==
             ProtocolGUI.decode_gui_action(0x2F, <<7::16, 91::64, 42::32>>)

    assert :error == ProtocolGUI.decode_gui_action(0x2F, <<42::32>>)
  end

  describe "decode_gui_action for semantic item activation" do
    test "decodes exact source identity for each local presentation surface" do
      opcode = Minga.Protocol.Opcodes.gui_action_semantic_item_activate()

      assert {:ok,
              %MingaEditor.Target{
                surface: :completion,
                intent: :accept,
                generation: 7,
                item_id: "completion-2"
              }} ==
               ProtocolGUI.decode_gui_action(opcode, <<1, 1, 7::32, 12::16, "completion-2">>)

      assert {:ok,
              %MingaEditor.Target{
                surface: :picker,
                intent: :activate_item,
                generation: 8,
                item_id: <<42::32>>
              }} ==
               ProtocolGUI.decode_gui_action(opcode, <<2, 1, 8::32, 4::16, 42::32>>)

      assert {:ok,
              %MingaEditor.Target{
                surface: :file_tree,
                intent: :rename,
                generation: 9,
                item_id: "row-id"
              }} ==
               ProtocolGUI.decode_gui_action(opcode, <<3, 5, 9::32, 6::16, "row-id">>)

      for {surface, intent, name, operation, id} <- [
            {3, 7, :file_tree, :new_file, ""},
            {3, 8, :file_tree, :new_folder, "parent-id"},
            {4, 1, :command_completion, :accept, "write"},
            {5, 1, :timeline, :navigate, "entry-id"},
            {5, 2, :timeline, :review_file, "selected.ex"},
            {6, 1, :review, :back_to_chat, "r1.é:source"},
            {6, 2, :review, :review_file, "r1.é:source"},
            {6, 3, :review, :keep_mine, "r1.é:conflict"},
            {6, 4, :review, :use_agent_version, "r1.é:conflict"}
          ] do
        assert {:ok,
                %MingaEditor.Target{surface: name, intent: operation, generation: 10, item_id: id}} ==
                 ProtocolGUI.decode_gui_action(
                   opcode,
                   <<surface, intent, 10::32, byte_size(id)::16, id::binary>>
                 )
      end
    end

    test "rejects unknown surface or intent and malformed identity payloads" do
      opcode = Minga.Protocol.Opcodes.gui_action_semantic_item_activate()

      assert :error == ProtocolGUI.decode_gui_action(opcode, <<9, 1, 7::32, 1::16, "x">>)
      assert :error == ProtocolGUI.decode_gui_action(opcode, <<1, 9, 7::32, 1::16, "x">>)
      assert :error == ProtocolGUI.decode_gui_action(opcode, <<1, 1, 7::32, 4::16, "x">>)
      assert :error == ProtocolGUI.decode_gui_action(opcode, <<2, 2, 8::32, 4::16, 42::32>>)
      assert :error == ProtocolGUI.decode_gui_action(opcode, <<6, 5, 7::32, 1::16, "x">>)
      assert :error == ProtocolGUI.decode_gui_action(opcode, <<6, 1, 7::32, 4::16, "x">>)
    end
  end

  test "opening and choosing a picker Act menu use different exact identities" do
    target = Opcodes.gui_action_act_menu_target()
    action = Opcodes.gui_action_act_menu_action()

    assert {:ok, {:act_menu_target, {:picker, 8, 42}}} ==
             ProtocolGUI.decode_gui_action(target, <<0, 8::32, 42::32>>)

    assert {:ok, {:act_menu_action, 0x100000008, 42}} ==
             ProtocolGUI.decode_gui_action(action, <<0x100000008::64, 42::16>>)

    assert {:ok, {:act_menu_action, 0x100000008, 42, false}} ==
             ProtocolGUI.decode_gui_action(action, <<0x100000008::64, 42::16, 0>>)

    assert {:ok, {:act_menu_key, 0x100000008, ?y, 0, true}} ==
             ProtocolGUI.decode_gui_action(action, <<0x100000008::64, ?y::32, 0, 1>>)

    assert :error == ProtocolGUI.decode_gui_action(action, <<0x100000008::64, ?y::32, 0, 2>>)

    assert {:ok, {:act_menu_filter_text, 0x100000008, "y"}} ==
             ProtocolGUI.decode_gui_action(action, <<0x100000008::64, 0xFF, 1::32, "y">>)
  end

  test "retired index-targeted and unused actions reject their former payloads" do
    for {opcode, payload} <- [
          {0x03, <<2::16>>},
          {0x04, <<2::16>>},
          {0x05, <<6, "item-3">>},
          {0x06, <<2>>},
          {0x09, <<2>>},
          {0x0D, <<2::16>>},
          {0x0E, <<2::16>>},
          {0x17, <<2::16>>},
          {0x30, <<2::16>>},
          {0x31, <<2::16>>},
          {0x32, <<2::16>>},
          {0x33, <<2::16, 3::16>>},
          {0x3D, <<2::16>>},
          {0x4F, <<2::16>>}
        ] do
      assert :error == ProtocolGUI.decode_gui_action(opcode, payload)
      assert :error == ProtocolGUI.decode_gui_action(opcode, <<>>)
    end
  end

  describe "decode_gui_action for retired tool manager actions" do
    test "rejects old native panel action slots" do
      assert :error == ProtocolGUI.decode_gui_action(0x11, <<0::16>>)
      assert :error == ProtocolGUI.decode_gui_action(0x12, <<7::16, "oldtool">>)
      assert :error == ProtocolGUI.decode_gui_action(0x13, <<7::16, "oldtool">>)
      assert :error == ProtocolGUI.decode_gui_action(0x14, <<>>)
    end
  end

  describe "decode_gui_action for agent chat pin intents (#2654)" do
    test "decodes the two no-payload pin intents" do
      assert {:ok, :chat_scrolled_away_from_bottom} ==
               ProtocolGUI.decode_gui_action(0x5C, <<>>)

      assert {:ok, :chat_returned_to_bottom} ==
               ProtocolGUI.decode_gui_action(0x5D, <<>>)
    end

    test "rejects unexpected payload bytes" do
      assert :error == ProtocolGUI.decode_gui_action(0x5C, <<1>>)
      assert :error == ProtocolGUI.decode_gui_action(0x5D, <<1>>)
    end
  end

  describe "decode_gui_action for power and thermal state" do
    test "decodes low power and thermal tiers" do
      assert {:ok, {:power_thermal_state, false, :nominal}} ==
               ProtocolGUI.decode_gui_action(0x47, <<0, 0>>)

      assert {:ok, {:power_thermal_state, true, :fair}} ==
               ProtocolGUI.decode_gui_action(0x47, <<1, 1>>)

      assert {:ok, {:power_thermal_state, true, :serious}} ==
               ProtocolGUI.decode_gui_action(0x47, <<1, 2>>)

      assert {:ok, {:power_thermal_state, true, :critical}} ==
               ProtocolGUI.decode_gui_action(0x47, <<1, 3>>)
    end

    test "rejects invalid low power byte and preserves unknown thermal byte" do
      assert :error == ProtocolGUI.decode_gui_action(0x47, <<2, 0>>)

      assert {:ok, {:power_thermal_state, false, {:unknown, 255}}} ==
               ProtocolGUI.decode_gui_action(0x47, <<0, 255>>)
    end

    test "rejects malformed payloads" do
      assert :error == ProtocolGUI.decode_gui_action(0x47, <<0>>)
      assert :error == ProtocolGUI.decode_gui_action(0x47, <<0, 1, 2>>)
    end
  end

  describe "decode_gui_action for system_will_unmount" do
    test "decodes the unmounting volume path from a string16 payload" do
      path = "/Volumes/USB"
      payload = <<byte_size(path)::16, path::binary>>

      assert {:ok, {:system_will_unmount, ^path}} =
               ProtocolGUI.decode_gui_action(0x5A, payload)
    end

    test "rejects a payload whose declared length does not match" do
      assert :error == ProtocolGUI.decode_gui_action(0x5A, <<99::16, "short"::binary>>)
    end
  end

  test "a frontend using the retired activity rail cannot activate a sidebar" do
    payload = <<3::16, "git", 3::16, "git", 8::16, "activate">>
    assert :error == ProtocolGUI.decode_gui_action(0x57, payload)
  end

  describe "decode_gui_action for observatory inspection" do
    test "decodes selected process PID" do
      pid = "#PID<0.123.0>"

      assert {:ok, {:observatory_inspect, pid}} ==
               ProtocolGUI.decode_gui_action(0x4D, <<byte_size(pid)::16, pid::binary>>)
    end

    test "rejects malformed selected process PID payload" do
      assert :error == ProtocolGUI.decode_gui_action(0x4D, <<0, 20, "short">>)
    end
  end

  describe "decode_gui_action for float popup dismiss" do
    test "decodes an empty-payload float_popup_dismiss" do
      opcode = Minga.Protocol.Opcodes.gui_action_float_popup_dismiss()
      assert {:ok, :float_popup_dismiss} == ProtocolGUI.decode_gui_action(opcode, <<>>)
    end

    test "rejects a float_popup_dismiss carrying a payload" do
      opcode = Minga.Protocol.Opcodes.gui_action_float_popup_dismiss()
      assert :error == ProtocolGUI.decode_gui_action(opcode, <<1>>)
    end
  end

  describe "decode_gui_action for context menu actions" do
    test "decodes scoped hover activation and refuses legacy and invalid offer identities" do
      assert {:ok, {:hover_open_action, 42, :open}} ==
               ProtocolGUI.decode_gui_action(0x3F, <<42::64, 0::16>>)

      assert {:ok, {:hover_open_action, 42, :actions}} ==
               ProtocolGUI.decode_gui_action(0x3F, <<42::64, 1::16>>)

      assert {:ok, {:hover_open_action, 42, {:link, 5}}} ==
               ProtocolGUI.decode_gui_action(0x3F, <<42::64, 5::16>>)

      assert :error == ProtocolGUI.decode_gui_action(0x3F, <<>>)
      assert :error == ProtocolGUI.decode_gui_action(0x3F, <<0::64, 0::16>>)
    end

    test "decodes only complete, nonzero hover focus offers on the focus action" do
      offer = <<42::64>>
      assert {:ok, {:hover_focus, 42}} == ProtocolGUI.decode_gui_action(0x7E, offer)

      for size <- 0..7 do
        assert :error == ProtocolGUI.decode_gui_action(0x7E, binary_part(offer, 0, size))
      end

      assert :error == ProtocolGUI.decode_gui_action(0x7E, <<0::64>>)
      assert :error == ProtocolGUI.decode_gui_action(0x7E, <<offer::binary, 0>>)
      assert :error == ProtocolGUI.decode_gui_action(0x7E, <<offer::binary, 0::16>>)
      assert :error == ProtocolGUI.decode_gui_action(0x3F, offer)
      assert :error == ProtocolGUI.decode_gui_action(0x3F, <<offer::binary, 0>>)
    end
  end

  # ── Clipboard write (forward-compatible 0x90+ format) ──────────────────

  describe "encode_clipboard_write/2" do
    test "encodes general pasteboard write with length prefix" do
      binary = ProtocolGUI.encode_clipboard_write("hello")

      # Format: opcode(1) + payload_length(4) + target(1) + text_len(4) + text
      assert <<0x90, payload_len::32, 0::8, text_len::32, text::binary>> = binary
      assert text == "hello"
      assert text_len == 5
      assert payload_len == 1 + 4 + 5
    end

    test "encodes find pasteboard write" do
      binary = ProtocolGUI.encode_clipboard_write("search", :find)

      assert <<0x90, _payload_len::32, 1::8, text_len::32, text::binary>> = binary
      assert text == "search"
      assert text_len == 6
    end

    test "encodes empty text" do
      binary = ProtocolGUI.encode_clipboard_write("")

      assert <<0x90, payload_len::32, 0::8, 0::32>> = binary
      assert payload_len == 5
    end

    test "encodes unicode text" do
      binary = ProtocolGUI.encode_clipboard_write("日本語")

      assert <<0x90, _payload_len::32, 0::8, text_len::32, text::binary>> = binary
      assert text == "日本語"
      assert text_len == byte_size("日本語")
    end

    test "forward-compatible: starts with 0x90 and length prefix is skippable" do
      binary = ProtocolGUI.encode_clipboard_write("test")

      # Verify a decoder that doesn't know 0x90 can still skip it:
      # read opcode (1 byte), read payload_len (4 bytes), skip payload_len bytes
      <<0x90, payload_len::32, _payload::binary-size(payload_len)>> = binary
    end

    test "encodes 65,536 UTF-8 bytes without truncation" do
      text = String.duplicate("x", 65_536)

      assert <<0x90, payload_len::32, 0::8, text_len::32, ^text::binary>> =
               ProtocolGUI.encode_clipboard_write(text)

      assert text_len == 65_536
      assert payload_len == 65_541
    end
  end

  # ── Find Pasteboard gui_action decode ────────────────────────────────────

  describe "decode_gui_action for find_pasteboard_search" do
    test "decodes forward search" do
      text = "hello"
      payload = <<0::8, byte_size(text)::16, text::binary>>

      assert {:ok, {:find_pasteboard_search, "hello", 0}} ==
               ProtocolGUI.decode_gui_action(0x24, payload)
    end

    test "decodes backward search" do
      text = "world"
      payload = <<1::8, byte_size(text)::16, text::binary>>

      assert {:ok, {:find_pasteboard_search, "world", 1}} ==
               ProtocolGUI.decode_gui_action(0x24, payload)
    end
  end

  describe "WindowEncoder indent guide encoding" do
    test "encodes guides with correct opcode, window_id, and columns" do
      data = %{
        window_id: 1,
        tab_width: 2,
        active_guide_col: 4,
        guide_cols: [2, 4],
        line_indent_levels: [1, 2, 2, 1, 0]
      }

      binary = encode_indent_guides(data)

      <<0x91, payload_len::16, win_id::16, tw::8, active_col::16, count::8, rest::binary>> =
        binary

      assert win_id == 1
      assert tw == 2
      assert active_col == 4
      assert count == 2
      # 6 (header) + 2*2 (guide cols) + 2 (line_count) + 5 (levels)
      assert payload_len == 6 + 2 * 2 + 2 + 5

      <<col1::16, col2::16, line_count::16, levels::binary>> = rest
      assert col1 == 2
      assert col2 == 4
      assert line_count == 5
      assert levels == <<1, 2, 2, 1, 0>>
    end

    test "encodes empty guide list" do
      binary =
        encode_indent_guides(%{
          window_id: 3,
          tab_width: 0,
          active_guide_col: 0xFFFF,
          guide_cols: [],
          line_indent_levels: []
        })

      <<0x91, payload_len::16, win_id::16, _tw::8, active_col::16, count::8>> = binary

      assert win_id == 3
      assert active_col == 0xFFFF
      assert count == 0
      assert payload_len == 6
    end

    test "guide columns round-trip through binary encoding" do
      cols = [4, 8, 12, 16]

      data = %{
        window_id: 2,
        tab_width: 4,
        active_guide_col: 8,
        guide_cols: cols,
        line_indent_levels: [2, 4, 4, 3, 1]
      }

      binary = encode_indent_guides(data)

      <<0x91, _len::16, _win::16, _tw::8, _active::16, count::8, rest::binary>> = binary

      col_bytes_len = count * 2
      <<col_data::binary-size(^col_bytes_len), line_count::16, levels::binary>> = rest

      decoded_cols =
        for <<col::16 <- col_data>>, do: col

      assert count == 4
      assert decoded_cols == cols
      assert line_count == 5
      assert levels == <<2, 4, 4, 3, 1>>
    end

    test "indent levels above 255 are rejected instead of clamped to fit uint8 wire format" do
      data = %{
        window_id: 1,
        tab_width: 2,
        active_guide_col: 0xFFFF,
        guide_cols: [2],
        line_indent_levels: [300, 0, 256, 255]
      }

      error =
        assert_raise Minga.Frontend.Adapter.GUI.EncodingError, fn ->
          encode_indent_guides(data)
        end

      assert %{
               command: :gui_indent_guides,
               field: :indent_level,
               actual: 300,
               min: 0,
               max: 255
             } = error
    end
  end

  defp encode_indent_guides(data) do
    model = %Window{
      window_id: data.window_id,
      content_kind: :buffer,
      rect: {0, 0, 1, 1},
      rows: [],
      cursor_row: 0,
      cursor_col: 0,
      cursor_shape: :block,
      indent_guides: %IndentGuides{
        window_id: data.window_id,
        tab_width: data.tab_width,
        active_guide_col: data.active_guide_col,
        guide_cols: data.guide_cols,
        line_indent_levels: data.line_indent_levels
      }
    }

    Enum.find(WindowEncoder.encode(model), fn <<opcode::8, _rest::binary>> -> opcode == 0x91 end)
  end
end
