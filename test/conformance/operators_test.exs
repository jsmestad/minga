defmodule Minga.Conformance.OperatorsTest do
  # Conformance tests invoke nvim as an OS process, so they run serially to avoid erl_child_setup EPIPE races.
  use Minga.Test.ConformanceCase, async: false

  @compare [:content, :cursor, :mode, :register, :register_type]

  @scenarios [
    %{
      name: "dw deletes word",
      type: :operator,
      content: "one two",
      cursor: %{line: 0, col: 0},
      keys: "dw",
      compare: @compare
    },
    %{
      name: "dw deletes across punctuation",
      type: :operator,
      content: "one, two",
      cursor: %{line: 0, col: 0},
      keys: "dw",
      compare: @compare
    },
    %{
      name: "2dw deletes two words",
      type: :operator,
      content: "one two three",
      cursor: %{line: 0, col: 0},
      keys: "2dw",
      compare: @compare
    },
    %{
      name: "dd deletes current line",
      type: :operator,
      content: "one\ntwo\nthree",
      cursor: %{line: 1, col: 0},
      keys: "dd",
      compare: @compare
    },
    %{
      name: "3dd deletes three lines",
      type: :operator,
      content: "one\ntwo\nthree\nfour",
      cursor: %{line: 0, col: 0},
      keys: "3dd",
      compare: @compare
    },
    %{
      name: "J places the cursor on the inserted separator",
      type: :operator,
      content: "hello\n  world",
      cursor: %{line: 0, col: 1},
      keys: "J",
      compare: [:content, :cursor, :mode]
    },
    %{
      name: "J places the cursor at the byte boundary after multibyte text",
      type: :operator,
      content: "é界\n  world",
      cursor: %{line: 0, col: 0},
      keys: "J",
      compare: [:content, :cursor, :mode]
    },
    %{
      name: "J with an empty first line leaves the cursor at the start",
      type: :operator,
      content: "\n  world",
      cursor: %{line: 0, col: 0},
      keys: "J",
      compare: [:content, :cursor, :mode]
    },
    %{
      name: "J with an empty next line leaves the cursor on the last character",
      type: :operator,
      content: "hello界\n\nnext",
      cursor: %{line: 0, col: 0},
      keys: "J",
      compare: [:content, :cursor, :mode]
    },
    %{
      name: "J on the final line leaves the cursor unchanged",
      type: :operator,
      content: "hello\nworld",
      cursor: %{line: 1, col: 1},
      keys: "J",
      compare: [:content, :cursor, :mode]
    },
    %{
      name: "dollar delete removes to end of line",
      type: :operator,
      content: "one two",
      cursor: %{line: 0, col: 4},
      keys: "d$",
      compare: @compare,
      tags: [:known_divergence],
      known_divergence: %{
        reason: "Minga still leaves the cursor one column too far right after `d$`.",
        failures: [:cursor],
        actual: %{line: 0, col: 4}
      }
    },
    %{
      name: "D deletes to end of line",
      type: :operator,
      content: "one two",
      cursor: %{line: 0, col: 4},
      keys: "D",
      compare: @compare,
      tags: [:known_divergence],
      known_divergence: %{
        reason: "Minga still leaves the cursor one column too far right after `D`.",
        failures: [:cursor],
        actual: %{line: 0, col: 4}
      }
    },
    %{
      name: "x deletes character under cursor",
      type: :operator,
      content: "one",
      cursor: %{line: 0, col: 1},
      keys: "x",
      compare: @compare
    },
    %{
      name: "X deletes character before cursor",
      type: :operator,
      content: "one",
      cursor: %{line: 0, col: 2},
      keys: "X",
      compare: @compare
    },
    %{
      name: "yw yanks word without changing content",
      type: :operator,
      content: "one two",
      cursor: %{line: 0, col: 0},
      keys: "yw",
      compare: @compare
    },
    %{
      name: "yy yanks line without changing content",
      type: :operator,
      content: "one\ntwo",
      cursor: %{line: 0, col: 0},
      keys: "yy",
      compare: @compare
    },
    %{
      name: "p pastes after deleted word",
      type: :operator,
      content: "one two",
      cursor: %{line: 0, col: 0},
      keys: "dwp",
      compare: @compare
    },
    %{
      name: "P pastes before deleted word",
      type: :operator,
      content: "one two",
      cursor: %{line: 0, col: 0},
      keys: "dwP",
      compare: @compare
    },
    %{
      name: "cw changes word",
      type: :operator,
      content: "one two",
      cursor: %{line: 0, col: 0},
      keys: "cw",
      compare: @compare
    },
    %{
      name: "c2$ changes through the next line end",
      type: :operator,
      content: "ab\ncd\nef",
      cursor: %{line: 0, col: 0},
      keys: "c2$X<Esc>",
      compare: @compare
    },
    %{
      name: "2c$ changes through the next line end",
      type: :operator,
      content: "ab\ncd\nef",
      cursor: %{line: 0, col: 0},
      keys: "2c$X<Esc>",
      compare: @compare
    },
    %{
      name: "d2$ deletes counted lines from column zero",
      type: :operator,
      content: "ab\ncd\nef",
      cursor: %{line: 0, col: 0},
      keys: "d2$",
      compare: @compare
    },
    %{
      name: "y2$ yanks counted lines from column zero",
      type: :operator,
      content: "ab\ncd\nef",
      cursor: %{line: 0, col: 0},
      keys: "y2$",
      compare: @compare
    },
    %{
      name: "c2$ stops before a blank target line terminator",
      type: :operator,
      content: "ab\n\nef",
      cursor: %{line: 0, col: 0},
      keys: "c2$X<Esc>",
      compare: @compare
    },
    %{
      name: "d2$ clamps a partial-line cursor to the surviving line end",
      type: :operator,
      content: "ab\ncd\nef",
      cursor: %{line: 0, col: 1},
      keys: "d2$",
      compare: @compare
    },
    %{
      name: "d2$ deletes whole lines from indentation",
      type: :operator,
      content: "  ab\ncd\nef",
      cursor: %{line: 0, col: 1},
      keys: "d2$",
      compare: @compare
    },
    %{
      name: "d2$ deletes whole lines from the first nonblank",
      type: :operator,
      content: "  ab\ncd\nef",
      cursor: %{line: 0, col: 2},
      keys: "d2$",
      compare: @compare
    },
    %{
      name: "d2$ deletes whole lines from a whitespace-only prefix",
      type: :operator,
      content: "  \ncd\nef",
      cursor: %{line: 0, col: 1},
      keys: "d2$",
      compare: @compare
    },
    %{
      name: "c2$ on the final line cancels",
      type: :operator,
      content: "ab\ncd\nef",
      cursor: %{line: 2, col: 0},
      keys: "c2$X<Esc>",
      compare: @compare
    },
    %{
      name: "d2$ on the final line cancels",
      type: :operator,
      content: "ab\ncd\nef",
      cursor: %{line: 2, col: 0},
      keys: "d2$",
      compare: @compare
    },
    %{
      name: "y2$ on the final line cancels",
      type: :operator,
      content: "ab\ncd\nef",
      cursor: %{line: 2, col: 0},
      keys: "y2$",
      compare: @compare
    },
    %{
      name: "cc changes current line",
      type: :operator,
      content: "one\ntwo",
      cursor: %{line: 0, col: 0},
      keys: "cc",
      compare: @compare
    },
    %{
      name: "C changes to end of line",
      type: :operator,
      content: "one two",
      cursor: %{line: 0, col: 4},
      keys: "C",
      compare: @compare,
      tags: [:known_divergence],
      known_divergence: %{
        reason: "Minga still leaves `C` one column too far right.",
        failures: [:cursor],
        actual: %{line: 0, col: 4}
      }
    },
    %{
      name: "right shift indents line",
      type: :operator,
      content: "one\ntwo",
      cursor: %{line: 0, col: 0},
      keys: ">>",
      compare: @compare,
      tags: [:known_divergence],
      known_divergence: %{
        reason: "Minga still indents with spaces and leaves the cursor shifted right for `>>`.",
        failures: [:content, :cursor],
        actual: %{line: 0, col: 2, content: "  one\ntwo"}
      }
    },
    %{
      name: "left shift dedents line",
      type: :operator,
      content: "  one\ntwo",
      cursor: %{line: 0, col: 0},
      keys: "<<",
      compare: @compare
    },
    %{
      name: "dG deletes through final line",
      type: :operator,
      content: "one\ntwo\nthree",
      cursor: %{line: 1, col: 0},
      keys: "dG",
      compare: @compare
    },
    %{
      name: "dgg deletes through first line",
      type: :operator,
      content: "one\ntwo\nthree",
      cursor: %{line: 2, col: 0},
      keys: "dgg",
      compare: @compare
    },
    %{
      name: "d0 deletes to first column",
      type: :operator,
      content: "one two",
      cursor: %{line: 0, col: 4},
      keys: "d0",
      compare: @compare
    },
    %{
      name: "d caret deletes to first nonblank",
      type: :operator,
      content: "  one two",
      cursor: %{line: 0, col: 6},
      keys: "d^",
      compare: @compare
    }
  ]

  @scenarios @scenarios ++
               (for {keys, content, col} <- [
                      {"c0X<Esc>", "one two", 4},
                      {"y0", "one two", 4},
                      {"c^X<Esc>", "  one two", 6},
                      {"y^", "  one two", 6},
                      {"d^", " \t one two", 1},
                      {"c^X<Esc>", " \t one two", 1},
                      {"y^", " \t one two", 1},
                      {"yyd0", "one two", 0},
                      {"yyc0X<Esc>", "one two", 0},
                      {"yyy0", "one two", 0},
                      {"yy^d^", "  one two", 0},
                      {"yy^c^X<Esc>", "  one two", 0},
                      {"yy^y^", "  one two", 0},
                      {"d0", "\nnext", 0},
                      {"c^X<Esc>", "\nnext", 0},
                      {"y^", "\nnext", 0},
                      {"d^", " \t  \nnext", 0},
                      {"y^", " \t  \nnext", 1},
                      {"c^X<Esc>", " \t  \nnext", 3},
                      {"2d0", "one two\nnext", 4},
                      {"2d3^", "  one two\nnext", 6},
                      {"c3^X<Esc>", "  one two\nnext", 6},
                      {"2y0", "one two\nnext", 4},
                      {"d0", "é界 λ", 6},
                      {"c^X<Esc>", " \té界 λ", 8},
                      {"y0", "é界 λ", 6},
                      {"d0j$.", "one two\nfour five", 4},
                      {"d^j$.", "  one two\n  four five", 6},
                      {"c0X<Esc>j$.", "one two\nfour five", 4},
                      {"x0d0w.", "one two", 0}
                    ] do
                  %{
                    name: "#{keys} on #{inspect(content)} at byte #{col}",
                    type: :operator,
                    content: content,
                    cursor: %{line: 0, col: col},
                    keys: keys,
                    compare: @compare
                  }
                end)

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
