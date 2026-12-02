defmodule MingaAgent.ProviderPacks.StandIn.ScriptTest do
  use ExUnit.Case, async: true

  alias MingaAgent.InferenceRoute.{Message, ToolCall}
  alias MingaAgent.ProviderPacks.StandIn.Script

  defp parse!(turns) do
    {:ok, script} = turns |> JSON.encode!() |> Script.parse()
    script
  end

  defp user(text), do: %Message{role: :user, content: [{:text, text}]}

  defp assistant(events) do
    calls = for {:tool_call, call} <- events, do: {:tool_call, call}
    text = for {:text, text} <- events, do: {:text, text}
    %Message{role: :assistant, content: text ++ calls}
  end

  defp result(id, text),
    do: %Message{role: :tool, content: [{:tool_result, id, [{:text, text}], false}]}

  defp calls(events), do: for({:tool_call, %ToolCall{} = call} <- events, do: call)

  describe "parse/1" do
    test "reads every edit kind with optional reply and done" do
      assert [
               %{
                 reply: "On it.",
                 done: "Done.",
                 edits: [
                   {:create, "lib/new.ex", "new\n"},
                   {:write, "README.md", "whole\n"},
                   {:edit, "lib/app.ex", "old", "new"},
                   {:delete, "lib/old.ex"}
                 ]
               },
               %{reply: nil, edits: [], done: nil}
             ] =
               parse!([
                 %{
                   "reply" => "On it.",
                   "edits" => [
                     %{"create" => "lib/new.ex", "text" => "new\n"},
                     %{"write" => "README.md", "text" => "whole\n"},
                     %{"edit" => "lib/app.ex", "old" => "old", "new" => "new"},
                     %{"delete" => "lib/old.ex"}
                   ],
                   "done" => "Done."
                 },
                 %{}
               ])
    end

    test "names the turn and edit that does not parse" do
      assert {:error, "turn 2: edit 1: " <> _} =
               Script.parse(~s([{"reply": "ok"}, {"edits": [{"rename": "a.ex"}]}]))
    end

    test "refuses unknown fields, paths outside the project, and two edits to one file" do
      assert {:error, "turn 1: a turn takes reply, edits, done, not prompt"} =
               Script.parse(~s([{"prompt": "hi"}]))

      assert {:error, "turn 1: edit 1: \"../x\" is not a path inside the project"} =
               Script.parse(~s([{"edits": [{"delete": "../x"}]}]))

      assert {:error, "turn 1: a.ex is edited twice" <> _} =
               Script.parse(~s([{"edits": [{"delete": "a.ex"}, {"create": "a.ex", "text": ""}]}]))
    end

    test "refuses text that is not a JSON list" do
      assert {:error, "the script is a JSON list of turns"} = Script.parse(~s({"turns": []}))
      assert {:error, "the script is not JSON" <> _} = Script.parse("[")
    end
  end

  describe "respond/2" do
    test "a prompt with no edits gets its reply and ends the turn" do
      script = parse!([%{"reply" => "Hello."}])
      assert [{:text, "Hello."}, {:finish, :stop}] = Script.respond(script, [user("hi")])
    end

    test "a turn with no edits still shows its done text" do
      script = parse!([%{"reply" => "A", "done" => "B"}, %{"done" => "only done"}])

      assert [{:text, "A"}, {:text, "B"}, {:finish, :stop}] = Script.respond(script, [user("hi")])

      history = [user("one"), %Message{role: :assistant, content: [{:text, "A"}]}, user("two")]
      assert [{:text, "only done"}, {:finish, :stop}] = Script.respond(script, history)
    end

    test "each prompt in a conversation plays the next turn" do
      script = parse!([%{"reply" => "first"}, %{"reply" => "second"}])

      history = [
        user("one"),
        %Message{role: :assistant, content: [{:text, "first"}]},
        user("two")
      ]

      assert [{:text, "second"}, {:finish, :stop}] = Script.respond(script, history)
    end

    test "a prompt past the end of the script says so" do
      assert [{:text, "The stand-in agent has no scripted turn for prompt 1."}, {:finish, :stop}] =
               Script.respond([], [user("hi")])
    end

    test "creations need no read and are written at once" do
      script = parse!([%{"edits" => [%{"create" => "lib/new.ex", "text" => "x\n"}]}])
      events = Script.respond(script, [user("go")])

      assert [
               %ToolCall{
                 name: "write_file",
                 arguments: %{
                   "path" => "lib/new.ex",
                   "mode" => "create",
                   "content" => "x\n",
                   "expected_revision" => "absent"
                 }
               }
             ] = calls(events)

      assert {:finish, :tool_calls} in events
    end

    test "changes to existing files read them first, then edit with the revisions the reads reported" do
      script =
        parse!([
          %{
            "reply" => "Editing.",
            "edits" => [
              %{"edit" => "lib/app.ex", "old" => "a", "new" => "b"},
              %{"create" => "lib/new.ex", "text" => "x"},
              %{"delete" => "lib/old.ex"}
            ],
            "done" => "Finished."
          }
        ])

      first = Script.respond(script, [user("go")])
      assert {:text, "Editing."} = hd(first)
      reads = calls(first)
      assert Enum.map(reads, & &1.name) == ["read_file", "read_file"]
      assert Enum.map(reads, & &1.arguments["path"]) == ["lib/app.ex", "lib/old.ex"]

      [app_read, old_read] = reads

      after_reads = [
        user("go"),
        assistant(first),
        result(app_read.id, "a\n[expected_revision: rev-app]"),
        result(old_read.id, "gone\n[expected_revision: rev-old]")
      ]

      second = Script.respond(script, after_reads)

      assert [
               %ToolCall{name: "edit_file", arguments: edit},
               %ToolCall{name: "write_file", arguments: %{"mode" => "create"}},
               %ToolCall{name: "delete_file", arguments: delete}
             ] = calls(second)

      assert edit == %{
               "path" => "lib/app.ex",
               "expected_revision" => "rev-app",
               "edits" => [%{"old_text" => "a", "new_text" => "b"}]
             }

      assert delete == %{"path" => "lib/old.ex", "expected_revision" => "rev-old"}

      after_edits =
        after_reads ++
          [assistant(second)] ++ Enum.map(calls(second), &result(&1.id, "ok"))

      assert [{:text, "Finished."}, {:finish, :stop}] = Script.respond(script, after_edits)
    end

    test "a whole-file write uses the read revision and replace mode" do
      script = parse!([%{"edits" => [%{"write" => "README.md", "text" => "new\n"}]}])
      [read] = script |> Script.respond([user("go")]) |> calls()

      history = [
        user("go"),
        %Message{role: :assistant, content: [{:tool_call, read}]},
        result(read.id, "old\n[expected_revision: rev-1]")
      ]

      assert [
               %ToolCall{
                 name: "write_file",
                 arguments: %{"mode" => "replace", "expected_revision" => "rev-1"}
               }
             ] = script |> Script.respond(history) |> calls()
    end
  end
end
