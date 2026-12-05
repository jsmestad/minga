defmodule Minga.Conformance.MarksTest do
  # Conformance tests invoke nvim as an OS process, so they run serially to avoid erl_child_setup EPIPE races.
  use Minga.Test.ConformanceCase, async: false

  @scenarios [
    %{
      name: "tick-a jumps to mark line first non-blank",
      type: :mark,
      content: "  one\n  two\n  three\n  four\n  five",
      cursor: %{line: 2, col: 4},
      commands: ["ma", "gg", "'a"],
      compare: :cursor
    },
    %{
      name: "backtick-a jumps to exact mark position",
      type: :mark,
      content: "  one\n  two\n  three\n  four\n  five",
      cursor: %{line: 2, col: 4},
      commands: ["ma", "gg", "`a"],
      compare: :cursor
    },
    %{
      name: "multiple marks: backtick-a returns to first mark",
      type: :mark,
      content: "one\ntwo\nthree\nfour\nfive",
      cursor: %{line: 1, col: 1},
      commands: ["ma", "3G2l", "mb", "gg", "`a"],
      compare: :cursor
    },
    %{
      name: "multiple marks: backtick-b goes to second mark",
      type: :mark,
      content: "one\ntwo\nthree\nfour\nfive",
      cursor: %{line: 1, col: 1},
      commands: ["ma", "3G2l", "mb", "gg", "`b"],
      compare: :cursor,
      tags: [:known_divergence],
      known_divergence: %{
        reason:
          "Minga's 3G goes to first non-blank (col 0) instead of preserving column. Mark b is set one column earlier, so backtick-b lands at (2, 2) instead of (2, 3).",
        failures: [:cursor],
        actual: %{line: 2, col: 2}
      }
    },
    %{
      name: "jump to unset mark leaves cursor unchanged",
      type: :mark,
      content: "one\ntwo\nthree",
      cursor: %{line: 1, col: 1},
      commands: ["'z"],
      compare: :cursor
    },
    %{
      name: "tick-tick after tick-a returns to pre-jump line",
      type: :mark,
      content: "  one\n  two\n  three\n  four\n  five",
      cursor: %{line: 3, col: 3},
      commands: ["ma", "gg", "'a", "''"],
      compare: :cursor
    },
    %{
      name: "backtick-backtick after backtick-a returns to exact pre-jump position",
      type: :mark,
      content: "one\ntwo\nthree\nfour\nfive",
      cursor: %{line: 3, col: 2},
      commands: ["ma", "gg", "`a", "``"],
      compare: :cursor,
      tags: [:known_divergence],
      known_divergence: %{
        reason:
          "Minga's gg goes to col 0 instead of preserving column, so the backtick-backtick mark records (0, 0) instead of (0, 2).",
        failures: [:cursor],
        actual: %{line: 0, col: 0}
      }
    },
    %{
      name: "mark line shifts down when lines inserted above",
      type: :mark,
      content: "one\ntwo\nthree\nfour\nfive",
      cursor: %{line: 2, col: 2},
      commands: ["ma", "ggOnew line<Esc>", "`a"],
      compare: :cursor
    },
    %{
      name: "setting a mark and immediately inserting above it keeps the marked position",
      type: :mark,
      content: "a\nmarked\nz",
      cursor: %{line: 0, col: 0},
      commands: ["jllmaggOnew<Esc>`a"],
      compare: :both
    },
    %{
      name: "deleting marked line invalidates mark",
      type: :mark,
      content: "one\ntwo\nthree\nfour\nfive",
      cursor: %{line: 2, col: 1},
      commands: ["ma", "dd", "gg0", "`a"],
      compare: :cursor
    },
    %{
      name: "open above the marked line shifts the mark",
      type: :mark,
      content: "a\nmarked\nz",
      cursor: %{line: 1, col: 2},
      commands: ["ma", "O<Esc>", "`a"],
      compare: :both
    },
    %{
      name: "enter at column zero retains the mark on the split line",
      type: :mark,
      content: "a\nmarked\nz",
      cursor: %{line: 1, col: 2},
      commands: ["ma", "0i<CR><Esc>", "gg0", "'a"],
      compare: :both
    },
    %{
      name: "linewise deletion above moves the mark up",
      type: :mark,
      content: "a\nb\n  marked\nz",
      cursor: %{line: 2, col: 3},
      commands: ["ma", "gg0dd", "'a"],
      compare: :both
    },
    %{
      name: "deleting the final marked line invalidates it",
      type: :mark,
      content: "a\nb\nmarked",
      cursor: %{line: 2, col: 2},
      commands: ["ma", "dd", "gg0", "`a"],
      compare: :both
    },
    %{
      name: "undo restores a mark on a deleted line",
      type: :mark,
      content: "a\nmarked\nz",
      cursor: %{line: 1, col: 2},
      commands: ["ma", "dd", "u", "gg0", "`a"],
      compare: :both
    },
    %{
      name: "redo invalidates the restored mark again",
      type: :mark,
      content: "a\nmarked\nz",
      cursor: %{line: 1, col: 2},
      commands: ["ma", "dd", "u", "<C-r>", "gg0", "`a"],
      compare: :both
    },
    %{
      name: "redo retains a reassigned mark away from the deleted line",
      type: :mark,
      content: "aaa\nmarked\nzzz",
      cursor: %{line: 1, col: 2},
      commands: ["ma", "dd", "u", "G0ma", "<C-r>", "gg0", "`a"],
      compare: :both
    },
    %{
      name: "redo invalidates a new mark on the deleted final line",
      type: :mark,
      content: "aaa\nbbb\nmarked",
      cursor: %{line: 2, col: 2},
      commands: ["dd", "u", "G0ma", "<C-r>", "gg0", "`a"],
      compare: :both
    },
    %{
      name: "undo follows a newly marked line past an identical inserted line",
      type: :mark,
      content: "same\nsame\nz",
      cursor: %{line: 0, col: 0},
      commands: ["Osame<Esc>", "2j0llma", "u", "gg0", "`a"],
      compare: :both
    },
    %{
      name: "redo of opening above shifts a mark first set after undo",
      type: :mark,
      content: "a\nmarked\nz",
      cursor: %{line: 1, col: 0},
      commands: ["O<Esc>", "u", "gg0jma", "<C-r>", "gg0", "'a"],
      compare: :both
    },
    %{
      name: "redo of splitting at column zero unsets a new mark on a replaced row",
      type: :mark,
      content: "a\nmarked\nz",
      cursor: %{line: 1, col: 0},
      commands: ["i<CR><Esc>", "u", "gg0jma", "<C-r>", "gg0", "'a"],
      compare: :both
    },
    %{
      name: "redo of opening below retains a mark on the original line",
      type: :mark,
      content: "a\nmarked\nz",
      cursor: %{line: 1, col: 0},
      commands: ["o<Esc>", "u", "gg0jma", "<C-r>", "gg0", "'a"],
      compare: :both
    },
    %{
      name: "redo of linewise paste below retains a mark on the original line",
      type: :mark,
      content: "a\nmarked\nz",
      cursor: %{line: 1, col: 0},
      commands: ["yy", "p", "u", "gg0jma", "<C-r>", "gg0", "'a"],
      compare: :both
    },
    %{
      name: "redo of a multiline insert unsets a new mark on a replaced row",
      type: :mark,
      content: "a\nmarked\nz",
      cursor: %{line: 1, col: 0},
      commands: ["iX<CR>Y<Esc>", "u", "gg0jma", "<C-r>", "gg0", "'a"],
      compare: :both
    },
    %{
      name: "redo of multiline characterwise paste unsets a new mark on a replaced row",
      type: :mark,
      content: "aaa\nmarked\nzzz",
      cursor: %{line: 0, col: 0},
      commands: ["gg0vjy", "gg0j0p", "u", "gg0jma", "<C-r>", "gg0", "'a"],
      compare: :both
    },
    %{
      name: "undo preserves a mark first assigned after the edit",
      type: :mark,
      content: "aaa\nmarked\nzzz",
      cursor: %{line: 0, col: 0},
      commands: ["dd", "G0ma", "u", "gg0", "`a"],
      compare: :both
    },
    %{
      name: "undo restores the previous assignment of a reassigned mark",
      type: :mark,
      content: "aaa\nmarked\nzzz",
      cursor: %{line: 1, col: 2},
      commands: ["ma", "gg0Onew<Esc>", "G0ma", "u", "gg0", "`a"],
      compare: :both
    },
    %{
      name: "undo restores an existing mark and redo restores its new assignment",
      type: :mark,
      content: "aaa\nmarked\nzzz",
      cursor: %{line: 1, col: 2},
      commands: ["ma", "gg0Onew<Esc>", "G0ma", "u", "<C-r>", "gg0", "`a"],
      compare: :both
    },
    %{
      name: "tick-tick from last line after gg returns to last line",
      type: :mark,
      content: "one\ntwo\nthree\nfour\nfive",
      cursor: %{line: 4, col: 0},
      commands: ["gg", "''"],
      compare: :cursor
    },
    %{
      name: "marks on same line at different columns resolve independently",
      type: :mark,
      content: "hello world test",
      cursor: %{line: 0, col: 2},
      commands: ["ma", "8l", "mb", "0", "`b"],
      compare: :cursor
    },
    %{
      name: "mark col preserved after editing text on marked line",
      type: :mark,
      content: "one\nhello world\nthree",
      cursor: %{line: 1, col: 6},
      commands: ["ma", "0x", "`a"],
      compare: :cursor
    }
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
