defmodule Minga.Conformance.CharSearchOperatorsTest do
  # The Neovim oracle spawns an OS process, so this suite runs serially.
  use Minga.Test.ConformanceCase, async: false

  @compare [:content, :cursor, :mode, :register, :register_type]

  @scenarios (for {name, content, keys} <- [
                    {"operator repeat without a search cancels", "one two", "d;"},
                    {"missed operator find cannot reinterpret its target as a word motion",
                     "one two", "2dfw"},
                    {"missed find cannot reinterpret the target as a repeated operator",
                     "one two", "yydfd"},
                    {"missed counted backward find preserves the register", "one two", "yy$2dF0"},
                    {"missed forward till preserves the register", "one two", "yy2dtw"},
                    {"missed backward till preserves the register", "one two", "yy$2dTw"},
                    {"too few occurrences cannot apply a partial find range", "a,b", "yy2df,"},
                    {"failed change remains in normal mode", "one two", "yycfw"},
                    {"escape cancels a pending counted search", "one two", "yy2df<Esc>"},
                    {"cancelled find preserves previous dot change", "abcde",
                     ["x", "df<Esc>", "."]},
                    {"failed dot search discards recorded insertion keys", "a,b",
                     ["cf,x<Esc>", "."]},
                    {"a failed dot does not prevent replay on a later valid target", "a,b\na,b",
                     ["cf,x<Esc>", ".", "j0.<Esc>"]},
                    {"find matches the base of a composed grapheme", "abe\u0301c", "dfe"},
                    {"till leaves a composed target intact", "abe\u0301c", "dte"},
                    {"backward find deletes the whole composed grapheme", "abe\u0301c", "$dFe"},
                    {"forward repeat finds the next composed target", "abe\u0301ce\u0301d",
                     "fed;"},
                    {"backward repeat finds the previous composed target", "abe\u0301ce\u0301d",
                     "$Fed;"},
                    {"missed character search cannot launch a line operator motion", "  one two",
                     "<fw"},
                    {"line operator applies once on a successful search", "  a,b", "<f,"},
                    {"forward find includes the target", "a,b,c", "df,"},
                    {"forward till includes an adjacent stopping character", "a,b,c", "dt,"},
                    {"backward find excludes the origin", "a,b,c,d", "$dF,"},
                    {"backward till excludes both target and origin", "a,b,c,d", "$2dT,"},
                    {"adjacent backward till is an empty delete", "a,b,c", "yy$dT,"},
                    {"adjacent backward till is an empty change", "a,b,c", "yy$cT,z<Esc>"},
                    {"adjacent backward till yanks zero characters", "a,b,c", "yy$yT,"},
                    {"backward yank lands at the start of its range", "a,b,c", "$yF,"},
                    {"count prefixes select one multiplied search range", "a,b,c,d,e", "2d2f,"},
                    {"counted change replaces the intended till range", "a,b,c,d,e",
                     "c2t,z<Esc>"},
                    {"numeric target is not a count or line motion", "a0b0c", "d2f0"},
                    {"search repeats after a successful operator find", "a,b,c,d", "df,;"},
                    {"operator repeat skips an adjacent till target", "a,b,c,d", "t,d;"},
                    {"operator counted till repeat includes the adjacent target", "a,b,c,d",
                     "t,d2;"},
                    {"reverse repeat uses a backward exclusive range", "a,b,c,d", "2f,d,"},
                    {"count prefixes multiply before repeating a search", "a,b,c,d,e,f",
                     "f,2d2;"},
                    {"failed repeat cannot apply a partial range", "a,b,c,d", "yyf,d4;"},
                    {"failed repeat change remains in normal mode", "a,b,c,d", "yyf,c4;"},
                    {"failed repeat preserves the previous search", "a,b,c,d",
                     ["f,", "d4;", "d;"]},
                    {"failed explicit operator search replaces previous find history", "a,b,c,d",
                     ["f,", "dfw", ";"]},
                    {"cancelled operator search retains previous find history", "a,b,c,d",
                     ["f,", "df<Esc>", ";"]},
                    {"counted Unicode find selects complete graphemes", "aébéc", "2dfé"},
                    {"counted backward Unicode find includes an entire grapheme", "aébéc",
                     "$2dFé"},
                    {"backward Unicode till excludes an entire grapheme", "aébéc", "$2dTé"}
                  ] do
                scenario = %{
                  name: name,
                  type: :operator,
                  content: content,
                  cursor: %{line: 0, col: 0},
                  compare: @compare
                }

                if is_list(keys),
                  do: Map.put(scenario, :commands, keys),
                  else: Map.put(scenario, :keys, keys)
              end)

  @scenarios [
    %{
      name: "backward till does not split a composed target",
      type: :operator,
      content: "abe\u0301c",
      cursor: %{line: 0, col: 0},
      keys: "$dTe",
      compare: @compare,
      tags: [:known_divergence],
      known_divergence: %{
        reason:
          "Neovim's T stops inside a composed grapheme; Minga keeps its caret on a grapheme boundary and leaves the adjacent grapheme intact.",
        failures: [:content, :cursor, :register],
        actual: %{content: "abe\u0301c", line: 0, col: 5, register: ""}
      }
    },
    %{
      name: "a failed named-register search neither changes nor retains the selection",
      type: :operator,
      content: "one two\nthree",
      cursor: %{line: 0, col: 0},
      commands: ["\"ayy", "\"adfw", "dw"],
      compare: [:registers | @compare],
      capture_registers: ["a"]
    }
    | @scenarios
  ]

  @spec scenarios() :: [Minga.Test.NeovimOracle.scenario()]
  def scenarios, do: @scenarios

  for scenario <- @scenarios do
    if :known_divergence in Map.get(scenario, :tags, []) do
      @tag :known_divergence
    end

    @tag scenario: scenario.name
    test scenario.name, %{oracle_results: oracle_results} do
      assert_conforms(unquote(Macro.escape(scenario)), oracle_results)
    end
  end
end
