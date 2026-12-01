defmodule Minga.Frontend.Adapter.GUI.OutputDrawerEncoder do
  @moduledoc "Sends the matching output history once per view, then prunes and appends by message ID."

  alias Minga.Frontend.Adapter.GUI.Caches
  alias Minga.Frontend.Adapter.GUI.Wire.Writer
  alias Minga.Protocol.{Encode, Opcodes}
  alias Minga.RenderModel.UI.OutputDrawer

  @typep filter_key :: {non_neg_integer(), non_neg_integer(), byte(), byte(), String.t()}
  @typep presentation ::
           {boolean(), String.t(), non_neg_integer(), boolean(), byte(), non_neg_integer(),
            non_neg_integer(), non_neg_integer(), non_neg_integer()}
  @type cursor :: {filter_key(), presentation(), non_neg_integer()}

  @doc "Emits only changes since the adapter last delivered this stream and filter."
  @spec encode(OutputDrawer.t(), Caches.t()) :: {binary() | nil, Caches.t()}
  def encode(%OutputDrawer{} = view, %Caches{} = caches) do
    filter = {view.offer, view.stream_instance, view.level_mask, view.subsystem_mask, view.query}

    presentation =
      {view.focused, view.title, view.selected_id, view.follow, view.height_percent,
       view.first_retained_id, view.anchor_id, view.resume_generation, view.scroll_sequence}

    last = OutputDrawer.last_id(view)
    cursor = {filter, presentation, last}

    case caches.last_output_drawer do
      ^cursor ->
        {nil, caches}

      {^filter, previous_presentation, since} when since <= last ->
        rows = if since == last, do: [], else: OutputDrawer.rows_since(view, since)
        unchanged? = rows == [] and previous_presentation == presentation
        command = if unchanged?, do: nil, else: packet(view, false, rows)
        {command, %{caches | last_output_drawer: cursor}}

      _ ->
        {packet(view, true, OutputDrawer.rows_since(view, 0)),
         %{caches | last_output_drawer: cursor}}
    end
  end

  @spec packet(OutputDrawer.t(), boolean(), [map()]) :: binary()
  defp packet(view, replace?, rows) do
    fields = %{
      offer: view.offer,
      stream_instance: view.stream_instance,
      focused: bit(view.focused),
      title: view.title,
      level_mask: view.level_mask,
      subsystem_mask: view.subsystem_mask,
      query: view.query,
      selected_id: view.selected_id,
      follow: bit(view.follow),
      height_percent: view.height_percent,
      replace_rows: bit(replace?),
      first_retained_id: view.first_retained_id,
      anchor_id: view.anchor_id,
      resume_generation: view.resume_generation,
      scroll_sequence: view.scroll_sequence,
      rows: Enum.map(rows, fn row -> %{row | has_source: bit(row.has_source)} end)
    }

    payload = Encode.encode_gui_output_drawer(fields)

    :gui_output_drawer
    |> Writer.new()
    |> Writer.uint8(:opcode, Opcodes.gui_output_drawer())
    |> Writer.uint32(:payload, :erlang.iolist_size(payload))
    |> Writer.append(payload)
    |> Writer.finish()
  end

  @spec bit(boolean()) :: 0 | 1
  defp bit(true), do: 1
  defp bit(false), do: 0
end
