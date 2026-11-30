defmodule Minga.HighlightTest do
  use ExUnit.Case, async: true

  alias Minga.Buffer.Syntax
  alias Minga.Core.Face
  alias Minga.Language.Highlight.Span
  alias Minga.Test.HighlightFixture
  alias Minga.Language.Highlight.LineSpans
  alias MingaEditor.UI.Highlight
  alias MingaEditor.UI.Highlight.SemanticLayer
  alias MingaEditor.UI.Theme

  defp assert_segments(result, expected) do
    assert Enum.count(result) == Enum.count(expected),
           "expected #{Enum.count(expected)} segments, got #{Enum.count(result)}: #{inspect(Enum.map(result, fn {text, _face} -> text end))}"

    Enum.zip(result, expected)
    |> Enum.each(fn {{actual_text, actual_face}, {expected_text, expected_attrs}} ->
      assert actual_text == expected_text
      assert %Face{} = actual_face

      for {key, val} <- expected_attrs do
        assert Map.get(actual_face, key) == val,
               "segment #{inspect(expected_text)}: expected #{key}=#{inspect(val)}, got #{inspect(Map.get(actual_face, key))}"
      end
    end)
  end

  # A highlight without spans, and the absolute spans a test places in a document with `styles/3` or `visible/2`.
  defp highlight_with(attrs) do
    theme = Keyword.get(attrs, :theme, %{})
    hl = Highlight.new(theme) |> Highlight.put_names(Keyword.get(attrs, :capture_names, []))
    {hl, Keyword.get(attrs, :spans, [])}
  end

  # A highlight holding the spans as a parse result of a document whose lines are long enough for every span.
  defp stored({hl, spans}),
    do: HighlightFixture.with_spans(hl, spans, String.duplicate("x", 300_000))

  # Paints `line`, which starts at byte `offset` of a document that has room for every span before and after it.
  defp styles({hl, spans}, line, offset), do: hd(visible({hl, spans}, [{line, offset}]))

  # Paints consecutive lines at their byte offsets. Padding lines fill the bytes between them.
  defp visible({hl, spans}, lines) do
    {text, indexes} = document(lines)
    stored = HighlightFixture.with_spans(hl, spans, text)

    for {{line, _offset}, index} <- Enum.zip(lines, indexes),
        do: Highlight.styles_for_line(stored, index, line, nil)
  end

  defp document(lines) do
    {parts, indexes, _next_byte, _next_line} =
      Enum.reduce(lines, {[], [], 0, 0}, fn {line, offset}, {parts, indexes, at, index} ->
        {parts, index} =
          if offset > at,
            do: {[String.duplicate(" ", offset - at - 1) <> "\n" | parts], index + 1},
            else: {parts, index}

        {[line <> "\n" | parts], [index | indexes], offset + byte_size(line) + 1, index + 1}
      end)

    {IO.iodata_to_binary(Enum.reverse([String.duplicate(" ", 1_000) | parts])),
     Enum.reverse(indexes)}
  end

  describe "render fingerprint" do
    test "every highlight input invalidates rendering, including a replacement with the same spans" do
      original = stored(highlight_with(capture_names: ["keyword"], spans: [Span.new(0, 3, 0)]))
      generation = make_ref()
      published = publication(generation, 5, 0, [0])
      correlated = Highlight.adopt(original, published, [])

      changes = [
        HighlightFixture.with_spans(original, [Span.new(4, 7, 0)], "xxxxxxxx"),
        HighlightFixture.with_spans(original, [Span.new(0, 3, 0)], "xxxxxxxx"),
        Highlight.put_names(original, ["string"]),
        Highlight.retheme(original, Theme.get!(:one_light)),
        Highlight.with_face_registry(
          original,
          Highlight.new(%{"keyword" => [fg: 0x123456]}).face_registry
        ),
        Highlight.with_semantic(original, semantic_layer([{0, 3, 0}])),
        correlated
      ]

      for changed <- changes do
        refute Highlight.fingerprint(changed) == Highlight.fingerprint(original)
      end

      restarted = Highlight.adopt(correlated, Syntax.reset_parser_version(published), [])
      refute Highlight.fingerprint(restarted) == Highlight.fingerprint(correlated)

      {:accepted, newer} = Syntax.accept_completion(published, {generation, 6, 0})

      refute Highlight.fingerprint(Highlight.adopt(correlated, newer, [])) ==
               Highlight.fingerprint(correlated)
    end

    test "every accepted result advances identity, and attaching the same semantic layer again does not" do
      spans = [Span.new(0, 3, 0)]
      original = stored(highlight_with(capture_names: ["keyword"], spans: spans))
      rebuilt = stored(highlight_with(capture_names: ["keyword"], spans: spans))
      refute Highlight.fingerprint(original) == Highlight.fingerprint(rebuilt)

      assert Highlight.fingerprint(original) ==
               Highlight.fingerprint(
                 Highlight.with_face_registry(original, original.face_registry)
               )

      layer = semantic_layer([{0, 3, 0}])
      composed = Highlight.with_semantic(original, layer)

      assert Highlight.fingerprint(composed) ==
               Highlight.fingerprint(Highlight.with_semantic(original, layer))

      # Every installed result is a new one, even with the same tokens; following an edit is not.
      reinstalled = SemanticLayer.install(layer, layer.names, semantic_lines([{0, 3, 0}]), 0)

      refute Highlight.fingerprint(composed) ==
               Highlight.fingerprint(Highlight.with_semantic(original, reinstalled))

      edit = Minga.Buffer.EditDelta.insertion(0, {0, 0}, "x", {0, 1})
      followed = SemanticLayer.apply_buffer_change(layer, edit, 1)

      assert Highlight.fingerprint(composed) ==
               Highlight.fingerprint(Highlight.with_semantic(original, followed))
    end

    test "fingerprint reductions do not grow with the document's span count" do
      small = stored(highlight_with(capture_names: ["keyword"], spans: [Span.new(0, 3, 0)]))

      large =
        stored(
          highlight_with(
            capture_names: ["keyword"],
            spans: for(i <- 0..64_999, do: Span.new(i * 4, i * 4 + 3, 0))
          )
        )

      small_cost = fingerprint_reductions(small)
      large_cost = fingerprint_reductions(large)
      assert large_cost <= small_cost * 2 + 200
    end
  end

  defp fingerprint_reductions(highlight) do
    {:reductions, before_count} = Process.info(self(), :reductions)
    Enum.each(1..50, fn _ -> Highlight.fingerprint(highlight) end)
    {:reductions, after_count} = Process.info(self(), :reductions)
    after_count - before_count
  end

  # The buffer's syntax as it publishes it: the result of `version` of `generation`, parsed from change `parsed`, with
  # one record of capture `id` on each line, or none for `nil`.
  defp publication(generation, version, parsed, ids) do
    lines = ids |> Enum.map(&line_record/1) |> List.to_tuple()
    parse = {generation, version, parsed}

    {:accepted, syntax} =
      generation |> Syntax.for_registration() |> Syntax.accept_names(parse, ["keyword", "string"])

    {:accepted, syntax} = Syntax.accept_result(syntax, parse, lines, parsed)
    syntax
  end

  defp line_record(nil), do: ""
  defp line_record(id), do: LineSpans.line_record(0, 3, id, 0, 3)

  defp line_break, do: Minga.Buffer.EditDelta.insertion(0, {0, 0}, "\n", {1, 0})

  defp first_ids(highlight, count) do
    for line <- 0..(count - 1) do
      case Syntax.records(Highlight.syntax(highlight), line) do
        [record | _] -> record.capture_id
        [] -> nil
      end
    end
  end

  describe "adopting the buffer's syntax" do
    test "a publication is carried to the copy's sequence, held while ahead of it, and dropped when it cannot be aligned" do
      generation = make_ref()
      # The copy took the result parsed from change 0 and followed one line break (change 1).
      copy = Highlight.new() |> Highlight.adopt(publication(generation, 1, 0, [0, 1]), [])
      followed = Highlight.apply_buffer_change(copy, line_break(), 1)

      rows = [
        # Parsed from change 0, with the line break since: carried through it.
        behind:
          {followed, publication(generation, 2, 0, [1, 0]), [line_break()],
           {:adopted, [nil, 1, 0]}},
        equal:
          {followed, publication(generation, 2, 1, [nil, 1, 1]), [], {:adopted, [nil, 1, 1]}},
        # Parsed from change 1, which the copy has not followed yet.
        ahead: {copy, publication(generation, 2, 1, [nil, 1, 1]), [], :pending},
        # The copy passed the edits the publication carries.
        passed: {followed, publication(generation, 2, 0, [1, 0]), [], :kept},
        unavailable: {followed, publication(generation, 2, 0, [1, 0]), :unavailable, :kept}
      ]

      for {row, {highlight, published, deltas, expected}} <- rows do
        adopted = Highlight.adopt(highlight, published, deltas)

        case expected do
          {:adopted, ids} ->
            assert {row, first_ids(adopted, length(ids)), adopted.pending} == {row, ids, nil}

          :pending ->
            assert {row, adopted.syntax, adopted.pending} ==
                     {row, highlight.syntax, {published, deltas}}

          :kept ->
            assert {row, adopted.syntax, adopted.pending} == {row, highlight.syntax, nil}
        end
      end
    end

    test "a held publication is adopted when the copy follows the edits up to it, and dropped if it passes them" do
      generation = make_ref()
      copy = Highlight.new() |> Highlight.adopt(publication(generation, 1, 0, [0, 1]), [])
      # Parsed from change 1; the buffer's second line break followed it.
      held = Highlight.adopt(copy, publication(generation, 2, 1, [nil, 1, 1]), [line_break()])
      assert held.pending != nil

      reached = Highlight.apply_buffer_change(held, line_break(), 1)
      assert reached.pending == nil
      assert first_ids(reached, 3) == [nil, 1, 1]

      # A copy that jumps past the publication's edits, with a change it cannot describe, drops it.
      passed =
        held
        |> Highlight.apply_buffer_change(nil, 3)

      assert passed.pending == nil
      refute Highlight.has_line_spans?(passed)
    end

    # A semantic layer keeps spans on screen, so only a new store identity tells the renderer to repaint every line.
    test "a withdrawn syntax that aligns with the copy still repaints every line under semantic tokens" do
      generation = make_ref()
      published = publication(generation, 1, 0, [0, 1])
      {:ok, cleared} = Syntax.clear_syntax(published, generation)

      copy =
        Highlight.new()
        |> Highlight.adopt(published, [])
        |> Highlight.with_semantic(semantic_layer([{0, 3, 0}]))

      followed = Highlight.apply_buffer_change(copy, line_break(), 1)

      # At the copy's own sequence, and one edit behind it with that edit published.
      for {before, deltas} <- [{copy, []}, {followed, [line_break()]}] do
        adopted = Highlight.adopt(before, cleared, deltas)
        assert Highlight.lines_changed_since(adopted, Highlight.cursor(before)) == :all
        refute Syntax.has_records?(Highlight.syntax(adopted))
      end
    end

    test "a parse is settled only when the buffer published its completion" do
      generation = make_ref()
      published = publication(generation, 1, 0, [0])
      copy = Highlight.adopt(Highlight.new(), published, [])
      refute Highlight.parse_settled?(copy)

      {:accepted, completed} = Syntax.accept_completion(published, {generation, 1, 0})
      assert Highlight.parse_settled?(Highlight.adopt(copy, completed, []))

      restarted = Syntax.reset_parser_version(completed)
      refute Highlight.parse_settled?(Highlight.adopt(copy, restarted, []))
    end
  end

  describe "state construction and versioning" do
    test "new, custom themes and capture names keep their public contracts" do
      hl = Highlight.new()
      assert Highlight.capture_names(hl) == {}
      refute Highlight.has_line_spans?(hl)
      assert is_map(hl.theme)
      assert map_size(hl.theme) > 0

      theme = %{"keyword" => [fg: 0xFF0000]}
      assert Highlight.new(theme).theme == theme

      assert Highlight.new()
             |> Highlight.put_names(["keyword", "string"])
             |> Highlight.capture_names() == {"keyword", "string"}
    end

    test "a semantic layer paints over the parser's spans in its own names, and leaves the parser's alone" do
      parser =
        highlight_with(
          spans: [Span.new(0, 3, 0), Span.new(4, 9, 1), Span.new(100, 103, 0)],
          capture_names: ["keyword", "@lsp.type.variable"],
          theme: %{"keyword" => [fg: 0xFF0000], "@lsp.type.variable" => [fg: 0x00FF00]}
        )

      {parser_hl, parser_spans} = parser

      stored_parser =
        HighlightFixture.with_spans(
          parser_hl,
          parser_spans,
          "def name\n" <> String.duplicate(" ", 200)
        )

      # The tokens of 0..3, 4..7 and 10..13: the last is on the second line.
      layer =
        SemanticLayer.install(
          nil,
          {"@lsp.type.variable", "@lsp.type.function"},
          {LineSpans.line_record(0, 3, 0, 0, 2) <> LineSpans.line_record(4, 7, 1, 0, 2),
           LineSpans.line_record(1, 4, 1, 0, 2)},
          0
        )

      composed = Highlight.with_semantic(stored_parser, layer)

      assert Highlight.capture_names(composed) == {"keyword", "@lsp.type.variable"}
      assert line_store(composed) == line_store(stored_parser)

      assert Highlight.captures_starting_on_line(composed, 0) == [
               {0, 3, "keyword"},
               {4, 5, "@lsp.type.variable"}
             ]

      assert_segments(
        Highlight.styles_for_line(composed, 0, "def name", nil),
        [
          {"def", fg: 0x00FF00},
          {" ", []},
          {"nam", []},
          {"e", fg: 0x00FF00}
        ]
      )

      assert Highlight.with_semantic(composed, nil) == stored_parser
    end

    test "a semantic record resolves its capture in the layer's names, whatever the parser's names are" do
      parser = Highlight.new(%{"keyword" => [fg: 0xFF0000], "function" => [fg: 0x0000FF]})
      parser = Highlight.put_names(parser, ["keyword", "function"])
      layer = SemanticLayer.install(nil, {"function"}, {LineSpans.line_record(0, 2, 0, 0, 2)}, 0)

      assert_segments(
        Highlight.styles_for_line(Highlight.with_semantic(parser, layer), 0, "abc", nil),
        [{"ab", fg: 0x0000FF}, {"c", []}]
      )
    end
  end

  describe "styles_for_line/4" do
    test "empty or non-overlapping input returns unstyled or empty segments" do
      assert_segments(styles({Highlight.new(), []}, "hello world", 0), [
        {"hello world", []}
      ])

      with_span =
        highlight_with(
          spans: [Span.new(0, 10, 0)],
          capture_names: ["keyword"],
          theme: %{"keyword" => [fg: 0xFF0000]}
        )

      assert styles(with_span, "", 5) == []

      excluded =
        highlight_with(
          spans: [Span.new(100, 110, 0)],
          capture_names: ["keyword"],
          theme: %{"keyword" => [fg: 0xFF0000]}
        )

      assert_segments(styles(excluded, "hello", 0), [{"hello", []}])
    end

    test "unicode boundaries preserve valid text and style only complete characters" do
      mismatched =
        highlight_with(
          spans: [
            Span.new(2, 5, 0),
            Span.new(10, 20, 0)
          ],
          capture_names: ["keyword"],
          theme: %{"keyword" => [fg: 0xFF0000]}
        )

      line = "# ── Server Callbacks ──────"
      text = styles(mismatched, line, 0) |> joined_text()
      assert String.valid?(text)
      assert text == line

      partial =
        highlight_with(
          spans: [Span.new(0, 1, 0)],
          capture_names: ["comment"],
          theme: %{"comment" => [fg: 0x888888]}
        )

      assert styles(partial, "──", 0) |> joined_text() |> byte_size() ==
               byte_size("──")

      complete =
        highlight_with(
          spans: [Span.new(0, 3, 0)],
          capture_names: ["comment"],
          theme: %{"comment" => [fg: 0x888888]}
        )

      assert_segments(styles(complete, "──", 0), [
        {"─", fg: 0x888888},
        {"─", []}
      ])
    end

    test "simple spans split leading, middle, multiple, crossing, unknown, and offset cases" do
      cases = [
        {
          highlight_with(
            spans: [Span.new(0, 3, 0)],
            capture_names: ["keyword"],
            theme: %{"keyword" => [fg: 0xFF0000]}
          ),
          "def foo",
          0,
          [{"def", fg: 0xFF0000}, {" foo", []}]
        },
        {
          highlight_with(
            spans: [Span.new(4, 7, 0)],
            capture_names: ["string"],
            theme: %{"string" => [fg: 0x00FF00]}
          ),
          "x = :foo + 1",
          0,
          [{"x = ", []}, {":fo", fg: 0x00FF00}, {"o + 1", []}]
        },
        {
          highlight_with(
            spans: [
              Span.new(0, 3, 0),
              Span.new(4, 7, 1)
            ],
            capture_names: ["keyword", "function"],
            theme: %{"keyword" => [fg: 0xFF0000], "function" => [fg: 0x00FF00]}
          ),
          "def foo()",
          0,
          [{"def", fg: 0xFF0000}, {" ", []}, {"foo", fg: 0x00FF00}, {"()", []}]
        },
        {
          highlight_with(
            spans: [Span.new(0, 20, 0)],
            capture_names: ["comment"],
            theme: %{"comment" => [fg: 0x888888, italic: true]}
          ),
          "hello",
          5,
          [{"hello", fg: 0x888888, italic: true}]
        },
        {
          highlight_with(
            spans: [Span.new(0, 3, 99)],
            capture_names: ["keyword"],
            theme: %{"keyword" => [fg: 0xFF0000]}
          ),
          "def foo",
          0,
          [{"def", []}, {" foo", []}]
        },
        {
          highlight_with(
            spans: [Span.new(8, 11, 0)],
            capture_names: ["keyword"],
            theme: %{"keyword" => [fg: 0xFF0000]}
          ),
          "bar baz",
          8,
          [{"bar", fg: 0xFF0000}, {" baz", []}]
        }
      ]

      for {hl, line, offset, expected} <- cases do
        assert_segments(styles(hl, line, offset), expected)
      end
    end

    test "overlap precedence keeps text intact and chooses the most specific visible style" do
      same_width =
        highlight_with(
          spans: [
            Span.new(0, 9, 0, 3),
            Span.new(0, 9, 1, 10)
          ],
          capture_names: ["keyword", "keyword.function"],
          theme: %{"keyword" => [fg: 0xFF0000], "keyword.function" => [fg: 0x00FF00]}
        )

      assert_segments(styles(same_width, "defmodule Foo do", 0), [
        {"defmodule", fg: 0x00FF00},
        {" Foo do", []}
      ])

      partial =
        highlight_with(
          spans: [
            Span.new(0, 5, 0),
            Span.new(3, 8, 1)
          ],
          capture_names: ["keyword", "string"],
          theme: %{"keyword" => [fg: 0xFF0000], "string" => [fg: 0x00FF00]}
        )

      assert styles(partial, "hello world", 0) |> joined_text() ==
               "hello world"

      injection =
        highlight_with(
          spans: [
            Span.new(0, 5, 0, 10, 0),
            Span.new(0, 10, 1, 1, 1)
          ],
          capture_names: ["outer.keyword", "injection.string"],
          theme: %{"outer.keyword" => [fg: 0xFF0000], "injection.string" => [fg: 0x00FF00]}
        )

      assert_segments(styles(injection, "hello world", 0), [
        {"hello", fg: 0x00FF00},
        {" worl", fg: 0x00FF00},
        {"d", []}
      ])
    end

    test "innermost spans override parents across representative nesting shapes" do
      interpolation =
        highlight_with(
          spans: [
            Span.new(0, 2, 1, 10),
            Span.new(0, 10, 0, 5),
            Span.new(9, 10, 1, 10)
          ],
          capture_names: ["embedded", "punctuation.special"],
          theme: %{"embedded" => [fg: 0xAAAAAA], "punctuation.special" => [fg: 0xFF0000]}
        )

      assert_segments(styles(interpolation, ~S(#{content}), 0), [
        {~S(#{), fg: 0xFF0000},
        {"content", fg: 0xAAAAAA},
        {"}", fg: 0xFF0000}
      ])

      attributes =
        highlight_with(
          spans: [
            Span.new(0, 44, 1, 38),
            Span.new(18, 24, 0, 5),
            Span.new(26, 33, 0, 5),
            Span.new(35, 43, 0, 5)
          ],
          capture_names: ["string.special.symbol", "constant"],
          theme: %{"string.special.symbol" => [fg: 0xAA00FF], "constant" => [fg: 0xDA8548]}
        )

      assert_segments(
        styles(attributes, "@reference_forms [:alias, :import, :require]", 0),
        [
          {"@reference_forms [", fg: 0xDA8548},
          {":alias", fg: 0xAA00FF},
          {", ", fg: 0xDA8548},
          {":import", fg: 0xAA00FF},
          {", ", fg: 0xDA8548},
          {":require", fg: 0xAA00FF},
          {"]", fg: 0xDA8548}
        ]
      )

      three_levels =
        highlight_with(
          spans: [
            Span.new(0, 20, 0, 1),
            Span.new(5, 15, 1, 2),
            Span.new(8, 12, 2, 3)
          ],
          capture_names: ["outer", "middle", "inner"],
          theme: %{
            "outer" => [fg: 0x111111],
            "middle" => [fg: 0x222222],
            "inner" => [fg: 0x333333]
          }
        )

      assert_segments(styles(three_levels, "01234567890123456789", 0), [
        {"01234", fg: 0x111111},
        {"567", fg: 0x222222},
        {"8901", fg: 0x333333},
        {"234", fg: 0x222222},
        {"56789", fg: 0x111111}
      ])
    end
  end

  describe "styles_for_visible_lines/4" do
    test "batch styling matches per-line styling and handles empty highlights" do
      empty = visible({Highlight.new(), []}, [{"hello", 0}, {"world", 6}])
      assert_segments(Enum.at(empty, 0), [{"hello", []}])
      assert_segments(Enum.at(empty, 1), [{"world", []}])

      hl =
        highlight_with(
          spans: [
            Span.new(0, 3, 0, 1),
            Span.new(8, 13, 1, 2)
          ],
          capture_names: ["keyword", "string"],
          theme: %{"keyword" => [fg: 0xFF0000], "string" => [fg: 0x00FF00]}
        )

      lines = [{"def foo", 0}, {"world", 8}]

      per_line =
        Enum.map(lines, fn {text, offset} -> styles(hl, text, offset) end)

      assert visible(hl, lines) == per_line
    end

    test "batch styling carries multi-line spans and watermark state across visible lines" do
      multiline =
        highlight_with(
          spans: [Span.new(0, 30, 0, 1)],
          capture_names: ["comment"],
          theme: %{"comment" => [fg: 0x888888]}
        )

      result =
        visible(multiline, [{"first", 0}, {"second", 6}, {"third", 13}])

      assert_segments(Enum.at(result, 0), [{"first", fg: 0x888888}])
      assert_segments(Enum.at(result, 1), [{"second", fg: 0x888888}])
      assert_segments(Enum.at(result, 2), [{"third", fg: 0x888888}])

      watermark =
        highlight_with(
          spans: [
            Span.new(0, 3, 0, 1),
            Span.new(10, 15, 1, 2)
          ],
          capture_names: ["keyword", "string"],
          theme: %{"keyword" => [fg: 0xFF0000], "string" => [fg: 0x00FF00]}
        )

      result =
        visible(watermark, [
          {"def foo", 0},
          {"hello", 8},
          {"world", 14}
        ])

      assert_segments(Enum.at(result, 0), [{"def", fg: 0xFF0000}, {" foo", []}])
      assert_segments(Enum.at(result, 1), [{"he", []}, {"llo", fg: 0x00FF00}])
      assert_segments(Enum.at(result, 2), [{"w", fg: 0x00FF00}, {"orld", []}])
    end
  end

  describe "from_theme/1" do
    test "builds a face registry that resolves direct and dotted inherited styles" do
      theme = MingaEditor.UI.Theme.get!(:doom_one)
      hl = Highlight.from_theme(theme)
      assert hl.face_registry != nil
      assert hl.theme == theme.syntax

      keyword = MingaEditor.UI.Face.Registry.style_for(hl.face_registry, "keyword")
      assert keyword.bold == true
      assert keyword.fg != nil

      dotted =
        MingaEditor.UI.Face.Registry.style_for(
          hl.face_registry,
          "keyword.function.builtin.whatever"
        )

      assert dotted.fg != nil
    end

    test "renders config-document keys (@property) distinctly from plain text and strings" do
      theme = MingaEditor.UI.Theme.get!(:astrodark)

      # Render `key: "value"` the way the YAML query captures it:
      #   `key`     -> @property
      #   `"value"` -> @string
      line = ~s(key: "value")
      key_span = Span.new(0, 3, 0)
      value_span = Span.new(5, 12, 1)

      hl = Highlight.from_theme(theme) |> Highlight.put_names(["property", "string"])

      [{"key", key_face}, {": ", _gap}, {~s("value"), value_face}] =
        styles({hl, [key_span, value_span]}, line, 0)

      registry = hl.face_registry
      default_fg = MingaEditor.UI.Face.Registry.style_for(registry, "default").fg
      string_fg = MingaEditor.UI.Face.Registry.style_for(registry, "string").fg

      # The key is visibly distinct from plain editor foreground (the bug):
      # in astrodark, @property is a real accent, not the muted editor fg.
      assert key_face.fg != nil
      assert key_face.fg != default_fg

      # Quoted values still resolve through the string face, and remain
      # visibly distinct from keys.
      assert value_face.fg == string_fg
      assert value_face.fg != key_face.fg
    end
  end

  describe "retheme/2" do
    test "swaps colors to the new theme while preserving the line store and capture names" do
      spans = [Span.new(0, 7, 0)]

      hl =
        Highlight.from_theme(MingaEditor.UI.Theme.get!(:doom_one))
        |> Highlight.put_names(["keyword"])
        |> HighlightFixture.with_spans(spans, "keyword")

      before_fg = MingaEditor.UI.Face.Registry.style_for(hl.face_registry, "keyword").fg

      one_light = MingaEditor.UI.Theme.get!(:one_light)
      rethemed = Highlight.retheme(hl, one_light)

      # Parse results are theme-independent and survive the swap.
      assert line_store(rethemed) == line_store(hl)
      assert Highlight.capture_names(rethemed) == {"keyword"}

      # Colors come from the new theme.
      assert rethemed.theme == one_light.syntax
      after_fg = MingaEditor.UI.Face.Registry.style_for(rethemed.face_registry, "keyword").fg
      assert after_fg != before_fg
    end
  end

  defp joined_text(result), do: Enum.map_join(result, fn {text, _style} -> text end)

  # A semantic layer of one line with records `{start_col, end_col, capture_id}` in the names `@lsp.type.variable`.
  defp semantic_layer(records),
    do: SemanticLayer.install(nil, {"@lsp.type.variable"}, semantic_lines(records), 0)

  defp semantic_lines(records),
    do:
      {for(
         {start_col, end_col, id} <- records,
         into: <<>>,
         do: LineSpans.line_record(start_col, end_col, id, 0, 2)
       )}

  defp line_store(hl), do: hl |> Highlight.syntax() |> Syntax.line_store()
end
