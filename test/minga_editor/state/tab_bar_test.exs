defmodule MingaEditor.State.TabBarTest do
  use ExUnit.Case, async: true

  alias Minga.Buffer.Process, as: BufferProcess
  alias Minga.Project.FileRef
  alias MingaEditor.State.Buffers
  alias MingaEditor.State.Tab
  alias MingaEditor.State.Tab.Agent
  alias MingaEditor.State.TabBar
  alias MingaEditor.State.Workspace
  alias MingaEditor.State.Workspace.RemoteSession
  alias MingaEditor.VimState

  defp file_tab(id, label \\ ""), do: Tab.new_file(id, label)

  defp tab(:file, id, label), do: file_tab(id, label)
  defp tab(:agent, id, label), do: Tab.new_agent(id, label)

  defp tab_bar([{kind, label} | rest]) do
    tb = TabBar.new(tab(kind, 1, label))

    Enum.reduce(rest, tb, fn {kind, label}, acc ->
      {acc, _tab} = TabBar.add(acc, kind, label)
      acc
    end)
  end

  defp labels(tb), do: Enum.map(tb.tabs, & &1.label)
  defp active_label(tb), do: TabBar.active(tb).label

  defp buffer_for_path(path) do
    {:ok, pid} = BufferProcess.start_link(file_path: path)
    pid
  end

  defp tab_with_active_buffer(tab, buffer) do
    Tab.set_context(tab, %{buffers: %Buffers{active: buffer, list: [buffer], active_index: 0}})
  end

  defp two_workspaces do
    tb = TabBar.new(file_tab(1, "a.ex"))
    {tb, _} = TabBar.add(tb, :file, "b.ex")
    {tb, group1} = TabBar.add_workspace(tb, "Agent 1")
    tb = TabBar.move_tab_to_workspace(tb, 2, group1.id)
    {tb, group2} = TabBar.add_workspace(tb, "Agent 2")
    {tb, _} = TabBar.add(tb, :file, "c.ex")
    tb = TabBar.move_tab_to_workspace(tb, 3, group2.id)
    {tb, group1, group2}
  end

  describe "new/1, active/1, and active_index/1" do
    test "initializes the first tab as active with the next id" do
      tab = file_tab(1, "main.ex")
      tb = TabBar.new(tab)

      assert TabBar.count(tb) == 1
      assert TabBar.active(tb) == tab
      assert TabBar.active_index(tb) == 0
      assert tb.next_id == 2
    end

    test "new_empty/1 represents no active tab with nil" do
      tb = TabBar.new_empty()

      assert tb.tabs == []
      assert tb.active_id == nil
      assert tb.next_id == 1
      assert TabBar.active(tb) == nil
      assert TabBar.active_index(tb) == nil
      assert TabBar.count(tb) == 0
      assert TabBar.active_workspace_id(tb) == 0
      assert TabBar.visible_file_tabs(tb) == []
    end
  end

  describe "add/3" do
    test "adds supported tab kinds after the active tab and activates them" do
      for {kind, label} <- [file: "b.ex", agent: "Agent"] do
        tb = TabBar.new(file_tab(1, "a.ex"))
        {tb, new_tab} = TabBar.add(tb, kind, label)

        assert new_tab.kind == kind
        assert new_tab.label == label
        assert TabBar.count(tb) == 2
        assert TabBar.active(tb).id == new_tab.id
      end
    end

    test "inserts after active, not at end" do
      tb = tab_bar(file: "a", file: "b")
      tb = TabBar.switch_to(tb, 1)
      {tb, c} = TabBar.add(tb, :file, "c")

      assert labels(tb) == ["a", "c", "b"]
      assert TabBar.active(tb).id == c.id
    end

    test "assigns monotonically increasing ids" do
      tb = TabBar.new(file_tab(1))
      {tb, t2} = TabBar.add(tb, :file, "b")
      {_tb, t3} = TabBar.add(tb, :file, "c")

      assert {t2.id, t3.id} == {2, 3}
    end

    test "first tab opened from empty state uses id 1 and becomes active" do
      {tb, new_tab} = TabBar.new_empty() |> TabBar.add(:file, "main.ex")

      assert new_tab.id == 1
      assert tb.active_id == 1
      assert TabBar.active(tb) == new_tab
      assert tb.next_id == 2
      assert Enum.map(tb.tabs, & &1.id) == [1]
    end

    test "insert from empty creates first real id without activating" do
      {tb, new_tab} = TabBar.new_empty() |> TabBar.insert(:agent, "Agent")

      assert new_tab.id == 1
      assert tb.tabs == [new_tab]
      assert tb.active_id == nil
      assert TabBar.active(tb) == nil
      assert tb.next_id == 2
    end
  end

  describe "remove_file_tabs/1" do
    test "clears active id when no tabs remain" do
      tb = TabBar.new(file_tab(1, "a.ex")) |> TabBar.remove_file_tabs()

      assert tb.tabs == []
      assert tb.active_id == nil
      assert TabBar.active(tb) == nil
      assert tb.next_id == 2
    end

    test "activates only a remaining real tab" do
      tb = TabBar.new(file_tab(1, "a.ex"))
      {tb, agent} = TabBar.add(tb, :agent, "agent")
      tb = TabBar.switch_to(tb, 1) |> TabBar.remove_file_tabs()

      assert Enum.map(tb.tabs, & &1.id) == [agent.id]
      assert tb.active_id == agent.id
      assert Enum.all?(tb.tabs, &(&1.kind == :agent))
    end
  end

  describe "remove/2" do
    test "cannot remove the last tab" do
      tb = TabBar.new(file_tab(1))
      assert TabBar.remove(tb, 1) == :last_tab
    end

    test "removes tabs and chooses the expected active neighbor" do
      cases = [
        {fn ->
           tb = tab_bar(file: "a", file: "b")
           TabBar.remove(tb, 1)
         end, ["b"], "b"},
        {fn ->
           tb = tab_bar(file: "a", file: "b", file: "c")
           tb = TabBar.switch_to(tb, 2)
           TabBar.remove(tb, 2)
         end, ["a", "c"], "c"},
        {fn ->
           tb = tab_bar(file: "a", file: "b")
           TabBar.remove(tb, TabBar.active(tb).id)
         end, ["a"], "a"},
        {fn ->
           tb = tab_bar(file: "a", file: "b")
           TabBar.remove(tb, 999)
         end, ["a", "b"], "b"}
      ]

      for {remove, expected_labels, expected_active} <- cases do
        assert {:ok, tb} = remove.()
        assert labels(tb) == expected_labels
        assert active_label(tb) == expected_active
      end
    end
  end

  describe "switch_to/2 and next_of_kind/2" do
    test "switches to existing tabs and ignores missing ids" do
      tb = tab_bar(file: "a", file: "b")
      assert active_label(tb) == "b"

      tb = TabBar.switch_to(tb, 1)
      assert active_label(tb) == "a"
      assert TabBar.switch_to(tb, 999) == tb
    end

    test "a sole file can be selected by kind" do
      tb = tab_bar(file: "a", agent: "Agent")

      assert TabBar.next_of_kind(tb, :file).active_id == 1
    end
  end

  describe "tab updates" do
    test "updates context and label on the selected tab" do
      tb = TabBar.new(file_tab(1, "old"))
      editing = VimState.new()

      tb =
        tb
        |> TabBar.update_context(1, %{editing: editing})
        |> TabBar.update_label(1, "new")

      assert TabBar.get(tb, 1).context.editing == editing
      assert TabBar.get(tb, 1).label == "new"
    end

    test "snapshot_and_switch accepts no outgoing tab" do
      context = %{keymap_scope: :agent, buffers: %Buffers{}}
      {tb, tab} = TabBar.new_empty() |> TabBar.insert(:agent, "Agent")
      tb = TabBar.update_context(tb, tab.id, context)

      switched = TabBar.snapshot_and_switch(tb, nil, %{keymap_scope: :editor}, tab.id)

      assert switched.active_id == tab.id
      assert TabBar.active(switched).context.keymap_scope == :agent
      assert Enum.map(switched.tabs, & &1.id) == [tab.id]
    end

    test "retargets file tabs and ignores agent or missing tab ids" do
      {:ok, ref} = FileRef.from_path("/tmp/minga", "lib/new.ex")
      tb = tab_bar(file: "file.ex", agent: "Agent")

      retargeted = TabBar.retarget_tab_file(tb, 1, ref)
      assert TabBar.get(retargeted, 1).payload.file_ref == ref
      assert TabBar.retarget_tab_file(tb, 2, ref) == tb
      assert TabBar.retarget_tab_file(tb, 999, ref) == tb
    end
  end

  describe "kind queries" do
    test "finds and filters tabs by kind" do
      tb = tab_bar(file: "a", file: "b", agent: "Agent")

      assert TabBar.find_by_kind(tb, :agent).label == "Agent"
      assert TabBar.find_by_kind(tb, :file).label == "a"
      assert TabBar.find_by_kind(TabBar.new(file_tab(1)), :agent) == nil
      assert Enum.count(TabBar.filter_by_kind(tb, :file)) == 2
      assert Enum.count(TabBar.filter_by_kind(tb, :agent)) == 1
    end
  end

  describe "visible_file_tabs/1 and visible_file_tabs/2" do
    test "returns only file tabs in the active workspace" do
      tb = tab_bar(file: "manual.ex", agent: "Agent", file: "agent.ex", file: "other.ex")
      {tb, group} = TabBar.add_workspace(tb, "Agent")
      tb = TabBar.move_tab_to_workspace(tb, 2, group.id)
      tb = TabBar.move_tab_to_workspace(tb, 3, group.id)
      tb = TabBar.switch_to(tb, 2)

      assert Enum.map(TabBar.visible_file_tabs(tb), & &1.label) == ["agent.ex"]
      assert Enum.map(TabBar.visible_file_tabs(tb, 0), & &1.label) == ["manual.ex", "other.ex"]
    end

    test "finds same-path file tabs by workspace and excludes agent tabs" do
      path = "/tmp/minga-tab-bar-same-file.ex"
      manual_buffer = buffer_for_path(path)
      agent_file_buffer = buffer_for_path(path)

      file_ref = FileRef.from_file_path(path)

      manual_tab =
        file_tab(1, "same.ex")
        |> tab_with_active_buffer(manual_buffer)
        |> Tab.set_file_ref(file_ref)

      agent_tab = Tab.new_agent(2, "Agent")

      agent_file_tab =
        file_tab(3, "same.ex")
        |> tab_with_active_buffer(agent_file_buffer)
        |> Tab.set_file_ref(file_ref)

      tb = %TabBar{tabs: [manual_tab, agent_tab, agent_file_tab], active_id: 2, next_id: 4}
      {tb, group} = TabBar.add_workspace(tb, "Agent")
      tb = TabBar.move_tab_to_workspace(tb, 2, group.id)
      tb = TabBar.move_tab_to_workspace(tb, 3, group.id)

      assert TabBar.find_file_tab_in_workspace(tb, 0, file_ref).id == 1
      assert TabBar.find_file_tab_in_workspace(tb, group.id, file_ref).id == 3
      refute Enum.any?(TabBar.visible_file_tabs(tb), &(&1.kind == :agent))
    end
  end

  describe "most_recent_of_kind/2" do
    test "returns the last non-active matching tab or nil" do
      tb = tab_bar(file: "a", file: "b", agent: "Agent")
      assert TabBar.most_recent_of_kind(tb, :file).label == "b"

      tb = TabBar.switch_to(tb, 1)
      assert TabBar.most_recent_of_kind(tb, :file).label == "b"
      assert TabBar.most_recent_of_kind(TabBar.new(file_tab(1)), :file) == nil
    end

    test "uses storage order rather than the active tab's position" do
      tb = tab_bar(file: "a", file: "b", file: "c") |> TabBar.switch_to(2)

      assert TabBar.most_recent_of_kind(tb, :file).label == "c"
      assert TabBar.most_recent_of_kind(TabBar.switch_to(tb, 3), :file).label == "b"
    end
  end

  describe "lookup helpers" do
    test "gets tabs by id and existence" do
      tb = tab_bar(file: "first.ex", file: "second.ex", file: "third.ex")

      assert TabBar.get(tb, 1).label == "first.ex"
      assert TabBar.get(tb, 99) == nil
      assert TabBar.has_tab?(tb, 1)
      refute TabBar.has_tab?(tb, 99)
    end
  end

  describe "next_of_kind/2" do
    test "cycles through tabs of the requested kind only" do
      tb = tab_bar(file: "file.ex", agent: "Agent 1", file: "other.ex", agent: "Agent 2")
      tb = TabBar.switch_to(tb, 1)

      tb = TabBar.next_of_kind(tb, :agent)
      assert active_label(tb) == "Agent 1"

      tb = TabBar.next_of_kind(tb, :agent)
      assert active_label(tb) == "Agent 2"

      tb = TabBar.next_of_kind(tb, :agent)
      assert active_label(tb) == "Agent 1"
    end

    test "handles missing or single matching kinds" do
      only_file = TabBar.new(file_tab(1, "only.ex"))
      assert TabBar.next_of_kind(only_file, :agent).active_id == only_file.active_id

      tb = tab_bar(file: "file.ex", agent: "Solo") |> TabBar.switch_to(1)
      assert TabBar.next_of_kind(tb, :agent) |> active_label() == "Solo"
    end
  end

  describe "attention by tab or session" do
    test "detects attention and updates by matching session" do
      tb = TabBar.new(file_tab(1, "a.ex"))
      {tb, agent} = TabBar.add(tb, :agent, "Agent")
      {tb, workspace} = TabBar.add_workspace(tb, "Agent")

      tb =
        tb
        |> TabBar.move_tab_to_workspace(agent.id, workspace.id)
        |> TabBar.set_workspace_session(workspace.id, self())
        |> TabBar.set_attention_by_session(self(), true)

      assert TabBar.any_attention?(tb)
      assert %Agent{attention: true} = TabBar.get(tb, agent.id).payload
    end

    test "returns unchanged when no session matches" do
      tb = TabBar.new(file_tab(1, "a.ex"))
      assert TabBar.set_attention_by_session(tb, self(), true) == tb
    end
  end

  describe "workspace agent projection" do
    test "projects workspace status and session only to matching agent tabs" do
      session = self()
      other_session = spawn(fn -> :ok end)
      tb = TabBar.new(file_tab(1, "a.ex"))
      {tb, agent} = TabBar.add(tb, :agent, "Agent")
      {tb, other_agent} = TabBar.add(tb, :agent, "Other")
      {tb, workspace} = TabBar.add_workspace(tb, "Agent")
      {tb, other_workspace} = TabBar.add_workspace(tb, "Other", other_session)

      tb =
        tb
        |> TabBar.move_tab_to_workspace(agent.id, workspace.id)
        |> TabBar.move_tab_to_workspace(other_agent.id, other_workspace.id)
        |> TabBar.accept_workspace(other_workspace)
        |> TabBar.set_workspace_session(workspace.id, session)
        |> TabBar.set_workspace_agent_status(workspace.id, :thinking)

      assert TabBar.get(tb, agent.id).payload.session == session
      assert TabBar.get(tb, agent.id).payload.agent_status == :thinking
      assert TabBar.get(tb, other_agent.id).payload.session == other_session
      assert TabBar.get(tb, other_agent.id).payload.agent_status == :idle
    end

    test "projects remote connection changes while preserving remote identity" do
      session = self()
      tb = TabBar.new(file_tab(1, "a.ex"))
      {tb, agent} = TabBar.add(tb, :agent, "Agent")
      {tb, workspace} = TabBar.add_workspace(tb, "Agent", session)

      workspace =
        workspace
        |> Workspace.set_remote_session(RemoteSession.new("home", "session-1", :connected))
        |> Workspace.set_session(session)

      tb =
        tb
        |> TabBar.move_tab_to_workspace(agent.id, workspace.id)
        |> TabBar.accept_workspace(workspace)
        |> TabBar.set_workspace_remote_connection_status(workspace.id, :disconnected)

      projected = TabBar.get(tb, agent.id).payload
      assert projected.server_name == "home"
      assert projected.remote_session_id == "session-1"
      assert projected.connection_status == :disconnected

      assert TabBar.get_workspace(tb, workspace.id).payload.remote_session.connection_status ==
               :disconnected
    end

    test "clearing workspace session preserves remote metadata and projects nil session" do
      session = self()
      tb = TabBar.new(file_tab(1, "a.ex"))
      {tb, agent} = TabBar.add(tb, :agent, "Agent")
      {tb, workspace} = TabBar.add_workspace(tb, "Agent", session)

      workspace =
        workspace
        |> Workspace.set_remote_session(RemoteSession.new("home", "session-1", :connected))
        |> Workspace.set_session(session)

      tb =
        tb
        |> TabBar.move_tab_to_workspace(agent.id, workspace.id)
        |> TabBar.accept_workspace(workspace)
        |> TabBar.clear_workspace_session(workspace.id)

      assert TabBar.get_workspace(tb, workspace.id).payload.remote_session.session_id ==
               "session-1"

      assert TabBar.get(tb, agent.id).payload.session == nil
      assert TabBar.get(tb, agent.id).payload.agent_status == :idle
    end

    test "ending a session reprojects owned groups and clears only matching orphan tabs" do
      session = self()
      other_session = spawn(fn -> :ok end)
      tb = TabBar.new(file_tab(1, "a.ex"))
      {tb, workspace} = TabBar.add_workspace(tb, "Owned", session)
      {tb, grouped} = TabBar.insert(tb, :agent, "Stale projection")
      {tb, orphan} = TabBar.insert(tb, :agent, "Matching orphan")
      {tb, other} = TabBar.insert(tb, :agent, "Unrelated orphan")

      tb = TabBar.move_tab_to_workspace(tb, grouped.id, workspace.id)
      grouped = TabBar.get(tb, grouped.id)
      stale_workspace = Workspace.set_session(workspace, other_session)
      grouped = Tab.project_agent_lifecycle(grouped, stale_workspace)
      orphan = Tab.project_agent_lifecycle(orphan, workspace)
      other = Tab.project_agent_lifecycle(other, stale_workspace)

      updated =
        tb
        |> TabBar.accept_tab(grouped)
        |> TabBar.accept_tab(orphan)
        |> TabBar.accept_tab(other)
        |> TabBar.session_ended(session, :error)

      assert %{session: nil, agent_status: :error} =
               TabBar.get_workspace(updated, workspace.id).payload

      assert %{session: nil, agent_status: :error} = TabBar.get(updated, grouped.id).payload
      assert %{session: nil, agent_status: :error} = TabBar.get(updated, orphan.id).payload
      assert TabBar.get(updated, other.id) == other
    end

    test "accept_workspace projects only the stored workspace identity" do
      session = self()
      tb = TabBar.new(file_tab(1, "a.ex"))
      {tb, agent} = TabBar.add(tb, :agent, "Agent")
      {tb, workspace} = TabBar.add_workspace(tb, "Stored")

      accepted =
        Workspace.new_agent(workspace.id + 100, "Foreign", session)
        |> Workspace.set_agent_status(:thinking)

      tb =
        tb
        |> TabBar.move_tab_to_workspace(agent.id, accepted.id)
        |> TabBar.accept_workspace(accepted)

      assert TabBar.get_workspace(tb, accepted.id) == nil
      assert TabBar.get(tb, agent.id).payload.session == nil
      assert TabBar.get(tb, agent.id).payload.agent_status == nil
    end

    test "moving an agent tab to a workspace projects the stored workspace lifecycle" do
      session = self()
      tb = TabBar.new(file_tab(1, "a.ex"))
      {tb, agent} = TabBar.add(tb, :agent, "Agent")
      {tb, workspace} = TabBar.add_workspace(tb, "Agent", session)

      workspace =
        workspace
        |> Workspace.set_agent_status(:thinking)
        |> Workspace.set_remote_session(RemoteSession.new("home", "session-1", :connected))

      tb =
        tb
        |> TabBar.accept_workspace(workspace)
        |> TabBar.move_tab_to_workspace(agent.id, workspace.id)

      projected = TabBar.get(tb, agent.id).payload
      assert projected.session == session
      assert projected.agent_status == :thinking
      assert projected.server_name == "home"
      assert projected.remote_session_id == "session-1"
    end

    test "restore_workspaces preserves nil active id when nothing is restored" do
      tb = TabBar.new_empty() |> TabBar.restore_workspaces([], "/tmp/minga")

      assert tb.tabs == []
      assert tb.active_id == nil
      assert TabBar.active(tb) == nil
    end

    test "restore_workspaces projects restored workspace lifecycle onto restored tabs" do
      session = self()

      workspace =
        Workspace.new_agent(5, "Restored", session)
        |> Workspace.set_agent_status(:thinking)
        |> Workspace.set_remote_session(RemoteSession.new("home", "restored-session", :connected))

      tb =
        TabBar.new(file_tab(1, "a.ex"))
        |> TabBar.restore_workspaces([workspace], "/tmp/minga")

      assert [restored_tab] = TabBar.tabs_in_workspace(tb, workspace.id)
      projected = restored_tab.payload
      assert restored_tab.kind == :agent
      assert projected.session == session
      assert projected.agent_status == :thinking
      assert projected.server_name == "home"
      assert projected.remote_session_id == "restored-session"
    end

    test "restore_workspaces preserves nil active id when empty input gains workspace tabs" do
      workspace = Workspace.new_agent(5, "Restored", self())

      tb =
        TabBar.new_empty()
        |> TabBar.restore_workspaces([workspace], "/tmp/minga")

      assert [%Tab{id: restored_id, kind: :agent, group_id: 5}] = tb.tabs
      assert tb.active_id == nil
      assert TabBar.active(tb) == nil
      assert tb.next_id == restored_id + 1
    end
  end

  describe "add_workspace/3" do
    test "adds agent workspaces with monotonically increasing ids and optional session" do
      tb = TabBar.new(file_tab(1, "a.ex"))
      {tb, group1} = TabBar.add_workspace(tb, "Agent 1")
      {tb, group2} = TabBar.add_workspace(tb, "Agent 2", self())

      agent_workspaces = Enum.filter(tb.workspaces, &(&1.kind == :agent))
      assert Enum.map(agent_workspaces, & &1.label) == ["Agent 1", "Agent 2"]
      assert {group1.id, group2.id} == {1, 2}
      assert group2.payload.session == self()
    end
  end

  describe "remove_workspace/2" do
    test "removes workspaces, migrates tabs to manual, and leaves missing workspaces alone" do
      tb = TabBar.new(file_tab(1, "a.ex"))
      assert TabBar.remove_workspace(tb, 0) == tb

      {tb, _} = TabBar.add(tb, :file, "b.ex")
      {tb, group} = TabBar.add_workspace(tb, "Agent")
      tb = TabBar.move_tab_to_workspace(tb, 2, group.id)
      tb = TabBar.switch_to_workspace(tb, group.id)
      tb = TabBar.remove_workspace(tb, group.id)

      assert TabBar.active_workspace_id(tb) == 0
      assert TabBar.get(tb, 2).group_id == 0

      initial_count = Enum.count(tb.workspaces)
      assert Enum.count(TabBar.remove_workspace(tb, 999).workspaces) == initial_count
    end
  end

  describe "workspace membership and switching" do
    test "moves tabs to workspaces, lists members, and switches to the workspace's first visible tab" do
      tb = TabBar.new(file_tab(1, "a.ex"))
      {tb, file_tab_two} = TabBar.add(tb, :file, "workspace.ex")
      {tb, _} = TabBar.add(tb, :agent, "Agent")
      {tb, group} = TabBar.add_workspace(tb, "Agent")
      tb = TabBar.move_tab_to_workspace(tb, file_tab_two.id, group.id)
      tb = TabBar.move_tab_to_workspace(tb, 3, group.id)
      tb = TabBar.switch_to(tb, 1)

      assert TabBar.tabs_in_workspace(tb, group.id) |> Enum.map(& &1.id) == [2, 3]
      assert TabBar.visible_workspace_tabs(tb, group.id) |> Enum.map(& &1.id) == [3, 2]
      assert TabBar.tabs_in_workspace(tb, 0) |> Enum.map(& &1.id) == [1]

      tb = TabBar.switch_to_workspace(tb, group.id)
      assert TabBar.active_workspace_id(tb) == group.id
      assert tb.active_id == 3
      assert TabBar.switch_to_workspace(tb, 999) == tb
    end
  end

  describe "workspace cycling" do
    test "next and previous workspace wrap through agent workspaces only" do
      {tb, group1, group2} = two_workspaces()

      tb = TabBar.switch_to_workspace(tb, group2.id)
      assert TabBar.next_agent_workspace(tb) |> TabBar.active_workspace_id() == group1.id

      tb = TabBar.switch_to_workspace(tb, group1.id)
      assert TabBar.prev_agent_workspace(tb) |> TabBar.active_workspace_id() == group2.id
    end

    test "next_agent_workspace skips manual and cycles agent workspaces" do
      {tb, group1, group2} = two_workspaces()
      tb = TabBar.switch_to_workspace(tb, 0)

      tb = TabBar.next_agent_workspace(tb)
      assert TabBar.active_workspace_id(tb) == group1.id

      tb = TabBar.next_agent_workspace(tb)
      assert TabBar.active_workspace_id(tb) == group2.id

      tb = TabBar.next_agent_workspace(tb)
      assert TabBar.active_workspace_id(tb) == group1.id
    end

    test "handles no agent workspaces and a single agent workspace" do
      manual = TabBar.new(file_tab(1, "a.ex"))
      assert TabBar.next_agent_workspace(manual) == manual
      assert TabBar.prev_agent_workspace(manual) == manual

      tb = tab_bar(file: "a.ex", file: "b.ex")
      {tb, group} = TabBar.add_workspace(tb, "Agent")
      tb = TabBar.move_tab_to_workspace(tb, 2, group.id) |> TabBar.switch_to_workspace(0)

      assert TabBar.next_agent_workspace(tb) |> TabBar.active_workspace_id() == group.id

      assert TabBar.next_agent_workspace(TabBar.next_agent_workspace(tb))
             |> TabBar.active_workspace_id() ==
               group.id
    end
  end

  describe "disclosure_tier/1" do
    test "maps workspace count to progressive disclosure tier" do
      for {workspace_count, expected_tier} <- [{0, 0}, {1, 1}, {2, 2}, {4, 2}, {5, 3}] do
        tb =
          Enum.reduce(1..workspace_count//1, TabBar.new(file_tab(1, "a.ex")), fn i, acc ->
            {acc, _} = TabBar.add_workspace(acc, "A#{i}")
            acc
          end)

        assert TabBar.disclosure_tier(tb) == expected_tier
      end
    end
  end

  describe "workspace lookup and updates" do
    test "finds workspaces by session and active tab" do
      tb = TabBar.new(file_tab(1, "a.ex"))
      assert TabBar.active_workspace(tb).kind == :manual
      assert TabBar.find_workspace_by_session(tb, self()) == nil
      assert TabBar.get_workspace(tb, 999) == nil
      refute TabBar.has_agent_workspaces?(tb)

      {tb, group} = TabBar.add_workspace(tb, "Agent", self())
      {tb, _} = TabBar.add(tb, :agent, "Agent")
      tb = TabBar.move_tab_to_workspace(tb, 2, group.id) |> TabBar.switch_to_workspace(group.id)

      assert TabBar.has_agent_workspaces?(tb)
      assert TabBar.find_workspace_by_session(tb, self()).id == group.id
      assert TabBar.active_workspace(tb).id == group.id
    end

    test "updates a workspace through the owning function" do
      tb = TabBar.new(file_tab(1, "a.ex"))
      {tb, group} = TabBar.add_workspace(tb, "Agent")
      tb = TabBar.set_workspace_agent_status(tb, group.id, :error)

      assert TabBar.get_workspace(tb, group.id).payload.agent_status == :error
    end
  end

  describe "scrub_dead_buffer/2" do
    test "removes dead pid from inactive tab context buffers" do
      {:ok, dead} = BufferProcess.start_link(content: "dead")
      {:ok, live} = BufferProcess.start_link(content: "live")

      tab1 = file_tab(1, "active")

      tab2 =
        file_tab(2, "inactive")
        |> Tab.set_context(%{
          buffers: %Buffers{list: [dead, live], active: dead, active_index: 0}
        })

      tb = %TabBar{tabs: [tab1, tab2], active_id: 1, next_id: 3}
      result = TabBar.scrub_dead_buffer(tb, dead)

      scrubbed = TabBar.get(result, 2)
      assert scrubbed.context.buffers.list == [live]
      assert scrubbed.context.buffers.active == live
      refute dead in scrubbed.context.buffers.list
    end

    test "no-op for tabs without context buffers" do
      tab1 = file_tab(1, "empty context")
      tb = TabBar.new(tab1)

      assert TabBar.scrub_dead_buffer(tb, :some_pid) == tb
    end

    test "scrubs multiple tabs in one pass" do
      {:ok, dead} = BufferProcess.start_link(content: "dead")
      {:ok, live} = BufferProcess.start_link(content: "live")

      tab1 =
        file_tab(1, "a")
        |> Tab.set_context(%{buffers: %Buffers{list: [dead], active: dead, active_index: 0}})

      tab2 =
        file_tab(2, "b")
        |> Tab.set_context(%{
          buffers: %Buffers{list: [live, dead], active: live, active_index: 0}
        })

      tb = %TabBar{tabs: [tab1, tab2], active_id: 1, next_id: 3}
      result = TabBar.scrub_dead_buffer(tb, dead)

      assert TabBar.get(result, 1).context.buffers.list == []
      assert TabBar.get(result, 1).context.buffers.active == nil
      assert TabBar.get(result, 2).context.buffers.list == [live]
      refute dead in TabBar.get(result, 2).context.buffers.list
    end
  end
end
