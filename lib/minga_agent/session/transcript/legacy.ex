defmodule MingaAgent.Session.Transcript.Legacy do
  @moduledoc false

  alias MingaAgent.Branch
  alias MingaAgent.Message
  alias MingaAgent.Session.Transcript
  alias MingaAgent.ToolCall
  alias MingaAgent.TranscriptEntry

  @typep prefix :: {pos_integer() | :root, Message.t()}
  @typep claims :: %{
           optional(pos_integer()) =>
             {prefix(), pos_integer(), %{optional(prefix()) => pos_integer()}}
         }
  @typep index :: %{
           next_id: pos_integer(),
           prefixes: %{optional(prefix()) => pos_integer() | :ambiguous},
           claims: claims()
         }
  @typep candidates :: [term()] | :infer

  @doc "Identifies legacy display snapshots before they enter the canonical transcript."
  @spec identify(
          [Message.t()],
          term(),
          [Transcript.restore_branch()],
          MapSet.t(pos_integer()),
          pos_integer()
        ) :: {[TranscriptEntry.t()], [Branch.t()], MapSet.t(pos_integer()), pos_integer()}
  def identify(messages, message_ids, branches, pins, minimum_next_id) do
    # Source IDs are evidence, not an allocation floor. This is a new record:
    # allocate densely instead of exhausting the wire ID range on sparse IDs.
    index = %{next_id: minimum_next_id, prefixes: %{}, claims: %{}}
    {active, index} = identify_path(messages, active_ids(messages, message_ids), index)

    # Read all explicit evidence before inferring identities for ID-less branches.
    # Each pass preserves snapshot order; explicit branches need no second walk.
    {branches, index} = Enum.map_reduce(branches, index, &identify_explicit_branch/2)
    {branches, index} = Enum.map_reduce(branches, index, &identify_unlabelled_branch/2)
    {active, branches, retain_known_pins(pins, index.claims), index.next_id}
  end

  @spec active_ids([Message.t()], term()) :: [term()]
  defp active_ids([], _ids), do: []
  defp active_ids(_messages, [_id | _rest] = ids), do: ids

  # Old active-only records used these structural IDs. Do not infer them for archives.
  defp active_ids(messages, _ids), do: Enum.with_index(messages, fn _message, i -> i + 1 end)

  @spec identify_explicit_branch(Transcript.restore_branch(), index()) ::
          {Transcript.restore_branch() | Branch.t(), index()}
  defp identify_explicit_branch({_name, _messages, [], _created_at} = branch, index),
    do: {branch, index}

  defp identify_explicit_branch({name, messages, ids, created_at}, index) do
    {entries, index} = identify_path(messages, ids, index)
    {Branch.new(name, entries, created_at), index}
  end

  @spec identify_unlabelled_branch(Transcript.restore_branch() | Branch.t(), index()) ::
          {Branch.t(), index()}
  defp identify_unlabelled_branch(%Branch{} = branch, index), do: {branch, index}

  defp identify_unlabelled_branch({name, messages, [], created_at}, index) do
    {entries, index} = identify_path(messages, :infer, index)
    {Branch.new(name, entries, created_at), index}
  end

  @spec identify_path([Message.t()], candidates(), index()) :: {[TranscriptEntry.t()], index()}
  defp identify_path(messages, candidates, index) do
    identify_entries(messages, candidates, :root, index, [])
  end

  @spec identify_entries(
          [Message.t()],
          candidates(),
          pos_integer() | :root,
          index(),
          [TranscriptEntry.t()]
        ) :: {[TranscriptEntry.t()], index()}
  defp identify_entries([], _ids, _parent, index, entries),
    do: {:lists.reverse(entries), index}

  defp identify_entries([message | rest], candidates, parent, index, entries) do
    prefix = {parent, substantive_message(message)}
    {id, remaining, index} = identify_entry(candidates, prefix, index)
    index = remember_prefix(index, prefix, id)
    identify_entries(rest, remaining, id, index, [TranscriptEntry.new(id, message) | entries])
  end

  # Branch snapshots keep their own display state. It isn't identity evidence.
  @spec substantive_message(Message.t()) :: Message.t()
  defp substantive_message({:thinking, text, _collapsed}), do: {:thinking, text, false}

  defp substantive_message({:tool_call, tool}),
    do: {:tool_call, ToolCall.set_collapsed(tool, false)}

  defp substantive_message(message), do: message

  @spec identify_entry(candidates(), prefix(), index()) :: {pos_integer(), candidates(), index()}
  defp identify_entry(:infer, prefix, %{prefixes: prefixes} = index) do
    {id, index} =
      case prefixes do
        %{^prefix => id} when is_integer(id) -> {id, index}
        _other -> allocate(index)
      end

    {id, :infer, index}
  end

  defp identify_entry([candidate | rest], prefix, index)
       when is_integer(candidate) and candidate > 0 do
    {id, index} = claim(index, candidate, prefix)
    {id, rest, index}
  end

  defp identify_entry([_invalid | rest], _prefix, index) do
    {id, index} = allocate(index)
    {id, rest, index}
  end

  defp identify_entry([], _prefix, index) do
    {id, index} = allocate(index)
    {id, [], index}
  end

  @spec claim(index(), pos_integer(), prefix()) :: {pos_integer(), index()}
  defp claim(%{claims: claims} = index, candidate, prefix) do
    case claims do
      %{^candidate => {^prefix, id, _repairs}} ->
        {id, index}

      %{^candidate => {first, first_id, repairs}} ->
        case repairs do
          %{^prefix => id} ->
            {id, index}

          %{} ->
            {id, index} = allocate(index)
            repairs = Map.put(repairs, prefix, id)
            {id, %{index | claims: Map.put(claims, candidate, {first, first_id, repairs})}}
        end

      %{} ->
        {id, index} = allocate(index)
        {id, %{index | claims: Map.put(claims, candidate, {prefix, id, %{}})}}
    end
  end

  @spec allocate(index()) :: {pos_integer(), index()}
  defp allocate(%{next_id: id} = index), do: {id, %{index | next_id: id + 1}}

  @spec remember_prefix(index(), prefix(), pos_integer()) :: index()
  defp remember_prefix(%{prefixes: prefixes} = index, prefix, id) do
    case prefixes do
      %{^prefix => ^id} -> index
      %{^prefix => :ambiguous} -> index
      %{^prefix => _other_id} -> %{index | prefixes: Map.put(prefixes, prefix, :ambiguous)}
      %{} -> %{index | prefixes: Map.put(prefixes, prefix, id)}
    end
  end

  @spec retain_known_pins(MapSet.t(pos_integer()), claims()) :: MapSet.t(pos_integer())
  defp retain_known_pins(pins, claims) do
    # Neither a conflicting old ID nor a new allocation identifies an old pin target.
    :lists.foldl(
      fn id, kept ->
        case claims do
          %{^id => {_prefix, mapped_id, repairs}} when map_size(repairs) == 0 ->
            MapSet.put(kept, mapped_id)

          %{} ->
            kept
        end
      end,
      MapSet.new(),
      MapSet.to_list(pins)
    )
  end
end
