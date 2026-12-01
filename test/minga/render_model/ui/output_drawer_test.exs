defmodule Minga.RenderModel.UI.OutputDrawerTest do
  use ExUnit.Case, async: true

  alias Minga.RenderModel.UI.OutputDrawer

  test "projects only matching rows after the cursor, without hiding prune progress" do
    rows =
      :gb_trees.from_orddict([
        {9, row(9, 2, 1, "WARN: MÜNCHEN", true)},
        {10, row(10, 3, 1, "other text", false)},
        {11, row(11, 0, 1, "münchen (debug)", false)},
        {12, row(12, 2, 0, "münchen (editor)", false)},
        {13, row(13, 3, 1, "named münchen again", false)},
        {14, row(14, 1, 1, "information", false)}
      ])

    view = %OutputDrawer{
      offer: 3,
      stream_instance: 10,
      level_mask: 12,
      subsystem_mask: 2,
      query: "MüNcHeN",
      first_retained_id: 9,
      last_id: 14,
      rows: rows
    }

    assert OutputDrawer.last_id(view) == 14
    assert [%{id: 9, has_source: true}, %{id: 13}] = OutputDrawer.rows_since(view, 0)
    assert [%{id: 13}] = OutputDrawer.rows_since(view, 9)
    assert OutputDrawer.rows_since(view, 13) == []
    assert OutputDrawer.rows_since(OutputDrawer.hidden(), 0) == []
    assert OutputDrawer.last_id(OutputDrawer.hidden()) == 0
  end

  defp row(id, level, subsystem, text, has_source) do
    %{
      id: id,
      level: level,
      subsystem: subsystem,
      text: text,
      ts_secs: 123,
      has_source: has_source
    }
  end
end
