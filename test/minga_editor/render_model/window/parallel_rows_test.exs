defmodule MingaEditor.RenderModel.Window.ParallelRowsTest do
  use ExUnit.Case, async: true

  alias MingaEditor.RenderModel.Window.ParallelRows

  test "each chunk starts at its first line's buffer line and byte offset" do
    lines = ["ab", "", "é🙂", "x", "yz"]

    assert ParallelRows.chunks(lines, 10, 100, 2) == [
             {["ab", ""], 10, 100},
             {["é🙂", "x"], 12, 104},
             {["yz"], 14, 113}
           ]
  end

  test "results come back in document order and cover every line once" do
    lines = Enum.map(1..2000, &Integer.to_string/1)

    results =
      ParallelRows.map_chunks(lines, 5, 0, 100, fn {chunk, line, _byte} -> {line, chunk} end)

    assert Enum.flat_map(results, &elem(&1, 1)) == lines
    assert results |> Enum.map(&elem(&1, 0)) |> hd() == 5

    assert Enum.all?(results, fn {_line, chunk} ->
             length(chunk) >= 100 or chunk == elem(List.last(results), 1)
           end)
  end

  test "an empty document has no chunks" do
    assert ParallelRows.map_chunks([], 0, 0, 256, & &1) == []
  end
end
