defmodule MingaEditor.UI.Picker.OverhaulTest do
  @moduledoc "Tests for match positions on picker items and item defaults."

  use ExUnit.Case, async: true

  alias MingaEditor.UI.Picker
  alias MingaEditor.UI.Picker.Item

  @items [
    %Item{id: :a, label: "README.md", description: "/project/README.md"},
    %Item{id: :b, label: "config.exs", description: "/project/config/config.exs"},
    %Item{id: :c, label: "mix.exs", description: "/project/mix.exs"},
    %Item{
      id: :d,
      label: "editor.ex",
      description: "/project/lib/minga/editor.ex",
      annotation: "SPC f f"
    }
  ]

  describe "match positions on filtered items" do
    test "filtering stores match_positions on items" do
      picker = Picker.new(@items, title: "Test") |> Picker.filter("config")

      assert Picker.count(picker) >= 1
      item = Picker.selected_item(picker)
      assert item.match_positions != []
    end

    test "filtering matches hidden search text" do
      items = [
        %Item{id: :a, label: "visible", description: "", search_text: "hidden hash abc123"}
      ]

      picker = Picker.new(items, title: "Test") |> Picker.filter("abc123")

      assert Picker.count(picker) == 1
    end

    test "empty query clears match_positions" do
      picker =
        Picker.new(@items, title: "Test")
        |> Picker.filter("config")
        |> Picker.filter("")

      Enum.each(picker.filtered, fn item ->
        assert item.match_positions == []
      end)
    end

    test "match_positions are 0-based character indices" do
      items = [%Item{id: :a, label: "config.exs", description: ""}]
      picker = Picker.new(items, title: "Test") |> Picker.filter("config")

      item = Picker.selected_item(picker)
      # "config" matches at positions 0,1,2,3,4,5 in "config.exs"
      assert item.match_positions == [0, 1, 2, 3, 4, 5]
    end
  end

  describe "Item struct fields" do
    test "status and active default to no chip and not current" do
      item = %Item{id: :test, label: "test"}
      assert item.status == nil
      refute item.active
    end

    test "annotation defaults to nil" do
      item = %Item{id: :test, label: "test"}
      assert item.annotation == nil
    end

    test "match_positions defaults to empty list" do
      item = %Item{id: :test, label: "test"}
      assert item.match_positions == []
    end

    test "search_text defaults to an empty string" do
      item = %Item{id: :test, label: "test"}
      assert item.search_text == ""
    end
  end
end
