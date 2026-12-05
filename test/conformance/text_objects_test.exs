defmodule Minga.Conformance.TextObjectsTest do
  # Conformance tests invoke nvim as an OS process, so they run serially to avoid erl_child_setup EPIPE races.
  use Minga.Test.ConformanceCase, async: false

  @compare [:content, :cursor, :mode, :register, :register_type]

  @around_word_cases [
    {"inside separating blanks", "one   two three", 0, 4},
    {"inside indentation", "  one two", 0, 1},
    {"after indentation", "  one", 0, 2},
    {"at final word", "one  two", 0, 6},
    {"at word with trailing blanks", "one  two  ", 0, 6},
    {"at word before a line break", "one  two\nnext", 0, 6},
    {"before punctuation", "one ... next", 0, 3},
    {"inside punctuation", "word... next", 0, 5},
    {"on tabs", "one\t\ttwo three", 0, 4},
    {"before Unicode word", "café   déjà vu", 0, 6},
    {"before a decomposed word", "one  e\u0301lan tail", 0, 4},
    {"before CJK characters", "one  日本語 next", 0, 4},
    {"before emoji", "one  🍵🍣 next", 0, 4},
    {"across a line break", "one   \n  two x", 0, 4},
    {"across whitespace-only rows", "one  \n   \ntwo", 0, 3},
    {"before an empty row", "one  \n\ntwo", 0, 3},
    {"on an empty row before a partial line", "one\n\ntwo more", 1, 0},
    {"on an empty row before a whole line", "one\n\ntwo", 1, 0},
    {"on empty row before a row with trailing blanks", "one\n\ntwo  ", 1, 0},
    {"on empty first row", "\nfoo", 0, 0},
    {"on consecutive empty rows", "one\n\n\ntwo", 1, 0},
    {"on whitespace-only row", "one\n   \ntwo", 1, 1},
    {"on whitespace row before a surviving line", "one\n  \nword\n z", 1, 1},
    {"before final empty row", "one\n\n", 1, 0}
  ]

  # A rejected change ends the command in Normal. Do not send an extra
  # normal-mode X after rejection; Neovim's batched feedkeys discards it.
  @around_word_misses [
    {"on final empty row", "one\n", 1, 0},
    {"on trailing blanks at EOF", "one   ", 0, 4},
    {"on blank-only EOF", "one\n   ", 1, 1},
    {"before blank-only EOF", "one\n\n   ", 1, 0},
    {"in an empty buffer", "", 0, 0}
  ]

  @counted_around_word_cases [
    {"from separating blanks", "one two three four", 0, 3},
    {"ending at EOF", "one two three", 0, 3},
    {"across adjacent punctuation", "one two... next", 0, 3},
    {"crossing to a word with trailing blanks", "one two\nthree four", 0, 3},
    {"crossing two empty rows", "one two\n\n\nthree", 0, 3},
    {"extending an empty-row target", "one  \n\nthree", 0, 3},
    {"from the first word", "one two three four", 0, 1},
    {"from indentation before complete rows", "  one\n  two\nlast", 0, 3},
    {"from indentation before a partial row", "  one\n  two tail", 0, 3},
    {"from indentation before empty rows", "  one\n\n\nlast", 0, 3},
    {"retaining leading blanks if the final word has trailing blanks", "one two three  ", 0, 5},
    {"consuming leading blanks if the final word ends the row", "one two three", 0, 5}
  ]

  @counted_around_word_misses [
    {"missing the second word", "one two", 0, 3},
    {"missing the second word after trailing blanks", "one two  ", 0, 3},
    {"missing the second word after a final empty row", "one  \n\n", 0, 3},
    {"missing the second word on the last line", "one\n\ntwo", 1, 0}
  ]

  @around_word_scenarios (for {samples, commands} <- [
                                {@around_word_cases, ["daw", "cawX<Esc>", "yaw"]},
                                {@around_word_misses, ["daw", "caw", "yaw"]},
                                {@counted_around_word_cases,
                                 ["2daw", "d2aw", "c2awX<Esc>", "y2aw"]},
                                {@counted_around_word_misses, ["2daw", "d2aw", "c2aw", "y2aw"]},
                                {[
                                   {"multiplying both counts", "one two three four five six", 0,
                                    3}
                                 ], ["2d2aw", "2c2awX<Esc>", "2y2aw"]}
                              ],
                              {label, content, line, col} <- samples,
                              keys <- commands do
                            %{
                              name: "#{keys} #{label}",
                              type: :text_object,
                              content: content,
                              cursor: %{line: line, col: col},
                              keys: keys,
                              compare: @compare
                            }
                          end)

  @scenarios [
    %{
      name: "diw deletes inner word",
      type: :text_object,
      content: "one two",
      cursor: %{line: 0, col: 1},
      keys: "diw",
      compare: @compare
    },
    %{
      name: "daw deletes a word",
      type: :text_object,
      content: "one two",
      cursor: %{line: 0, col: 1},
      keys: "daw",
      compare: @compare
    },
    %{
      name: "daw on whitespace deletes surrounding word text",
      type: :text_object,
      content: "one two",
      cursor: %{line: 0, col: 3},
      keys: "daw",
      compare: @compare
    },
    %{
      name: "di double quote deletes inside quotes",
      type: :text_object,
      content: "say \"hello\" now",
      cursor: %{line: 0, col: 6},
      keys: "di\"",
      compare: @compare
    },
    %{
      name: "ci double quote inserts between empty quotes",
      type: :text_object,
      content: ~s[α"" tail],
      cursor: %{line: 0, col: 2},
      register_setup: %{"a" => "kept"},
      keys: ~S["aci"NEW<Esc>],
      capture_registers: ["a"],
      compare: [:content, :cursor, :mode, :registers]
    },
    %{
      name: "di single quote preserves an empty pair and the delete register",
      type: :text_object,
      content: "x''y",
      cursor: %{line: 0, col: 1},
      register_setup: %{"a" => "kept"},
      keys: ~S["adi'],
      capture_registers: ["a"],
      compare: [:content, :cursor, :mode, :registers]
    },
    %{
      name: "yi double quote yanks no delimiters from an empty pair",
      type: :text_object,
      content: ~s[x""y],
      cursor: %{line: 0, col: 2},
      register_setup: %{"a" => "kept"},
      keys: ~S["ayi"],
      capture_registers: ["a"],
      compare: [:content, :cursor, :mode, :registers]
    },
    %{
      name: "da double quote deletes around quotes",
      type: :text_object,
      content: "say \"hello\" now",
      cursor: %{line: 0, col: 6},
      keys: "da\"",
      compare: @compare,
      tags: [:known_divergence],
      known_divergence: %{
        reason: "Minga still leaves a doubled space after `da\"`.",
        failures: [:content, :register],
        actual: %{
          line: 0,
          content: "say  now",
          mode: "n",
          register: "\"hello\"",
          register_type: "v"
        }
      }
    },
    %{
      name: "di single quote deletes inside quotes",
      type: :text_object,
      content: "say 'hello' now",
      cursor: %{line: 0, col: 6},
      keys: "di'",
      compare: @compare
    },
    %{
      name: "da single quote deletes around quotes",
      type: :text_object,
      content: "say 'hello' now",
      cursor: %{line: 0, col: 6},
      keys: "da'",
      compare: @compare,
      tags: [:known_divergence],
      known_divergence: %{
        reason: "Minga still leaves a doubled space after `da'`.",
        failures: [:content, :register],
        actual: %{
          line: 0,
          content: "say  now",
          mode: "n",
          register: "'hello'",
          register_type: "v"
        }
      }
    },
    %{
      name: "di paren deletes inside parentheses",
      type: :text_object,
      content: "call(one, two)",
      cursor: %{line: 0, col: 6},
      keys: "di(",
      compare: @compare
    },
    %{
      name: "da paren deletes around parentheses",
      type: :text_object,
      content: "call(one, two)",
      cursor: %{line: 0, col: 6},
      keys: "da(",
      compare: @compare,
      tags: [:known_divergence],
      known_divergence: %{
        reason: "Minga still lands one column too far right for `da(`.",
        failures: [:cursor],
        actual: %{
          line: 0,
          col: 4,
          mode: "n",
          register: "(one, two)",
          register_type: "v"
        }
      }
    },
    %{
      name: "di brace deletes inside braces",
      type: :text_object,
      content: "map{one: two}",
      cursor: %{line: 0, col: 5},
      keys: "di{",
      compare: @compare
    },
    %{
      name: "da brace deletes around braces",
      type: :text_object,
      content: "map{one: two}",
      cursor: %{line: 0, col: 5},
      keys: "da{",
      compare: @compare,
      tags: [:known_divergence],
      known_divergence: %{
        reason: "Minga still lands one column too far right for `da{`.",
        failures: [:cursor],
        actual: %{
          line: 0,
          col: 3,
          mode: "n",
          register: "{one: two}",
          register_type: "v"
        }
      }
    },
    %{
      name: "di bracket deletes inside brackets",
      type: :text_object,
      content: "list[one, two]",
      cursor: %{line: 0, col: 6},
      keys: "di[",
      compare: @compare
    },
    %{
      name: "da bracket deletes around brackets",
      type: :text_object,
      content: "list[one, two]",
      cursor: %{line: 0, col: 6},
      keys: "da[",
      compare: @compare,
      tags: [:known_divergence],
      known_divergence: %{
        reason: "Minga still lands one column too far right for `da[`.",
        failures: [:cursor],
        actual: %{
          line: 0,
          col: 4,
          mode: "n",
          register: "[one, two]",
          register_type: "v"
        }
      }
    },
    %{
      name: "di paren handles empty pair",
      type: :text_object,
      content: "call()",
      cursor: %{line: 0, col: 4},
      keys: "di(",
      compare: @compare
    },
    %{
      name: "di paren handles nested pair",
      type: :text_object,
      content: "outer(inner(value))",
      cursor: %{line: 0, col: 12},
      keys: "di(",
      compare: @compare
    },
    %{
      name: "di paren at nested opener preserves the surrounding arguments",
      type: :text_object,
      content: "outer(a(inner) z) tail",
      cursor: %{line: 0, col: 7},
      keys: "di(",
      compare: @compare
    },
    %{
      name: "ci brace at nested opener replaces only the inner body after a multibyte prefix",
      type: :text_object,
      content: "α{left{inner}right} tail",
      cursor: %{line: 0, col: 7},
      keys: "ci{X<Esc>",
      compare: @compare
    },
    %{
      name: "da bracket at adjacent empty nested opener preserves its sibling",
      type: :text_object,
      content: "[left[][keep]right] tail",
      cursor: %{line: 0, col: 5},
      keys: "da[",
      compare: @compare
    },
    %{
      name: "ci paren on an empty nested opener inserts in the matched pair",
      type: :text_object,
      content: "outer(a() z) tail",
      cursor: %{line: 0, col: 7},
      register_setup: %{"a" => "kept"},
      keys: ~S["aci(X<Esc>],
      capture_registers: ["a"],
      compare: [:content, :cursor, :mode, :registers]
    },
    %{
      name: "di paren on an empty nested opener leaves the surrounding contents intact",
      type: :text_object,
      content: "outer(a() z) tail",
      cursor: %{line: 0, col: 7},
      register_setup: %{"a" => "kept"},
      keys: ~S["adi(],
      capture_registers: ["a"],
      compare: [:content, :cursor, :mode, :registers]
    },
    %{
      name: "di paren with no enclosing pair preserves text and register",
      type: :text_object,
      content: "plain tail",
      cursor: %{line: 0, col: 3},
      register_setup: %{"a" => "kept"},
      keys: ~S["adi(],
      capture_registers: ["a"],
      compare: [:content, :cursor, :mode, :registers]
    },
    %{
      name: "da paren from delimiter deletes pair",
      type: :text_object,
      content: "call(one)",
      cursor: %{line: 0, col: 4},
      keys: "da(",
      compare: @compare,
      tags: [:known_divergence],
      known_divergence: %{
        reason: "Minga still lands one column too far right for `da(`.",
        failures: [:cursor],
        actual: %{
          line: 0,
          col: 4,
          mode: "n",
          register: "(one)",
          register_type: "v"
        }
      }
    }
  ]

  @scenarios @scenarios ++ @around_word_scenarios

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
