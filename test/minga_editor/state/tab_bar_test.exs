defmodule MingaEditor.State.TabBarTest do
  use ExUnit.Case, async: true

  alias Minga.Buffer.Process, as: BufferProcess
  alias Minga.Project.FileRef
  alias MingaEditor.State.Buffers
  alias MingaEditor.State.Tab
  alias MingaEditor.State.TabBar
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

  describe "new/1, active/1, and active_index/1" do
    test "initializes the first tab as active with the next id" do
      tab = file_tab(1, "main.ex")
      tb = TabBar.new(tab)

      assert TabBar.count(tb) == 1
      assert TabBar.active(tb) == tab
      assert TabBar.active_index(tb) == 0
      assert tb.next_id == 2
    end

    test "new_empty/0 represents no active tab with nil" do
      tb = TabBar.new_empty()

      assert tb.tabs == []
      assert tb.active_id == nil
      assert tb.next_id == 1
      assert TabBar.active(tb) == nil
      assert TabBar.active_index(tb) == nil
      assert TabBar.count(tb) == 0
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

  describe "lookup helpers" do
    test "gets tabs by id and existence" do
      tb = tab_bar(["first.ex", "second.ex", "third.ex"])

      assert TabBar.get(tb, 1).label == "first.ex"
      assert TabBar.get(tb, 99) == nil
      assert TabBar.has_tab?(tb, 1)
      refute TabBar.has_tab?(tb, 99)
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
