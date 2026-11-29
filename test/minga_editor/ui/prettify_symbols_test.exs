defmodule Minga.PrettifySymbolsTest do
  use ExUnit.Case, async: true
  use ExUnitProperties

  alias Minga.Language.Highlight.Span
  alias Minga.Test.AbsoluteHighlightOracle, as: Oracle
  alias Minga.Test.HighlightFixture
  alias MingaEditor.UI.Highlight
  alias MingaEditor.UI.PrettifySymbols

  describe "rules_for/1" do
    test "returns common rules for unknown filetype" do
      rules = PrettifySymbols.rules_for(:text)
      assert rules != []

      arrow = Enum.find(rules, &(&1.source == "->"))
      assert arrow != nil
      assert arrow.replacement == "→"
      assert "operator" in arrow.captures
    end

    test "returns common plus elixir rules for :elixir" do
      rules = PrettifySymbols.rules_for(:elixir)

      fn_rule = Enum.find(rules, &(&1.source == "fn"))
      assert fn_rule != nil
      assert fn_rule.replacement == "λ"
      assert "keyword" in fn_rule.captures
    end

    test "returns common plus python rules for :python" do
      rules = PrettifySymbols.rules_for(:python)

      lambda_rule = Enum.find(rules, &(&1.source == "lambda"))
      assert lambda_rule != nil
      assert lambda_rule.replacement == "λ"
    end

    test "rules are sorted by source length descending (greedy match)" do
      rules = PrettifySymbols.rules_for(:elixir)
      lengths = Enum.map(rules, &byte_size(&1.source))

      # Each length should be >= the next (descending order)
      pairs = Enum.zip(lengths, Enum.drop(lengths, 1))
      assert Enum.all?(pairs, fn {a, b} -> a >= b end)
    end

    test "includes !== and === (3-char) before != and == (2-char)" do
      rules = PrettifySymbols.rules_for(:javascript)

      idx_neq3 = Enum.find_index(rules, &(&1.source == "!=="))
      idx_neq2 = Enum.find_index(rules, &(&1.source == "!="))

      if idx_neq3 && idx_neq2 do
        assert idx_neq3 < idx_neq2, "!== should come before != for greedy matching"
      end
    end

    test "haskell has unique rules" do
      rules = PrettifySymbols.rules_for(:haskell)

      composition = Enum.find(rules, &(&1.source == "."))
      assert composition != nil
      assert composition.replacement == "∘"

      type_sig = Enum.find(rules, &(&1.source == "::"))
      assert type_sig != nil
      assert type_sig.replacement == "∷"
    end
  end

  describe "prepare/3" do
    @names ["operator", "keyword", "punctuation.delimiter", "string", "_hidden"]

    defp text_gen do
      piece = member_of(["->", "=>", "fn", "|>", " ", "a", "!=", "\n", "é", "x", "-"])
      map(list_of(piece, max_length: 30), &Enum.join/1)
    end

    defp spans_gen(text) do
      size = byte_size(text)

      span =
        gen(
          all(
            start <- integer(0..size),
            len <- one_of([integer(0..3), integer(0..(size + 1))]),
            id <- integer(0..(length(@names) - 1))
          ),
          do: Span.new(start, min(start + len, size), id)
        )

      map(list_of(span, max_length: 30), &Enum.sort_by(&1, fn span -> span.start_byte end))
    end

    property "conceals every span whose capture names a rule and whose text is the rule's source" do
      check all(text <- text_gen(), spans <- spans_gen(text), max_runs: 200) do
        id = make_ref()
        buffer = start_supervised!({Minga.Buffer, content: text}, id: id)

        hl =
          Highlight.new()
          |> Highlight.put_names(@names)
          |> HighlightFixture.with_spans(spans, text)

        expected =
          Oracle.prettify_conceals(
            spans,
            List.to_tuple(@names),
            PrettifySymbols.rules_for(:elixir),
            text
          )

        assert PrettifySymbols.prepare(buffer, hl, :elixir) == {:replace, expected}
        stop_supervised!(id)
      end
    end

    test "an arrow inside a string capture is not concealed, an operator arrow is" do
      text = "a -> \"->\""
      spans = [Span.new(2, 4, 0), Span.new(5, 9, 3)]
      buffer = start_supervised!({Minga.Buffer, content: text})

      hl =
        Highlight.new() |> Highlight.put_names(@names) |> HighlightFixture.with_spans(spans, text)

      assert PrettifySymbols.prepare(buffer, hl, :elixir) == {:replace, [{{0, 2}, {0, 4}, "→"}]}
    end
  end
end
