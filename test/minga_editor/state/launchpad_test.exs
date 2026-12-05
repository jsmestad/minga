defmodule MingaEditor.State.LaunchpadTest do
  use ExUnit.Case, async: true

  alias MingaEditor.State.Launchpad

  @moduletag :tmp_dir

  defp home(opts) do
    defaults = [project_root: "/work/minga", place: :project, git: nil, recents: [], projects: []]
    Launchpad.new(Keyword.merge(defaults, opts))
  end

  describe "item_ids/2" do
    test "recent files, then Minga's tasks, then the next actions" do
      lp = home(recents: ["a.ex", "b.ex"])

      assert Launchpad.item_ids(lp, ["task-7"]) == [
               "recent-1",
               "recent-2",
               "task-7",
               "action-project_find_file",
               "action-agent_new_task",
               "action-toggle_file_tree",
               "action-project_switch"
             ]
    end

    test "outside a project the rows are recent projects" do
      lp = home(project_root: nil, place: :outside, projects: ["/a", "/b"])

      assert Launchpad.item_ids(lp, []) == [
               "project-1",
               "project-2",
               "action-project_switch",
               "action-find_file",
               "action-project_add"
             ]
    end

    test "a folder that is not a project offers the file tree first" do
      lp = home(project_root: "/tmp/notes", place: :folder)
      assert lp.focused_id == "action-toggle_file_tree"
    end
  end

  describe "activation resolution" do
    test "number keys select the recent collection for the current place" do
      project = home(recents: ["lib/a.ex"], projects: ["/other"])
      outside = home(project_root: nil, place: :outside, recents: ["a.ex"], projects: ["/other"])

      assert Launchpad.numbered_activation(project, 1) == {:edit, "/work/minga/lib/a.ex"}
      assert Launchpad.numbered_activation(project, 2) == nil
      assert Launchpad.numbered_activation(outside, 1) == {:open_project, "/other"}
    end

    test "IDs name their own collection and malformed or unoffered items do not resolve" do
      lp = home(recents: ["lib/a.ex"], projects: ["/other"])

      for {id, expected} <- [
            {"recent-+01", {:edit, "/work/minga/lib/a.ex"}},
            {"project-1", {:open_project, "/other"}},
            {"task-session-0", {:conversation, "session-0"}},
            {"task-session-37", {:conversation, "session-37"}},
            {"action-project_find_file", {:command, :project_find_file}},
            {"action-find_file", nil},
            {"recent-0", nil},
            {"recent--1", nil},
            {"recent-9", nil},
            {"project-1x", nil},
            {"task-", nil},
            {"unknown", nil}
          ] do
        assert Launchpad.activation(lp, id) == expected
      end
    end
  end

  describe "move_focus/3" do
    test "moves over rows and tasks and clamps at the edges" do
      lp = home(recents: ["a.ex"])
      assert lp.focused_id == "recent-1"

      assert Launchpad.move_focus(lp, :prev, []).focused_id == "recent-1"
      assert Launchpad.move_focus(lp, :next, ["task-3"]).focused_id == "task-3"
      assert Launchpad.move_focus(lp, :last, []).focused_id == "action-project_switch"
    end

    test "gg goes to the first row" do
      lp = home(recents: ["a.ex"]) |> Launchpad.move_focus(:last, [])
      lp = lp |> Launchpad.press_g([]) |> Launchpad.press_g([])

      assert lp.focused_id == "recent-1"
      refute lp.pending_g?
    end
  end

  describe "new/1 reads the root" do
    test "a root with a project marker is a project, any other directory a folder", %{
      tmp_dir: dir
    } do
      project = Path.join(dir, "project")
      folder = Path.join(dir, "folder")
      File.mkdir_p!(project)
      File.mkdir_p!(folder)
      File.write!(Path.join(project, "mix.exs"), "")

      assert Launchpad.new(project_root: project, recents: [], git: nil).place == :project
      assert Launchpad.new(project_root: folder, recents: [], git: nil).place == :folder
      assert Launchpad.new(project_root: nil, projects: []).place == :outside
    end
  end

  describe "tasks/3" do
    alias MingaEditor.Agent.Tasks
    alias MingaEditor.Agent.UIState
    alias MingaEditor.State.Conversation

    defp followed(specs) do
      Enum.reduce(specs, {Tasks.new(), %{}}, fn {id, root}, {tasks, conversations} ->
        pid = start_supervised!({Minga.Test.StubServer, []}, id: id)
        conversation = Conversation.new(id, UIState.new(), root) |> Conversation.attach(pid)
        tasks = Tasks.follow(tasks, pid, 0, session_id: id, title: "Goal #{id}")
        {tasks, Map.put(conversations, id, conversation)}
      end)
    end

    defp listed(tasks, conversations, home),
      do: tasks |> Launchpad.tasks(conversations, home) |> Enum.map(&elem(&1, 0)) |> Enum.sort()

    test "a project's home lists that project's tasks and tasks tied to no project" do
      {tasks, conversations} = followed([{"a", "/work/minga"}, {"b", "/work/other"}, {"c", nil}])

      assert listed(tasks, conversations, home([])) == ["a", "c"]
    end

    test "an aliased home lists the project's tasks and keeps its open path", %{tmp_dir: dir} do
      project = Path.join(dir, "project")
      alias_root = Path.join(dir, "alias")
      other = Path.join(project, "other")
      File.mkdir_p!(other)
      File.ln_s!(project, alias_root)
      {:ok, project_root} = Minga.Project.Root.canonical_path(project)
      {:ok, other_root} = Minga.Project.Root.canonical_path(other)

      {tasks, conversations} = followed([{"a", project_root}, {"b", other_root}])
      home = home(project_root: alias_root, recents: ["note.txt"])

      assert listed(tasks, conversations, home) == ["a"]
      assert home.root == alias_root
      assert Launchpad.numbered_activation(home, 1) == {:edit, Path.join(alias_root, "note.txt")}
    end

    test "remote task associations still use the original local tree spelling", %{tmp_dir: dir} do
      project = Path.join(dir, "project")
      alias_root = Path.join(dir, "alias")
      File.mkdir_p!(project)
      File.ln_s!(project, alias_root)
      {:ok, project_root} = Minga.Project.Root.canonical_path(project)

      {tasks, conversations} = followed([{"a", alias_root}, {"b", project_root}])

      conversations =
        Map.new(conversations, fn {id, conversation} ->
          remote = Conversation.RemoteSession.new("server", id)
          {id, Conversation.set_remote_session(conversation, remote)}
        end)

      assert listed(tasks, conversations, home(project_root: alias_root)) == ["a"]
    end

    test "outside a project every task is listed" do
      {tasks, conversations} = followed([{"a", "/work/minga"}, {"b", "/work/other"}])

      assert listed(tasks, conversations, home(project_root: nil, place: :outside)) == ["a", "b"]
    end

    test "a conversation that was opened and never prompted is not listed" do
      pid = start_supervised!({Minga.Test.StubServer, []})
      conversation = Conversation.new("unprompted", UIState.new(), "/work/minga")
      conversations = %{"unprompted" => Conversation.attach(conversation, pid)}

      tasks = Tasks.follow(Tasks.new(), pid, 0, session_id: "unprompted")

      assert listed(tasks, conversations, home([])) == []
    end

    test "a task with no matching conversation is not listed" do
      {tasks, _conversations} = followed([{"a", "/work/minga"}])

      assert listed(tasks, %{}, home([])) == []
    end
  end

  describe "mark_waiting/2" do
    test "marks the recent projects with unsaved text waiting, comparing canonical roots", %{
      tmp_dir: dir
    } do
      waiting = Path.join(dir, "waiting")
      clean = Path.join(dir, "clean")
      File.mkdir_p!(waiting)
      File.mkdir_p!(clean)
      outside = home(project_root: nil, place: :outside, projects: [waiting, clean])

      marked =
        Launchpad.mark_waiting(outside, [
          %{root: waiting <> "/", files: 2},
          %{root: nil, files: 1}
        ])

      assert Launchpad.waiting?(marked, waiting)
      refute Launchpad.waiting?(marked, clean)
    end
  end

  describe "accept_git/2" do
    test "takes the branch and change count of the repository the root is in" do
      event = %Minga.Events.GitStatusEvent{
        git_root: "/work/minga",
        entries: [:a, :b],
        branch: "main",
        ahead: 0,
        behind: 0
      }

      assert Launchpad.accept_git(home([]), event).git == %{branch: "main", changed: 2}

      other = %{event | git_root: "/work/other"}
      assert Launchpad.accept_git(home([]), other).git == nil
    end
  end
end
