defmodule Minga.LSP.SemanticTokensTest do
  use ExUnit.Case, async: true

  alias Minga.Language.Highlight.LineSpans
  alias Minga.LSP.SemanticTokens

  @token_types ["namespace", "type", "variable", "parameter", "function"]
  @token_modifiers ["declaration", "readonly", "deprecated"]

  describe "decode/3" do
    test "decodes a single token" do
      # Line 0, char 5, length 3, type "variable" (idx 2), no modifiers
      data = [0, 5, 3, 2, 0]
      [token] = SemanticTokens.decode(data, @token_types, @token_modifiers)

      assert token.line == 0
      assert token.start_char == 5
      assert token.length == 3
      assert token.type == "variable"
      assert token.modifiers == []
    end

    test "decodes delta-encoded positions" do
      data = [
        # Token 1: line 0, char 5, len 3, type variable
        0,
        5,
        3,
        2,
        0,
        # Token 2: same line, char 10 (delta 5 from char 5), len 4, type function
        0,
        5,
        4,
        4,
        0,
        # Token 3: next line (delta 1), char 2, len 6, type type
        1,
        2,
        6,
        1,
        0
      ]

      tokens = SemanticTokens.decode(data, @token_types, @token_modifiers)
      assert Enum.count(tokens) == 3

      [t1, t2, t3] = tokens
      assert {t1.line, t1.start_char} == {0, 5}
      assert {t2.line, t2.start_char} == {0, 10}
      assert {t3.line, t3.start_char} == {1, 2}
    end

    test "delta start resets on new line" do
      data = [
        # Line 0, char 10
        0,
        10,
        3,
        0,
        0,
        # Line 2 (delta 2), char 5 (absolute, not relative to 10)
        2,
        5,
        3,
        0,
        0
      ]

      tokens = SemanticTokens.decode(data, @token_types, @token_modifiers)
      [t1, t2] = tokens
      assert {t1.line, t1.start_char} == {0, 10}
      assert {t2.line, t2.start_char} == {2, 5}
    end

    test "decodes modifier bitmask" do
      # Modifiers: declaration (bit 0) + deprecated (bit 2) = 0b101 = 5
      data = [0, 0, 3, 2, 5]
      [token] = SemanticTokens.decode(data, @token_types, @token_modifiers)

      assert token.modifiers == ["declaration", "deprecated"]
    end

    test "retains legend order and ignores modifier bits beyond the legend" do
      data = [0, 0, 3, 0, 0b10101, 0, 4, 3, 0, 0b10000]
      [known, unknown] = SemanticTokens.decode(data, @token_types, ["z", "a", "m"])

      assert known.modifiers == ["z", "m"]
      assert unknown.modifiers == []
    end

    test "handles unknown type index gracefully" do
      data = [0, 0, 3, 99, 0]
      [token] = SemanticTokens.decode(data, @token_types, @token_modifiers)

      assert token.type == "unknown"
    end

    test "empty data returns empty list" do
      assert SemanticTokens.decode([], @token_types, @token_modifiers) == []
    end

    test "incomplete group is ignored" do
      # Only 3 integers, not a complete group of 5
      data = [0, 5, 3]
      assert SemanticTokens.decode(data, @token_types, @token_modifiers) == []
    end
  end

  describe "pack/2 and line_spans/4" do
    # Converts relative token data for `text` and returns each line's records as {start_col, end_col, name}.
    defp convert(data, text, encoding, names \\ {}) do
      tokens = SemanticTokens.decode(data, @token_types, @token_modifiers)
      {names, packed} = SemanticTokens.pack(tokens, names)
      lines = text |> String.split("\n") |> List.to_tuple()
      line_at = fn index -> if index < tuple_size(lines), do: elem(lines, index) end

      packed
      |> SemanticTokens.line_spans(tuple_size(lines), line_at, encoding)
      |> LineSpans.unpack()
      |> Tuple.to_list()
      |> Enum.map(fn line ->
        for record <- LineSpans.records(line) do
          assert {record.layer, record.pattern_index, record.width} ==
                   {SemanticTokens.layer(), 0, record.end_col - record.start_col}

          refute record.continued_above or record.continues_below
          {record.start_col, record.end_col, elem(names, record.capture_id)}
        end
      end)
    end

    # {name, text, encoding, data, records per line}
    @cases [
      {"an ASCII token keeps its columns", "def foo bar", :utf16, [0, 4, 3, 2, 0],
       [[{4, 7, "@lsp.type.variable"}]]},
      {"a token with modifiers is one record with a composite name", "hello_world", :utf8,
       [0, 0, 5, 4, 4], [[{0, 5, "@lsp.type.function+deprecated"}]]},
      {"relative lines and columns place tokens on their lines", "first\nsecond\n    call(x)",
       :utf16, [0, 0, 3, 2, 0, 2, 4, 4, 4, 0, 0, 5, 1, 3, 0],
       [
         [{0, 3, "@lsp.type.variable"}],
         [],
         [{4, 8, "@lsp.type.function"}, {9, 10, "@lsp.type.parameter"}]
       ]},
      {"UTF-16 columns over a two-byte character", "café", :utf16, [0, 3, 1, 2, 0],
       [[{3, 5, "@lsp.type.variable"}]]},
      {"UTF-16 columns over an astral character count two units", "a😀b", :utf16,
       [0, 1, 2, 2, 0, 0, 2, 1, 2, 0],
       [[{1, 5, "@lsp.type.variable"}, {5, 6, "@lsp.type.variable"}]]},
      {"a UTF-16 column inside a surrogate pair walks to the line's end, so the token is empty",
       "a😀b", :utf16, [0, 2, 1, 2, 0], [[{6, 6, "@lsp.type.variable"}]]},
      {"UTF-32 columns count characters", "a😀b", :utf32, [0, 1, 1, 2, 0],
       [[{1, 5, "@lsp.type.variable"}]]},
      {"a token past its line's end is clipped to the line, in every encoding", "ab\ncd", :utf8,
       [0, 1, 9, 2, 0, 1, 5, 1, 2, 0],
       [[{1, 2, "@lsp.type.variable"}], [{2, 2, "@lsp.type.variable"}]]},
      {"a UTF-16 token past its line's end is clipped too", "é\nx", :utf16, [0, 0, 7, 2, 0],
       [[{0, 2, "@lsp.type.variable"}], []]},
      {"a token on a line past the text is dropped", "ab", :utf16, [0, 0, 1, 2, 0, 3, 0, 1, 2, 0],
       [[{0, 1, "@lsp.type.variable"}]]},
      {"an empty result has no record on any line", "ab\ncd", :utf16, [], [[], []]},
      {"overlapping tokens are kept in start order, equal starts in token order", "abcdef",
       :utf16, [0, 2, 3, 4, 0, 0, 0, 2, 2, 0, 0, 0, 1, 3, 0],
       [
         [
           {2, 5, "@lsp.type.function"},
           {2, 4, "@lsp.type.variable"},
           {2, 3, "@lsp.type.parameter"}
         ]
       ]},
      {"an unknown type and unknown modifier bits", "abc", :utf16, [0, 0, 3, 9, 0b11000],
       [[{0, 3, "@lsp.type.unknown"}]]}
    ]

    for {name, text, encoding, data, expected} <- @cases do
      test name do
        assert convert(unquote(data), unquote(text), unquote(encoding)) ==
                 unquote(Macro.escape(expected))
      end
    end

    test "text that is not valid UTF-8 counts one column per byte instead of failing" do
      assert convert([0, 1, 2, 2, 0], <<"a", 0xFF, "bc">>, :utf16) ==
               [[{1, 3, "@lsp.type.variable"}]]
    end

    test "a name keeps its id and new names are added at the end, so unchanged lines keep their bytes" do
      tokens =
        SemanticTokens.decode([0, 0, 1, 2, 0, 1, 0, 1, 4, 0], @token_types, @token_modifiers)

      {names, packed} = SemanticTokens.pack(tokens, {"@lsp.type.function"})

      assert names == {"@lsp.type.function", "@lsp.type.variable"}
      assert <<0::32, 0::32, 1::32, 1::16, 1::32, 0::32, 1::32, 0::16>> == packed

      {same, _packed} = SemanticTokens.pack(tokens, names)
      assert same == names
    end
  end

  describe "line_spans/4 columns" do
    use ExUnitProperties

    # An independent UTF-16 conversion: the UTF-8 length of the first `units` code units, the line's end past it, and
    # the line's end for a column inside a surrogate pair.
    defp utf16_byte(text, units) do
      utf16 = :unicode.characters_to_binary(text, :utf8, :utf16)
      prefix = binary_part(utf16, 0, min(2 * units, byte_size(utf16)))

      case :unicode.characters_to_binary(prefix, :utf16, :utf8) do
        bytes when is_binary(bytes) -> byte_size(bytes)
        {:incomplete, _bytes, _rest} -> byte_size(text)
      end
    end

    property "every token becomes the bytes of its UTF-16 columns, clipped to its line" do
      line = map(list_of(member_of(["a", "é", "€", "😀", " "]), max_length: 10), &Enum.join/1)

      check all(
              lines <- list_of(line, min_length: 1, max_length: 5),
              tokens <-
                list_of(tuple({integer(0..6), integer(0..14), integer(0..14)}), max_length: 12)
            ) do
        text = Enum.join(lines, "\n")

        absolute =
          tokens
          |> Enum.map(fn {line, start, length} -> {line, start, length} end)
          |> Enum.sort_by(fn {line, start, _length} -> {line, start} end)

        {data, _prev} =
          Enum.flat_map_reduce(absolute, {0, 0}, fn {line, start, length},
                                                    {prev_line, prev_start} ->
            delta_start = if line == prev_line, do: start - prev_start, else: start
            {[line - prev_line, delta_start, length, 2, 0], {line, start}}
          end)

        expected =
          lines
          |> Enum.with_index()
          |> Enum.map(fn {text, index} ->
            for {^index, start, length} <- absolute do
              start_col = utf16_byte(text, start)
              {start_col, max(utf16_byte(text, start + length), start_col), "@lsp.type.variable"}
            end
            |> Enum.sort_by(&elem(&1, 0))
          end)

        assert convert(data, text, :utf16) == expected
      end
    end
  end

  describe "extract_legend/1" do
    test "extracts legend from server capabilities" do
      caps = %{
        "semanticTokensProvider" => %{
          "legend" => %{
            "tokenTypes" => ["namespace", "type"],
            "tokenModifiers" => ["declaration"]
          },
          "full" => true
        }
      }

      assert {["namespace", "type"], ["declaration"]} = SemanticTokens.extract_legend(caps)
    end

    test "returns :not_supported when no semantic tokens" do
      assert :not_supported == SemanticTokens.extract_legend(%{})
    end

    test "returns :not_supported when legend is incomplete" do
      caps = %{
        "semanticTokensProvider" => %{
          "legend" => %{"tokenTypes" => ["namespace"]}
        }
      }

      assert :not_supported == SemanticTokens.extract_legend(caps)
    end
  end

  describe "capture_name/1 and modifier_capture_name/1" do
    test "formats type capture names" do
      assert SemanticTokens.capture_name("variable") == "@lsp.type.variable"
      assert SemanticTokens.capture_name("function") == "@lsp.type.function"
    end

    test "formats modifier capture names" do
      assert SemanticTokens.modifier_capture_name("readonly") == "@lsp.mod.readonly"
      assert SemanticTokens.modifier_capture_name("deprecated") == "@lsp.mod.deprecated"
    end
  end
end
