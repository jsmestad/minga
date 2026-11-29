defmodule MingaEditor.RenderModel.Window.FoldLayoutTest do
  use ExUnit.Case, async: true

  alias Minga.Editing.Fold.Range, as: FoldRange
  alias MingaEditor.FoldMap
  alias MingaEditor.RenderModel.Window.FoldLayout

  defp layout(ranges) do
    ranges
    |> Enum.reduce(FoldMap.new(), fn {first, last}, map ->
      FoldMap.fold(map, FoldRange.new!(first, last))
    end)
    |> FoldLayout.new()
  end

  test "a window with no closed fold shows every line" do
    assert FoldLayout.empty?(FoldLayout.none())
    assert FoldLayout.empty?(layout([]))
    assert FoldLayout.role(layout([]), 7) == :line
    assert FoldLayout.folds(layout([])) == []
  end

  test "a closed fold shows its first line as a header and hides the rest" do
    layout = layout([{10, 30}, {2, 4}, {40, 41}])

    assert FoldLayout.folds(layout) == [{2, 4}, {10, 30}, {40, 41}]

    for {line, role} <- [
          {0, :line},
          {2, {:header, 2}},
          {3, :hidden},
          {4, :hidden},
          {5, :line},
          {10, {:header, 20}},
          {30, :hidden},
          {31, :line},
          {40, {:header, 1}},
          {41, :hidden},
          {42, :line}
        ] do
      assert FoldLayout.role(layout, line) == role, "line #{line}"
    end
  end

  test "a fold inside a closed fold is hidden with it" do
    layout = layout([{10, 30}, {12, 15}])

    assert FoldLayout.folds(layout) == [{10, 30}]
    assert FoldLayout.role(layout, 12) == :hidden
  end
end
