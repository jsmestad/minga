defmodule Minga.Conformance.CountedWordOperatorsTest do
  use Minga.Test.ConformanceCase, async: false

  @samples [
    {"at a word before punctuation", "one two.three   final", 0, 0},
    {"on a separator", "a b c", 0, 1},
    {"on indentation", " one two three", 0, 0},
    {"inside a word", "one two three four", 0, 5},
    {"at the last two words", "one two", 0, 0},
    {"at the second line", "one two\nthree four", 1, 0},
    {"before a line break", "one two\nthree four", 0, 0},
    {"after a line with unselected words", "save one two three\nnext", 1, 0},
    {"at the only word on the first line", "one\ntwo", 0, 0}
  ]

  @word_cases for {sample, content, line, column} <- @samples,
                  operator <- ~w(d y c),
                  motion <- ~w(w W b B e E),
                  count <- [2, 3],
                  do:
                    {sample, content, line, column,
                     "#{operator}#{count}#{motion}" <> if(operator == "c", do: "X<Esc>", else: "")}

  @newline_cases [
    {"before indentation on the next line", "one two\n  three", 0, 0, "d2w"},
    {"with blanks outside the selection", " one\ntwo   ", 0, 1, "d2e"},
    {"with blanks outside the selection", " one\ntwo   ", 0, 1, "y2e"},
    {"with blanks outside the selection", " one\ntwo   ", 0, 1, "c2eX<Esc>"},
    {"across an empty middle line", "foo\n\ntwo", 0, 0, "d2w"},
    {"across an empty middle line", "foo\n\ntwo", 0, 0, "y2w"},
    {"from an empty first line", "\n   two", 0, 0, "yw"},
    {"from an empty first line", "\n   two", 0, 0, "cwX<Esc>"}
  ]

  @scenarios for {sample, content, line, column, keys} <- @word_cases ++ @newline_cases,
                 do: %{
                   name: "#{keys} #{sample}",
                   type: :operator,
                   content: content,
                   cursor: %{line: line, col: column},
                   keys: keys,
                   compare: [:content, :register, :register_type]
                 }

  @spec scenarios() :: [Minga.Test.NeovimOracle.scenario()]
  def scenarios, do: @scenarios

  for scenario <- @scenarios do
    @tag scenario: scenario.name
    test scenario.name, %{oracle_results: oracle_results} do
      assert_conforms(unquote(Macro.escape(scenario)), oracle_results)
    end
  end
end
