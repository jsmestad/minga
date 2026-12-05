defmodule Minga.Conformance.CharSearchTest do
  # The Neovim oracle spawns an OS process, so this suite runs serially.
  use Minga.Test.ConformanceCase, async: false

  @scenarios (for {name, content, keys} <- [
                    {"repeat before any search does not move", "a,b,c", "2;"},
                    {"single till stops before an adjacent target", "a,b,c", "t,"},
                    {"repeated till skips an adjacent target", "a,b,c", "t,;"},
                    {"counted till stops beside the second target", "a,b,c", "2t,"},
                    {"backward till repeats past an adjacent target", "a,b,c", "$T,;"},
                    {"counted backward till stops beside the second target", "a,b,c", "$2T,"},
                    {"counted repeat includes adjacent target", "a,b,c", "t,2;"},
                    {"counted backward repeat includes adjacent target", "a,b,c", "$T,2;"},
                    {"reverse repeat retains original search direction", "a,b,c,d,e", "2t,;,;"},
                    {"reverse counted repeat reaches an earlier target", "a,b,c,d,e", "3t,2,"},
                    {"repeated till can land on another target", "a,,,b,c", "t,;"},
                    {"repeated backward till can land on another target", "a,,,b,c", "$T,;;"},
                    {"insufficient till targets leave cursor unchanged", "a,b,c", "3t,"},
                    {"insufficient backward till targets leave cursor unchanged", "a,b,c",
                     "$3T,"},
                    {"insufficient repeat targets leave cursor unchanged", "a,b,c", "t,3;"},
                    {"missed repeat leaves cursor at the last successful location", "a,b,c",
                     "t,;;"},
                    {"find repeat lands on the target", "a,b,c", "f,;"},
                    {"insufficient find targets leave cursor unchanged", "a,b,c", "3f,"},
                    {"insufficient backward find targets leave cursor unchanged", "a,b,c",
                     "$3F,"},
                    {"counted till uses multibyte stopping columns", "é,界,🙂", "2t,"},
                    {"counted backward till uses multibyte target columns", "aébéc", "$2Té"},
                    {"repeated till skips a multibyte adjacent target", "aébéc", "té;"},
                    {"repeated backward till skips a multibyte adjacent target", "aébéc", "$Té;"}
                  ] do
                %{
                  name: name,
                  type: :motion,
                  content: content,
                  cursor: %{line: 0, col: 0},
                  keys: keys,
                  compare: :cursor
                }
              end)

  @spec scenarios() :: [Minga.Test.NeovimOracle.scenario()]
  def scenarios, do: @scenarios

  for scenario <- @scenarios do
    @tag scenario: scenario.name
    test scenario.name, %{oracle_results: oracle_results} do
      assert_conforms(unquote(Macro.escape(scenario)), oracle_results)
    end
  end
end
