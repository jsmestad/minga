defmodule Minga.Editing.TextObjectPropertyTest do
  @moduledoc """
  Property-based tests for text objects.

  Verifies that successful text object ranges are within buffer bounds,
  start <= end, and inner ranges are subsets of around ranges.
  """

  use ExUnit.Case, async: true
  use ExUnitProperties

  alias Minga.Buffer.Document
  alias Minga.Editing.TextObject

  import Minga.Test.Generators

  defp assert_range_in_bounds({{sl, sc}, {el, ec}}, content)
       when is_integer(sl) and is_integer(sc) and is_integer(el) and is_integer(ec) and
              is_binary(content) do
    lines = String.split(content, "\n")
    line_count = Enum.count(lines)

    assert sl >= 0, "start line #{sl} is negative"
    assert sl < line_count, "start line #{sl} >= line_count #{line_count}"
    assert sc >= 0, "start col #{sc} is negative"

    assert sc <= byte_size(Enum.at(lines, sl, "")),
           "start col #{sc} > line length #{byte_size(Enum.at(lines, sl, ""))}"

    assert el >= 0, "end line #{el} is negative"
    assert el < line_count, "end line #{el} >= line_count #{line_count}"
    assert ec >= 0, "end col #{ec} is negative"

    assert ec <= byte_size(Enum.at(lines, el, "")),
           "end col #{ec} > line length #{byte_size(Enum.at(lines, el, ""))}"
  end

  defp assert_start_before_end({start_pos, end_pos}) do
    {sl, sc} = start_pos
    {el, ec} = end_pos

    assert {sl, sc} <= {el, ec},
           "start #{inspect(start_pos)} > end #{inspect(end_pos)}"
  end

  defp assert_inner_within_around(inner_range, around_range) do
    {inner_start, inner_end} = inner_range
    {around_start, around_end} = around_range

    assert inner_start >= around_start,
           "inner start #{inspect(inner_start)} < around start #{inspect(around_start)}"

    assert inner_end <= around_end,
           "inner end #{inspect(inner_end)} > around end #{inspect(around_end)}"
  end

  # ── Word text objects ──────────────────────────────────────────────────

  property "inner_word range is within buffer bounds and start <= end" do
    check all({content, pos} <- content_and_position(), max_runs: 200) do
      doc = Document.new(content)
      range = TextObject.inner_word(doc, pos)
      assert_range_in_bounds(range, content)
      assert_start_before_end(range)
    end
  end

  property "a_word resolves valid ranges containing inner_word exactly when a target exists" do
    check all({content, pos} <- content_and_position(), max_runs: 400) do
      doc = Document.new(content)
      around = TextObject.a_word(doc, pos)

      if around_word_available?(content, pos) do
        assert_range_in_bounds(around, content)
        assert_start_before_end(around)
        assert_inner_within_around(TextObject.inner_word(doc, pos), around)
      else
        assert around == nil
      end
    end
  end

  # This generator supplies printable ASCII rows and includes the EOL caret
  # position. The caret on a nonempty row denotes its final character for aw.
  defp around_word_available?(content, {line, col}) do
    [row | later] = content |> String.split("\n") |> Enum.drop(line)
    first = min(col, max(byte_size(row) - 1, 0))
    remaining = binary_part(row, first, byte_size(row) - first)

    String.trim(remaining, " ") != "" or
      Enum.any?(later, fn text -> text == "" or String.trim(text, " ") != "" end)
  end

  property "blank-origin aw refuses exactly until a following word or empty row becomes available" do
    check all(
            prefix <- member_of(["", "word"]),
            blanks <- string([?\s, ?\t], min_length: 1, max_length: 10),
            later <- list_of(string([?\s, ?\t], min_length: 1, max_length: 10), max_length: 5),
            col <- integer(0..byte_size(blanks)),
            separator <- member_of(["\n", "\r\n"])
          ) do
      for {row, start, cursor} <- [
            {"", 0, 0},
            {prefix <> blanks, byte_size(prefix), byte_size(prefix) + col}
          ] do
        content = Enum.join([row | later], separator)

        {last, last_size} =
          Enum.reduce(later, {0, byte_size(row)}, fn text, {index, _size} ->
            {index + 1, byte_size(text)}
          end)

        pos = {0, cursor}

        assert TextObject.a_word(Document.new(content), pos) == nil

        assert TextObject.a_word(Document.new(content <> separator), pos) ==
                 {{0, start}, {last, last_size}}

        assert TextObject.a_word(Document.new(content <> separator <> "word"), pos) ==
                 {{0, start}, {last + 1, 3}}
      end
    end
  end

  # ── Quote text objects ─────────────────────────────────────────────────

  # Generate alphanumeric strings that won't contain delimiter characters
  defp safe_text(max_len \\ 20) do
    gen all(
          len <- integer(0..max_len),
          chars <-
            list_of(member_of(Enum.to_list(?a..?z) ++ Enum.to_list(?0..?9) ++ [?_, ?\s]),
              length: len
            )
        ) do
      List.to_string(chars)
    end
  end

  defp safe_text_nonempty(max_len \\ 20) do
    gen all(
          len <- integer(1..max_len),
          chars <-
            list_of(member_of(Enum.to_list(?a..?z) ++ Enum.to_list(?0..?9) ++ [?_, ?\s]),
              length: len
            )
        ) do
      List.to_string(chars)
    end
  end

  property "inner_quotes range is within buffer bounds when cursor is inside quotes" do
    check all(
            before <- safe_text(),
            inside <- safe_text_nonempty(),
            after_text <- safe_text()
          ) do
      content = "#{before}\"#{inside}\"#{after_text}"
      doc = Document.new(content)
      col = byte_size(before) + 1
      pos = {0, col}

      range = TextObject.inner_quotes(doc, pos, "\"")
      assert_range_in_bounds(range, content)
      assert_start_before_end(range)
    end
  end

  property "inner_quotes is within a_quotes when cursor is inside quotes" do
    check all(
            before <- safe_text(),
            inside <- safe_text_nonempty(),
            after_text <- safe_text()
          ) do
      content = "#{before}'#{inside}'#{after_text}"
      doc = Document.new(content)
      col = byte_size(before) + 1
      pos = {0, col}

      inner = TextObject.inner_quotes(doc, pos, "'")
      around = TextObject.a_quotes(doc, pos, "'")
      assert_inner_within_around(inner, around)
    end
  end

  # ── Paren text objects ─────────────────────────────────────────────────

  property "inner_parens range is within buffer bounds when cursor is inside parens" do
    check all(
            before <- safe_text(),
            inside <- safe_text_nonempty(),
            after_text <- safe_text()
          ) do
      content = "#{before}(#{inside})#{after_text}"
      doc = Document.new(content)
      col = byte_size(before) + 1
      pos = {0, col}

      range = TextObject.inner_parens(doc, pos, "(", ")")
      assert_range_in_bounds(range, content)
      assert_start_before_end(range)
    end
  end

  property "inner_parens is within a_parens when cursor is inside parens" do
    check all(
            before <- safe_text(),
            inside <- safe_text_nonempty(),
            after_text <- safe_text()
          ) do
      content = "#{before}[#{inside}]#{after_text}"
      doc = Document.new(content)
      col = byte_size(before) + 1
      pos = {0, col}

      inner = TextObject.inner_parens(doc, pos, "[", "]")
      around = TextObject.a_parens(doc, pos, "[", "]")
      assert_inner_within_around(inner, around)
    end
  end
end
