defmodule MingaEditor.Agent.ActivityTest do
  use ExUnit.Case, async: true

  alias MingaAgent.TodoItem
  alias MingaEditor.Agent.Activity

  describe "progress/1" do
    test "is the step Minga has reached through its plan, or nil without one" do
      assert Activity.progress(Activity.new()) == nil

      todos =
        for {status, id} <- Enum.with_index([:done, :in_progress, :pending]),
            do: %TodoItem{id: "#{id}", description: "step #{id}", status: status}

      assert Activity.progress(Activity.set_todos(Activity.new(), todos)) == {2, 3}

      blocked = List.replace_at(todos, 1, %{Enum.at(todos, 1) | status: :blocked})
      assert Activity.progress(Activity.set_todos(Activity.new(), blocked)) == {2, 3}

      done = Enum.map(todos, &%{&1 | status: :done})
      assert Activity.progress(Activity.set_todos(Activity.new(), done)) == {3, 3}
    end
  end

  describe "turn projection" do
    test "finish_turn clears the live tool while preserving the plan and the task's last file" do
      todo = %TodoItem{id: "1", description: "Inspect files", status: :in_progress}
      author = Activity.task_author("task-1")

      activity =
        Activity.new()
        |> Activity.set_todos([todo])
        |> Activity.start_tool("call-1", "read_file", %{"path" => "lib/a.ex"})
        |> Activity.record_file(author, "lib/a.ex", "/p/lib/a.ex")
        |> Activity.finish_turn()

      assert Activity.active_tool_name(activity) == nil
      assert activity.active_action == ""
      assert Activity.progress(activity) == {1, 1}
      assert Activity.current_file(activity, author) == {"/p/lib/a.ex", "lib/a.ex"}
    end

    test "restored concurrent calls with the same name retire separately" do
      activity = Activity.restore_running_tools(Activity.new(), [{"a", "shell"}, {"b", "shell"}])
      activity = Activity.start_tool(activity, "b", "shell", %{"command" => "ls"})
      activity = Activity.finish_tool(activity, "b")
      assert Activity.active_tool_name(activity) == "shell"
      # A restored call is known by name only, so its sentence names no target.
      assert activity.active_action == "Running"
      assert activity.tool_count == 2

      activity = Activity.finish_tool(activity, "a")
      assert Activity.active_tool_name(activity) == nil
      assert activity.active_action == "Thinking"
    end
  end

  describe "apply_status/2" do
    setup do
      %{running: Activity.start_tool(Activity.new(), "call-1", "shell", %{})}
    end

    test "every Session status maps to its turn transition", %{running: running} do
      idle = Activity.finish_turn(running)

      for {status, from, expected} <- [
            {:thinking, Activity.new(), Activity.start_turn(Activity.new())},
            {:tool_executing, Activity.new(), Activity.start_turn(Activity.new())},
            {:thinking, running, running},
            {:idle, running, idle},
            {:error, Activity.finish_tool(running, "call-1"), idle},
            {:plan, Activity.finish_tool(running, "call-1"), idle},
            {:error, running, running},
            {:plan, running, running},
            {:approval_waiting, running, running}
          ] do
        assert Activity.apply_status(from, status) == expected,
               "#{status} from #{inspect(from.active_action)}"
      end
    end

    test "a turn after an idle status counts its tools from zero", %{running: running} do
      next = running |> Activity.apply_status(:idle) |> Activity.apply_status(:thinking)

      assert next.active_action == "Thinking"
      assert next.tool_count == 0
    end
  end
end
