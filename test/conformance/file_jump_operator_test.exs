defmodule Minga.Conformance.FileJumpOperatorTest do
  # The pinned Neovim oracle starts an OS process.
  use Minga.Test.ConformanceCase, async: false

  @compare [:content, :cursor, :mode, :register, :register_type]
  @source "first\nsecond\nthird\nfourth\nfifth\nsixth\nseventh"
  @scenarios [
               %{name: "explicit leading one targets first line", keys: "1dG"},
               %{name: "explicit motion one targets first line", keys: "d1G"},
               %{name: "G multiplies counts into an absolute line", keys: "2d3G"},
               %{name: "gg multiplies counts into an absolute line", keys: "2d3gg"},
               %{name: "G can delete backward", keys: "d2G"},
               %{name: "leading count alone targets a line", keys: "2dG"},
               %{name: "motion count alone targets a line with gg", keys: "d2gg"},
               %{name: "gg can delete forward", keys: "d4gg"},
               %{name: "gg clamps an excessive target to EOF", keys: "d99gg"},
               %{name: "G clamps an excessive target to EOF", keys: "d99G"},
               %{name: "G on current line deletes it", keys: "d3G"},
               %{name: "G yanks all remaining lines", keys: "yG"},
               %{name: "gg yanks back to first line", keys: "ygg"},
               %{
                 name: "delete through EOF can leave a blank line",
                 keys: "dG",
                 content: "one\n\nthree",
                 cursor: %{line: 2, col: 1}
               },
               %{name: "counted G yanks backward", keys: "y2G"},
               %{name: "counted gg yanks forward", keys: "y4gg"},
               %{name: "G changes all remaining lines", keys: "cGX<Esc>"},
               %{name: "gg changes back to first line", keys: "cggX<Esc>"},
               %{name: "counted G changes backward", keys: "c2GX<Esc>"},
               %{name: "counted gg changes forward", keys: "c4ggX<Esc>"},
               %{name: "both counts multiply for yank", keys: "2y3gg"},
               %{name: "both counts multiply for change", keys: "2c3GX<Esc>"},
               %{
                 name: "G deletes an empty buffer linewise",
                 keys: "dG",
                 content: "",
                 cursor: %{line: 0, col: 0}
               },
               %{
                 name: "gg changes the sole line",
                 keys: "cggX<Esc>",
                 content: "界é",
                 cursor: %{line: 0, col: 3}
               },
               %{
                 name: "delete clamps the cursor to a Unicode character",
                 keys: "dG",
                 content: "界\né界\nabcdef",
                 cursor: %{line: 2, col: 5}
               },
               %{
                 name: "backward yank maps display column onto Unicode text",
                 keys: "ygg",
                 content: "界a\nabc\n1234",
                 cursor: %{line: 2, col: 2}
               }
             ]
             |> Enum.map(
               &Map.merge(
                 %{
                   type: :operator,
                   content: @source,
                   cursor: %{line: 2, col: 2},
                   compare: @compare
                 },
                 &1
               )
             )

  @spec scenarios() :: [Minga.Test.NeovimOracle.scenario()]
  def scenarios, do: @scenarios

  for scenario <- @scenarios do
    @tag scenario: scenario.name
    test scenario.name, %{oracle_results: oracle_results} do
      assert_conforms(unquote(Macro.escape(scenario)), oracle_results)
    end
  end
end
