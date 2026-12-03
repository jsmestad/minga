defmodule Minga.Frontend.Adapter.GUI.QuickfixDrawerEncoder do
  @moduledoc "Emits a quickfix list's rows once per offer and sends only changed focus, highlight and current entry within that offer."

  alias Minga.Frontend.Adapter.GUI.Caches
  alias Minga.Frontend.Adapter.GUI.Wire.Writer
  alias Minga.Protocol.{Encode, Opcodes}
  alias Minga.RenderModel.UI.QuickfixDrawer

  @hints [
    %{key: "↩", label: "jump"},
    %{key: "]q [q", label: "next / prev"},
    %{key: "q", label: "close"}
  ]

  @doc "Encodes a new offer, or changed focus, highlight and current entry."
  @spec encode(QuickfixDrawer.t(), Caches.t()) :: {binary() | nil, Caches.t()}
  def encode(%QuickfixDrawer{} = model, %Caches{} = caches) do
    meta = {model.offer, model.focused?, model.selected, model.current, model.title}

    case caches.last_quickfix_drawer do
      ^meta ->
        {nil, caches}

      prior ->
        replace_rows? = prior == nil or elem(prior, 0) != model.offer
        {encode_command(model, replace_rows?), %{caches | last_quickfix_drawer: meta}}
    end
  end

  @spec encode_command(QuickfixDrawer.t(), boolean()) :: binary()
  defp encode_command(model, replace_rows?) do
    fields = %{
      offer: model.offer,
      focused: if(model.focused?, do: 1, else: 0),
      selected_id: model.selected || 0,
      current_id: model.current || 0,
      title: model.title,
      hints: if(model.offer != 0, do: @hints, else: []),
      replace_rows: if(replace_rows?, do: 1, else: 0),
      rows: if(replace_rows?, do: rows(model.rows), else: [])
    }

    payload = fields |> Encode.encode_gui_quickfix_drawer() |> :erlang.iolist_to_binary()

    :gui_quickfix_drawer
    |> Writer.new()
    |> Writer.uint8(:opcode, Opcodes.gui_quickfix_drawer())
    |> Writer.payload32(:payload, payload)
    |> Writer.finish()
  end

  @spec rows(tuple()) :: [map()]
  defp rows(rows) do
    for {location, text} <- Tuple.to_list(rows), do: %{location: location, text: text}
  end
end
