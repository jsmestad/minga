defmodule MingaEditor.Frontend.HeadlessResidentAnchorTest do
  @moduledoc """
  The headless frontend rejects a resident frame whose anchor a real frontend would reject, so a producer that sends
  one fails its test instead of drawing a wrong screen.
  """

  use ExUnit.Case, async: true

  alias Minga.Test.HeadlessPort

  # Rows as the guard reads them: only the lines each row stands for.
  defp rows(counts), do: Enum.map(counts, &%{source_lines: &1})

  defp anchor(top, offset, total_lines),
    do: %{top: top, visual_row_offset: offset, total_lines: total_lines}

  # Two rows above line 0, line 0, a row below it, then line 1 and line 2.
  @lens_rows [0, 0, 1, 0, 1, 1]

  test "an anchor on any row of its line's group is accepted" do
    for offset <- 0..3 do
      assert HeadlessPort.validate_resident_anchor!(rows(@lens_rows), anchor(0, offset, 3), 7) ==
               :ok
    end

    assert HeadlessPort.validate_resident_anchor!(rows(@lens_rows), anchor(1, 0, 3), 7) == :ok
  end

  test "an anchor past the end of its line's group raises" do
    assert_raise RuntimeError, ~r/anchor offset 4 is outside line 0's group of 4 rows/, fn ->
      HeadlessPort.validate_resident_anchor!(rows(@lens_rows), anchor(0, 4, 3), 7)
    end

    assert_raise RuntimeError, ~r/anchor offset 1 is outside line 1's group of 1 rows/, fn ->
      HeadlessPort.validate_resident_anchor!(rows(@lens_rows), anchor(1, 1, 3), 7)
    end
  end

  test "an anchor on a line the store does not have raises" do
    assert_raise RuntimeError, ~r/anchor line 3 is past the last of 3 lines/, fn ->
      HeadlessPort.validate_resident_anchor!(rows(@lens_rows), anchor(3, 0, 3), 7)
    end
  end

  test "a line a closed fold hides anchors in the fold header's group" do
    # Line 0, a header for lines 1 to 3, then line 4.
    folded = rows([1, 3, 1])

    assert HeadlessPort.validate_resident_anchor!(folded, anchor(2, 0, 5), 7) == :ok

    assert_raise RuntimeError, ~r/anchor offset 1 is outside line 2's group of 1 rows/, fn ->
      HeadlessPort.validate_resident_anchor!(folded, anchor(2, 1, 5), 7)
    end
  end
end
