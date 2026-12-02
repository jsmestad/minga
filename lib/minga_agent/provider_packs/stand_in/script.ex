defmodule MingaAgent.ProviderPacks.StandIn.Script do
  @moduledoc """
  The stand-in agent's script and the model output it plays for each request.

  A script is a list of turns, one per prompt in a conversation: the first prompt gets the first turn, the second prompt the second, and so on. A turn has an optional `reply` (text shown when the prompt arrives), an optional list of `edits`, and an optional `done` (text shown after the edits ran). Each edit names one project file, and a file appears at most once per turn:

      [{"reply": "Adding a greeting.",
        "edits": [{"create": "lib/hello.ex", "text": "defmodule Hello do\\nend\\n"},
                  {"edit": "lib/app.ex", "old": "old text", "new": "new text"},
                  {"write": "README.md", "text": "whole new contents\\n"},
                  {"delete": "lib/unused.ex"}],
        "done": "Added it."}]

  The stand-in edits the way a model does, through tool calls that Minga's native loop runs, approves and records: it reads each file it changes with `read_file` to learn its revision, then calls `write_file`, `edit_file` or `delete_file` with that revision. `create` needs no read. This module is pure: `respond/2` decides the next events from the script and the messages of one request, which is how a route tells a new prompt from a tool follow-up.
  """

  alias MingaAgent.InferenceRoute.{Event, Message, ToolCall}

  @typedoc "One scripted change to a project file."
  @type edit ::
          {:create, String.t(), String.t()}
          | {:write, String.t(), String.t()}
          | {:edit, String.t(), String.t(), String.t()}
          | {:delete, String.t()}

  @typedoc "What the stand-in does for one prompt."
  @type turn :: %{reply: String.t() | nil, edits: [edit()], done: String.t() | nil}

  @typedoc "A parsed script: one turn per prompt, in order."
  @type t :: [turn()]

  @revision_pattern ~r/\[expected_revision: ([^\]\s]+)\]/
  @call_id_pattern ~r/\Astand-in-(\d+)-(read|edit)-(\d+)\z/

  @doc "Parses a script from its JSON text."
  @spec parse(String.t()) :: {:ok, t()} | {:error, String.t()}
  def parse(json) when is_binary(json) do
    case JSON.decode(json) do
      {:ok, turns} when is_list(turns) -> parse_turns(turns, 1, [])
      {:ok, _other} -> {:error, "the script is a JSON list of turns"}
      {:error, reason} -> {:error, "the script is not JSON: #{inspect(reason)}"}
    end
  end

  @doc "Returns the events the stand-in streams for a request with these conversation messages."
  @spec respond(t(), [Message.t()]) :: [Event.t()]
  def respond(turns, messages) when is_list(turns) and is_list(messages) do
    case Enum.reverse(messages) do
      [%Message{role: :tool} | _] = newest_first -> follow_up(turns, newest_first)
      _prompt -> prompt(turns, messages)
    end
  end

  # ── Parsing ──

  @spec parse_turns([term()], pos_integer(), t()) :: {:ok, t()} | {:error, String.t()}
  defp parse_turns([], _number, parsed), do: {:ok, Enum.reverse(parsed)}

  defp parse_turns([turn | rest], number, parsed) do
    case parse_turn(turn) do
      {:ok, turn} -> parse_turns(rest, number + 1, [turn | parsed])
      {:error, reason} -> {:error, "turn #{number}: #{reason}"}
    end
  end

  @spec parse_turn(term()) :: {:ok, turn()} | {:error, String.t()}
  defp parse_turn(turn) when is_map(turn) do
    with :ok <- known_keys(turn, ~w(reply edits done), "a turn"),
         {:ok, reply} <- optional_text(turn, "reply"),
         {:ok, done} <- optional_text(turn, "done"),
         {:ok, edits} <- parse_edits(Map.get(turn, "edits", [])),
         :ok <- one_edit_per_file(edits) do
      {:ok, %{reply: reply, edits: edits, done: done}}
    end
  end

  defp parse_turn(_turn), do: {:error, "a turn is an object with reply, edits and done"}

  @spec parse_edits(term()) :: {:ok, [edit()]} | {:error, String.t()}
  defp parse_edits(edits) when is_list(edits) do
    edits
    |> Enum.with_index(1)
    |> Enum.reduce_while({:ok, []}, fn {edit, number}, {:ok, parsed} ->
      case parse_edit(edit) do
        {:ok, edit} -> {:cont, {:ok, [edit | parsed]}}
        {:error, reason} -> {:halt, {:error, "edit #{number}: #{reason}"}}
      end
    end)
    |> then(fn
      {:ok, parsed} -> {:ok, Enum.reverse(parsed)}
      error -> error
    end)
  end

  defp parse_edits(_edits), do: {:error, "edits is a list"}

  @spec parse_edit(term()) :: {:ok, edit()} | {:error, String.t()}
  defp parse_edit(%{"create" => path, "text" => text} = edit)
       when is_binary(path) and is_binary(text) do
    with :ok <- known_keys(edit, ~w(create text), "a create edit"),
         :ok <- project_path(path),
         do: {:ok, {:create, path, text}}
  end

  defp parse_edit(%{"write" => path, "text" => text} = edit)
       when is_binary(path) and is_binary(text) do
    with :ok <- known_keys(edit, ~w(write text), "a write edit"),
         :ok <- project_path(path),
         do: {:ok, {:write, path, text}}
  end

  defp parse_edit(%{"edit" => path, "old" => old, "new" => new} = edit)
       when is_binary(path) and is_binary(old) and is_binary(new) do
    with :ok <- known_keys(edit, ~w(edit old new), "an edit"),
         :ok <- project_path(path),
         do: {:ok, {:edit, path, old, new}}
  end

  defp parse_edit(%{"delete" => path} = edit) when is_binary(path) do
    with :ok <- known_keys(edit, ~w(delete), "a delete edit"),
         :ok <- project_path(path),
         do: {:ok, {:delete, path}}
  end

  defp parse_edit(_edit) do
    {:error,
     ~s(each edit is {"create": path, "text": ...}, {"write": path, "text": ...}, ) <>
       ~s({"edit": path, "old": ..., "new": ...} or {"delete": path})}
  end

  @spec known_keys(map(), [String.t()], String.t()) :: :ok | {:error, String.t()}
  defp known_keys(map, known, what) do
    case Map.keys(map) -- known do
      [] ->
        :ok

      unknown ->
        {:error, "#{what} takes #{Enum.join(known, ", ")}, not #{Enum.join(unknown, ", ")}"}
    end
  end

  @spec optional_text(map(), String.t()) :: {:ok, String.t() | nil} | {:error, String.t()}
  defp optional_text(map, key) do
    case Map.get(map, key) do
      nil -> {:ok, nil}
      text when is_binary(text) -> {:ok, text}
      _other -> {:error, "#{key} is text"}
    end
  end

  # Paths go to the agent's own tools, which refuse anything outside the project; this check only catches typos early.
  @spec project_path(String.t()) :: :ok | {:error, String.t()}
  defp project_path(path) do
    if path != "" and Path.type(path) == :relative and ".." not in Path.split(path),
      do: :ok,
      else: {:error, "#{inspect(path)} is not a path inside the project"}
  end

  # A second edit to the same file in one turn would carry a revision the first edit made stale.
  @spec one_edit_per_file([edit()]) :: :ok | {:error, String.t()}
  defp one_edit_per_file(edits) do
    paths = Enum.map(edits, &elem(&1, 1))

    case paths -- Enum.uniq(paths) do
      [] -> :ok
      [path | _] -> {:error, "#{path} is edited twice; give each file one edit per turn"}
    end
  end

  # ── Responding ──

  @spec prompt(t(), [Message.t()]) :: [Event.t()]
  defp prompt(turns, messages) do
    index = Enum.count(messages, &(&1.role == :user)) - 1

    case Enum.at(turns, index) do
      nil ->
        [
          {:text, "The stand-in agent has no scripted turn for prompt #{index + 1}."},
          {:finish, :stop}
        ]

      turn ->
        text_events(turn.reply) ++ first_calls(index, turn)
    end
  end

  @spec first_calls(non_neg_integer(), turn()) :: [Event.t()]
  defp first_calls(_index, %{edits: [], done: done}),
    do: done |> text_events() |> then_finish(:stop)

  defp first_calls(index, %{edits: edits} = turn) do
    reads =
      for {edit, position} <- Enum.with_index(edits),
          not match?({:create, _path, _text}, edit) do
        tool_call(index, "read", position, "read_file", %{"path" => elem(edit, 1)})
      end

    case reads do
      [] -> edit_calls(index, turn, %{})
      reads -> then_finish(reads, :tool_calls)
    end
  end

  @spec follow_up(t(), [Message.t()]) :: [Event.t()]
  defp follow_up(turns, newest_first) do
    {results, calls} = last_step(newest_first)

    case Enum.map(calls, &parse_call_id/1) do
      [{index, "read", _position} | _] ->
        case Enum.at(turns, index) do
          nil -> [{:finish, :stop}]
          turn -> edit_calls(index, turn, revisions(index, results))
        end

      [{index, "edit", _position} | _] ->
        done = turns |> Enum.at(index, %{done: nil}) |> Map.get(:done)
        done |> text_events() |> then_finish(:stop)

      _unknown ->
        [{:finish, :stop}]
    end
  end

  # The tool results after the last assistant message, and that message's tool call ids, from the messages newest first.
  @spec last_step([Message.t()]) :: {[Message.part()], [String.t()]}
  defp last_step(newest_first) do
    {results, rest} = Enum.split_while(newest_first, &(&1.role == :tool))

    calls =
      case rest do
        [%Message{role: :assistant, content: content} | _] ->
          for {:tool_call, %ToolCall{id: id}} <- content, do: id

        _other ->
          []
      end

    {Enum.flat_map(results, & &1.content), calls}
  end

  @spec parse_call_id(String.t()) :: {non_neg_integer(), String.t(), non_neg_integer()} | nil
  defp parse_call_id(id) do
    case Regex.run(@call_id_pattern, id) do
      [_id, index, phase, position] ->
        {String.to_integer(index), phase, String.to_integer(position)}

      nil ->
        nil
    end
  end

  # Maps each read's edit position to the revision its result reported.
  @spec revisions(non_neg_integer(), [Message.part()]) :: %{non_neg_integer() => String.t()}
  defp revisions(index, results) do
    for {:tool_result, id, parts, false} <- results,
        {^index, "read", position} <- [parse_call_id(id)],
        revision when is_binary(revision) <- [revision(parts)],
        into: %{},
        do: {position, revision}
  end

  @spec revision([Message.part()]) :: String.t() | nil
  defp revision(parts) do
    text =
      Enum.map_join(parts, "", fn
        {:text, text} -> text
        _other -> ""
      end)

    case Regex.run(@revision_pattern, text) do
      [_match, revision] -> revision
      nil -> nil
    end
  end

  # A file whose read failed gets no revision, so its tool call is refused and the conversation shows why.
  @spec edit_calls(non_neg_integer(), turn(), %{non_neg_integer() => String.t()}) :: [Event.t()]
  defp edit_calls(index, %{edits: edits}, revisions) do
    calls =
      for {edit, position} <- Enum.with_index(edits) do
        revision = Map.get(revisions, position, "unread")
        {name, arguments} = edit_call(edit, revision)
        tool_call(index, "edit", position, name, arguments)
      end

    then_finish(calls, :tool_calls)
  end

  @spec edit_call(edit(), String.t()) :: {String.t(), map()}
  defp edit_call({:create, path, text}, _revision) do
    {"write_file",
     %{"path" => path, "mode" => "create", "content" => text, "expected_revision" => "absent"}}
  end

  defp edit_call({:write, path, text}, revision) do
    {"write_file",
     %{"path" => path, "mode" => "replace", "content" => text, "expected_revision" => revision}}
  end

  defp edit_call({:edit, path, old, new}, revision) do
    {"edit_file",
     %{
       "path" => path,
       "expected_revision" => revision,
       "edits" => [%{"old_text" => old, "new_text" => new}]
     }}
  end

  defp edit_call({:delete, path}, revision) do
    {"delete_file", %{"path" => path, "expected_revision" => revision}}
  end

  @spec tool_call(non_neg_integer(), String.t(), non_neg_integer(), String.t(), map()) ::
          Event.t()
  defp tool_call(index, phase, position, name, arguments) do
    id = "stand-in-#{index}-#{phase}-#{position}"
    {:tool_call, %ToolCall{id: id, name: name, arguments: arguments}}
  end

  # Ends a few events with the finish event.
  @spec then_finish([Event.t()], Event.finish_reason()) :: [Event.t()]
  defp then_finish(events, reason), do: Enum.reverse([{:finish, reason} | Enum.reverse(events)])

  @spec text_events(String.t() | nil) :: [Event.t()]
  defp text_events(nil), do: []
  defp text_events(text), do: [{:text, text}]
end
