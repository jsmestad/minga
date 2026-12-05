defmodule Minga.Conformance.RegistersTest do
  # Conformance tests invoke nvim as an OS process, so they run serially to avoid erl_child_setup EPIPE races.
  use Minga.Test.ConformanceCase, async: false

  @compare [:content, :cursor, :mode, :register, :register_type]

  @scenarios [
    %{
      name: "yy populates default register with linewise content",
      type: :register,
      content: "one\ntwo",
      cursor: %{line: 0, col: 0},
      keys: "yy",
      compare: @compare
    },
    %{
      name: "yw populates default register with charwise word",
      type: :register,
      content: "one two",
      cursor: %{line: 0, col: 0},
      keys: "yw",
      compare: @compare,
      tags: [:known_divergence],
      known_divergence: %{
        reason: "Minga still yanks the wrong trailing span for `yw`.",
        failures: [:register],
        actual: %{register: "one t"}
      }
    },
    %{
      name: "named register ayy populates register a",
      type: :register,
      content: "one\ntwo",
      cursor: %{line: 0, col: 0},
      keys: "\"ayy",
      capture_registers: ["a", ""],
      compare: [:content, :cursor, :mode, :registers]
    },
    %{
      name: "black hole register does not populate default register",
      type: :register,
      content: "one\ntwo\nthree",
      cursor: %{line: 0, col: 0},
      keys: "\"_dd",
      compare: [:content, :cursor, :mode, :register]
    },
    %{
      name: "dd then p pastes deleted line below",
      type: :register,
      content: "one\ntwo\nthree",
      cursor: %{line: 0, col: 0},
      keys: "ddp",
      compare: @compare
    },
    %{
      name: "xp puts the deleted multibyte character after the cursor",
      type: :register,
      content: "界ab",
      cursor: %{line: 0, col: 0},
      keys: "xp",
      compare: @compare
    },
    %{
      name: "xP puts the deleted multibyte character before the cursor",
      type: :register,
      content: "界ab",
      cursor: %{line: 0, col: 0},
      keys: "xP",
      compare: @compare
    },
    %{
      name: "x$p leaves the cursor on the pasted character at end of line",
      type: :register,
      content: "界ab",
      cursor: %{line: 0, col: 0},
      keys: "x$p",
      compare: @compare
    },
    %{
      name: "x2p places the cursor on the last copy",
      type: :register,
      content: "界ab",
      cursor: %{line: 0, col: 0},
      keys: "x2p",
      compare: @compare
    },
    %{
      name: "p on an empty middle line inserts on that line",
      type: :register,
      content: "X\n\nabc",
      cursor: %{line: 0, col: 0},
      keys: "xjp",
      compare: @compare
    },
    %{
      name: "P on an empty middle line inserts on that line",
      type: :register,
      content: "X\n\nabc",
      cursor: %{line: 0, col: 0},
      keys: "xjP",
      compare: @compare
    },
    %{
      name: "p on an empty final line inserts on that line",
      type: :register,
      content: "X\n",
      cursor: %{line: 0, col: 0},
      keys: "xjp",
      compare: @compare
    },
    %{
      name: "P on an empty final line inserts on that line",
      type: :register,
      content: "X\n",
      cursor: %{line: 0, col: 0},
      keys: "xjP",
      compare: @compare
    },
    %{
      name: "p after the last grapheme of a nonempty line inserts before its newline",
      type: :register,
      content: "X\nab界\nnext",
      cursor: %{line: 0, col: 0},
      keys: "xj$p",
      compare: @compare
    },
    %{
      name: "counted multiline charwise p starts on an empty middle line",
      type: :register,
      content: "top\n\nbottom",
      cursor: %{line: 1, col: 0},
      register_setup: %{"a" => "界\nβ"},
      keys: "\"a2p",
      capture_registers: ["a"],
      compare: [:content, :cursor, :mode, :registers]
    },
    %{
      name: "counted P repeats the entire charwise register in order",
      type: :register,
      content: "abcd",
      cursor: %{line: 0, col: 1},
      register_setup: %{"a" => "界β"},
      keys: "\"a2P",
      capture_registers: ["a"],
      compare: [:content, :cursor, :mode, :registers]
    },
    %{
      name: "multiline charwise p leaves the cursor on the first inserted character",
      type: :register,
      content: "abcd",
      cursor: %{line: 0, col: 1},
      register_setup: %{"a" => "界\nβ"},
      keys: "\"ap",
      capture_registers: ["a"],
      compare: [:content, :cursor, :mode, :registers]
    },
    %{
      name: "multiline charwise P leaves the cursor on the first inserted character",
      type: :register,
      content: "abcd",
      cursor: %{line: 0, col: 1},
      register_setup: %{"a" => "界\nβ"},
      keys: "\"aP",
      capture_registers: ["a"],
      compare: [:content, :cursor, :mode, :registers]
    },
    %{
      name: "counted multiline charwise p leaves the cursor at the insertion start",
      type: :register,
      content: "abcd",
      cursor: %{line: 0, col: 1},
      register_setup: %{"a" => "界\nβ"},
      keys: "\"a2p",
      capture_registers: ["a"],
      compare: [:content, :cursor, :mode, :registers]
    },
    %{
      name: "multiline charwise P starting with newline clamps the first-line endpoint",
      type: :register,
      content: "界bcd",
      cursor: %{line: 0, col: 3},
      register_setup: %{"a" => "\nβ"},
      keys: "\"aP",
      capture_registers: ["a"],
      compare: [:content, :cursor, :mode, :registers]
    },
    %{
      name: "dw then p pastes deleted word after cursor",
      type: :register,
      content: "one two three",
      cursor: %{line: 0, col: 0},
      keys: "dwp",
      compare: @compare,
      tags: [:known_divergence],
      known_divergence: %{
        reason: "The incorrect `dw` register span changes the paste position and text.",
        failures: [:content, :cursor, :register],
        actual: %{content: "wone to three", line: 0, col: 5, register: "one t"}
      }
    },
    %{
      name: "uppercase register appends to named register",
      type: :register,
      content: "first\nsecond\nthird",
      cursor: %{line: 0, col: 0},
      keys: "\"ayyj\"Ayy",
      capture_registers: ["a"],
      compare: [:content, :cursor, :mode, :registers]
    },
    %{
      name: "yy overwrites previous default register content",
      type: :register,
      content: "first\nsecond",
      cursor: %{line: 0, col: 0},
      keys: "yyjyy",
      compare: @compare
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
