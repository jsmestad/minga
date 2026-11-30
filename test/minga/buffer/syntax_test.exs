defmodule Minga.Buffer.SyntaxTest do
  use ExUnit.Case, async: true

  alias Minga.Buffer.EditDelta
  alias Minga.Buffer.Syntax
  alias Minga.Editing.Fold.Range, as: FoldRange
  alias Minga.Language.Highlight.InjectionRange
  alias Minga.Language.Highlight.LineSpans

  # One record of capture `id` per line, or none for `nil`.
  defp lines(ids), do: ids |> Enum.map(&line/1) |> List.to_tuple()

  defp line(nil), do: ""
  defp line(id), do: LineSpans.line_record(0, 3, id, 0, 3)

  defp ids(syntax, count), do: for(line <- 0..(count - 1), do: capture_id(syntax, line))

  defp capture_id(syntax, line) do
    case Syntax.records(syntax, line) do
      [record | _] -> record.capture_id
      [] -> nil
    end
  end

  # A line break typed at the start of `line`, which pushes that line down.
  defp line_break(line), do: EditDelta.insertion(0, {line, 0}, "\n", {line + 1, 0})

  defp accepted!({:accepted, syntax}), do: syntax

  defp outcome_of({:accepted, _syntax}), do: :accepted
  defp outcome_of(other), do: other

  # The buffer's syntax: the result of version 3 of `generation`, parsed from buffer change 5.
  defp stored(generation, ids \\ [1, 2, 3]) do
    generation
    |> Syntax.for_registration()
    |> Syntax.accept_names({generation, 3, 5}, ["keyword", "string", "number", "comment"])
    |> accepted!()
    |> Syntax.accept_result({generation, 3, 5}, lines(ids), 5)
    |> accepted!()
  end

  @ranges [%InjectionRange{start_byte: 4, end_byte: 9, language: "markdown"}]

  defp folds(spans), do: Enum.map(spans, fn {first, last} -> FoldRange.new!(first, last) end)
  defp spans(syntax), do: Enum.map(Syntax.folds(syntax), &{&1.start_line, &1.end_line})

  # The stored syntax with the injection ranges, conceals and fold ranges of its parse.
  defp with_outputs(generation) do
    generation
    |> stored()
    |> Syntax.accept_injections({generation, 3, 5}, @ranges)
    |> accepted!()
    |> Syntax.accept_conceals({generation, 3, 5})
    |> accepted!()
    |> Syntax.accept_folds({generation, 3, 5}, folds([{0, 2}]))
    |> accepted!()
  end

  # Every state of a buffer's syntax, built only through its transitions.
  defp buffer_states(generation) do
    stored = stored(generation)
    settled = stored |> Syntax.accept_completion({generation, 3, 5}) |> accepted!()
    {:ok, cleared} = Syntax.clear_syntax(stored, generation)

    %{
      registered: Syntax.for_registration(generation),
      stored: stored,
      outputs: with_outputs(generation),
      settled: settled,
      cleared: cleared,
      restarted: Syntax.reset_parser_version(settled),
      freed: Syntax.new()
    }
  end

  defp each_state(expected) do
    generation = make_ref()
    states = buffer_states(generation)
    assert Map.keys(states) |> Enum.sort() == Map.keys(expected) |> Enum.sort()
    for {tag, syntax} <- states, do: {tag, syntax, generation, Map.fetch!(expected, tag)}
  end

  describe "the buffer's acceptance" do
    test "a result is ordered by the sequence it was parsed from, then its version, in every state" do
      # Each row is a parse of the current generation, {version, parsed sequence}; each state lists the rows it takes.
      rows = [
        same_sequence: {3, 5},
        newer_sequence: {4, 6},
        older_sequence: {4, 4},
        older_version: {2, 5}
      ]

      for {tag, syntax, generation, taken} <-
            each_state(%{
              registered: [:same_sequence, :newer_sequence, :older_sequence, :older_version],
              stored: [:same_sequence, :newer_sequence],
              outputs: [:same_sequence, :newer_sequence],
              settled: [:same_sequence, :newer_sequence],
              cleared: [:same_sequence, :newer_sequence],
              restarted: [:same_sequence, :newer_sequence, :older_version],
              freed: []
            }),
          {row, {version, parsed}} <- rows do
        expected = if row in taken, do: :accepted, else: :stale
        result = Syntax.accept_result(syntax, {generation, version, parsed}, lines([4]), 9)
        assert {tag, row, outcome_of(result)} == {tag, row, expected}

        with {:accepted, taken_syntax} <- result do
          assert {tag, row, Syntax.sequence(taken_syntax), ids(taken_syntax, 1)} ==
                   {tag, row, parsed, [4]}

          assert Syntax.parse(taken_syntax) == {generation, version, parsed}
        end
      end
    end

    test "a foreign generation is stale in every state, and a result for text the buffer never held is ahead" do
      for {tag, syntax, generation, :stale} <-
            each_state(%{
              registered: :stale,
              stored: :stale,
              outputs: :stale,
              settled: :stale,
              cleared: :stale,
              restarted: :stale,
              freed: :stale
            }) do
        assert {tag, Syntax.accept_result(syntax, {make_ref(), 9, 9}, lines([4]), 9)} ==
                 {tag, :stale}

        assert {tag, Syntax.accept_names(syntax, {make_ref(), 9, 9}, ["x"])} == {tag, :stale}
        assert {tag, Syntax.accept_completion(syntax, {make_ref(), 9, 9})} == {tag, :stale}

        assert {tag, Syntax.accept_result(syntax, {generation, 9, 10}, lines([4]), 9)} ==
                 {tag, :ahead}
      end
    end

    test "completion makes the named parse the current one and settles it" do
      for {tag, syntax, generation, expected} <-
            each_state(%{
              registered: :settles,
              stored: :settles,
              outputs: :settles,
              settled: :settles,
              cleared: :settles,
              restarted: :settles,
              freed: :stale
            }) do
        case {expected, Syntax.accept_completion(syntax, {generation, 9, 11})} do
          {:settles, {:accepted, completed}} ->
            assert {tag, Syntax.parse(completed), Syntax.completed(completed)} ==
                     {tag, {generation, 9, 11}, {generation, 9, 11}}

            assert Syntax.parse_settled?(completed)
            assert Syntax.line_store(completed) == Syntax.line_store(syntax)

          {:stale, outcome} ->
            assert {tag, outcome} == {tag, :stale}
        end
      end
    end

    test "parse_settled? holds only when generation, version and sequence all match the completed parse" do
      for {tag, syntax, _generation, settled?} <-
            each_state(%{
              registered: false,
              stored: false,
              outputs: false,
              settled: true,
              cleared: true,
              restarted: false,
              freed: false
            }) do
        assert {tag, Syntax.parse_settled?(syntax)} == {tag, settled?}
      end
    end

    test "reset_parser_version keeps the generation and the records, and forgets the version and the completed parse" do
      for {tag, syntax, generation, expected} <-
            each_state(%{
              registered: :reset,
              stored: :reset,
              outputs: :reset,
              settled: :reset,
              cleared: :reset,
              restarted: :reset,
              freed: :unchanged
            }) do
        reset = Syntax.reset_parser_version(syntax)

        case expected do
          :unchanged ->
            assert {tag, reset} == {tag, syntax}

          :reset ->
            assert {tag, Syntax.parser_generation(reset), reset.version, Syntax.completed(reset)} ==
                     {tag, generation, 0, nil}

            refute Syntax.parse_settled?(reset), "#{tag}: a reset parse is not settled"
            assert Syntax.line_store(reset) == Syntax.line_store(syntax)
        end
      end
    end

    test "clear_syntax withdraws the records of its own generation and settles the parse, and leaves others alone" do
      for {tag, syntax, generation, expected} <-
            each_state(%{
              registered: :cleared,
              stored: :cleared,
              outputs: :cleared,
              settled: :cleared,
              cleared: :cleared,
              restarted: :cleared,
              freed: :foreign
            }) do
        assert {tag, Syntax.clear_syntax(syntax, make_ref())} == {tag, :foreign}

        case expected do
          :foreign ->
            assert {tag, Syntax.clear_syntax(syntax, generation)} == {tag, :foreign}

          :cleared ->
            assert {:ok, cleared} = Syntax.clear_syntax(syntax, generation)
            refute Syntax.has_records?(cleared), "#{tag}: no record survives"
            assert Syntax.parse_settled?(cleared), "#{tag}: nothing more is coming"
            assert cleared.result == syntax.result + 1
            assert cleared.sequence == syntax.sequence
        end
      end
    end
  end

  describe "injection ranges, conceals and fold ranges" do
    # Deltas that stand for buffer edits: `from` and `to` name the change sequences.
    defp edits_from(log), do: fn from, to -> Map.get(log, {from, to}, :unavailable) end

    defp byte_delta(start, remove, text),
      do: EditDelta.replacement(start, start + remove, {0, 0}, {0, 0}, text, {0, 0})

    test "only the parse whose records the store holds, before it completes, gives ranges, conceals and folds, in every state" do
      # Each row is a parse of the current generation, {version, parsed sequence}, or one of another generation.
      rows = [
        same_parse: {3, 5},
        older_sequence: {3, 4},
        newer_sequence: {4, 6},
        older_version: {2, 5},
        foreign: :foreign
      ]

      ranges = [%InjectionRange{start_byte: 0, end_byte: 2, language: "heex"}]

      for {tag, syntax, generation, taken} <-
            each_state(%{
              registered: [],
              stored: [:same_parse],
              outputs: [:same_parse],
              settled: [],
              cleared: [],
              restarted: [],
              freed: []
            }),
          {row, at} <- rows do
        parse =
          if at == :foreign, do: {make_ref(), 3, 5}, else: Tuple.insert_at(at, 0, generation)

        expected = if row in taken, do: :accepted, else: :stale

        injected = Syntax.accept_injections(syntax, parse, ranges)
        concealed = Syntax.accept_conceals(syntax, parse)
        folded = Syntax.accept_folds(syntax, parse, folds([{1, 2}]))

        assert {tag, row, outcome_of(injected), outcome_of(concealed), outcome_of(folded)} ==
                 {tag, row, expected, expected, expected}

        with {:accepted, injected} <- injected,
             {:accepted, concealed} <- concealed,
             {:accepted, folded} <- folded do
          assert {tag, row, injected.injections, Syntax.concealed?(concealed), spans(folded)} ==
                   {tag, row, ranges, true, [{1, 2}]}

          assert Syntax.line_store(injected) == Syntax.line_store(syntax)
          assert Syntax.line_store(folded) == Syntax.line_store(syntax)
          assert folded.result == syntax.result
        end
      end
    end

    test "the completion of the parse the store holds keeps what it sent and withdraws what came from an earlier parse" do
      generation = make_ref()
      earlier = with_outputs(generation)
      next = {generation, 4, 6}
      next_stored = earlier |> Syntax.accept_result(next, lines([1]), 6) |> accepted!()

      # Before the next parse completes, the earlier parse's ranges, conceals and folds stay.
      assert {next_stored.injections, Syntax.concealed?(next_stored), spans(next_stored)} ==
               {@ranges, true, [{0, 2}]}

      none = next_stored |> Syntax.accept_completion(next) |> accepted!()
      assert {none.injections, Syntax.concealed?(none), spans(none)} == {[], false, []}

      only_folds =
        next_stored
        |> Syntax.accept_folds(next, folds([{1, 3}]))
        |> accepted!()
        |> Syntax.accept_completion(next)
        |> accepted!()

      assert {only_folds.injections, Syntax.concealed?(only_folds), spans(only_folds)} ==
               {[], false, [{1, 3}]}

      ranges = [%InjectionRange{start_byte: 0, end_byte: 3, language: "css"}]

      only_ranges =
        next_stored
        |> Syntax.accept_injections(next, ranges)
        |> accepted!()
        |> Syntax.accept_completion(next)
        |> accepted!()

      assert {only_ranges.injections, Syntax.concealed?(only_ranges)} == {ranges, false}

      only_conceals =
        next_stored
        |> Syntax.accept_conceals(next)
        |> accepted!()
        |> Syntax.accept_completion(next)
        |> accepted!()

      assert {only_conceals.injections, Syntax.concealed?(only_conceals)} == {[], true}

      # A completion whose records never reached the store says nothing about the outputs the store's parse sent.
      kept = earlier |> Syntax.accept_completion(next) |> accepted!()
      assert {kept.injections, Syntax.concealed?(kept), spans(kept)} == {@ranges, true, [{0, 2}]}
    end

    test "a registration, an unregistration, a cleared syntax and a parser restart withdraw ranges, conceals and folds" do
      generation = make_ref()
      outputs = with_outputs(generation)
      {:ok, cleared} = Syntax.clear_syntax(outputs, generation)

      for {transition, syntax} <- [
            registered: Syntax.for_registration(make_ref()),
            unregistered: Syntax.new(),
            cleared: cleared,
            restarted: Syntax.reset_parser_version(outputs)
          ] do
        assert {transition, syntax.injections, Syntax.concealed?(syntax), spans(syntax)} ==
                 {transition, [], false, []}
      end
    end

    test "the language at a position of the current text is read through the edits since the ranges' text" do
      generation = make_ref()
      # The ranges describe the text at change 5: bytes 4 to 9 are Markdown.
      syntax = with_outputs(generation)
      # Change 6 inserted three bytes at byte 0, so the Markdown region now starts at byte 7.
      edits = edits_from(%{{5, 6} => {:ok, [byte_delta(0, 0, "abc")]}, {5, 5} => {:ok, []}})

      assert Syntax.injected_language_at(syntax, 5, 5, edits) == "markdown"
      assert Syntax.injected_language_at(syntax, 5, 6, edits) == nil
      assert Syntax.injected_language_at(syntax, 7, 6, edits) == "markdown"
      assert Syntax.injected_language_at(syntax, 11, 6, edits) == "markdown"
      assert Syntax.injected_language_at(syntax, 12, 6, edits) == nil

      # Without the edits the language is unknown, and with no ranges there is none.
      assert Syntax.injected_language_at(syntax, 7, 7, edits) == nil
      assert Syntax.injected_language_at(stored(generation), 5, 5, edits) == nil
    end

    test "a later parse's records leave the ranges at the text they describe" do
      generation = make_ref()

      syntax =
        generation
        |> with_outputs()
        |> Syntax.accept_result({generation, 4, 6}, lines([1]), 6)
        |> accepted!()

      edits = edits_from(%{{5, 6} => {:ok, [byte_delta(0, 0, "abc")]}})
      assert Syntax.injected_language_at(syntax, 7, 6, edits) == "markdown"
    end

    test "the publication carries no injection ranges, and carries the fold ranges" do
      published = Syntax.for_publication(with_outputs(make_ref()))
      assert published.injections == []
      assert Syntax.concealed?(published)
      assert spans(published) == [{0, 2}]
    end
  end

  describe "the Editor's copy" do
    # A copy that adopted `published` and then followed `edits` from its sequence.
    defp copy_of(published, edits) do
      {:adopted, copy} = Syntax.adopt(Syntax.new(), published, [])

      edits
      |> Enum.with_index(Syntax.sequence(published) + 1)
      |> Enum.reduce(copy, fn {delta, sequence}, copy ->
        Syntax.apply_buffer_change(copy, delta, sequence)
      end)
    end

    test "adopt carries a publication to the copy's sequence, holds one ahead of it, and otherwise keeps the copy" do
      generation = make_ref()
      old = stored(generation, [1, 2, 3])
      edits = [line_break(0), line_break(0)]

      # The buffer's next result was parsed from change 6, one line break after 5; the second line break followed.
      newer =
        old
        |> Syntax.accept_result({generation, 4, 6}, lines([nil, 3, 2, 3]), 7)
        |> accepted!()

      rows = [
        # The copy followed both line breaks (at 7); the publication is at 6 with one edit since.
        behind: {copy_of(old, edits), [Enum.at(edits, 1)], {:adopted, [nil, nil, 3, 2, 3]}},
        # The copy is at the publication's own sequence.
        equal: {copy_of(old, Enum.take(edits, 1)), [], {:adopted, [nil, 3, 2, 3]}},
        # The copy has not heard the first line break yet.
        ahead: {copy_of(old, []), [Enum.at(edits, 1)], :ahead},
        # The copy passed the edits the publication carries.
        passed: {copy_of(old, edits), [], :unaligned},
        unavailable: {copy_of(old, edits), :unavailable, :unaligned}
      ]

      for {row, {copy, deltas, expected}} <- rows do
        case {Syntax.adopt(copy, newer, deltas), expected} do
          {{:adopted, adopted}, {:adopted, ids}} ->
            assert {row, ids(adopted, length(ids))} == {row, ids}
            assert {row, Syntax.sequence(adopted)} == {row, Syntax.sequence(copy)}
            assert {row, Syntax.identity(adopted)} == {row, Syntax.identity(copy)}
            assert {row, Syntax.parse(adopted)} == {row, {generation, 4, 6}}

          {outcome, expected} ->
            assert {row, outcome} == {row, expected}
        end
      end
    end

    test "adopt stamps only the lines whose records changed" do
      generation = make_ref()
      copy = copy_of(stored(generation, [1, 2, 3]), [])

      changed =
        generation
        |> stored([1, 2, 3])
        |> Syntax.accept_result({generation, 4, 5}, lines([1, 4, 3]), 5)
        |> accepted!()

      {:adopted, adopted} = Syntax.adopt(copy, changed, [])
      assert Syntax.changed_lines(adopted, Syntax.revision(copy)) == [1]
      assert adopted.result == copy.result + 1
    end

    test "a publication ahead of the copy is adopted once the copy follows the edits up to it" do
      generation = make_ref()
      old = stored(generation, [1, 2])
      edits = [line_break(0), line_break(0)]

      newer =
        old
        |> Syntax.accept_result({generation, 4, 6}, lines([nil, 2, 1]), 7)
        |> accepted!()

      copy = copy_of(old, [])
      assert Syntax.adopt(copy, newer, [Enum.at(edits, 1)]) == :ahead

      copy = Syntax.apply_buffer_change(copy, Enum.at(edits, 0), 6)
      assert {:adopted, at_six} = Syntax.adopt(copy, newer, [Enum.at(edits, 1)])
      assert ids(at_six, 3) == [nil, 2, 1]
    end

    test "a copy with no store takes the publication carried to the buffer's sequence, and skips the changes it carried" do
      published = stored(make_ref(), [1, 2])

      assert {:adopted, adopted} = Syntax.adopt(Syntax.new(), published, [line_break(0)])
      assert Syntax.sequence(adopted) == 6
      assert ids(adopted, 3) == [nil, 1, 2]
      skipped = Syntax.apply_buffer_change(adopted, line_break(0), 6)

      assert {Syntax.line_store(skipped), skipped.folds} ==
               {Syntax.line_store(adopted), adopted.folds}

      assert Syntax.adopt(Syntax.new(), published, :unavailable) == :unaligned
    end

    test "a publication without records repaints every line, whatever the edits" do
      generation = make_ref()
      copy = copy_of(stored(generation, [1, 2]), [line_break(0)])
      {:ok, cleared} = Syntax.clear_syntax(stored(generation, [1, 2]), generation)

      for publication <- [cleared, Syntax.for_registration(generation), Syntax.new()],
          deltas <- [[], :unavailable] do
        assert {:adopted, adopted} = Syntax.adopt(copy, publication, deltas)
        refute Syntax.has_records?(adopted)
        refute Syntax.identity(adopted) == Syntax.identity(copy)
      end
    end

    test "the same records published again with a completed parse change only the correlation" do
      generation = make_ref()
      published = stored(generation, [1, 2])
      copy = copy_of(published, [line_break(0)])
      completed = published |> Syntax.accept_completion({generation, 3, 5}) |> accepted!()

      assert {:adopted, adopted} = Syntax.adopt(copy, completed, :unavailable)
      assert Syntax.parse_settled?(adopted)
      assert Syntax.line_store(adopted) == Syntax.line_store(copy)
      assert adopted.result == copy.result
    end
  end

  describe "fold ranges in the Editor's copy" do
    # The settled syntax of version 3, parsed from change 5, with fold ranges `spans`.
    defp settled_with_folds(generation, spans) do
      generation
      |> stored([1, 2, 3, 4])
      |> Syntax.accept_folds({generation, 3, 5}, folds(spans))
      |> accepted!()
      |> Syntax.accept_completion({generation, 3, 5})
      |> accepted!()
    end

    # A copy that adopted `published` and then followed `edits`, numbered from the publication's sequence.
    defp follower(published, edits) do
      {:adopted, copy} = Syntax.adopt(Syntax.new(), published, [])

      edits
      |> Enum.with_index(Syntax.sequence(published) + 1)
      |> Enum.reduce(copy, fn {delta, sequence}, copy ->
        Syntax.apply_buffer_change(copy, delta, sequence)
      end)
    end

    test "the copy carries its fold ranges through each buffer change" do
      copy = follower(settled_with_folds(make_ref(), [{1, 3}, {5, 8}]), [])

      # A line break above both ranges moves them; one inside the first moves only its last line.
      assert spans(Syntax.apply_buffer_change(copy, line_break(0), 6)) == [{2, 4}, {6, 9}]
      assert spans(Syntax.apply_buffer_change(copy, line_break(2), 6)) == [{1, 4}, {6, 9}]

      # Typing on one line leaves the very same ranges.
      typing = EditDelta.insertion(0, {2, 1}, "x", {2, 2})
      assert Syntax.apply_buffer_change(copy, typing, 6).folds === copy.folds

      # Deleting the first line of a range removes it.
      deletion = EditDelta.deletion(0, 4, {1, 0}, {2, 0})
      assert spans(Syntax.apply_buffer_change(copy, deletion, 6)) == [{4, 7}]

      # A change with no delta leaves them where they were, and a change the copy already reflects is skipped.
      assert spans(Syntax.apply_buffer_change(copy, nil, 6)) == [{1, 3}, {5, 8}]
      skipped = Syntax.apply_buffer_change(copy, line_break(0), 5)

      assert {spans(skipped), Syntax.line_store(skipped)} ==
               {spans(copy), Syntax.line_store(copy)}
    end

    test "a copy that guessed the change it heard settles its ranges only when it hears that change" do
      # A first copy: no change heard, so it guesses the buffer's change when the buffer published, 6.
      published = settled_with_folds(make_ref(), [{10, 20}])
      assert {:adopted, guessed} = Syntax.adopt(Syntax.new(), published, [line_break(0)])
      assert spans(guessed) == [{11, 21}]
      refute Syntax.folds_settled?(guessed)

      # A change the guess already covers, heard before it, confirms nothing.
      assert guessed |> Syntax.apply_buffer_change(line_break(0), 5) |> Syntax.folds_settled?() ==
               false

      confirmed = Syntax.apply_buffer_change(guessed, line_break(0), 6)
      assert Syntax.folds_settled?(confirmed)
      assert spans(confirmed) == [{11, 21}]

      # A later change settles it too, and moves the ranges.
      later = Syntax.apply_buffer_change(guessed, line_break(0), 7)
      assert {Syntax.folds_settled?(later), spans(later)} == {true, [{12, 22}]}
    end

    test "adopt carries the publication's fold ranges to the copy's sequence in every branch" do
      generation = make_ref()
      old = settled_with_folds(generation, [{1, 3}])
      edits = [line_break(0), line_break(0)]

      # The next parse read change 6 (one line break after 5) and reported the range one line down, then completed.
      next = {generation, 4, 6}

      newer =
        old
        |> Syntax.accept_result(next, lines([nil, 1, 2, 3, 4]), 7)
        |> accepted!()
        |> Syntax.accept_folds(next, folds([{2, 4}, {6, 7}]))
        |> accepted!()
        |> Syntax.accept_completion(next)
        |> accepted!()

      {:ok, cleared} = Syntax.clear_syntax(newer, generation)

      rows = [
        # P < M: the copy followed both line breaks; the publication is at 6 with one edit since.
        behind: {follower(old, edits), newer, [Enum.at(edits, 1)], {:adopted, [{3, 5}, {7, 8}]}},
        # P = M.
        equal: {follower(old, Enum.take(edits, 1)), newer, [], {:adopted, [{2, 4}, {6, 7}]}},
        # P > M: held until the copy follows the edits up to it.
        ahead: {follower(old, []), newer, [Enum.at(edits, 1)], :ahead},
        # The copy cannot align the publication, so it keeps the ranges it followed.
        unaligned: {follower(old, edits), newer, :unavailable, :unaligned},
        # A withdrawn store and a new registration have no ranges.
        withdrawn: {follower(old, edits), cleared, :unavailable, {:adopted, []}},
        registered:
          {follower(old, edits), Syntax.for_registration(generation), [], {:adopted, []}}
      ]

      for {row, {copy, publication, deltas, expected}} <- rows do
        case {Syntax.adopt(copy, publication, deltas), expected} do
          {{:adopted, adopted}, {:adopted, expected_spans}} ->
            assert {row, spans(adopted)} == {row, expected_spans}

          {outcome, expected} ->
            assert {row, outcome} == {row, expected}
        end
      end
    end

    test "a publication of records the copy already took takes its new fold ranges with the correlation" do
      generation = make_ref()
      parse = {generation, 3, 5}
      published = stored(generation, [1, 2, 3, 4])
      copy = follower(published, [line_break(0)])
      assert spans(copy) == []

      completed =
        published
        |> Syntax.accept_folds(parse, folds([{1, 3}]))
        |> accepted!()
        |> Syntax.accept_completion(parse)
        |> accepted!()

      assert {:adopted, adopted} = Syntax.adopt(copy, completed, [line_break(0)])
      assert spans(adopted) == [{2, 4}]
      assert Syntax.line_store(adopted) == Syntax.line_store(copy)
      assert adopted.result == copy.result
    end

    # A new registration replaced the copy after it heard change 5; the user's edit (change 6, a line above every range)
    # reaches the buffer while the first parse is in flight, and the buffer's publications reach the Editor before the
    # edit's :buffer_changed does.
    test "a new copy keeps its ranges at the change it heard, and moves them once when that edit arrives" do
      generation = make_ref()
      heard = Syntax.continue_from(Syntax.new(), follower(settled_with_folds(generation, []), []))
      assert heard.folds_sequence == 5

      published = settled_with_folds(make_ref(), [{10, 20}])

      # The parse read change 5; the publication carries the edit since.
      assert {:adopted, adopted} = Syntax.adopt(heard, published, [line_break(0)])
      assert Syntax.sequence(adopted) == 6
      assert spans(adopted) == [{10, 20}]

      moved = Syntax.apply_buffer_change(adopted, line_break(0), 6)
      assert spans(moved) == [{11, 21}]
      assert Syntax.line_store(moved) == Syntax.line_store(adopted)
      assert Syntax.apply_buffer_change(moved, line_break(0), 6) == moved
    end

    test "ranges parsed from a change the copy has not heard wait for it, and are not moved by it" do
      generation = make_ref()
      heard = Syntax.continue_from(Syntax.new(), follower(settled_with_folds(generation, []), []))

      # The parse read change 6, the edit the copy has not heard yet.
      published =
        make_ref()
        |> settled_with_folds([])
        |> then(fn old ->
          parse = {old.generation, 4, 6}

          old
          |> Syntax.accept_result(parse, lines([nil, 1, 2, 3, 4]), 6)
          |> accepted!()
          |> Syntax.accept_folds(parse, folds([{11, 21}]))
          |> accepted!()
          |> Syntax.accept_completion(parse)
          |> accepted!()
        end)

      assert {:adopted, adopted} = Syntax.adopt(heard, published, [])
      assert spans(adopted) == []

      arrived = Syntax.apply_buffer_change(adopted, line_break(0), 6)
      assert spans(arrived) == [{11, 21}]
      assert Syntax.folds_settled?(arrived)
    end

    test "a later parse's records keep the copy's own ranges until that parse's ranges arrive" do
      generation = make_ref()
      old = settled_with_folds(generation, [{1, 3}])
      # A line added above the range, which the copy follows.
      copy = follower(old, [line_break(0)])
      assert spans(copy) == [{2, 4}]

      # The next parse's line spans arrive; its fold ranges have not, so the published ranges are the old parse's.
      next = {generation, 4, 6}
      records = old |> Syntax.accept_result(next, lines([nil, 1, 2, 3, 4]), 6) |> accepted!()
      assert {:adopted, adopted} = Syntax.adopt(copy, records, [])
      assert spans(adopted) == [{2, 4}]

      # Its ranges and completion follow.
      done =
        records
        |> Syntax.accept_folds(next, folds([{2, 5}]))
        |> accepted!()
        |> Syntax.accept_completion(next)
        |> accepted!()

      assert {:adopted, adopted} = Syntax.adopt(adopted, done, [])
      assert spans(adopted) == [{2, 5}]
    end
  end

  describe "the line store" do
    test "a change with no delta empties the copy's store under a new identity, and an old change is skipped" do
      {:adopted, syntax} = Syntax.adopt(Syntax.new(), stored(make_ref()), [])
      emptied = Syntax.apply_buffer_change(syntax, nil, 6)
      refute Syntax.has_records?(emptied)
      refute Syntax.identity(emptied) == Syntax.identity(syntax)
      assert Syntax.matches?(emptied, 6)
      assert Syntax.apply_buffer_change(emptied, nil, 6) == emptied
    end

    test "following projects a store that is behind, and drops its records when the edits are unavailable" do
      syntax = stored(make_ref())
      assert Syntax.following(syntax, 5, fn _, _ -> flunk("no edits needed") end) == syntax

      projected = Syntax.following(syntax, 6, fn 5, 6 -> {:ok, []} end)
      assert Syntax.records(projected, 0) == Syntax.records(syntax, 0)
      refute Syntax.matches?(projected, 6)

      lost = Syntax.following(syntax, 6, fn 5, 6 -> :unavailable end)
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
      syntax = stored(generation)
      term = Syntax.fingerprint_term(syntax)
      completed = accepted!(Syntax.accept_completion(syntax, {generation, 3, 5}))
      again = accepted!(Syntax.accept_result(syntax, {generation, 3, 5}, lines([1, 2, 3]), 5))

      assert Syntax.fingerprint_term(completed) == term
      refute Syntax.fingerprint_term(Syntax.put_names(syntax, ["keyword"])) == term
      refute Syntax.fingerprint_term(again) == term
    end
  end
end
