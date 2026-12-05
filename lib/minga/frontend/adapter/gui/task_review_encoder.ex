defmodule Minga.Frontend.Adapter.GUI.TaskReviewEncoder do
  @moduledoc "Emits Review nodes once for a document generation, and only the changed presentation metadata during navigation."

  alias Minga.Design.Tokens
  alias Minga.Frontend.Adapter.GUI.Caches
  alias Minga.Frontend.Adapter.GUI.Wire.Writer
  alias Minga.Protocol.{Encode, Opcodes}
  alias Minga.RenderModel.UI.TaskReview

  @no_selection 0xFFFFFFFF

  @spec encode(TaskReview.t(), Caches.t()) :: {binary() | nil, Caches.t()}
  def encode(%TaskReview{} = model, %Caches{} = caches) do
    identity = {model.window_id, model.generation}
    metadata = {identity, model.offer, model.selected_line, model.closed_groups}

    case caches.last_task_review do
      ^metadata ->
        {nil, caches}

      prior ->
        replace? = is_nil(prior) or elem(prior, 0) != identity
        {encode_command(model, replace?), %{caches | last_task_review: metadata}}
    end
  end

  @spec encode_command(TaskReview.t(), boolean()) :: binary()
  defp encode_command(model, replace?) do
    fields = %{
      window_id: model.window_id,
      generation: model.generation,
      offer: model.offer,
      selected_line: model.selected_line || @no_selection,
      closed_groups: Enum.map(model.closed_groups, &%{line: &1}),
      replace_nodes: if(replace?, do: 1, else: 0),
      nodes: if(replace?, do: Enum.map(model.nodes, &node(&1, model.expandable_groups)), else: [])
    }

    payload = fields |> Encode.encode_gui_task_review() |> :erlang.iolist_to_binary()

    :gui_task_review
    |> Writer.new()
    |> Writer.uint8(:opcode, Opcodes.gui_task_review())
    |> Writer.payload32(:payload, payload)
    |> Writer.finish()
  end

  @spec node(TaskReview.review_node(), map()) :: map()
  defp node(node, groups) do
    expandable = if Map.has_key?(groups, node.id), do: 1, else: 0
    new_file = if Map.get(node.data, :new_file, false), do: 2, else: 0

    %{
      id: identity(node.id),
      parent_id: identity(node.parent),
      kind: node.kind,
      line: node.line,
      flags: expandable + new_file,
      fields: Enum.map(node.fields, &field/1)
    }
  end

  @spec identity(tuple() | nil) :: String.t()
  defp identity(nil), do: ""

  defp identity(id),
    do: Base.encode16(:crypto.hash(:sha256, :erlang.term_to_binary(id)), case: :lower)

  @spec field(TaskReview.field()) :: map()
  defp field(%{
         role: role,
         text: text,
         range: {first, last},
         action: action,
         requires_current?: current?
       }) do
    {kind, state} = role(role)

    %{
      role: kind,
      state: Tokens.state_wire(state),
      action: action_kind(action, current?),
      first_byte: first,
      last_byte: last,
      text: text
    }
  end

  @spec role(TaskReview.role()) :: {atom(), Tokens.state_id() | nil}
  defp role({:state, state}), do: {:state, state}
  defp role(role), do: {role, nil}

  @spec action_kind(nil | tuple(), boolean()) :: 0..4
  defp action_kind(nil, _current?), do: 0
  defp action_kind({:select, _}, _current?), do: 1
  defp action_kind({:disclose, _}, _current?), do: 2
  defp action_kind({:command, _}, false), do: 3
  defp action_kind({:command, _}, true), do: 4
end
