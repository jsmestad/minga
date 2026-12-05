defmodule Minga.Frontend.Adapter.GUI.PickerEncoder do
  @moduledoc false

  alias Minga.Frontend.Adapter.GUI.Caches
  alias Minga.Frontend.Adapter.GUI.Wire.Writer
  alias Minga.Protocol.Encode
  alias Minga.Protocol.Opcodes
  alias Minga.RenderModel.UI.EmptyList
  alias Minga.RenderModel.UI.Picker

  @op_gui_picker Opcodes.gui_picker()
  @op_gui_picker_preview Opcodes.gui_picker_preview()
  @op_gui_picker_selection Opcodes.gui_picker_selection()
  @section_picker_header 0x01
  @section_picker_query 0x02
  @section_picker_items 0x03
  @section_picker_mode_prefix 0x05
  @section_picker_load_status 0x06
  @section_picker_empty 0x07
  @section_picker_keys 0x08
  @section_picker_enter_selection 0x09
  @section_picker_hints 0x0A

  @spec encode(Picker.t(), Caches.t()) :: {binary() | nil, Caches.t()}
  def encode(%Picker{} = model, %Caches{} = caches) do
    fp = fingerprint(model)

    command =
      case {caches.last_picker_fp, fp} do
        {^fp, ^fp} ->
          nil

        {{:open, structural, old_selection, old_preview}, {:open, structural, selection, preview}} ->
          [
            if(old_selection == selection, do: nil, else: encode_selection_command(model)),
            if(old_preview == preview, do: nil, else: encode_preview(model.preview_lines))
          ]
          |> Enum.reject(&is_nil/1)
          |> IO.iodata_to_binary()

        {_previous, _next} ->
          encode_command(model)
      end

    {command, %{caches | last_picker_fp: fp}}
  end

  @spec encode_command(Picker.t()) :: binary()
  def encode_command(%Picker{visible?: false}) do
    IO.iodata_to_binary([encode_picker_hidden(), encode_preview(nil)])
  end

  def encode_command(%Picker{} = model) do
    IO.iodata_to_binary([encode_picker(model), encode_preview(model.preview_lines)])
  end

  @spec fingerprint(Picker.t()) :: term()
  defp fingerprint(%Picker{visible?: false}), do: :closed

  defp fingerprint(%Picker{} = model) do
    structural =
      :erlang.phash2({
        model.title,
        model.presentation,
        model.query,
        model.query_generation,
        model.acknowledged_query_edit_seq,
        model.mode_prefix,
        model.filtered_count,
        model.total_count,
        model.activation_generation,
        model.has_preview?,
        model.items,
        model.load_status,
        model.empty,
        model.list_keys?,
        model.keys,
        model.enter_selects?,
        model.hints
      })

    preview = :erlang.phash2(model.preview_lines)
    {:open, {model.list_revision, structural}, model.selected_item_id, preview}
  end

  @spec encode_selection_command(Picker.t()) :: binary()
  defp encode_selection_command(%Picker{} = model) do
    payload =
      :gui_picker_selection
      |> Writer.new()
      |> Writer.uint32(:generation, model.activation_generation)
      |> Writer.uint32(:selected_item_id, model.selected_item_id)
      |> Writer.uint32(:reserved, 0)
      |> Writer.finish()

    :gui_picker_selection
    |> Writer.new()
    |> Writer.append(<<@op_gui_picker_selection>>)
    |> Writer.payload16(:payload, payload)
    |> Writer.finish()
  end

  @spec encode_picker_hidden() :: binary()
  defp encode_picker_hidden, do: <<@op_gui_picker, 0::8>>

  # Each section body delegates to the schema-generated pure encoder. The builder
  # has already normalized the model into wire-shaped maps, so each projection is
  # a plain key rename with no derivation.
  @spec encode_picker(Picker.t()) :: binary()
  defp encode_picker(%Picker{} = model) do
    :gui_picker
    |> Writer.new()
    |> Writer.append(<<@op_gui_picker>>)
    |> Writer.uint8(:section_count, if(model.empty || switcher_hints?(model), do: 8, else: 7))
    |> section(
      :picker_header,
      @section_picker_header,
      Encode.encode_gui_picker_header(to_wire_header(model))
    )
    |> section(
      :picker_query,
      @section_picker_query,
      Encode.encode_gui_picker_query(%{
        text: model.query,
        generation: model.query_generation,
        acknowledged_edit_seq: model.acknowledged_query_edit_seq
      })
    )
    |> section(
      :picker_items,
      @section_picker_items,
      Encode.encode_gui_picker_items(model.items)
    )
    |> section(
      :picker_mode_prefix,
      @section_picker_mode_prefix,
      Encode.encode_gui_picker_mode_prefix(%{text: model.mode_prefix})
    )
    |> section(
      :picker_load_status,
      @section_picker_load_status,
      Encode.encode_gui_picker_load_status(to_wire_load_status(model.load_status))
    )
    |> encode_empty_section(model)
    |> section(
      :picker_keys,
      @section_picker_keys,
      Encode.encode_gui_picker_keys(model.keys)
    )
    |> section(
      :picker_enter_selection,
      @section_picker_enter_selection,
      Encode.encode_gui_picker_enter_selection(%{
        selects: if(model.enter_selects?, do: 1, else: 0)
      })
    )
    |> encode_hints_section(model)
    |> Writer.finish()
  end

  @spec section(Writer.t(), atom(), byte(), iodata()) :: Writer.t()
  defp section(writer, field, id, payload) do
    writer
    |> Writer.uint8(:section_id, id)
    |> Writer.payload32(field, payload)
  end

  @spec encode_empty_section(Writer.t(), Picker.t()) :: Writer.t()
  defp encode_empty_section(writer, %Picker{empty: nil}), do: writer

  defp encode_empty_section(writer, %Picker{empty: %EmptyList{} = empty} = model) do
    section(
      writer,
      :picker_empty,
      @section_picker_empty,
      Encode.encode_gui_picker_empty(%{
        empty: Minga.Frontend.Adapter.GUI.EmptyListWire.to_wire(empty),
        list_keys: if(model.list_keys?, do: 1, else: 0),
        hints: Enum.map(model.hints, fn {keys, word} -> %{keys: keys, word: word} end)
      })
    )
  end

  @spec switcher_hints?(Picker.t()) :: boolean()
  defp switcher_hints?(%Picker{presentation: :switcher, empty: nil}), do: true
  defp switcher_hints?(%Picker{}), do: false

  @spec encode_hints_section(Writer.t(), Picker.t()) :: Writer.t()
  defp encode_hints_section(writer, model) do
    if switcher_hints?(model) do
      hints = Enum.map(model.hints, fn {keys, word} -> %{keys: keys, word: word} end)
      section(writer, :picker_hints, @section_picker_hints, Encode.encode_gui_picker_hints(hints))
    else
      writer
    end
  end

  @spec to_wire_header(Picker.t()) :: map()
  defp to_wire_header(%Picker{} = model) do
    %{
      visible: 1,
      selected_index: model.selected_index,
      filtered_count: model.filtered_count,
      total_count: model.total_count,
      has_preview: if(model.has_preview?, do: 1, else: 0),
      title: model.title,
      activation_generation: model.activation_generation,
      list_revision: model.list_revision,
      presentation: if(model.presentation == :switcher, do: 1, else: 0)
    }
  end

  @spec to_wire_load_status(Picker.load_status()) :: map()
  defp to_wire_load_status(:ready), do: %{status: 0}
  defp to_wire_load_status(:loading), do: %{status: 1}
  defp to_wire_load_status({:error, reason}), do: %{status: 2, message: reason}

  @spec encode_preview([[Picker.preview_segment()]] | nil) :: binary()
  defp encode_preview(nil), do: <<@op_gui_picker_preview, 0::8>>

  defp encode_preview(lines) when is_list(lines) do
    writer =
      :gui_picker_preview
      |> Writer.new()
      |> Writer.append(<<@op_gui_picker_preview, 1::8>>)
      |> Writer.uint16(:line_count, Enum.count(lines))

    lines
    |> Enum.reduce(writer, &encode_preview_line/2)
    |> Writer.finish()
  end

  @spec encode_preview_line([Picker.preview_segment()], Writer.t()) :: Writer.t()
  defp encode_preview_line(segments, %Writer{} = writer) do
    writer = Writer.uint8(writer, :segment_count, Enum.count(segments))
    Enum.reduce(segments, writer, &encode_preview_segment/2)
  end

  @spec encode_preview_segment(Picker.preview_segment(), Writer.t()) :: Writer.t()
  defp encode_preview_segment({text, fg_color, bold}, %Writer{} = writer) do
    flags = if bold, do: 1, else: 0

    writer
    |> Writer.rgb24(:segment_fg_color, fg_color)
    |> Writer.uint8(:segment_flags, flags)
    |> Writer.string16(:segment_text, text)
  end
end
