defmodule MingaEditor.FoldMapLaws do
  # Lynx runs Lake in an external process for this group of laws.
  use ExUnit.Case, async: false
  use Lynx.Case

  alias Minga.Editing.Fold.Range
  alias MingaEditor.FoldMap

  @moduletag timeout: 120_000

  laws "opening one level preserves every other closed fold" do
    law(single_level_open(), expects: opens_in_order?(), proof: ~LEAN"rfl")
  end

  defp opens_in_order? do
    before = %Range{start_line: 0, end_line: 1}
    outer = %Range{start_line: 2, end_line: 9}
    inner = %Range{start_line: 2, end_line: 5}
    after_fold = %Range{start_line: 11, end_line: 12}
    closed = %FoldMap{folds: [before, outer, inner, after_fold]}
    once = FoldMap.unfold_at(closed, 2)
    twice = FoldMap.unfold_at(once, 2)

    FoldMap.folds(once) === [before, inner, after_fold] and
      FoldMap.folds(twice) === [before, after_fold]
  end
end
