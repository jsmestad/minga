defmodule MingaEditor.State.TabBarTest do
  use ExUnit.Case, async: true

  alias Minga.Buffer.Process, as: BufferProcess
  alias Minga.Project.FileRef
  alias MingaEditor.State.Buffers
  alias MingaEditor.State.Tab
  alias MingaEditor.State.TabBar
  alias MingaEditor.State.Workspace
  alias MingaEditor.VimState

  defp file_tab(id, label \\ ""), do: Tab.new_file(id, label)

  defp tab_bar([label | rest]) do
    tb = TabBar.new(file_tab(1, label))

    Enum.reduce(rest, tb, fn label, acc ->
      {acc, _tab} = TabBar.add(acc, :file, label)
      acc
    end)
  end

  defp labels(tb), do: Enum.map(tb.tabs, & &1.label)
  defp active_label(tb), do: TabBar.active(tb).label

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
    test "adds a file tab after the active tab and activates it" do
      tb = TabBar.new(file_tab(1, "a.ex"))
      {tb, new_tab} = TabBar.add(tb, :file, "b.ex")

      assert %Tab{kind: :file, label: "b.ex"} = new_tab
      assert TabBar.count(tb) == 2
      assert TabBar.active(tb).id == new_tab.id
    end

    test "inserts after active, not at end" do
      tb = tab_bar(["a", "b"])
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
      {tb, new_tab} = TabBar.new_empty() |> TabBar.insert(:file, "a.ex")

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
  end

  describe "remove/2" do
    test "cannot remove the last tab" do
      tb = TabBar.new(file_tab(1))
      assert TabBar.remove(tb, 1) == :last_tab
    end

    test "removes tabs and chooses the expected active neighbor" do
      cases = [
        {fn ->
           tb = tab_bar(["a", "b"])
           TabBar.remove(tb, 1)
         end, ["b"], "b"},
        {fn ->
           tb = tab_bar(["a", "b", "c"])
           tb = TabBar.switch_to(tb, 2)
           TabBar.remove(tb, 2)
         end, ["a", "c"], "c"},
        {fn ->
           tb = tab_bar(["a", "b"])
           TabBar.remove(tb, TabBar.active(tb).id)
         end, ["a"], "a"},
        {fn ->
           tb = tab_bar(["a", "b"])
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

  describe "switch_to/2" do
    test "switches to existing tabs and ignores missing ids" do
      tb = tab_bar(["a", "b"])
      assert active_label(tb) == "b"

      tb = TabBar.switch_to(tb, 1)
      assert active_label(tb) == "a"
      assert TabBar.switch_to(tb, 999) == tb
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
      {:ok, buf} = BufferProcess.start_link(content: "saved")
      context = %{buffers: %Buffers{active: buf, list: [buf], active_index: 0}}
      {tb, tab} = TabBar.new_empty() |> TabBar.insert(:file, "saved.ex")
      tb = TabBar.update_context(tb, tab.id, context)

      switched = TabBar.snapshot_and_switch(tb, nil, %{keymap_scope: :editor}, tab.id)

      assert switched.active_id == tab.id
      assert TabBar.active(switched).context.buffers.active == buf
      assert Enum.map(switched.tabs, & &1.id) == [tab.id]
    end

    test "retargets the identified file tab and ignores missing tab ids" do
      {:ok, ref} = FileRef.from_path("/tmp/minga", "lib/new.ex")
      tb = tab_bar(["file.ex", "other.ex"])

      retargeted = TabBar.retarget_tab_file(tb, 1, ref)
      assert TabBar.get(retargeted, 1).payload.file_ref == ref
      assert TabBar.get(retargeted, 2) == TabBar.get(tb, 2)
      assert TabBar.retarget_tab_file(tb, 999, ref) == tb
    end
  end

  describe "visible_file_tabs/1 and visible_file_tabs/2" do
    test "returns only file tabs in the active workspace" do
      tb = tab_bar(["manual.ex", "group.ex", "other.ex"])
      {tb, group} = TabBar.add_workspace(tb, "Agent")
      tb = TabBar.move_tab_to_workspace(tb, 2, group.id)
      tb = TabBar.switch_to(tb, 2)

      assert Enum.map(TabBar.visible_file_tabs(tb), & &1.label) == ["group.ex"]
      assert Enum.map(TabBar.visible_file_tabs(tb, 0), & &1.label) == ["manual.ex", "other.ex"]
    end

    test "finds same-path file tabs by workspace" do
      file_ref = FileRef.from_file_path("/tmp/minga-tab-bar-same-file.ex")
      manual_tab = file_tab(1, "same.ex") |> Tab.set_file_ref(file_ref)
      group_tab = file_tab(2, "same.ex") |> Tab.set_file_ref(file_ref)
      tb = %TabBar{tabs: [manual_tab, group_tab], active_id: 2, next_id: 3}
      {tb, group} = TabBar.add_workspace(tb, "Agent")
      tb = TabBar.move_tab_to_workspace(tb, 2, group.id)

      assert TabBar.find_file_tab_in_workspace(tb, 0, file_ref).id == 1
      assert TabBar.find_file_tab_in_workspace(tb, group.id, file_ref).id == 2
    end
  end

  describe "lookup helpers" do
    test "gets tabs by id and existence" do
      tb = tab_bar(["first.ex", "second.ex", "third.ex"])

      assert TabBar.get(tb, 1).label == "first.ex"
      assert TabBar.get(tb, 99) == nil
      assert TabBar.has_tab?(tb, 1)
      refute TabBar.has_tab?(tb, 99)
    end
  end

  describe "restore_workspaces/3" do
    test "restore_workspaces preserves nil active id when nothing is restored" do
      tb = TabBar.new_empty() |> TabBar.restore_workspaces([], "/tmp/minga")

      assert tb.tabs == []
      assert tb.active_id == nil
      assert TabBar.active(tb) == nil
    end

    test "restore_workspaces retains metadata without creating an Agent tab" do
      workspace = Workspace.rename(Workspace.new_agent(5, "Restored"), "Renamed")

      tb =
        TabBar.new(file_tab(1, "a.ex"))
        |> TabBar.restore_workspaces([workspace], "/tmp/minga")

      assert TabBar.get_workspace(tb, workspace.id) == workspace
      assert TabBar.tabs_in_workspace(tb, workspace.id) == []
      assert %Tab{id: 1, kind: :file} = TabBar.active(tb)
    end
  end

  describe "add_workspace/2" do
    test "adds workspaces with monotonically increasing ids" do
      tb = TabBar.new(file_tab(1, "a.ex"))
      {tb, group1} = TabBar.add_workspace(tb, "Agent 1")
      {tb, group2} = TabBar.add_workspace(tb, "Agent 2")

      agent_workspaces = Enum.filter(tb.workspaces, &(&1.kind == :agent))
      assert Enum.map(agent_workspaces, & &1.label) == ["Agent 1", "Agent 2"]
      assert {group1.id, group2.id} == {1, 2}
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
    test "moves file tabs to workspaces, lists members, and switches to the workspace's editor" do
      tb = TabBar.new(file_tab(1, "a.ex"))
      {tb, file_tab_two} = TabBar.add(tb, :file, "workspace.ex")
      {tb, group} = TabBar.add_workspace(tb, "Agent")
      tb = TabBar.move_tab_to_workspace(tb, file_tab_two.id, group.id)
      tb = TabBar.switch_to(tb, 1)

      assert TabBar.tabs_in_workspace(tb, group.id) == [TabBar.get(tb, file_tab_two.id)]
      assert TabBar.visible_workspace_tabs(tb, group.id) == [TabBar.get(tb, file_tab_two.id)]
      assert TabBar.tabs_in_workspace(tb, 0) |> Enum.map(& &1.id) == [1]

      tb = TabBar.switch_to_workspace(tb, group.id)
      assert TabBar.active_workspace_id(tb) == group.id
      assert tb.active_id == file_tab_two.id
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

      tb = tab_bar(["a.ex", "b.ex"])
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
    test "finds the workspace for the active file tab" do
      tb = tab_bar(["a.ex", "b.ex"]) |> TabBar.switch_to(1)
      assert TabBar.active_workspace(tb).kind == :manual
      assert TabBar.get_workspace(tb, 999) == nil
      refute TabBar.has_agent_workspaces?(tb)

      {tb, group} = TabBar.add_workspace(tb, "Agent")
      tb = TabBar.move_tab_to_workspace(tb, 2, group.id) |> TabBar.switch_to_workspace(group.id)

      assert TabBar.has_agent_workspaces?(tb)
      assert TabBar.active_workspace(tb).id == group.id
    end

    test "updates a workspace through the owning function" do
      tb = TabBar.new(file_tab(1, "a.ex"))
      {tb, group} = TabBar.add_workspace(tb, "Agent")
      tb = TabBar.set_workspace_icon(tb, group.id, "sparkles")

      assert TabBar.get_workspace(tb, group.id).icon == "sparkles"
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
