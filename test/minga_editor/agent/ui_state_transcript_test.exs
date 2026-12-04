defmodule MingaEditor.Agent.UIStateTranscriptTest do
  use ExUnit.Case, async: true

  alias MingaEditor.Agent.EditTimeline
  alias MingaEditor.Agent.FileChange
  alias MingaEditor.Agent.UIState

  describe "search" do
    test "starts with no search" do
      ui = UIState.new()
      refute UIState.searching?(ui)
      refute UIState.search_input_active?(ui)
    end

    test "start_search activates search with saved scroll" do
      ui = UIState.new() |> UIState.start_search(42)
      assert UIState.searching?(ui)
      assert UIState.search_input_active?(ui)
      assert UIState.search_saved_scroll(ui) == 42
      assert UIState.search_query(ui) == ""
    end

    test "update_search_query modifies the query" do
      ui = UIState.new() |> UIState.start_search(0) |> UIState.update_search_query("hello")
      assert UIState.search_query(ui) == "hello"
    end

    test "set_search_matches stores matches and resets current" do
      ui = UIState.new() |> UIState.start_search(0)
      matches = [{0, 5, 10}, {1, 0, 5}]
      ui = UIState.set_search_matches(ui, matches)
      assert ui.panel.search.matches == matches
      assert ui.panel.search.current == 0
    end

    test "next_search_match cycles forward" do
      ui =
        UIState.new()
        |> UIState.start_search(0)
        |> UIState.set_search_matches([{0, 0, 5}, {1, 0, 5}, {2, 0, 5}])

      ui = UIState.next_search_match(ui)
      assert ui.panel.search.current == 1
      ui = UIState.next_search_match(ui)
      assert ui.panel.search.current == 2
      ui = UIState.next_search_match(ui)
      assert ui.panel.search.current == 0
    end

    test "prev_search_match cycles backward" do
      ui =
        UIState.new()
        |> UIState.start_search(0)
        |> UIState.set_search_matches([{0, 0, 5}, {1, 0, 5}, {2, 0, 5}])

      ui = UIState.prev_search_match(ui)
      assert ui.panel.search.current == 2
      ui = UIState.prev_search_match(ui)
      assert ui.panel.search.current == 1
    end

    test "cancel_search clears the search state" do
      ui = UIState.new() |> UIState.start_search(10) |> UIState.cancel_search()
      refute UIState.searching?(ui)
      assert ui.panel.search == nil
    end

    test "confirm_search clears search when no matches" do
      ui = UIState.new() |> UIState.start_search(0) |> UIState.confirm_search()
      refute UIState.searching?(ui)
    end

    test "confirm_search keeps matches and disables input" do
      ui =
        UIState.new()
        |> UIState.start_search(0)
        |> UIState.set_search_matches([{0, 0, 5}])
        |> UIState.confirm_search()

      assert UIState.searching?(ui)
      refute UIState.search_input_active?(ui)
    end

    test "next/prev no-op when no search" do
      ui = UIState.new()
      assert ui == UIState.next_search_match(ui)
      assert ui == UIState.prev_search_match(ui)
    end

    test "next/prev no-op when no matches" do
      ui = UIState.new() |> UIState.start_search(0)
      assert ui == UIState.next_search_match(ui)
      assert ui == UIState.prev_search_match(ui)
    end
  end

  describe "toasts" do
    test "starts with no toast" do
      ui = UIState.new()
      refute UIState.toast_visible?(ui)
    end

    test "push_toast sets current toast when empty" do
      ui = UIState.new() |> UIState.push_toast("Hello", :info)
      assert UIState.toast_visible?(ui)
      assert ui.toast.message == "Hello"
      assert ui.toast.icon == "✓"
      assert ui.toast.level == :info
    end

    test "push_toast queues when a toast is already showing" do
      ui =
        UIState.new()
        |> UIState.push_toast("First", :info)
        |> UIState.push_toast("Second", :warning)

      assert ui.toast.message == "First"
      assert :queue.len(ui.toast_queue) == 1
    end

    test "dismiss_toast shows next from queue" do
      ui =
        UIState.new()
        |> UIState.push_toast("First", :info)
        |> UIState.push_toast("Second", :warning)
        |> UIState.dismiss_toast()

      assert ui.toast.message == "Second"
      assert ui.toast.icon == "⚠"
    end

    test "dismiss_toast clears when queue is empty" do
      ui =
        UIState.new()
        |> UIState.push_toast("Only", :info)
        |> UIState.dismiss_toast()

      refute UIState.toast_visible?(ui)
    end

    test "clear_toasts removes everything" do
      ui =
        UIState.new()
        |> UIState.push_toast("A", :info)
        |> UIState.push_toast("B", :error)
        |> UIState.clear_toasts()

      refute UIState.toast_visible?(ui)
    end

    test "error toast has ✗ icon" do
      ui = UIState.new() |> UIState.push_toast("Fail", :error)
      assert ui.toast.icon == "✗"
    end

    test "warning toast has ⚠ icon" do
      ui = UIState.new() |> UIState.push_toast("Warn", :warning)
      assert ui.toast.icon == "⚠"
    end
  end

  describe "edit timeline reset" do
    test "reset_edit_timeline clears entries and hunk projections" do
      timeline =
        EditTimeline.new()
        |> EditTimeline.record_edit(%FileChange{
          path: "lib/foo.ex",
          before_content: "old",
          after_content: "new",
          tool_call_id: "tc1",
          tool_name: "edit_file"
        })
        |> EditTimeline.set_viewing("lib/foo.ex", 0)

      ui =
        UIState.new()
        |> UIState.replace_edit_timeline(timeline)
        |> UIState.reset_edit_timeline()

      reset = ui.edit_timeline
      assert reset.entries == %{}
      assert reset.cumulative_hunks == %{}
      assert reset.viewing == %{}
      assert reset.generation != timeline.generation
    end
  end
end
