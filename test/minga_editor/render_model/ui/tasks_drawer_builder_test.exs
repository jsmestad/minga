defmodule MingaEditor.RenderModel.UI.TasksDrawerBuilderTest do
  @moduledoc "Keeps task text within display and wire bounds without losing the truncation reason."

  use ExUnit.Case, async: true

  alias Minga.Frontend.Adapter.GUI.TasksDrawerEncoder
  alias MingaAgent.ToolApproval.Preview
  alias MingaAgent.ToolApproval.Public
  alias MingaAgent.ToolApproval.Target
  alias MingaEditor.Agent.Tasks
  alias MingaEditor.RenderModel.UI.TasksDrawerBuilder
  alias MingaEditor.Shell.Traditional.Drawers

  describe "fit/1" do
    test "keeps text a row can show and cuts longer text to the limit, ending in an ellipsis" do
      assert TasksDrawerBuilder.fit("Add tests") == "Add tests"

      cut = TasksDrawerBuilder.fit(String.duplicate("é", 1_000))
      assert String.length(cut) == 400
      assert String.ends_with?(cut, "…")
    end
  end

  describe "bound/1" do
    test "keeps a short view whole and ends a long one with how many lines are left" do
      assert TasksDrawerBuilder.bound(["a", "b"]) == ["a", "b"]
      assert TasksDrawerBuilder.bound([]) == []

      lines = for n <- 1..5_003, do: "+ line #{n}"
      bounded = TasksDrawerBuilder.bound(lines)
      assert Enum.at(bounded, 5_000) == "… 3 more lines, in the conversation"
      assert Enum.at(bounded, 5_001) == nil
    end

    test "cuts a line longer than a view line carries, ending in an ellipsis" do
      [line] = TasksDrawerBuilder.bound([String.duplicate("é", 40_000)])
      assert byte_size(line) <= 16_384 + 3
      assert String.valid?(line)
      assert String.ends_with?(line, "…")
    end
  end

  test "a request far larger than the wire carries still builds and encodes" do
    pid = spawn(fn -> :ok end)
    goal = String.duplicate("x", 70_000)
    lines = for n <- 1..70_000, do: "+ line #{n}"

    approval =
      Public.new(
        Target.new("session-1", "request-1", "call-1"),
        "write_file",
        %{"path" => "big.ex"},
        Preview.new(:diff, String.duplicate("big.ex ", 20_000), lines)
      )

    tasks =
      Tasks.new()
      |> Tasks.follow(pid, 0, title: goal)
      |> Tasks.observe(pid, {:approval_pending, approval}, 1)

    {drawers, _hidden} = Drawers.open(%Drawers{}, :tasks)
    [row_id] = TasksDrawerBuilder.row_ids(tasks)

    list = TasksDrawerBuilder.build(tasks, Drawers.select(drawers, row_id), 1, true, nil)

    assert [
             %{
               title: title,
               detail: ["Open the task to inspect its request."],
               actions: [{"↩", "Open conversation"}],
               approval_offer: 0
             }
           ] =
             list.rows

    assert String.length(title) == 400
    assert is_binary(TasksDrawerEncoder.encode_command(list))

    {:ok, entry} = Tasks.fetch(tasks, pid)
    lines = TasksDrawerBuilder.diff_lines(entry)
    assert Enum.at(lines, 5_000) =~ "more lines"
    assert Enum.at(lines, 5_001) == nil

    diff =
      TasksDrawerBuilder.build(
        tasks,
        Drawers.show(drawers, {:diff, row_id, list.key_offer}),
        1,
        true,
        nil
      )

    assert diff.view == :list
    assert diff.key_offer == 0
    assert is_binary(TasksDrawerEncoder.encode_command(diff))
  end

  test "list and Diff retain the distinguishing suffix of a long, representable approval" do
    pid = spawn(fn -> :ok end)
    prefix = String.duplicate("common/", 80)
    {drawers, _hidden} = Drawers.open(%Drawers{}, :tasks)

    for file <- ["api.txt", "web.txt"] do
      path = prefix <> file

      approval =
        Public.new(
          Target.new("session-1", file, "call-1"),
          "write_file",
          %{"path" => path},
          Preview.new(:diff, path, ["+hello"])
        )

      tasks =
        Tasks.new()
        |> Tasks.follow(pid, 0, title: "Edit file")
        |> Tasks.observe(pid, {:approval_pending, approval}, 1)

      [row] = TasksDrawerBuilder.row_ids(tasks)
      selected = Drawers.select(drawers, row)
      list = TasksDrawerBuilder.build(tasks, selected, 1, true, nil)
      assert [%{detail: [^path]}] = list.rows

      diff =
        TasksDrawerBuilder.build(
          tasks,
          Drawers.show(selected, {:diff, row, list.key_offer}),
          1,
          true,
          nil
        )

      assert String.ends_with?(diff.view_title, path)
    end
  end

  test "a task that waits for you to save a file needs you, says which file, and offers only Open and Stop" do
    pid = spawn(fn -> :ok end)

    tasks =
      Tasks.new()
      |> Tasks.follow(pid, 0, title: "Record refunds")
      |> Tasks.observe(pid, {:status_changed, :tool_executing}, 1)
      |> Tasks.observe(pid, {:tool_waiting_for_save, "e1", "lib/ledger.ex"}, 1)

    {drawers, _hidden} = Drawers.open(%Drawers{}, :tasks)
    [row_id] = TasksDrawerBuilder.row_ids(tasks)
    drawer = TasksDrawerBuilder.build(tasks, Drawers.select(drawers, row_id), 1, true, nil)

    assert [%{state: :needs_you, words: words, detail: [], actions: actions}] = drawer.rows
    assert words == "Needs you · Waiting for you to save lib/ledger.ex"
    assert actions == [{"↩", "Open conversation"}, {"x", "Stop"}]
    assert [{:needs_you, 1}] = drawer.counts
    assert is_binary(TasksDrawerEncoder.encode_command(drawer))
  end

  test "a provider failure far larger than a view line still builds and encodes" do
    pid = spawn(fn -> :ok end)
    body = String.duplicate("<html>error page</html>", 10_000)

    tasks =
      Tasks.new()
      |> Tasks.follow(pid, 0, title: "Run the suite")
      |> Tasks.observe(pid, {:status_changed, :thinking}, 1)
      |> Tasks.observe(pid, {:error, body}, 2)

    {drawers, _hidden} = Drawers.open(%Drawers{}, :tasks)
    [row_id] = TasksDrawerBuilder.row_ids(tasks)

    output =
      TasksDrawerBuilder.build(tasks, Drawers.show(drawers, {:output, row_id}), 3, true, nil)

    assert Enum.all?(output.view_lines, &(byte_size(&1) <= 16_384 + 3))
    assert is_binary(TasksDrawerEncoder.encode_command(output))
  end
end
