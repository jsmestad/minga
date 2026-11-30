defmodule Minga.Buffer.SyntaxDeliveryTest do
  @moduledoc "The buffer process owns its syntax: it takes parser output, decides what is current and publishes it."
  use ExUnit.Case, async: true
  use ExUnitProperties

  alias Minga.Buffer
  alias Minga.Buffer.EditDelta
  alias Minga.Buffer.EditSource
  alias Minga.Buffer.Syntax
  alias Minga.Events.BufferConcealsChangedEvent, as: ConcealsEvent
  alias Minga.Events.BufferSyntaxEvent
  alias Minga.Language.Highlight.InjectionRange
  alias Minga.Language.Highlight.LineSpans

  setup do
    registry = :"syntax_delivery_events_#{System.unique_integer([:positive])}"
    start_supervised!({Registry, keys: :duplicate, name: registry})
    :ok = Minga.Events.subscribe(:buffer_syntax_changed, registry: registry)
    buffer = start_supervised!({Buffer, content: "one\ntwo", events_registry: registry})
    generation = make_ref()
    :ok = Buffer.deliver_syntax(buffer, {:registered, generation})
    assert_receive {:minga_event, :buffer_syntax_changed, %BufferSyntaxEvent{buffer: ^buffer}}
    %{buffer: buffer, generation: generation, registry: registry}
  end

  defp lines(ids), do: ids |> Enum.map(&line/1) |> List.to_tuple()
  defp line(nil), do: ""
  defp line(id), do: LineSpans.line_record(0, 3, id, 0, 3)

  defp sequence(buffer), do: buffer |> Buffer.sync_revision() |> elem(1)

  defp first_ids(syntax, count) do
    for line <- 0..(count - 1) do
      case Syntax.records(syntax, line) do
        [record | _] -> record.capture_id
        [] -> nil
      end
    end
  end

  test "a registration starts the syntax over empty and publishes it", %{buffer: buffer} do
    generation = make_ref()
    :ok = Buffer.deliver_syntax(buffer, {:registered, generation})

    assert_receive {:minga_event, :buffer_syntax_changed,
                    %BufferSyntaxEvent{buffer: ^buffer, syntax: syntax, deltas: []}}

    assert Syntax.parser_generation(syntax) == generation
    refute Syntax.has_records?(syntax)
    assert Buffer.syntax(buffer) == syntax
  end

  test "a current result is published with no edits since; a stale one changes nothing and publishes nothing",
       %{buffer: buffer, generation: generation} do
    at = sequence(buffer)

    :ok =
      Buffer.deliver_syntax(buffer, {:result, {generation, 2, at}, {:line_spans, lines([1, 2])}})

    assert_receive {:minga_event, :buffer_syntax_changed,
                    %BufferSyntaxEvent{syntax: syntax, deltas: []}}

    assert first_ids(syntax, 2) == [1, 2]

    for stale <- [{make_ref(), 3, at}, {generation, 1, at}] do
      :ok = Buffer.deliver_syntax(buffer, {:result, stale, {:line_spans, lines([3, 3])}})
    end

    assert Buffer.syntax(buffer) == syntax
    refute_received {:minga_event, :buffer_syntax_changed, _event}
  end

  test "a result queued behind an edit is taken after the edit, at the text it was parsed from, with the edit to carry it",
       %{buffer: buffer, generation: generation} do
    parsed = sequence(buffer)

    # The edit and the result leave this process in this order, so they reach the buffer in this order.
    request = :gen_server.send_request(buffer, {:insert_text, "\n", EditSource.user()})

    :ok =
      Buffer.deliver_syntax(
        buffer,
        {:result, {generation, 2, parsed}, {:line_spans, lines([1, 2])}}
      )

    assert {:reply, :ok} = :gen_server.receive_response(request, 5_000)

    assert_receive {:minga_event, :buffer_syntax_changed,
                    %BufferSyntaxEvent{syntax: syntax, deltas: [%EditDelta{} = delta]}}

    assert Syntax.sequence(syntax) == parsed
    assert parsed + 1 == sequence(buffer)
    assert delta.inserted_text == "\n"
  end

  test "the renderer consuming the change log leaves a publication the edits since its result",
       %{buffer: buffer, generation: generation} do
    parsed = sequence(buffer)
    :ok = Buffer.insert_text(buffer, "a")
    :ok = Buffer.insert_text(buffer, "b")
    _consumed = Buffer.Process.renderer_consume(buffer)

    :ok =
      Buffer.deliver_syntax(
        buffer,
        {:result, {generation, 2, parsed}, {:line_spans, lines([1, 2])}}
      )

    assert_receive {:minga_event, :buffer_syntax_changed,
                    %BufferSyntaxEvent{syntax: syntax, deltas: deltas}}

    assert Syntax.sequence(syntax) == parsed
    assert Enum.map(deltas, & &1.inserted_text) == ["a", "b"]
  end

  test "names, completion, a restart and a cleared syntax are each published; a foreign clear is not",
       %{buffer: buffer, generation: generation} do
    at = sequence(buffer)

    deliveries = [
      {{:result, {generation, 2, at}, {:names, ["keyword"]}},
       &(Syntax.capture_names(&1) == {"keyword"})},
      {{:result, {generation, 2, at}, :parse_complete}, &Syntax.parse_settled?/1},
      {:parser_restarted, &(&1.version == 0 and Syntax.completed(&1) == nil)},
      {{:unavailable, generation}, &Syntax.parse_settled?/1},
      {:unregistered, &(Syntax.parser_generation(&1) == nil)}
    ]

    for {delivery, published?} <- deliveries do
      :ok = Buffer.deliver_syntax(buffer, delivery)

      assert_receive {:minga_event, :buffer_syntax_changed, %BufferSyntaxEvent{syntax: syntax}}
      assert published?.(syntax), "#{inspect(delivery)}"
    end

    :ok = Buffer.deliver_syntax(buffer, {:unavailable, make_ref()})
    _ = Buffer.syntax(buffer)
    refute_received {:minga_event, :buffer_syntax_changed, _event}
  end

  describe "fold ranges" do
    test "are taken from the parse whose records the buffer holds and published with its completion, not before",
         %{buffer: buffer, generation: generation} do
      parse = {generation, 2, sequence(buffer)}
      ranges = [Minga.Editing.Fold.Range.new!(0, 1)]

      :ok = Buffer.deliver_syntax(buffer, {:result, parse, {:line_spans, lines([1, 2])}})
      assert_receive {:minga_event, :buffer_syntax_changed, %BufferSyntaxEvent{buffer: ^buffer}}

      :ok = Buffer.deliver_syntax(buffer, {:result, parse, {:folds, ranges}})
      assert Syntax.folds(Buffer.syntax(buffer)) == ranges
      refute_received {:minga_event, :buffer_syntax_changed, %BufferSyntaxEvent{buffer: ^buffer}}

      :ok = Buffer.deliver_syntax(buffer, {:result, parse, :parse_complete})

      assert_receive {:minga_event, :buffer_syntax_changed,
                      %BufferSyntaxEvent{buffer: ^buffer, syntax: published}}

      assert Syntax.folds(published) == ranges

      # Ranges of a parse whose records the buffer does not hold are stale.
      :ok = Buffer.deliver_syntax(buffer, {:result, {generation, 1, 0}, {:folds, []}})
      assert Syntax.folds(Buffer.syntax(buffer)) == ranges
    end
  end

  describe "injection ranges and conceals" do
    setup %{registry: registry} do
      :ok = Minga.Events.subscribe(:buffer_conceals_changed, registry: registry)
      :ok
    end

    defp ts_conceals(buffer) do
      buffer
      |> Buffer.Process.decorations()
      |> Map.fetch!(:conceal_ranges)
      |> Enum.filter(&(&1.group == :ts_conceal))
      |> Enum.map(&{&1.start_pos, &1.end_pos, &1.replacement})
      |> Enum.sort()
    end

    defp conceal(first, stop, replacement),
      do: %{start_byte: first, end_byte: stop, replacement: replacement}

    # Delivers the line spans and conceals of `parse`, read from the buffer's text at its sequence.
    defp deliver_conceals(buffer, parse, line_count, conceals) do
      :ok =
        Buffer.deliver_syntax(
          buffer,
          {:result, parse, {:line_spans, lines(List.duplicate(nil, line_count))}}
        )

      :ok = Buffer.deliver_syntax(buffer, {:result, parse, {:conceals, conceals}})
      assert_receive {:minga_event, :buffer_conceals_changed, %ConcealsEvent{buffer: ^buffer}}
    end

    test "conceals land on the text they were parsed from, moved by an edit since, and an edited one is dropped",
         %{buffer: buffer, generation: generation} do
      :ok = Buffer.replace_content(buffer, "ab cd ef")
      parsed = sequence(buffer)

      # The edit lands between the parse reading the text and its conceals arriving.
      :ok = Buffer.move_to(buffer, {0, 4})
      :ok = Buffer.insert_text(buffer, "X")

      deliver_conceals(buffer, {generation, 2, parsed}, 1, [
        conceal(0, 2, "a"),
        conceal(3, 5, ""),
        conceal(6, 8, "e")
      ])

      assert ts_conceals(buffer) == [{{0, 0}, {0, 2}, "a"}, {{0, 7}, {0, 9}, "e"}]
    end

    test "conceals are placed at grapheme columns of multibyte text, and one past the end at the last line's start",
         %{buffer: buffer, generation: generation} do
      content = "héllo wörld\n\n  ünïcode → line\nlast"
      :ok = Buffer.replace_content(buffer, content)
      size = byte_size(content)
      third_line = byte_size("héllo wörld\n\n")

      conceals = [
        conceal(1, 3, "e"),
        conceal(7, 13, ""),
        conceal(third_line + 2, third_line + 9, "u"),
        conceal(size - 2, size, "·"),
        conceal(size + 3, size + 5, "x")
      ]

      deliver_conceals(buffer, {generation, 2, sequence(buffer)}, 4, conceals)
      lines = String.split(content, "\n")

      expected =
        Enum.map(conceals, fn conceal ->
          {Minga.Core.Unicode.position_at_byte_offset(lines, conceal.start_byte),
           Minga.Core.Unicode.position_at_byte_offset(lines, conceal.end_byte),
           if(conceal.replacement == "", do: nil, else: conceal.replacement)}
        end)

      assert ts_conceals(buffer) == Enum.sort(expected)
    end

    property "conceals are placed where a split of the content places their bytes, CRLF and multi-byte text included",
             %{registry: registry} do
      check all(
              content <- string([?a, ?\s, ?\n, ?\r, ?é, ?→, 0x0301], max_length: 60),
              offsets <-
                list_of(integer(0..(byte_size(content) + 4)), min_length: 2, max_length: 12)
            ) do
        buffer =
          start_supervised!({Buffer, content: content, events_registry: registry}, id: make_ref())

        generation = make_ref()
        :ok = Buffer.deliver_syntax(buffer, {:registered, generation})
        parse = {generation, 1, sequence(buffer)}
        spans = offsets |> Enum.sort() |> Enum.chunk_every(2, 1, :discard)
        conceals = for [first, stop] <- spans, do: conceal(first, stop, "x")
        deliver_conceals(buffer, parse, Buffer.line_count(buffer), conceals)

        lines = String.split(content, "\n")
        at = &Minga.Core.Unicode.position_at_byte_offset(lines, &1)
        expected = for [first, stop] <- spans, do: {at.(first), at.(stop), "x"}
        assert ts_conceals(buffer) == Enum.sort(expected)
      end
    end

    test "a parse that completes without conceals takes the earlier ones off; one that sends them keeps them",
         %{buffer: buffer, generation: generation} do
      at = sequence(buffer)
      deliver_conceals(buffer, {generation, 2, at}, 2, [conceal(0, 3, "1")])

      :ok = Buffer.deliver_syntax(buffer, {:result, {generation, 2, at}, :parse_complete})
      assert_receive {:minga_event, :buffer_syntax_changed, _event}
      assert ts_conceals(buffer) == [{{0, 0}, {0, 3}, "1"}]
      refute_received {:minga_event, :buffer_conceals_changed, _event}

      :ok =
        Buffer.deliver_syntax(
          buffer,
          {:result, {generation, 3, at}, {:line_spans, lines([nil, nil])}}
        )

      :ok = Buffer.deliver_syntax(buffer, {:result, {generation, 3, at}, :parse_complete})
      assert_receive {:minga_event, :buffer_conceals_changed, %ConcealsEvent{buffer: ^buffer}}
      assert ts_conceals(buffer) == []
    end

    test "syntax off, a new registration and an unregistration take the conceals off", %{
      buffer: buffer
    } do
      for transition <- [:unavailable, :registered, :unregistered] do
        generation = make_ref()
        :ok = Buffer.deliver_syntax(buffer, {:registered, generation})
        deliver_conceals(buffer, {generation, 1, sequence(buffer)}, 2, [conceal(4, 7, "")])
        assert ts_conceals(buffer) == [{{1, 0}, {1, 3}, nil}]

        delivery =
          case transition do
            :unavailable -> {:unavailable, generation}
            :registered -> {:registered, make_ref()}
            :unregistered -> :unregistered
          end

        :ok = Buffer.deliver_syntax(buffer, delivery)
        assert_receive {:minga_event, :buffer_conceals_changed, %ConcealsEvent{buffer: ^buffer}}
        assert {transition, ts_conceals(buffer)} == {transition, []}
      end
    end

    test "placing and withdrawing tree-sitter conceals leaves every other conceal group alone",
         %{buffer: buffer, generation: generation} do
      :ok =
        Buffer.Process.batch_decorations(buffer, fn decorations ->
          {_id, decorations} =
            Minga.Core.Decorations.add_conceal(decorations, {1, 0}, {1, 1},
              replacement: "λ",
              group: :prettify_symbols
            )

          decorations
        end)

      prettified = fn ->
        for %{group: :prettify_symbols} = range <-
              Buffer.Process.decorations(buffer).conceal_ranges,
            do: {range.start_pos, range.end_pos, range.replacement}
      end

      at = sequence(buffer)
      deliver_conceals(buffer, {generation, 2, at}, 2, [conceal(0, 3, "")])
      assert prettified.() == [{{1, 0}, {1, 1}, "λ"}]

      :ok =
        Buffer.deliver_syntax(
          buffer,
          {:result, {generation, 3, at}, {:line_spans, lines([nil, nil])}}
        )

      :ok = Buffer.deliver_syntax(buffer, {:result, {generation, 3, at}, :parse_complete})
      assert_receive {:minga_event, :buffer_conceals_changed, %ConcealsEvent{buffer: ^buffer}}
      assert ts_conceals(buffer) == []
      assert prettified.() == [{{1, 0}, {1, 1}, "λ"}]

      deliver_conceals(buffer, {generation, 4, at}, 2, [conceal(0, 3, "")])
      :ok = Buffer.deliver_syntax(buffer, :unregistered)
      assert_receive {:minga_event, :buffer_conceals_changed, %ConcealsEvent{buffer: ^buffer}}
      assert ts_conceals(buffer) == []
      assert prettified.() == [{{1, 0}, {1, 1}, "λ"}]
    end

    test "conceals of a parse the store does not hold are dropped and announce nothing",
         %{buffer: buffer, generation: generation} do
      at = sequence(buffer)

      :ok =
        Buffer.deliver_syntax(
          buffer,
          {:result, {generation, 2, at}, {:line_spans, lines([nil, nil])}}
        )

      :ok =
        Buffer.deliver_syntax(
          buffer,
          {:result, {generation, 1, at}, {:conceals, [conceal(0, 3, "")]}}
        )

      :ok =
        Buffer.deliver_syntax(
          buffer,
          {:result, {make_ref(), 2, at}, {:conceals, [conceal(0, 3, "")]}}
        )

      assert ts_conceals(buffer) == []
      refute_received {:minga_event, :buffer_conceals_changed, _event}
    end

    test "injection ranges stay in the buffer, publish nothing, and answer the language of a line of the current text",
         %{buffer: buffer, generation: generation} do
      :ok = Buffer.replace_content(buffer, "aa\nbb\ncc")
      at = sequence(buffer)
      parse = {generation, 2, at}
      :ok = Buffer.deliver_syntax(buffer, {:result, parse, {:line_spans, lines([nil, nil, nil])}})
      assert_receive {:minga_event, :buffer_syntax_changed, _event}

      ranges = [%InjectionRange{start_byte: 3, end_byte: 6, language: "heex"}]
      :ok = Buffer.deliver_syntax(buffer, {:result, parse, {:injections, ranges}})

      assert Buffer.language_at_line(buffer, 1) == "heex"
      assert Buffer.language_at_line(buffer, 0) == nil
      refute_received {:minga_event, :buffer_syntax_changed, _event}

      # A line typed above moves the region down before any parse of the new text arrives.
      :ok = Buffer.move_to(buffer, {0, 0})
      :ok = Buffer.insert_text(buffer, "zz\n")
      assert Buffer.language_at_line(buffer, 1) == nil
      assert Buffer.language_at_line(buffer, 2) == "heex"

      :ok = Buffer.deliver_syntax(buffer, {:result, parse, :parse_complete})
      assert_receive {:minga_event, :buffer_syntax_changed, %BufferSyntaxEvent{syntax: published}}
      assert published.injections == []
      assert Buffer.language_at_line(buffer, 2) == "heex"
    end
  end
end
