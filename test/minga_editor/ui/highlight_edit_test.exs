defmodule MingaEditor.UI.HighlightEditTest do
  @moduledoc """
  A line break typed into a line, or removed from between two lines, before the parse result (#4475).

  The line store distributes a split line's records by column and joins two lines' records into one, so every position answers and paints as the spans before the edit, mapped through the edit, would: what a fresh parse gives whenever the edit does not change the syntax.

  The mapping is the one an editor applies to absolute spans: the edit deletes `[p, q)` and inserts `t` bytes at `p`. A span boundary before `p` stays; one inside `[p, q]` moves to `p`; one after `q` moves back by `q - p`. Then a span that starts before `p` and still ends after it grows by `t`, and a span that starts at or after `p` moves forward by `t`. A span the deletion empties is dropped, but a span that was already empty at `p` stays there. The mapped spans keep their old width for precedence, as the store's records do until the result arrives.
  """

  use ExUnit.Case, async: true
  use ExUnitProperties

  alias Minga.Buffer.EditDelta
  alias Minga.Buffer.Syntax
  alias Minga.Language.Highlight.LineSpans
  alias Minga.Language.Highlight.Span
  alias Minga.Test.AbsoluteHighlightOracle, as: Oracle
  alias Minga.Test.HighlightFixture
  alias Minga.Test.LineSpansEncoder
  alias MingaEditor.UI.Highlight

  @syntax %{
    "string" => [fg: 0x222222],
    "comment" => [fg: 0x111111],
    "keyword" => [fg: 0x333333],
    "comment.documentation" => [fg: 0x444444]
  }
  @names ["string", "comment", "keyword", "_internal", "comment.documentation"]

  # ── Edits and the mapping ────────────────────────────────────────────

  defp line_starts(text), do: [0 | for({at, 1} <- :binary.matches(text, "\n"), do: at + 1)]

  defp position(text, byte) do
    [last | earlier] = text |> binary_part(0, byte) |> String.split("\n") |> Enum.reverse()
    {length(earlier), byte_size(last)}
  end

  # The delta that replaces bytes [p, q) of `text` with `inserted`, and the text after it.
  defp delta(text, p, q, inserted) do
    new_text = binary_part(text, 0, p) <> inserted <> binary_part(text, q, byte_size(text) - q)

    delta = %EditDelta{
      start_byte: p,
      old_end_byte: q,
      new_end_byte: p + byte_size(inserted),
      start_position: position(text, p),
      old_end_position: position(text, q),
      new_end_position: position(new_text, p + byte_size(inserted)),
      inserted_text: inserted
    }

    {delta, new_text}
  end

  defp map_spans(spans, p, q, t) do
    for span <- spans, mapped = map_span(span, p, q, t), mapped != nil, do: mapped
  end

  defp map_span(%Span{start_byte: s, end_byte: e} = span, p, q, t) do
    s1 = deleted(s, p, q)
    e1 = deleted(e, p, q)
    width = %{width: e - s}

    cond do
      s == e and s == p ->
        Map.merge(span, width)

      s1 == e1 and s1 == p ->
        nil

      s1 < p ->
        Map.merge(%{span | start_byte: s1, end_byte: if(e1 > p, do: e1 + t, else: e1)}, width)

      true ->
        Map.merge(%{span | start_byte: s1 + t, end_byte: e1 + t}, width)
    end
  end

  defp deleted(x, p, _q) when x < p, do: x
  defp deleted(x, p, q) when x <= q, do: p
  defp deleted(x, p, q), do: x - (q - p)

  defp highlight(text, spans) do
    Highlight.new(@syntax)
    |> Highlight.put_names(@names)
    |> HighlightFixture.with_spans(spans, text, 1)
  end

  defp line_text(text) do
    lines = text |> String.split("\n") |> List.to_tuple()
    fn line -> if line < tuple_size(lines), do: elem(lines, line) end
  end

  # Each line's records without their width, which stays stale until the result. A record that covers its line
  # through the line break without continuing reads as ending at the line's length plus one, as the parser says it.
  defp shapes(lines, text) when is_tuple(lines) do
    lengths = text |> String.split("\n") |> Enum.map(&byte_size/1)

    for {line, length} <- Enum.zip(Tuple.to_list(lines), lengths),
        do: Enum.map(LineSpans.records(line), &shape(&1, length))
  end

  defp shape(r, length) do
    end_col = if r.end_col == :line_end and not r.continues_below, do: length + 1, else: r.end_col
    {r.start_col, end_col, r.capture_id, r.continued_above, r.continues_below}
  end

  defp edited(text, spans, p, q, inserted) do
    {delta, new_text} = delta(text, p, q, inserted)
    hl = text |> highlight(spans) |> Highlight.apply_buffer_change(delta, 2)
    mapped = map_spans(spans, p, q, byte_size(inserted))
    {hl, new_text, mapped}
  end

  defp assert_exact(text, spans, p, q, inserted) do
    {hl, new_text, mapped} = edited(text, spans, p, q, inserted)
    names = List.to_tuple(@names)

    assert shapes(LineSpans.lines(Syntax.line_store(Highlight.syntax(hl))), new_text) ==
             shapes(LineSpansEncoder.encode(mapped, new_text), new_text)

    for byte <- 0..byte_size(new_text)//1 do
      expected = Oracle.classify_span(Oracle.winner(mapped, names, byte), names, new_text)

      assert Highlight.scope_at(hl, position(new_text, byte), line_text(new_text)) == expected,
             inspect({:scope, byte})
    end

    new_text
    |> String.split("\n")
    |> Enum.zip(line_starts(new_text))
    |> Enum.with_index()
    |> Enum.each(fn {{line, start}, index} ->
      assert Oracle.merge(Highlight.styles_for_line(hl, index, line, nil)) ==
               Oracle.styles_for_line(mapped, names, hl.face_registry, line, start),
             inspect({:paint, index})
    end)

    hl
  end

  # ── The reproductions ────────────────────────────────────────────────

  describe "Enter before a span that starts on the line" do
    test "Python: Enter at column 0 of a line that opens a string leaves the moved indent as code" do
      text = "x = 1\n    x = '''a\nb'''\n"
      string = Span.new(byte_size("x = 1\n    x = "), byte_size("x = 1\n    x = '''a\nb'''"), 0)
      at = byte_size("x = 1\n")
      hl = assert_exact(text, [string], at, at, "\n")
      new_text = "x = 1\n\n    x = '''a\nb'''\n"

      for col <- 0..3, do: assert(Highlight.scope_at(hl, {2, col}, line_text(new_text)) == :code)
      assert Highlight.scope_at(hl, {2, 8}, line_text(new_text)) == :string
      assert [{"", _face}] = Highlight.styles_for_line(hl, 1, "", nil)
    end

    test "C: Enter between a statement and a block comment leaves the moved comment's lead as code" do
      text = "int a; /* block\n comment */ int b;\n"
      comment = Span.new(7, byte_size("int a; /* block\n comment */"), 1)
      hl = assert_exact(text, [comment], 6, 6, "\n")
      new_text = "int a;\n /* block\n comment */ int b;\n"

      assert Highlight.scope_at(hl, {1, 0}, line_text(new_text)) == :code
      assert Highlight.scope_at(hl, {1, 2}, line_text(new_text)) == :comment
      assert Highlight.scope_at(hl, {2, 3}, line_text(new_text)) == :comment
    end

    test "Elixir: Enter at column 0 above @moduledoc leaves the blank line and the moved indent unpainted" do
      text = ~s(defmodule A do\n  @moduledoc """\n  Docs\n  """\nend\n)
      open = byte_size("defmodule A do\n  @moduledoc ")
      doc = Span.new(open, byte_size(~s(defmodule A do\n  @moduledoc """\n  Docs\n  """)), 4)
      at = byte_size("defmodule A do\n")
      hl = assert_exact(text, [doc], at, at, "\n")
      new_text = ~s(defmodule A do\n\n  @moduledoc """\n  Docs\n  """\nend\n)

      assert Syntax.records(Highlight.syntax(hl), 1) == []
      assert Highlight.scope_at(hl, {2, 0}, line_text(new_text)) == :code
      assert Highlight.scope_at(hl, {2, 13}, line_text(new_text)) == :comment

      [{"  @moduledoc ", plain}, {~s("""), doc_face}] =
        Highlight.styles_for_line(hl, 2, ~s(  @moduledoc """), nil)

      assert plain.fg == nil
      assert doc_face.fg == 0x444444
    end

    test "J of a comment's last line with code leaves the joined code as code" do
      text = "int a; /* block\n  comment */\nint b;\n"
      comment = Span.new(7, byte_size("int a; /* block\n  comment */"), 1)

      keyword =
        Span.new(
          byte_size("int a; /* block\n  comment */\n"),
          byte_size("int a; /* block\n  comment */\nint"),
          2
        )

      p = byte_size("int a; /* block\n  comment */")
      hl = assert_exact(text, [comment, keyword], p, p + 1, " ")
      new_text = "int a; /* block\n  comment */ int b;\n"

      assert Highlight.scope_at(hl, {1, 12}, line_text(new_text)) == :code
      assert Highlight.scope_at(hl, {1, 4}, line_text(new_text)) == :comment
    end
  end

  # ── Tables ───────────────────────────────────────────────────────────

  # Line 0 "ab", line 1 holds a one-line string at columns 2 to 5 and opens a comment at column 7 that runs to
  # column 3 of line 3.
  @table_text "ab\nx \"s\" /* c\nmid\nend */ y\nz"
  @table_spans [Span.new(5, 8, 0), Span.new(10, 25, 1)]

  describe "a split distributes the line's records by column" do
    # {name, line, column, lines inserted between head and tail}
    @split_cases [
      {"before a one-line span", 1, 1, 0},
      {"inside a one-line span", 1, 3, 0},
      {"after a one-line span, before the comment", 1, 6, 0},
      {"inside the comment's first line", 1, 9, 0},
      {"inside the comment's middle line", 2, 1, 0},
      {"inside the comment's last line", 3, 2, 0},
      {"after the comment ends", 3, 6, 0},
      {"at column 0", 1, 0, 0},
      {"at the end of a line", 1, 12, 0},
      {"with two lines between, inside the comment", 1, 9, 2},
      {"with two lines between, before the string", 1, 1, 2}
    ]

    for {name, line, col, between} <- @split_cases do
      test name do
        p = Enum.at(line_starts(@table_text), unquote(line)) + unquote(col)
        inserted = "q\n" <> String.duplicate("r\n", unquote(between)) <> "w"
        assert_exact(@table_text, @table_spans, p, p, inserted)
        assert_exact(@table_text, @table_spans, p, p, "\n")
      end
    end
  end

  describe "a join appends the next line's records to the line's" do
    # {name, line, column on the line, column on the next line, inserted text}
    @join_cases [
      {"the line break alone, before the comment", 0, 2, 0, ""},
      {"the line break alone, inside the comment", 1, 12, 0, ""},
      {"the line break alone, inside the comment's middle", 2, 3, 0, ""},
      {"the line break after the comment ends", 3, 8, 0, ""},
      {"J: the line break and the next line's lead, with a space", 2, 3, 2, " "},
      {"from inside the one-line string to inside the next line", 1, 3, 1, ""},
      {"dd: a whole line from column 0", 2, 0, 0, ""}
    ]

    for {name, line, col, next_col, inserted} <- @join_cases do
      test name do
        starts = line_starts(@table_text)
        p = Enum.at(starts, unquote(line)) + unquote(col)
        q = Enum.at(starts, unquote(line) + 1) + unquote(next_col)
        assert_exact(@table_text, @table_spans, p, q, unquote(inserted))
      end
    end
  end

  # ── Properties ───────────────────────────────────────────────────────

  defp text_gen do
    line = list_of(member_of(["a", "#", " ", "/", "*", "\"", "-"]), max_length: 10)

    gen(all(lines <- list_of(map(line, &Enum.join/1), min_length: 2, max_length: 8)),
      do: Enum.join(lines, "\n")
    )
  end

  defp span_gen(size) do
    gen(
      all(
        start <- integer(0..size),
        len <- one_of([integer(0..4), integer(0..(size + 1))]),
        id <- integer(0..(length(@names) - 1)),
        pattern <- integer(0..2),
        layer <- integer(0..1)
      ),
      do: Span.new(start, min(start + len, size), id, pattern, layer)
    )
  end

  defp case_gen do
    gen all(
          text <- text_gen(),
          spans <- list_of(span_gen(byte_size(text)), max_length: 14),
          line <- integer(0..(length(String.split(text, "\n")) - 2)),
          col_seed <- integer(0..100),
          next_seed <- integer(0..100),
          between <- integer(0..2),
          inserted <- member_of(["", " ", "zz"])
        ) do
      {text, Enum.sort_by(spans, & &1.start_byte), line, col_seed, next_seed, between, inserted}
    end
  end

  property "a line split at any column answers and paints as the mapped spans" do
    check all(
            {text, spans, line, col_seed, _next, between, inserted} <- case_gen(),
            max_runs: 300
          ) do
      lines = String.split(text, "\n")
      col = rem(col_seed, byte_size(Enum.at(lines, line)) + 1)
      p = Enum.at(line_starts(text), line) + col

      assert_exact(
        text,
        spans,
        p,
        p,
        inserted <> "\n" <> String.duplicate("r\n", between) <> inserted
      )
    end
  end

  property "two lines joined at any columns answer and paint as the mapped spans" do
    check all(
            {text, spans, line, col_seed, next_seed, _between, inserted} <- case_gen(),
            max_runs: 300
          ) do
      lines = String.split(text, "\n")
      starts = line_starts(text)
      p = Enum.at(starts, line) + rem(col_seed, byte_size(Enum.at(lines, line)) + 1)
      q = Enum.at(starts, line + 1) + rem(next_seed, byte_size(Enum.at(lines, line + 1)) + 1)
      assert_exact(text, spans, p, q, inserted)
    end
  end
end
