defmodule MingaEditor.UI.PickerTest do
  @moduledoc "Unit tests for the generic Picker data structure."

  use ExUnit.Case, async: true

  alias MingaEditor.UI.Picker
  alias MingaEditor.UI.Picker.Item

  @items [
    %Item{id: :a, label: "README.md", description: "/project/README.md"},
    %Item{id: :b, label: "config.exs", description: "/project/config/config.exs"},
    %Item{id: :c, label: "mix.exs", description: "/project/mix.exs"},
    %Item{id: :d, label: "editor.ex", description: "/project/lib/minga/editor.ex"}
  ]

  describe "new/2" do
    test "creates a picker with all items visible" do
      picker = Picker.new(@items, title: "Test")
      assert Picker.count(picker) == 4
      assert Picker.total(picker) == 4
      assert picker.selected == 0
      assert picker.query == ""
      assert picker.title == "Test"
    end

    test "defaults title to empty string" do
      picker = Picker.new(@items)
      assert picker.title == ""
    end
  end

  describe "type_char/2 and filtering" do
    test "typing filters items by label" do
      picker = Picker.new(@items) |> Picker.type_char("readme")
      # Only README.md matches "readme"
      assert Picker.count(picker) == 1
      assert picker.query == "readme"
    end

    test "filtering is case-insensitive" do
      picker = Picker.new(@items) |> Picker.type_char("README")
      assert Picker.count(picker) == 1
    end

    test "filtering also matches description" do
      picker = Picker.new(@items) |> Picker.type_char("config")
      # "config.exs" label and "/project/config/config.exs" desc
      assert Picker.count(picker) >= 1
    end

    test "no match returns empty filtered list" do
      picker = Picker.new(@items) |> Picker.type_char("zzz")
      assert Picker.count(picker) == 0
      assert Picker.selected_item(picker) == nil
    end

    test "multi-char query narrows progressively" do
      picker =
        Picker.new(@items)
        |> Picker.type_char("m")
        |> Picker.type_char("i")
        |> Picker.type_char("x")
        |> Picker.type_char(".")

      assert Picker.count(picker) == 1
      assert %Item{id: :c, label: "mix.exs"} = Picker.selected_item(picker)
    end
  end

  describe "bounded result set" do
    @result_limit 200

    test "filtering a huge candidate set is bounded to the result limit" do
      items = for i <- 1..5_000, do: %Item{id: i, label: "config_#{i}.ex"}
      picker = Picker.new(items) |> Picker.filter("config")

      assert Picker.count(picker) == @result_limit
      assert Picker.total(picker) == 5_000
      assert Picker.selected_item(picker) != nil
      assert Picker.match_count(picker) == 5_000
    end

    test "empty query on a huge set is also bounded" do
      items = for i <- 1..5_000, do: %Item{id: i, label: "file_#{i}.ex"}
      picker = Picker.new(items)

      assert Picker.count(picker) == @result_limit
      assert Picker.total(picker) == 5_000
      assert Picker.match_count(picker) == 5_000
    end

    test "small sets are unaffected (full list shown)" do
      items = for i <- 1..10, do: %Item{id: i, label: "thing_#{i}"}
      picker = Picker.new(items) |> Picker.filter("thing")

      assert Picker.count(picker) == 10
    end

    test "an explicit batch reaches matching items outside the bounded list, but never nonmatches" do
      matching = for i <- 1..220, do: %Item{id: i, label: "file_#{i}.ex"}
      other = %Item{id: :unrelated, label: "readme.md"}
      picker = Picker.new([other | matching]) |> Picker.filter("file_")
      full = Picker.new([other | matching], results: :all) |> Picker.filter("file_")

      assert Picker.count(picker) == @result_limit
      assert Picker.match_count(picker) == 220
      assert Enum.map(Picker.all_matches(picker), & &1.id) == Enum.map(full.filtered, & &1.id)
      refute Enum.any?(Picker.all_matches(picker), &(&1.id == :unrelated))
    end

    test "match positions are attached to filtered winners only" do
      items = for i <- 1..300, do: %Item{id: i, label: "config_#{i}.ex"}
      picker = Picker.new(items) |> Picker.filter("config")

      assert Enum.all?(picker.filtered, &(&1.match_positions != []))
      assert Enum.count(picker.filtered) == @result_limit
    end

    test "complete searches can navigate past the ordinary result cap" do
      items =
        for i <- 100..300, do: %Item{id: i, label: "format_command_#{i}", description: "Reindent"}

      picker = Picker.new(items, results: :all, max_visible: 10)
      assert %Item{id: 300} = picker |> Picker.move_up() |> Picker.selected_item()

      picker = picker |> Picker.filter("reindent") |> Picker.move_up()

      assert %Item{id: 300} = Picker.selected_item(picker)
      assert {visible, 9} = Picker.visible_items(picker)
      assert Enum.map(visible, & &1.id) == Enum.to_list(291..300)
    end
  end

  describe "fuzzy/orderless matching" do
    test "orderless matching — segments match independently" do
      items = [
        %Item{id: :a, label: "buffer-switch", description: "Switch to buffer"},
        %Item{id: :b, label: "file-open", description: "Open a file"},
        %Item{id: :c, label: "buffer-kill", description: "Kill buffer"}
      ]

      picker = Picker.new(items) |> Picker.filter("b sw")
      assert Picker.count(picker) == 1
      assert %Item{id: :a, label: "buffer-switch"} = Picker.selected_item(picker)
    end

    test "fuzzy character matching — characters in order but not contiguous" do
      items = [
        %Item{id: :a, label: "editor.ex", description: "/project/lib/minga/editor.ex"},
        %Item{id: :b, label: "readme.md", description: "/project/readme.md"}
      ]

      # "edr" matches e-d-itor (e, d, r are in order)
      picker = Picker.new(items) |> Picker.filter("edr")
      assert Picker.count(picker) >= 1
      assert %Item{id: :a, label: "editor.ex"} = Picker.selected_item(picker)
    end

    test "exact prefix match scores higher than substring" do
      items = [
        %Item{id: :a, label: "xconfig.exs", description: ""},
        %Item{id: :b, label: "config.exs", description: ""}
      ]

      picker = Picker.new(items) |> Picker.filter("config")
      # "config.exs" should be first (prefix match) over "xconfig.exs" (substring)
      assert %Item{id: :b, label: "config.exs"} = Picker.selected_item(picker)
    end

    test "substring match scores higher than fuzzy" do
      items = [
        %Item{id: :a, label: "m_o_d_e.ex", description: ""},
        %Item{id: :b, label: "mode.ex", description: ""}
      ]

      picker = Picker.new(items) |> Picker.filter("mode")
      # "mode.ex" (contiguous substring) should score higher than "m_o_d_e.ex" (fuzzy)
      assert %Item{id: :b, label: "mode.ex"} = Picker.selected_item(picker)
    end

    test "shorter labels score higher with same match type" do
      items = [
        %Item{id: :a, label: "very_long_editor_name.ex", description: ""},
        %Item{id: :b, label: "editor.ex", description: ""}
      ]

      picker = Picker.new(items) |> Picker.filter("editor")
      assert %Item{id: :b, label: "editor.ex"} = Picker.selected_item(picker)
    end

    test "all segments must match for a positive score" do
      items = [
        %Item{id: :a, label: "buffer-switch", description: "Switch to buffer"},
        %Item{id: :b, label: "file-open", description: "Open a file"}
      ]

      picker = Picker.new(items) |> Picker.filter("buffer zzz")
      assert Picker.count(picker) == 0
    end

    test "whitespace-only query shows all items" do
      picker = Picker.new(@items) |> Picker.filter("   ")
      assert Picker.count(picker) == 4
    end

    test "unicode characters match correctly" do
      items = [
        %Item{id: :a, label: "café.txt", description: "A café file"},
        %Item{id: :b, label: "resume.txt", description: "Plain text"}
      ]

      picker = Picker.new(items) |> Picker.filter("café")
      assert Picker.count(picker) == 1
      assert %Item{id: :a, label: "café.txt"} = Picker.selected_item(picker)
    end

    test "label match ranks above description-only match" do
      items = [
        %Item{id: :desc_only, label: "🔥 foo.ex", description: "lib/user/foo.ex"},
        %Item{id: :label_match, label: "🔥 user_model.ex", description: "lib/models"}
      ]

      picker = Picker.new(items) |> Picker.filter("user")
      assert %Item{id: :label_match} = Picker.selected_item(picker)
    end

    test "icon prefix does not block prefix matching" do
      items = [
        %Item{id: :icon_prefix, label: "🔥 config.exs", description: ""},
        %Item{id: :mid_match, label: "🔥 xconfig.exs", description: ""}
      ]

      picker = Picker.new(items) |> Picker.filter("config")
      assert %Item{id: :icon_prefix} = Picker.selected_item(picker)
    end

    test "icon stripping leaves plain labels intact" do
      items = [
        %Item{id: :plain, label: "config.exs", description: ""},
        %Item{id: :other, label: "readme.md", description: ""}
      ]

      picker = Picker.new(items) |> Picker.filter("config")
      assert Picker.count(picker) == 1
      assert %Item{id: :plain} = Picker.selected_item(picker)
    end

    test "icon-only label with no trailing text does not crash" do
      items = [%Item{id: :icon, label: "🔥", description: "some path"}]
      picker = Picker.new(items) |> Picker.filter("path")
      assert Picker.count(picker) == 1
    end
  end

  describe "match_positions/2" do
    test "returns empty list for empty query" do
      assert Picker.match_positions("buffer-switch", "") == []
    end

    test "returns positions for contiguous substring match" do
      positions = Picker.match_positions("config.exs", "config")
      assert positions == [0, 1, 2, 3, 4, 5]
    end

    test "returns positions for fuzzy match" do
      positions = Picker.match_positions("editor.ex", "edr")
      # e(0), d(1), (skip i,t,o), r(5)... but actually "edr" as substring
      # e=0, d=2 (wait, "editor" -> e(0) d(1) i(2) t(3) o(4) r(5))
      # "edr" -> contiguous not found, fuzzy: e(0), d(1), r(5)
      assert 0 in positions
      assert 1 in positions
    end

    test "returns positions for orderless multi-segment query" do
      positions = Picker.match_positions("buffer-switch", "b sw")
      # "b" matches at 0, "sw" matches at 7,8
      assert 0 in positions
      assert 7 in positions
      assert 8 in positions
    end

    test "returns empty list for non-matching query" do
      assert Picker.match_positions("hello", "zzz") == []
    end

    test "is case-insensitive" do
      positions = Picker.match_positions("README.md", "read")
      assert positions == [0, 1, 2, 3]
    end
  end

  describe "backspace/1" do
    test "removes last character and widens filter" do
      picker =
        Picker.new(@items)
        |> Picker.type_char("m")
        |> Picker.type_char("i")
        |> Picker.type_char("x")
        |> Picker.type_char(".")

      assert Picker.count(picker) == 1

      picker = Picker.backspace(picker)
      assert picker.query == "mix"
      assert Picker.count(picker) >= 1
    end

    test "backspace on empty query is a no-op" do
      picker = Picker.new(@items)
      result = Picker.backspace(picker)
      assert result.query == ""
      assert Picker.count(result) == 4
    end
  end

  describe "filter/2" do
    test "sets query directly" do
      picker = Picker.new(@items) |> Picker.filter("editor")
      assert picker.query == "editor"
      assert Picker.count(picker) == 1
    end
  end

  describe "replace_items/2 and put_candidates/3" do
    alias MingaEditor.UI.Picker.Candidate

    @new_items [
      %Item{id: :x, label: "router.ex", description: "/project/lib/router.ex"},
      %Item{id: :y, label: "schema.ex", description: "/project/lib/schema.ex"}
    ]

    test "replace_items swaps in a fresh set and refilters" do
      picker = Picker.new(@items) |> Picker.filter("router")
      replaced = Picker.replace_items(picker, @new_items)

      assert Picker.total(replaced) == 2
      assert replaced.query == "router"
      # "router" now matches router.ex from the new set, not the old README/config.
      assert Enum.map(replaced.filtered, & &1.id) == [:x]
    end

    test "put_candidates produces the same picker as replace_items for built candidates" do
      base = Picker.new(@items) |> Picker.filter("ex")

      via_replace = Picker.replace_items(base, @new_items)
      via_put = Picker.put_candidates(base, @new_items, Candidate.from_items(@new_items))

      # The seam split (build off-process, install cheaply) must not change scoring,
      # ordering, items, or candidates versus the all-in-one path.
      assert via_put.filtered == via_replace.filtered
      assert via_put.candidates == via_replace.candidates
      assert via_put.items == via_replace.items
      assert via_put.selected == via_replace.selected
    end
  end

  describe "grouped items" do
    @grouped [
      %Item{id: :sonnet, label: "Claude Sonnet", group: "Claude (subscription)"},
      %Item{id: :opus, label: "Claude Opus", group: "Claude (subscription)"},
      %Item{id: :gpt, label: "GPT-5", group: "ChatGPT"},
      %Item{id: :opus_api, label: "Opus", group: "anthropic API"},
      %Item{id: :connect, label: "Connect another provider…", group: "Connections"}
    ]

    test "an empty query keeps the source order" do
      picker = Picker.new(@grouped)
      assert Enum.map(picker.filtered, & &1.id) == [:sonnet, :opus, :gpt, :opus_api, :connect]
    end

    test "a query keeps a subgroup's items together inside their group" do
      items = [
        %Item{id: :mine, label: "limit.ex", group: "Changed"},
        %Item{id: :t1_a, label: "limit_test.ex", group: "Changed", subgroup: "Task one"},
        %Item{id: :t2, label: "docs.md", group: "Changed", subgroup: "Task two"},
        %Item{id: :t1_b, label: "limit_view.ex", group: "Changed", subgroup: "Task one"},
        %Item{id: :recent, label: "router.ex", group: "Recent"}
      ]

      picker = Picker.new(items) |> Picker.filter("limit")
      ids = Enum.map(picker.filtered, & &1.id)

      assert Enum.take(ids, 1) == [:mine]
      assert Enum.sort(Enum.slice(ids, 1, 2)) == [:t1_a, :t1_b]
    end

    test "an empty query gathers a group's stray items under its first item" do
      [sonnet, opus, gpt | rest] = @grouped
      picker = Picker.new([sonnet, gpt, opus | rest])
      assert Enum.map(picker.filtered, & &1.id) == [:sonnet, :opus, :gpt, :opus_api, :connect]
    end

    test "a query puts the group with the best match first and keeps each group together" do
      picker = Picker.filter(Picker.new(@grouped), "opus")

      # "Opus" is the tightest match, so its group leads; "Claude Opus" follows in its own group.
      assert Enum.map(picker.filtered, &{&1.group, &1.id}) == [
               {"anthropic API", :opus_api},
               {"Claude (subscription)", :opus}
             ]

      assert Picker.selected_id(picker) == :opus_api
    end

    test "a query keeps every match of a group next to each other" do
      items = [
        %Item{id: :b_fuzzy, label: "xxxxxxaxxxxxxb", group: "B"},
        %Item{id: :a_prefix, label: "abc", group: "A"},
        %Item{id: :b_exact, label: "ab", group: "B"}
      ]

      # Scored best-first the order is ab (B), abc (A), the fuzzy match (B); B's matches stay together.
      picker = Picker.filter(Picker.new(items), "ab")
      assert Enum.map(picker.filtered, & &1.id) == [:b_exact, :b_fuzzy, :a_prefix]
    end

    test "a group without a match drops out" do
      picker = Picker.filter(Picker.new(@grouped), "gpt")
      assert Enum.map(picker.filtered, & &1.group) == ["ChatGPT"]
    end

    test "selection moves over items only" do
      picker = Picker.new(@grouped)
      steps = Enum.scan(1..4, picker, fn _step, acc -> Picker.move_down(acc) end)
      assert Enum.map(steps, &Picker.selected_id/1) == [:opus, :gpt, :opus_api, :connect]
    end

    test "one shared group keeps the scored order" do
      plain = @items |> Picker.new() |> Picker.filter("e") |> Map.fetch!(:filtered)

      shared =
        @items
        |> Enum.map(&%{&1 | group: "Files"})
        |> Picker.new()
        |> Picker.filter("e")
        |> Map.fetch!(:filtered)

      assert [_, _ | _] = plain
      assert Enum.map(shared, & &1.id) == Enum.map(plain, & &1.id)
    end
  end

  describe "move_down/1 and move_up/1" do
    test "move_down advances selection" do
      picker = Picker.new(@items)
      assert picker.selected == 0

      picker = Picker.move_down(picker)
      assert picker.selected == 1
    end

    test "move_down wraps around" do
      picker = Picker.new(@items)
      picker = picker |> Picker.move_down() |> Picker.move_down() |> Picker.move_down()
      assert picker.selected == 3

      picker = Picker.move_down(picker)
      assert picker.selected == 0
    end

    test "move_up wraps around from 0" do
      picker = Picker.new(@items)
      picker = Picker.move_up(picker)
      assert picker.selected == 3
    end

    test "move_up decrements" do
      picker = Picker.new(@items) |> Picker.move_down() |> Picker.move_down()
      assert picker.selected == 2

      picker = Picker.move_up(picker)
      assert picker.selected == 1
    end

    test "move on empty filtered list is a no-op" do
      picker = Picker.new(@items) |> Picker.filter("zzz")
      assert Picker.move_down(picker).selected == 0
      assert Picker.move_up(picker).selected == 0
    end
  end

  describe "selected_item/1 and selected_id/1" do
    test "returns the item at the selected index" do
      picker = Picker.new(@items) |> Picker.move_down()
      item = Picker.selected_item(picker)
      assert item != nil
      assert Picker.selected_id(picker) != nil
    end

    test "returns nil when no items" do
      picker = Picker.new([])
      assert Picker.selected_item(picker) == nil
      assert Picker.selected_id(picker) == nil
    end
  end

  describe "visible_items/1" do
    test "returns all items when count <= max_visible" do
      picker = Picker.new(@items, max_visible: 10)
      {visible, offset} = Picker.visible_items(picker)
      assert Enum.count(visible) == 4
      assert offset == 0
    end

    test "scrolls to keep selection visible" do
      items = for i <- 1..20, do: %Item{id: i, label: "item #{i}", description: "desc #{i}"}
      picker = Picker.new(items, max_visible: 5)

      # Move to item 10
      picker = Enum.reduce(1..9, picker, fn _, p -> Picker.move_down(p) end)
      assert picker.selected == 9

      {visible, offset} = Picker.visible_items(picker)
      assert Enum.count(visible) == 5
      # Selected item should be within the visible window
      assert offset >= 0 and offset < 5
    end

    test "empty filtered returns empty" do
      picker = Picker.new(@items) |> Picker.filter("zzz")
      {visible, offset} = Picker.visible_items(picker)
      assert visible == []
      assert offset == 0
    end
  end

  describe "page_down/2" do
    test "jumps down by the rows it is given, whatever the picker's own capacity" do
      items = for i <- 1..20, do: %Item{id: i, label: "item #{i}", description: "desc #{i}"}
      picker = Picker.new(items, max_visible: 35)
      assert picker.selected == 0

      picker = Picker.page_down(picker, 5)
      assert picker.selected == 5

      picker = Picker.page_down(picker, 5)
      assert picker.selected == 10
    end

    test "clamps to last item" do
      items = for i <- 1..20, do: %Item{id: i, label: "item #{i}", description: "desc #{i}"}
      picker = Picker.new(items, max_visible: 5)

      # Jump 4 pages — should clamp to 19 (last item)
      picker =
        picker
        |> Picker.page_down(5)
        |> Picker.page_down(5)
        |> Picker.page_down(5)
        |> Picker.page_down(5)

      assert picker.selected == 19
    end

    test "no-op on empty filtered list" do
      picker = Picker.new(@items) |> Picker.filter("zzz")
      assert Picker.page_down(picker, 5).selected == 0
    end
  end

  describe "page_up/2" do
    test "jumps up by the rows it is given" do
      items = for i <- 1..20, do: %Item{id: i, label: "item #{i}", description: "desc #{i}"}
      picker = Picker.new(items, max_visible: 5)

      # Start at item 15
      picker = Enum.reduce(1..15, picker, fn _, p -> Picker.move_down(p) end)
      assert picker.selected == 15

      picker = Picker.page_up(picker, 5)
      assert picker.selected == 10

      picker = Picker.page_up(picker, 5)
      assert picker.selected == 5
    end

    test "clamps to first item" do
      items = for i <- 1..20, do: %Item{id: i, label: "item #{i}", description: "desc #{i}"}
      picker = Picker.new(items, max_visible: 5)

      # Start at item 3
      picker = Enum.reduce(1..3, picker, fn _, p -> Picker.move_down(p) end)
      assert picker.selected == 3

      picker = Picker.page_up(picker, 5)
      assert picker.selected == 0
    end

    test "no-op on empty filtered list" do
      picker = Picker.new(@items) |> Picker.filter("zzz")
      assert Picker.page_up(picker, 5).selected == 0
    end
  end

  describe "active field" do
    test "items with active: true filter and select correctly" do
      items = [
        %Item{id: :off, label: "Off", description: "No effort", active: false},
        %Item{id: :low, label: "Low", description: "Low effort", active: true},
        %Item{id: :high, label: "High", description: "High effort", active: false}
      ]

      picker = Picker.new(items, title: "Level")
      assert Picker.count(picker) == 3

      # Filter to the active item
      filtered = Picker.filter(picker, "low")
      assert Picker.count(filtered) == 1
      selected = Picker.selected_item(filtered)
      assert selected.id == :low
      assert selected.active == true
    end

    test "items default active to false" do
      item = %Item{id: :a, label: "Test"}
      assert item.active == false
    end
  end

  describe "selection clamping on filter" do
    test "selection is clamped when filter reduces results" do
      picker = Picker.new(@items)
      # Move to last item
      picker = picker |> Picker.move_down() |> Picker.move_down() |> Picker.move_down()
      assert picker.selected == 3

      # Filter to 1 item — selection must clamp to 0
      picker = Picker.filter(picker, "mix.exs")
      assert picker.selected == 0
    end
  end
end
