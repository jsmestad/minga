defmodule Minga.Frontend.Adapter.GUI.DiagnosticsDrawerEncoder do
  @moduledoc "Emits resident diagnostics once per offer and sends only changed metadata within that offer."

  alias Minga.Diagnostics.Diagnostic
  alias Minga.Frontend.Adapter.GUI.Caches
  alias Minga.Frontend.Adapter.GUI.Wire.Writer
  alias Minga.Protocol.{Encode, Opcodes}
  alias Minga.RenderModel.UI.{DiagnosticsDrawer, EmptyList}

  @hints [%{key: "j/k", label: "move"}, %{key: "↩", label: "open"}, %{key: "q", label: "close"}]

  @doc "Encodes the new offer or changed focus and selection."
  @spec encode(DiagnosticsDrawer.t(), Caches.t()) :: {binary() | nil, Caches.t()}
  def encode(%DiagnosticsDrawer{} = model, %Caches{} = caches) do
    meta = {model.offer, model.focused?, model.selected, model.empty}

    case caches.last_diagnostics_drawer do
      ^meta ->
        {nil, caches}

      prior ->
        replace_rows? = prior == nil or elem(prior, 0) != model.offer
        {encode_command(model, replace_rows?), %{caches | last_diagnostics_drawer: meta}}
    end
  end

  @spec encode_command(DiagnosticsDrawer.t(), boolean()) :: binary()
  defp encode_command(model, replace_rows?) do
    visible? = model.offer != 0

    fields = %{
      offer: model.offer,
      focused: if(model.focused?, do: 1, else: 0),
      selected_id: model.selected || 0,
      title: if(visible?, do: "Diagnostics", else: ""),
      hints: if(visible?, do: @hints, else: []),
      empty: empty(model.empty),
      replace_rows: if(replace_rows?, do: 1, else: 0),
      rows: if(replace_rows?, do: rows(model.rows), else: [])
    }

    payload = fields |> Encode.encode_gui_diagnostics_drawer() |> :erlang.iolist_to_binary()

    :gui_diagnostics_drawer
    |> Writer.new()
    |> Writer.uint8(:opcode, Opcodes.gui_diagnostics_drawer())
    |> Writer.payload32(:payload, payload)
    |> Writer.finish()
  end

  @spec rows(tuple()) :: [map()]
  defp rows(entries), do: rows(entries, tuple_size(entries) - 1, [])

  @spec rows(tuple(), integer(), [map()]) :: [map()]
  defp rows(_entries, -1, acc), do: acc

  defp rows(entries, index, acc) do
    {id, {line, col}, severity, message, producer} = elem(entries, index)

    row = %{
      id: id,
      severity: severity_byte(severity),
      message: message,
      location: "#{line + 1}:#{col + 1}",
      producer: producer || ""
    }

    rows(entries, index - 1, [row | acc])
  end

  @spec empty(EmptyList.t() | nil) :: map()
  defp empty(nil), do: %{glyph: "", title: "", why: "", actions: [], selected: 0}

  defp empty(%EmptyList{} = empty) do
    %{
      glyph: empty.glyph,
      title: empty.title,
      why: empty.why,
      selected: empty.selected,
      actions: empty.actions
    }
  end

  @spec severity_byte(Diagnostic.severity()) :: 1..4
  defp severity_byte(:error), do: 1
  defp severity_byte(:warning), do: 2
  defp severity_byte(:info), do: 3
  defp severity_byte(:hint), do: 4
end
