defmodule Minga.RenderModel.Window.Gutter.AuthorshipTest do
  use ExUnit.Case, async: true

  alias Minga.RenderModel.Window.Gutter.Authorship

  test "overlap reads deduplicate full regions while snapshots retain their source order" do
    text = {:text, 3, {1, 0}, 6}
    same_unit = {:text, 3, {1, 2}, 5}
    other_text = {:text, 4, {1, 0}, 6}
    kept = {:kept, {1, 0}, 6}
    shared = {:shared, {1, 0}, 6}
    gap = {:gap, 5, {4, 0}}

    gutter =
      Authorship.new(
        1,
        {self(), 1, {1, 0}},
        [{0, 7}],
        [gap, other_text, text, shared, text, same_unit, kept],
        :resident
      )

    assert Enum.sort(Authorship.overlapping(gutter, [{4, 4}, {6, 6}])) ==
             Enum.sort([text, same_unit, other_text, kept, shared, gap])

    assert Enum.sort(Authorship.overlapping(gutter, [{6, 6}])) ==
             Enum.sort([text, other_text, kept, shared])

    ordered = [kept, shared, text, text, same_unit, other_text, gap]
    assert Authorship.update(nil, gutter) == {:snapshot, 1, ordered}
  end
end
