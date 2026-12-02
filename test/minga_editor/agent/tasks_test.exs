defmodule MingaEditor.Agent.TasksTest do
  use ExUnit.Case, async: true

  alias MingaAgent.Event.ToolEnd
  alias MingaAgent.Event.ToolStart
  alias MingaAgent.ToolApproval.Preview
  alias MingaAgent.ToolApproval.Public
  alias MingaAgent.ToolApproval.Target
  alias MingaAgent.TodoItem
  alias MingaEditor.Agent.Tasks
  alias MingaEditor.Agent.Tasks.Entry
  alias MingaEditor.Agent.Tasks.Subagent

  defp session, do: spawn(fn -> :ok end)

  defp approval(id) do
    Public.new(
      Target.new("session-#{id}", "request-#{id}", "call-#{id}"),
      "write_file",
      %{"path" => "test/usage_limit_test.exs"},
      Preview.new(:diff, "Create test/usage_limit_test.exs +86", ["+ defmodule"])
    )
  end

  defp entry(tasks, pid) do
    {:ok, entry} = Tasks.fetch(tasks, pid)
    entry
  end

  defp state(tasks, pid), do: tasks |> entry(pid) |> Entry.state()

  describe "a task's state" do
    setup do
      pid = session()
      {:ok, pid: pid, tasks: Tasks.follow(Tasks.new(), pid, 0, title: "Add tests")}
    end

    test "every state a task shows comes from its session's events", %{pid: pid, tasks: tasks} do
      cases = [
        {[], nil},
        {[{:status_changed, :thinking}], :working},
        {[{:status_changed, :thinking}, {:status_changed, :idle}], :done},
        {[{:status_changed, :thinking}, {:approval_pending, approval(1)}], :needs_you},
        {[{:status_changed, :thinking}, {:retry_scheduled, 40_000, "HTTP 429"}], :waiting},
        {[{:status_changed, :thinking}, {:model_limit_reached, "Pro limit reached"}], :waiting},
        {[{:status_changed, :thinking}, {:error, "test run crashed"}], :failed},
        {[{:question_requested, :q1, "Which file?"}], :needs_you},
        {[{:question_requested, :q1, "Which file?"}, {:question_answered, :q1}], nil},
        {[{:status_changed, :thinking}, {:status_changed, :stopped}], :stopped},
        # A restored conversation that never ran a turn is at rest, not stopped.
        {[{:status_changed, :stopped}], nil},
        {[{:status_changed, :idle}, {:status_changed, :stopped}], nil}
      ]

      for {events, expected} <- cases do
        observed = Enum.reduce(events, tasks, &Tasks.observe(&2, pid, &1, 10))

        assert state(observed, pid) == expected,
               "#{inspect(events)} should be #{inspect(expected)}"
      end
    end

    test "a session's turn can be stopped while it reports one, without counting as progress", %{
      pid: pid,
      tasks: tasks
    } do
      assert Tasks.stoppable(tasks) == []
      {:ok, before} = Tasks.fetch(tasks, pid)

      working = Tasks.observe(tasks, pid, {:stop_target_changed, {"record", "turn-1"}}, 9_999)
      assert Tasks.stoppable(working) == [{pid, {"record", "turn-1"}}]

      {:ok, entry} = Tasks.fetch(working, pid)
      assert entry.changed_at == before.changed_at

      ended = Tasks.observe(working, pid, {:stop_target_changed, nil}, 9_999)
      assert Tasks.stoppable(ended) == []
    end

    test "a restarted session has no turn to stop until it reports one", %{pid: pid, tasks: tasks} do
      working = Tasks.observe(tasks, pid, {:stop_target_changed, {"record", "turn-1"}}, 1)
      replacement = session()

      assert working |> Tasks.replace(pid, replacement, 2) |> Tasks.stoppable() == []
    end

    test "an open approval needs you before any other state", %{pid: pid, tasks: tasks} do
      tasks =
        tasks
        |> Tasks.observe(pid, {:error, "boom"}, 1)
        |> Tasks.observe(pid, {:approval_pending, approval(1)}, 2)

      assert state(tasks, pid) == :needs_you
    end

    test "the session resolving the approval clears it, and only the request it names", %{
      pid: pid,
      tasks: tasks
    } do
      pending = Tasks.observe(tasks, pid, {:approval_pending, approval(1)}, 1)

      assert pending
             |> Tasks.observe(pid, {:approval_resolved, approval(2).target, :approve}, 2)
             |> state(pid) ==
               :needs_you

      resolved =
        Tasks.observe(pending, pid, {:approval_resolved, approval(1).target, :approve}, 2)

      assert Tasks.approval(resolved, pid) == nil
    end

    test "a retried request that streams output is working again", %{pid: pid, tasks: tasks} do
      retrying =
        tasks
        |> Tasks.observe(pid, {:status_changed, :thinking}, 1)
        |> Tasks.observe(pid, {:retry_scheduled, 2_000, "HTTP 429"}, 2)
        |> Tasks.observe(pid, {:status_changed, :thinking}, 3)

      assert state(retrying, pid) == :waiting
      assert retrying |> Tasks.observe(pid, :output_streamed, 4) |> state(pid) == :working
    end

    test "a usage limit waits until the next turn starts", %{pid: pid, tasks: tasks} do
      limited =
        tasks
        |> Tasks.observe(pid, {:status_changed, :error}, 1)
        |> Tasks.observe(pid, {:model_limit_reached, "Pro limit reached"}, 1)

      assert limited |> Tasks.observe(pid, :output_streamed, 2) |> state(pid) == :waiting

      assert limited |> Tasks.observe(pid, {:status_changed, :thinking}, 3) |> state(pid) ==
               :working
    end

    test "working again clears a failure; a finished turn clears waiting", %{
      pid: pid,
      tasks: tasks
    } do
      failed = Tasks.observe(tasks, pid, {:error, "boom"}, 1)

      assert failed |> Tasks.observe(pid, {:status_changed, :thinking}, 2) |> state(pid) ==
               :working

      waiting =
        tasks
        |> Tasks.observe(pid, {:status_changed, :thinking}, 1)
        |> Tasks.observe(pid, {:retry_scheduled, 1_000, "HTTP 429"}, 2)

      assert waiting |> Tasks.observe(pid, {:status_changed, :idle}, 3) |> state(pid) == :done
    end
  end

  describe "a task that waits for you to save a file" do
    setup do
      pid = session()

      tasks =
        Tasks.new()
        |> Tasks.follow(pid, 0, title: "Record refunds")
        |> Tasks.observe(pid, {:status_changed, :tool_executing}, 1)
        |> Tasks.observe(
          pid,
          {:tool_started, %ToolStart{tool_call_id: "e1", name: "edit_file"}},
          1
        )
        |> Tasks.observe(pid, {:tool_waiting_for_save, "e1", "lib/ledger.ex"}, 2)

      {:ok, pid: pid, tasks: tasks}
    end

    test "needs you, and says which file to save", %{pid: pid, tasks: tasks} do
      assert state(tasks, pid) == :needs_you
      assert Tasks.needs_you_count(tasks) == 1

      assert Entry.words(entry(tasks, pid), 2) ==
               "Needs you · Waiting for you to save lib/ledger.ex"

      assert Entry.request(entry(tasks, pid)) == nil
    end

    test "works again once the edit is made or refused", %{pid: pid, tasks: tasks} do
      ended = %ToolEnd{tool_call_id: "e1", name: "edit_file", outcome: :complete}
      assert tasks |> Tasks.observe(pid, {:tool_ended, ended}, 3) |> state(pid) == :working
      assert tasks |> Tasks.observe(pid, {:tool_interrupted, "e1"}, 3) |> state(pid) == :working
    end

    test "a stop or a finished turn ends the wait", %{pid: pid, tasks: tasks} do
      assert tasks |> Tasks.observe(pid, {:status_changed, :stopped}, 3) |> state(pid) == :stopped
      assert tasks |> Tasks.observe(pid, {:status_changed, :idle}, 3) |> state(pid) == :done
    end

    test "an approval is asked before the wait is shown", %{pid: pid, tasks: tasks} do
      asking = Tasks.observe(tasks, pid, {:approval_pending, approval(1)}, 3)
      assert Entry.words(entry(asking, pid), 3) == "Needs you · wants to change a file"
    end
  end

  describe "a task's words" do
    setup do
      pid = session()
      {:ok, pid: pid, tasks: Tasks.follow(Tasks.new(), pid, 0)}
    end

    test "name what the task is doing in the state's own word", %{pid: pid, tasks: tasks} do
      todos = [
        %TodoItem{id: "1", description: "Read", status: :done},
        %TodoItem{id: "2", description: "Edit", status: :in_progress},
        %TodoItem{id: "3", description: "Test", status: :pending}
      ]

      working =
        tasks
        |> Tasks.observe(pid, {:status_changed, :tool_executing}, 1)
        |> Tasks.observe(
          pid,
          {:tool_started, %ToolStart{tool_call_id: "t1", name: "edit_file"}},
          1
        )
        |> Tasks.observe(pid, {:todo_plan_updated, todos}, 1)

      assert Entry.words(entry(working, pid), 1) == "Editing · step 2 of 3"

      needs_you = Tasks.observe(tasks, pid, {:approval_pending, approval(1)}, 1)

      assert Entry.words(entry(needs_you, pid), 1) ==
               "Needs you · wants to change a file"

      waiting = Tasks.observe(tasks, pid, {:retry_scheduled, 40_000, "HTTP 429"}, 0)
      assert Entry.words(entry(waiting, pid), 0) == "Waiting · rate limited, retry in 40 s"
      assert Entry.words(entry(waiting, pid), 39_500) == "Waiting · rate limited, retry in 1 s"

      failed = Tasks.observe(tasks, pid, {:error, "test run crashed"}, 1)
      assert Entry.words(entry(failed, pid), 1) == "Failed · test run crashed"

      goal_only = Tasks.observe(tasks, pid, {:title_changed, "Add tests"}, 1)
      assert Entry.words(entry(goal_only, pid), 1) == "Starting"
    end

    test "a task is titled by its first goal and keeps it", %{pid: pid, tasks: tasks} do
      assert Entry.title(entry(tasks, pid)) == "New task"

      named =
        tasks
        |> Tasks.name(pid, "Add tests for the classifier\nwith a table")
        |> Tasks.name(pid, "Something later")

      assert Entry.title(entry(named, pid)) == "Add tests for the classifier"

      renamed = Tasks.observe(named, pid, {:title_changed, "Usage-limit tests"}, 1)
      assert Entry.title(entry(renamed, pid)) == "Usage-limit tests"
    end
  end

  describe "following sessions" do
    test "a session is followed from its subscription, and a late event cannot bring a stopped one back" do
      pid = session()

      assert Tasks.new() |> Tasks.observe(pid, {:status_changed, :thinking}, 1) |> Tasks.empty?()

      followed = Tasks.observe(Tasks.new(), pid, {:credentials_status, true}, 1)
      assert {:ok, _entry} = Tasks.fetch(followed, pid)

      forgotten = Tasks.forget(followed, pid)
      assert forgotten |> Tasks.observe(pid, {:status_changed, :idle}, 2) |> Tasks.empty?()
    end

    test "a session becomes a task row only once it has a goal" do
      cases = [
        {"an opened, never prompted conversation", [], false},
        {"a connection that comes and goes",
         [{:credentials_status, true}, {:connection_changed, :ready}], false},
        {"a provider failure before any prompt", [{:error, "provider exited"}], false},
        {"its first prompt names it", [{:title_changed, "Add tests"}], true},
        {"a prompt starts work", [{:status_changed, :thinking}], true},
        {"a finished turn", [{:status_changed, :thinking}, {:status_changed, :idle}], true},
        {"an untitled turn that fails", [{:status_changed, :thinking}, {:error, "HTTP 500"}],
         true},
        {"an untitled turn that is stopped",
         [{:status_changed, :thinking}, {:status_changed, :stopped}], true},
        {"an approval asks for you", [{:approval_pending, approval(1)}], true}
      ]

      for {label, events, shown?} <- cases do
        pid = session()

        tasks =
          Enum.reduce(events, Tasks.new() |> Tasks.follow(pid, 0), fn event, acc ->
            Tasks.observe(acc, pid, event, 1)
          end)

        assert Entry.goal?(entry(tasks, pid)) == shown?, label

        assert Enum.any?(Tasks.tree(tasks), &match?(%{item: %Entry{pid: ^pid}}, &1)) == shown?,
               label

        assert Tasks.empty?(tasks) == not shown?, label
      end
    end

    test "a task started from the drawer has its goal from the start" do
      pid = session()
      id = make_ref()
      {tasks, _seq} = Tasks.start(Tasks.new(), id, "Add tests", 0)
      tasks = Tasks.bind(tasks, id, pid, 1)

      assert [%{item: %Entry{pid: ^pid, title: "Add tests"}}] = Tasks.tree(tasks)
    end

    test "a disconnected node's tasks are forgotten" do
      pid = session()
      tasks = Tasks.follow(Tasks.new(), pid, 0)

      assert tasks |> Tasks.forget_node(:other@host) |> Tasks.fetch(pid) ==
               Tasks.fetch(tasks, pid)

      assert tasks |> Tasks.forget_node(node()) |> Tasks.empty?()
    end
  end

  describe "the task tree" do
    test "orders top-level tasks needs-you first, then working, waiting, stopped, failed and done" do
      seeds = [
        done: [{:status_changed, :thinking}, {:status_changed, :idle}],
        failed: [{:error, "crashed"}],
        stopped: [{:status_changed, :thinking}, {:status_changed, :stopped}],
        waiting: [{:retry_scheduled, 40_000, "HTTP 429"}],
        working: [{:status_changed, :thinking}],
        needs_you: [{:approval_pending, approval(1)}]
      ]

      tasks =
        Enum.reduce(seeds, Tasks.new(), fn {name, events}, acc ->
          pid = session()
          acc = Tasks.follow(acc, pid, 0, title: Atom.to_string(name))
          Enum.reduce(events, acc, &Tasks.observe(&2, pid, &1, 1))
        end)

      assert Enum.map(Tasks.tree(tasks), &{title(&1.item), Tasks.Entry.state(&1.item)}) == [
               {"needs_you", :needs_you},
               {"working", :working},
               {"waiting", :waiting},
               {"stopped", :stopped},
               {"failed", :failed},
               {"done", :done}
             ]
    end

    test "lists needs-you first, then by state, with subagents beneath their task" do
      [done, working, asks, child] = for _ <- 1..4, do: session()

      tasks =
        Tasks.new()
        |> Tasks.follow(done, 0, title: "Docs")
        |> Tasks.observe(done, {:status_changed, :thinking}, 1)
        |> Tasks.observe(done, {:status_changed, :idle}, 2)
        |> Tasks.follow(working, 0, title: "Plan limit")
        |> Tasks.observe(working, {:status_changed, :thinking}, 3)
        |> Tasks.observe(
          working,
          {:tool_started,
           %ToolStart{tool_call_id: "s1", name: "subagent", args: %{"task" => "Fact-check"}}},
          4
        )
        |> Tasks.follow(asks, 0, title: "Tests")
        |> Tasks.observe(asks, {:approval_pending, approval(1)}, 1)
        |> Tasks.follow(child, 5, title: "Background audit", parent: working)

      assert Enum.map(Tasks.tree(tasks), fn %{item: item, depth: depth} ->
               {title(item), depth}
             end) == [
               {"Tests", 0},
               {"Plan limit", 0},
               {"Fact-check", 1},
               {"Background audit", 1},
               {"Docs", 0}
             ]

      assert Tasks.counts(tasks) == %{needs_you: 1, working: 2, done: 1}
      assert Tasks.needs_you_count(tasks) == 1
    end

    test "foreground subagents settle independently when provider call IDs repeat" do
      pid = session()
      first = {"request-1", "checkpoint-1", "same"}
      second = {"request-2", "checkpoint-2", "same"}

      start = fn key, title ->
        {:tool_started,
         %ToolStart{
           tool_call_id: "same",
           name: "subagent",
           invocation_key: key,
           args: %{"task" => title}
         }}
      end

      background = %ToolStart{
        tool_call_id: "s3",
        name: "subagent",
        args: %{"task" => "Bg", "background" => true}
      }

      completed = %ToolEnd{
        tool_call_id: "same",
        name: "subagent",
        invocation_key: first,
        outcome: :complete
      }

      failed = %ToolEnd{
        tool_call_id: "same",
        name: "subagent",
        invocation_key: second,
        outcome: :error,
        is_error: true
      }

      tasks =
        Tasks.new()
        |> Tasks.follow(pid, 0, title: "Review two changes")
        |> Tasks.observe(pid, start.(first, "One"), 1)
        |> Tasks.observe(pid, start.(second, "Two"), 1)
        |> Tasks.observe(pid, {:tool_started, background}, 1)
        |> Tasks.observe(pid, {:tool_ended, completed}, 2)
        |> Tasks.observe(pid, {:tool_ended, failed}, 2)

      assert [
               %Subagent{title: "One", state: :done, invocation_key: ^first},
               %Subagent{title: "Two", state: :failed, invocation_key: ^second}
             ] = entry(tasks, pid).subagents

      [_parent, one, two] = MingaEditor.RenderModel.UI.TasksDrawerBuilder.row_ids(tasks)
      refute one == two
    end

    test "a fan-out records report counts and each child's original Result in handback order" do
      pid = session()
      earlier = {"request", "older", "old"}
      first = {"request", "current", "first"}
      second = {"request", "current", "second"}
      tasks = Tasks.follow(Tasks.new(), pid, 0)

      tasks =
        Enum.reduce([earlier, first, second], tasks, fn {_, _, call} = key, acc ->
          event = %ToolStart{tool_call_id: call, name: "subagent", invocation_key: key}
          Tasks.observe(acc, pid, {:tool_started, event}, 1)
        end)

      tasks =
        Enum.reduce([earlier, second, first, second], tasks, fn {_, _, call} = key, acc ->
          event = %ToolEnd{
            tool_call_id: call,
            name: "subagent",
            outcome: :complete,
            invocation_key: key,
            result: "original #{call} result"
          }

          Tasks.observe(acc, pid, {:tool_ended, event}, 2)
        end)

      assert Enum.map(entry(tasks, pid).subagents, &{&1.invocation_key, &1.reports, &1.result}) ==
               [
                 {earlier, {1, 1}, "original old result"},
                 {first, {2, 2}, "original first result"},
                 {second, {1, 2}, "original second result"}
               ]
    end

    test "a restarted session keeps its task; a stopped one is forgotten" do
      [old, new, child] = for _ <- 1..3, do: session()

      tasks =
        Tasks.new()
        |> Tasks.follow(old, 0, title: "Tests")
        |> Tasks.observe(old, {:approval_pending, approval(1)}, 1)
        |> Tasks.follow(child, 1, title: "Child", parent: old)
        |> Tasks.observe(old, {:status_changed, :thinking}, 1)
        |> Tasks.observe(old, {:retry_scheduled, 1_000, "HTTP 429"}, 1)
        |> Tasks.replace(old, new, 2)

      assert Entry.title(entry(tasks, new)) == "Tests"
      assert Tasks.approval(tasks, new) == nil
      assert entry(tasks, new) |> Entry.state() == nil
      assert entry(tasks, child).parent == new
      assert Tasks.fetch(Tasks.forget(tasks, new), new) == :error
    end
  end

  describe "the needs-you alert" do
    setup do
      pid = session()
      {:ok, pid: pid, tasks: Tasks.follow(Tasks.new(), pid, 0, title: "Add tests")}
    end

    test "attention names the moment a task starts or stops needing you", %{pid: pid, tasks: idle} do
      asking = Tasks.observe(idle, pid, {:approval_pending, approval(1)}, 1)
      also_asking = Tasks.observe(asking, pid, {:question_requested, :q1, "Which file?"}, 2)
      answered = Tasks.observe(asking, pid, {:approval_resolved, approval(1).target, :approve}, 3)
      stranger = session()

      cases = [
        {idle, asking, :started},
        {Tasks.new(), asking, :started},
        {asking, also_asking, :unchanged},
        {asking, asking, :unchanged},
        {asking, answered, :ended},
        {asking, Tasks.forget(asking, pid), :ended},
        {idle, answered, :unchanged}
      ]

      for {before, now, expected} <- cases do
        assert Tasks.attention(before, now, pid) == expected
      end

      assert Tasks.attention(asking, asking, stranger) == :unchanged
    end

    test "an alert is posted, then withdrawn, and its task is still found by it", %{
      pid: pid,
      tasks: tasks
    } do
      id = <<1::128>>
      assert Tasks.posted_alert(tasks, pid) == nil
      assert Tasks.alerted_session(tasks, id) == :error

      posted = Tasks.post_alert(tasks, pid, id)
      assert Tasks.posted_alert(posted, pid) == id
      assert Tasks.alerted_session(posted, id) == {:ok, pid}

      withdrawn = Tasks.withdraw_alert(posted, pid)
      assert Tasks.posted_alert(withdrawn, pid) == nil
      assert Tasks.alerted_session(withdrawn, id) == {:ok, pid}
      assert Tasks.withdraw_alert(withdrawn, pid) == withdrawn

      assert Tasks.alerted_session(Tasks.forget(posted, pid), id) == :error
    end

    test "a restarted task keeps its alert's identity, withdrawn with the crashed session", %{
      pid: pid,
      tasks: tasks
    } do
      id = <<2::128>>
      new = session()
      restarted = tasks |> Tasks.post_alert(pid, id) |> Tasks.replace(pid, new, 5)

      assert Tasks.posted_alert(restarted, new) == nil
      assert Tasks.alerted_session(restarted, id) == {:ok, new}
    end
  end

  defp title(%Entry{} = entry), do: Entry.title(entry)
  defp title(%Subagent{title: title}), do: title
end
