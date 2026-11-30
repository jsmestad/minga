defmodule Minga.Buffer.SyntaxTest do
  use ExUnit.Case, async: true

  alias Minga.Buffer.Syntax
  alias Minga.Language.Highlight.LineSpans

  @lines {LineSpans.line_record(0, 3, 0, 0, 3), ""}

  # Every correlation state the syntax can be in, built only through its transitions.
  # The current parse is version 3 of `generation`, read from buffer change 5, except where a row says otherwise.
  defp states(generation) do
    pending =
      Syntax.new() |> Syntax.correlate(generation, 3, 5) |> Syntax.put_line_spans(5, @lines)

    settled = Syntax.complete_parse(pending, generation, 3, 5)
    {:ok, cleared} = Syntax.clear_syntax(pending, generation)

    %{
      none: Syntax.new(),
      pending: pending,
      settled: settled,
      # A newer parse's results arrive after the last one completed.
      receiving: Syntax.correlate(settled, generation, 4, 6),
      # The completed parse has the current version but read other text.
      reread:
        settled |> Syntax.complete_parse(generation, 3, 4) |> Syntax.correlate(generation, 3, 5),
      cleared: cleared
    }
  end

  defp each_state(expected) do
    generation = make_ref()
    states = states(generation)
    assert Map.keys(states) |> Enum.sort() == Map.keys(expected) |> Enum.sort()
    for {tag, syntax} <- states, do: {tag, syntax, generation, Map.fetch!(expected, tag)}
  end

  test "parse_settled? holds only when generation, version and sequence all match the completed parse" do
    for {tag, syntax, _generation, settled?} <-
          each_state(%{
            none: false,
            pending: false,
            settled: true,
            receiving: false,
            reread: false,
            cleared: true
          }) do
      assert {tag, Syntax.parse_settled?(syntax)} == {tag, settled?}
    end
  end

  test "accepts_correlation? takes the current generation at the current version or later, and nothing else" do
    for {tag, syntax, generation, {current, newer}} <-
          each_state(%{
            none: {false, false},
            pending: {true, true},
            settled: {true, true},
            receiving: {true, true},
            reread: {true, true},
            cleared: {true, true}
          }) do
      version = syntax.version

      if version > 0,
        do:
          refute(
            Syntax.accepts_correlation?(syntax, generation, version - 1),
            "#{tag}: stale version"
          )

      assert {tag, Syntax.accepts_correlation?(syntax, generation, version)} == {tag, current}
      assert {tag, Syntax.accepts_correlation?(syntax, generation, version + 1)} == {tag, newer}

      refute Syntax.accepts_correlation?(syntax, make_ref(), version + 1),
             "#{tag}: foreign generation"
    end
  end

  test "complete_parse makes the named parse the current one and settles it, from every state" do
    for {tag, syntax, generation, :settles} <-
          each_state(%{
            none: :settles,
            pending: :settles,
            settled: :settles,
            receiving: :settles,
            reread: :settles,
            cleared: :settles
          }) do
      completed = Syntax.complete_parse(syntax, generation, 9, 11)

      assert {tag, Syntax.parse(completed), Syntax.completed(completed),
              Syntax.parse_settled?(completed)} ==
               {tag, {generation, 9, 11}, {generation, 9, 11}, true}

      assert Syntax.line_store(completed) == Syntax.line_store(syntax)
    end
  end

  test "reset_parser_version keeps the generation, forgets the version and the completed parse" do
    for {tag, syntax, generation, expected} <-
          each_state(%{
            none: :unchanged,
            pending: :reset,
            settled: :reset,
            receiving: :reset,
            reread: :reset,
            cleared: :reset
          }) do
      reset = Syntax.reset_parser_version(syntax)

      case expected do
        :unchanged ->
          assert {tag, reset} == {tag, syntax}

        :reset ->
          assert {tag, Syntax.parser_generation(reset), reset.version, Syntax.completed(reset)} ==
                   {tag, generation, 0, nil}

          refute Syntax.parse_settled?(reset), "#{tag}: a reset parse is not settled"

          assert Syntax.accepts_correlation?(reset, generation, 1),
                 "#{tag}: the restarted parser's first parse"

          assert Syntax.line_store(reset) == Syntax.line_store(syntax)
      end
    end
  end

  test "clear_syntax withdraws the records of its own generation and settles the parse, and leaves others alone" do
    for {tag, syntax, generation, expected} <-
          each_state(%{
            none: :foreign,
            pending: :cleared,
            settled: :cleared,
            receiving: :cleared,
            reread: :cleared,
            cleared: :cleared
          }) do
      assert {tag, Syntax.clear_syntax(syntax, make_ref())} == {tag, :foreign}

      case expected do
        :foreign ->
          assert {tag, Syntax.clear_syntax(syntax, generation)} == {tag, :foreign}

        :cleared ->
          assert {:ok, cleared} = Syntax.clear_syntax(syntax, generation)
          refute Syntax.has_records?(cleared), "#{tag}: no record survives"
          assert Syntax.parse_settled?(cleared), "#{tag}: nothing more is coming"
          assert Syntax.parse(cleared) == Syntax.parse(syntax)
          assert cleared.result == syntax.result + 1
          assert cleared.sequence == syntax.sequence
          refute Syntax.identity(cleared) == Syntax.identity(syntax)
      end
    end
  end

  describe "the line store" do
    test "a result for the matched text is compared, a later one taken whole, an earlier one dropped" do
      first = Syntax.put_line_spans(Syntax.new(), 2, @lines)
      assert Syntax.has_records?(first)
      assert Syntax.matches?(first, 2)
      identity = Syntax.identity(first)

      same = Syntax.put_line_spans(first, 2, @lines)
      assert Syntax.identity(same) == identity
      assert same.result == first.result + 1
      assert Syntax.changed_lines(same, Syntax.revision(first)) == []

      assert Syntax.put_line_spans(same, 1, {""}) == same

      later = Syntax.put_line_spans(same, 4, {"", ""})
      assert Syntax.matches?(later, 4)
      assert Syntax.changed_lines(later, Syntax.revision(same)) == [0, 1]
      refute Syntax.has_records?(later)
    end

    test "a change with no delta empties the store under a new identity, and an old change is skipped" do
      syntax = Syntax.put_line_spans(Syntax.new(), 2, @lines)
      emptied = Syntax.apply_buffer_change(syntax, nil, 3)
      refute Syntax.has_records?(emptied)
      refute Syntax.identity(emptied) == Syntax.identity(syntax)
      assert Syntax.matches?(emptied, 3)
      assert Syntax.apply_buffer_change(emptied, nil, 3) == emptied
    end

    test "following projects a store that is behind, and drops its records when the edits are unavailable" do
      syntax = Syntax.put_line_spans(Syntax.new(), 2, @lines)
      assert Syntax.following(syntax, 2, fn _, _ -> flunk("no edits needed") end) == syntax

      projected = Syntax.following(syntax, 3, fn 2, 3 -> {:ok, []} end)
      assert Syntax.records(projected, 0) == Syntax.records(syntax, 0)
      refute Syntax.matches?(projected, 3)

      lost = Syntax.following(syntax, 3, fn 2, 3 -> :unavailable end)
      assert Syntax.identity(lost) == nil
      refute Syntax.has_records?(lost)
    end

    test "capture names resolve by id and out-of-range ids have no name" do
      syntax = Syntax.put_names(Syntax.new(), ["keyword", "string"])
      assert Syntax.capture_names(syntax) == {"keyword", "string"}
      assert Syntax.capture_name(syntax, 1) == "string"
      assert Syntax.capture_name(syntax, 2) == nil
      assert Syntax.capture_name(syntax, -1) == nil
    end

    test "the fingerprint term covers names, the parse and every result, but not completing a parse" do
      generation = make_ref()
      syntax = Syntax.new() |> Syntax.correlate(generation, 1, 0)
      term = Syntax.fingerprint_term(syntax)

      assert Syntax.fingerprint_term(Syntax.complete_parse(syntax, generation, 1, 0)) == term
      refute Syntax.fingerprint_term(Syntax.put_names(syntax, ["keyword"])) == term
      refute Syntax.fingerprint_term(Syntax.correlate(syntax, generation, 2, 0)) == term
      refute Syntax.fingerprint_term(Syntax.put_line_spans(syntax, 0, {""})) == term
    end
  end
end
