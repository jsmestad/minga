defmodule Minga.Frontend.Adapter.GUI.PickerEncoderTest do
  use ExUnit.Case, async: true

  alias Minga.Frontend.Adapter.GUI.Caches
  alias Minga.Protocol.EncodingError
  alias Minga.Frontend.Adapter.GUI.PickerEncoder
  alias Minga.RenderModel.UI.EmptyList
  alias Minga.RenderModel.UI.Picker

  @op_gui_picker Minga.Protocol.Opcodes.gui_picker()
  @op_gui_picker_preview Minga.Protocol.Opcodes.gui_picker_preview()
  @op_gui_picker_selection Minga.Protocol.Opcodes.gui_picker_selection()

  describe "encode/2" do
    test "encodes closed picker and hidden preview" do
      {cmd, _caches} = PickerEncoder.encode(%Picker{}, Caches.new())

      assert cmd == <<@op_gui_picker, 0::8, @op_gui_picker_preview, 0::8>>
    end

    # Byte-exactness against the schema-generated codec is proven by the
    # cross-language golden tests (test/support/protocol_golden.ex +
    # go/tui/internal/protocol/golden_cross_lang_test.go), which replaced the
    # former hand-written ProtocolGUI.encode_gui_picker parity oracle for this
    # family. The case below decodes the production wire format and asserts on
    # every section's decoded fields, preserving the coverage the oracle-anchored
    # test carried: header counts/title/preview flag, a flagged item with
    # match_positions, the query, the mode prefix, an error load
    # status, and the styled preview line.
    test "encodes every picker section and the preview into the wire format" do
      model = %Picker{
        visible?: true,
        title: "Pick",
        query: "o",
        query_generation: 7,
        acknowledged_query_edit_seq: 11,
        selected_index: 0,
        filtered_count: 1,
        total_count: 2,
        list_revision: 42,
        has_preview?: true,
        items: [
          # Wire-shaped item map as produced by the builder: bit 3 marks the current value,
          # icon_color present, a status chip, no nil defaulting needed.
          %{
            icon_color: 0x123456,
            flags: 8,
            label: "One",
            description: "First",
            annotation: "open",
            match_positions: [0, 2],
            activation_id: 23,
            status: "Ready · 45%",
            status_tone: :warn,
            group: "ChatGPT",
            subgroup: "Plus"
          }
        ],
        mode_prefix: ">",
        load_status: {:error, "boom"},
        keys: [
          %{codepoint: ?j, modifiers: 0x02, preview: :next},
          %{codepoint: 57_352, modifiers: 0, preview: :previous},
          %{codepoint: 27, modifiers: 0, preview: :none}
        ],
        enter_selects?: true,
        preview_lines: [[{"hello", 0xFFFFFF, true}]]
      }

      {cmd, _caches} = PickerEncoder.encode(model, Caches.new())

      # The command is the picker payload followed by the preview payload.
      <<@op_gui_picker, 7::8, picker_rest::binary>> = cmd
      {sections, preview} = take_sections(picker_rest, 7, %{})

      # Header (0x01)
      <<1::8, selected::16, filtered::16, total::16, has_preview::8, title_len::16,
        title::binary-size(title_len), activation_generation::32, revision::32, 0::8>> =
        sections[0x01]

      assert selected == 0
      assert filtered == 1
      assert total == 2
      assert has_preview == 1
      assert title == "Pick"
      assert activation_generation == model.activation_generation
      assert revision == 42

      # Query (0x02): text plus native-edit generation and acknowledgement.
      assert <<1::16, "o", 7::32, 11::32>> = sections[0x02]

      # Items (0x03): one item, flags 8, icon color, match positions [0, 2], then the status chip
      # text and tone, then the section group and its subgroup.
      <<1::16, icon_color::24, flags::8, label_len::16, label::binary-size(label_len),
        desc_len::16, desc::binary-size(desc_len), ann_len::16, ann::binary-size(ann_len),
        pos_count::8, first_pos::16, second_pos::16, activation_id::32, status_len::16,
        status::binary-size(status_len), status_tone::8, group_len::16,
        group::binary-size(group_len), subgroup_len::16, subgroup::binary-size(subgroup_len)>> =
        sections[0x03]

      assert icon_color == 0x123456
      assert flags == 8
      assert status == "Ready · 45%"
      # status_tone warn is 2 (none 0, ready 1, warn 2, error 3, checking 4, neutral 5).
      assert status_tone == 2
      assert group == "ChatGPT"
      assert subgroup == "Plus"
      assert label == "One"
      assert desc == "First"
      assert ann == "open"
      assert pos_count == 2
      assert {first_pos, second_pos} == {0, 2}
      assert activation_id == 23

      # Mode prefix (0x05)
      assert <<1::16, ">">> = sections[0x05]

      # Load status (0x06): error (2) with message
      assert <<2::8, 4::16, "boom">> = sections[0x06]

      # Keys (0x08): count, then codepoint(u32), modifiers(u8) and preview(u8).
      assert <<3::32, ?j::32, 0x02::8, 1::8, 57_352::32, 0::8, 2::8, 27::32, 0::8, 0::8>> =
               sections[0x08]

      assert sections[0x09] == <<1>>

      # Preview: visible, one line, one bold white "hello" segment.
      assert <<@op_gui_picker_preview, 1::8, 1::16, 1::8, 0xFFFFFF::24, 1::8, 5::16, "hello">> =
               preview
    end

    test "keeps the first and last resolved keys when the offer exceeds a u16 section" do
      count = 11_000
      keys = for id <- 1..count, do: %{codepoint: 65_536 + id, modifiers: 0, preview: :none}
      model = %Picker{visible?: true, keys: keys}

      <<@op_gui_picker, 7::8, rest::binary>> = PickerEncoder.encode_command(model)
      {sections, _preview} = take_sections(rest, 7, %{})

      middle_size = 6 * (count - 2)
      last = 65_536 + count

      assert <<^count::32, 65_537::32, 0, 0, _::binary-size(^middle_size), ^last::32, 0, 0>> =
               sections[0x08]
    end

    test "a picker offering next steps adds its empty section" do
      model = %Picker{
        visible?: true,
        title: "Search project",
        items: [],
        empty: %EmptyList{
          title: "No results for “limit_lable”.",
          why: "Ignored and hidden files were skipped."
        },
        list_keys?: true,
        hints: [{"j k", "move"}]
      }

      {cmd, _caches} = PickerEncoder.encode(model, Caches.new())
      <<@op_gui_picker, 8::8, picker_rest::binary>> = cmd
      {sections, _preview} = take_sections(picker_rest, 8, %{})

      title = "No results for “limit_lable”."
      why = "Ignored and hidden files were skipped."

      expected =
        <<0::8, byte_size(title)::16, title::binary, byte_size(why)::16, why::binary, 0::8, 0::8,
          1::8, 1::8, 3::16, "j k", 4::16, "move">>

      assert sections[0x07] == expected
      assert sections[0x09] == <<0>>

      {plain, _caches} = PickerEncoder.encode(%{model | empty: nil}, Caches.new())
      assert <<@op_gui_picker, 7::8, _rest::binary>> = plain
    end

    test "a presentation-only change sends a new header and switcher action hints" do
      popup = %Picker{visible?: true, title: "Find file", list_revision: 42}
      {_, caches} = PickerEncoder.encode(popup, Caches.new())

      switcher = %{popup | presentation: :switcher}
      {command, caches} = PickerEncoder.encode(switcher, caches)
      assert <<@op_gui_picker, 8::8, rest::binary>> = command
      {sections, <<@op_gui_picker_preview, 0>>} = take_sections(rest, 8, %{})

      assert <<1, 0::16, 0::16, 0::16, 0, 9::16, "Find file", 0::32, 42::32, 1>> =
               sections[0x01]

      assert sections[0x0A] == <<0>>

      {command, caches} = PickerEncoder.encode(%{switcher | hints: [{"⌃T", "pin"}]}, caches)
      assert <<@op_gui_picker, 8::8, rest::binary>> = command
      {sections, _preview} = take_sections(rest, 8, %{})
      assert sections[0x0A] == <<1, 4::16, "⌃T", 3::16, "pin">>
      refute Map.has_key?(sections, 0x07)

      {command, _caches} = PickerEncoder.encode(popup, caches)
      assert <<@op_gui_picker, 7::8, _rest::binary>> = command
    end

    test "returns nil on second call with same semantic data" do
      model = %Picker{}

      {cmd1, caches} = PickerEncoder.encode(model, Caches.new())
      {cmd2, _caches} = PickerEncoder.encode(model, caches)

      assert cmd1 != nil
      assert cmd2 == nil
    end

    test "selection changes do not echo the picker item list" do
      first = %Picker{
        visible?: true,
        activation_generation: 7,
        selected_item_id: 1,
        items: [
          %{
            icon_color: 0,
            flags: 0,
            label: "One",
            description: "",
            annotation: "",
            match_positions: [],
            activation_id: 1,
            status: "",
            status_tone: :none,
            group: "",
            subgroup: ""
          },
          %{
            icon_color: 0,
            flags: 0,
            label: "Two",
            description: "",
            annotation: "",
            match_positions: [],
            activation_id: 2,
            status: "",
            status_tone: :none,
            group: "",
            subgroup: ""
          }
        ]
      }

      {_, caches} = PickerEncoder.encode(first, Caches.new())

      {command, _caches} =
        PickerEncoder.encode(%{first | selected_index: 1, selected_item_id: 2}, caches)

      assert <<@op_gui_picker_selection, 12::16, 7::32, 2::32, 0::32>> = command
      refute command =~ "One"
      refute command =~ "Two"
    end

    test "rejects oversized picker header coordinates and counts" do
      base = valid_picker()

      for field <- [:selected_index, :filtered_count, :total_count] do
        assert_encoding_error(Map.put(base, field, 65_536), field, 65_536, 65_535)
      end

      assert_encoding_error(
        %{base | items: List.duplicate(hd(base.items), 65_536)},
        :item_count,
        65_536,
        65_535
      )
    end

    test "rejects every oversized picker header and conditional string" do
      oversized = String.duplicate("x", 65_536)
      base = valid_picker()

      for {field, model} <- [
            title: %{base | title: oversized},
            query: %{base | query: oversized},
            mode_prefix: %{base | mode_prefix: oversized},
            load_status_message: %{base | load_status: {:error, oversized}}
          ] do
        assert_encoding_error(model, field, 65_536, 65_535)
      end
    end

    test "rejects oversized nested picker item fields and preserves all match positions" do
      base = valid_picker()
      [item] = base.items
      oversized = String.duplicate("x", 65_536)

      for {field, changed_item, actual, max} <- [
            {:item_icon_color, %{item | icon_color: 0x1000000}, 0x1000000, 0xFFFFFF},
            {:item_flags, %{item | flags: 256}, 256, 255},
            {:item_label, %{item | label: oversized}, 65_536, 65_535},
            {:item_description, %{item | description: oversized}, 65_536, 65_535},
            {:item_annotation, %{item | annotation: oversized}, 65_536, 65_535},
            {:item_match_position_count, %{item | match_positions: Enum.to_list(0..255)}, 256,
             255},
            {:item_match_position, %{item | match_positions: [65_536]}, 65_536, 65_535},
            {:item_status, %{item | status: oversized}, 65_536, 65_535},
            {:item_group, %{item | group: oversized}, 65_536, 65_535}
          ] do
        assert_encoding_error(%{base | items: [changed_item]}, field, actual, max)
      end
    end
  end

  defp valid_picker do
    %Picker{
      visible?: true,
      title: "Pick",
      query: "",
      items: [
        %{
          icon_color: 0,
          flags: 0,
          label: "One",
          description: "",
          annotation: "",
          match_positions: [],
          activation_id: 1,
          status: "",
          status_tone: :none,
          group: "",
          subgroup: ""
        }
      ]
    }
  end

  defp assert_encoding_error(model, adapter_field, actual, max) do
    field_path = picker_schema_path(adapter_field)
    field = Enum.find(Enum.reverse(field_path), &is_atom/1)
    error = assert_raise EncodingError, fn -> PickerEncoder.encode_command(model) end

    assert %EncodingError{
             command: :gui_picker,
             field: ^field,
             field_path: ^field_path,
             actual: ^actual,
             min: 0,
             max: ^max
           } = error
  end

  defp picker_schema_path(field)
       when field in [:selected_index, :filtered_count, :total_count, :title],
       do: [:header, field]

  defp picker_schema_path(:item_count), do: [:items]
  defp picker_schema_path(:query), do: [:query, :text]
  defp picker_schema_path(:mode_prefix), do: [:mode_prefix, :text]
  defp picker_schema_path(:load_status_message), do: [:load_status, :message]
  defp picker_schema_path(:item_icon_color), do: [:items, 0, :icon_color]
  defp picker_schema_path(:item_flags), do: [:items, 0, :flags]
  defp picker_schema_path(:item_label), do: [:items, 0, :label]
  defp picker_schema_path(:item_description), do: [:items, 0, :description]
  defp picker_schema_path(:item_annotation), do: [:items, 0, :annotation]
  defp picker_schema_path(:item_match_position_count), do: [:items, 0, :match_positions]
  defp picker_schema_path(:item_match_position), do: [:items, 0, :match_positions, 0]
  defp picker_schema_path(:item_status), do: [:items, 0, :status]
  defp picker_schema_path(:item_group), do: [:items, 0, :group]

  # Splits `count` self-describing sections (id:1, len:2, payload:len) off the
  # front of the picker payload, returning a section-id => payload map and the
  # trailing remainder (the gui_picker_preview command).
  defp take_sections(rest, 0, acc), do: {acc, rest}

  defp take_sections(<<id::8, len::32, payload::binary-size(len), rest::binary>>, n, acc) do
    take_sections(rest, n - 1, Map.put(acc, id, payload))
  end
end
