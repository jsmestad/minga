defmodule Minga.Buffer.DraftOriginsTest do
  use ExUnit.Case, async: true

  alias Minga.Buffer.Document
  alias Minga.Buffer.DraftOrigins

  test "replacing an identical byte keeps the original splice offsets and the new writer" do
    origin = {{:minga, "task", "step"}, 75}
    splices = [{1, "a", ""}, {4, "", "a"}]

    origins =
      4
      |> DraftOrigins.from_base()
      |> DraftOrigins.edited(nil, nil, splices, origin)

    assert DraftOrigins.splices_from_base(origins, "aaaa", "aaaa") == splices

    base = Document.new("aaaa")
    result = "P\naaaa"
    parent = Document.new(result)
    alignment = [{:keep, {0, 0, 1}}, {:replay, 0, 1, 1, 0, 1, 1}]

    assert DraftOrigins.replay(origins, base, parent, base, result, [{0, 1, 1}], alignment) ==
             {[{3, "a", ""}, {6, "", "a"}], [{5, 1, origin}]}
  end
end
