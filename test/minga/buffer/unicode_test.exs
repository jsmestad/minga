defmodule Minga.Core.UnicodeTest do
  use ExUnit.Case, async: true
  use ExUnitProperties

  alias Minga.Core.Unicode

  doctest Unicode, only: [cluster_boundaries_between: 3, cluster_boundary?: 2]

  # ── Cluster boundaries ────────────────────────────────────────────────────

  describe "cluster_boundary?/2" do
    # Pieces that build every shape a window could cut: wide CJK, ZWJ sequences, regional indicators in runs of odd and
    # even length, combining marks, emoji modifiers, CR, LF and CRLF, lone continuation bytes, and ASCII, so the anchors
    # (line feeds and ASCII pairs) fall at every alignment. Lines reach past 256 and 4096 bytes.
    @pieces [
      "a",
      " ",
      "語",
      "e\u0301",
      "\u0301",
      "\u0300\u0301",
      "👨‍👩‍👧",
      "\u200D",
      "🇫",
      "🇷",
      "🇫🇷",
      "👍🏽",
      "\u{1F3FD}",
      "❤️",
      "\u1100\u1161\u11A8",
      "\r",
      "\n",
      "\r\n"
    ]

    defp text_gen(extra \\ []) do
      StreamData.bind(StreamData.integer(1..3), fn scale ->
        StreamData.list_of(
          StreamData.frequency([
            {6, StreamData.member_of(@pieces ++ extra)},
            {1, StreamData.map(StreamData.integer(1..(400 * scale)), &String.duplicate("🇩", &1))},
            {1,
             StreamData.map(StreamData.integer(1..(1_500 * scale)), &String.duplicate("語", &1))}
          ]),
          max_length: 40
        )
        |> StreamData.map(&Enum.join/1)
      end)
    end

    # Each point query segments its own region. Check every byte of short strings, then sample
    # true starts and arbitrary bytes in long strings instead of repeatedly segmenting the same
    # long run.
    property "matches whole-text grapheme starts and interior bytes in short and long text" do
      pick_gen = StreamData.list_of(StreamData.integer(0..100_000), length: 24)

      check all(
              text <- text_gen(),
              picks <- pick_gen,
              max_runs: 60
            ) do
        cuts =
          text
          |> String.graphemes()
          |> Enum.scan(0, &(byte_size(&1) + &2))
          |> then(&[0 | &1])

        assert Unicode.cluster_boundaries_between(text, 0, byte_size(text)) == cuts
        cut_set = MapSet.new(cuts)

        bytes = byte_size(text)

        offsets =
          if bytes <= 256 do
            0..bytes
          else
            Enum.concat([
              Enum.take_every(cuts, max(div(length(cuts), 12), 1)),
              [bytes | Enum.map(picks, &rem(&1, bytes + 1))]
            ])
          end

        for offset <- offsets do
          assert Unicode.cluster_boundary?(text, offset) == MapSet.member?(cut_set, offset),
                 "offset #{offset} of #{inspect(text, limit: 20)}"
        end
      end
    end

    property "boundaries from any offset through the end are exactly the whole-text boundaries there" do
      check all(text <- text_gen(), at <- StreamData.integer(0..100_000), max_runs: 60) do
        from = rem(at, byte_size(text) + 1)

        cuts =
          text
          |> String.graphemes()
          |> Enum.scan(0, &(byte_size(&1) + &2))
          |> then(&[0 | &1])
          |> Enum.filter(&(&1 >= from))

        assert Unicode.cluster_boundaries_between(text, from, byte_size(text)) == cuts
      end
    end

    test "a stray continuation byte does not erase the anchor after a line feed" do
      assert Unicode.cluster_boundaries_between(<<10, 0x80, 0x81>>, 1, 3) == [1, 3]
    end

    property "invalid UTF-8 boundaries keep anchors and do not cut before other continuation bytes" do
      check all(
              text <- text_gen([<<0xAA>>, <<0xE8, 0xAA>>, <<0xFF>>]),
              at <- StreamData.integer(0..100_000),
              max_runs: 60
            ) do
        from = rem(at, byte_size(text) + 1)

        for offset <- Unicode.cluster_boundaries_between(text, from, byte_size(text)) do
          assert offset == byte_size(text) or :binary.at(text, offset) not in 0x80..0xBF or
                   Unicode.cluster_anchor(text, offset) == offset
        end
      end
    end
  end

  # ── valid_utf8?/1 ─────────────────────────────────────────────────────────

  describe "valid_utf8?/1" do
    property "agrees with String.valid?/1 on arbitrary binaries" do
      check all(bytes <- StreamData.binary(max_length: 64)) do
        assert Unicode.valid_utf8?(bytes) == String.valid?(bytes)
      end
    end

    property "accepts every valid Unicode string" do
      check all(text <- StreamData.string(:utf8, max_length: 64)) do
        assert Unicode.valid_utf8?(text)
      end
    end

    property "agrees with String.valid?/1 on every byte prefix of valid text" do
      check all(
              text <- StreamData.string(:utf8, min_length: 1, max_length: 32),
              cut <- StreamData.integer(0..byte_size(text))
            ) do
        prefix = binary_part(text, 0, cut)
        assert Unicode.valid_utf8?(prefix) == String.valid?(prefix)
      end
    end

    property "agrees with String.valid?/1 on multibyte-shaped sequences" do
      check all(
              valid_prefix <- StreamData.string(:utf8, max_length: 8),
              lead <- StreamData.integer(0xC0..0xFF),
              continuations <- StreamData.list_of(StreamData.integer(0x80..0xBF), max_length: 4),
              valid_suffix <- StreamData.string(:utf8, max_length: 8)
            ) do
        bytes = valid_prefix <> :erlang.list_to_binary([lead | continuations]) <> valid_suffix
        assert Unicode.valid_utf8?(bytes) == String.valid?(bytes)
      end
    end

    property "agrees with String.valid?/1 on valid text spliced with raw bytes" do
      check all(
              parts <-
                StreamData.list_of(
                  StreamData.one_of([
                    StreamData.string(:utf8, max_length: 8),
                    StreamData.binary(max_length: 4)
                  ]),
                  max_length: 8
                )
            ) do
        bytes = IO.iodata_to_binary(parts)
        assert Unicode.valid_utf8?(bytes) == String.valid?(bytes)
      end
    end

    test "accepts well-formed text including noncharacters, unassigned code points, BOM, and NUL" do
      for text <- [
            "",
            "plain ascii",
            "café",
            "日本語",
            "🥨👩‍👩‍👧",
            <<0xEF, 0xB7, 0x90>>,
            <<0xEF, 0xBF, 0xBE>>,
            <<0xEF, 0xBF, 0xBF>>,
            <<0xF0, 0x9F, 0xBF, 0xBE>>,
            <<0xCD, 0xB8>>,
            <<0xEF, 0xBB, 0xBF, "text">>,
            <<0>>,
            <<"a", 0, "b">>,
            <<0xED, 0x9F, 0xBF>>,
            <<0xEE, 0x80, 0x80>>,
            <<0xF4, 0x8F, 0xBF, 0xBF>>
          ] do
        assert String.valid?(text), "fixture should be valid: #{inspect(text, base: :hex)}"
        assert Unicode.valid_utf8?(text), "rejected valid #{inspect(text, base: :hex)}"
      end
    end

    test "rejects overlongs, surrogates, out-of-range code points, stray continuations, and truncations" do
      for bytes <- [
            <<0xC0, 0x80>>,
            <<0xC1, 0xBF>>,
            <<0xE0, 0x80, 0x80>>,
            <<0xE0, 0x9F, 0xBF>>,
            <<0xF0, 0x80, 0x80, 0x80>>,
            <<0xF0, 0x8F, 0xBF, 0xBF>>,
            <<0xED, 0xA0, 0x80>>,
            <<0xED, 0xBF, 0xBF>>,
            <<0xF4, 0x90, 0x80, 0x80>>,
            <<0xF5, 0x80, 0x80, 0x80>>,
            <<0xFF>>,
            <<0x80>>,
            <<0xBF>>,
            <<"a", 0x80, "b">>,
            <<"a", 0xE4, 0xB8, "b">>,
            <<"abc", 0xE4, 0xB8>>,
            <<"abc", 0xF0, 0x9F, 0x98>>,
            <<0xC3>>
          ] do
        refute String.valid?(bytes), "fixture should be invalid: #{inspect(bytes, base: :hex)}"
        refute Unicode.valid_utf8?(bytes), "accepted invalid #{inspect(bytes, base: :hex)}"
      end
    end

    test "rejects an invalid byte after a large valid prefix" do
      prefix = String.duplicate("abc 日本 🥨\n", 50_000)

      assert Unicode.valid_utf8?(prefix)
      refute Unicode.valid_utf8?(prefix <> <<0xFF>>)
      refute Unicode.valid_utf8?(prefix <> <<0xF0, 0x9F, 0x98>>)
      refute Unicode.valid_utf8?(prefix <> <<0xED, 0xA0, 0x80>> <> prefix)
    end

    test "classifies byte-range prefixes of a large document like String.valid?/1" do
      text = String.duplicate("abc 日本 🥨\n", 50_000)
      size = byte_size(text)
      cuts = Enum.concat([0..40, div(size, 2)..(div(size, 2) + 40), (size - 40)..size])

      results =
        for cut <- cuts do
          prefix = binary_part(text, 0, cut)
          valid? = Unicode.valid_utf8?(prefix)
          assert valid? == String.valid?(prefix), "prefix of #{cut} bytes disagreed"
          valid?
        end

      assert true in results
      assert false in results
    end

    test "rejects non-binary input instead of accepting chardata" do
      for term <- [~c"abc", ["a", "b"], nil, 97] do
        assert_raise FunctionClauseError, fn -> Unicode.valid_utf8?(dynamic_term(term)) end
      end
    end
  end

  # ── graphemes_with_byte_offsets/1 ─────────────────────────────────────────

  describe "graphemes_with_byte_offsets/1" do
    test "ASCII text has byte offsets equal to grapheme indices" do
      {graphemes, offsets} = Unicode.graphemes_with_byte_offsets("hello")
      assert tuple_size(graphemes) == 5
      assert tuple_size(offsets) == 5

      for i <- 0..4 do
        assert elem(offsets, i) == i
      end
    end

    test "multi-byte characters have increasing byte offsets" do
      # "café" — é is 2 bytes (U+00E9)
      {graphemes, offsets} = Unicode.graphemes_with_byte_offsets("café")
      assert tuple_size(graphemes) == 4
      assert elem(graphemes, 0) == "c"
      assert elem(graphemes, 1) == "a"
      assert elem(graphemes, 2) == "f"
      assert elem(graphemes, 3) == "é"
      assert elem(offsets, 0) == 0
      assert elem(offsets, 1) == 1
      assert elem(offsets, 2) == 2
      assert elem(offsets, 3) == 3
      # "é" is 2 bytes, so total byte_size is 5
      assert byte_size("café") == 5
    end

    test "emoji (4-byte grapheme)" do
      {graphemes, offsets} = Unicode.graphemes_with_byte_offsets("a🥨b")
      assert tuple_size(graphemes) == 3
      assert elem(graphemes, 0) == "a"
      assert elem(graphemes, 1) == "🥨"
      assert elem(graphemes, 2) == "b"
      assert elem(offsets, 0) == 0
      assert elem(offsets, 1) == 1
      assert elem(offsets, 2) == 5
    end

    test "empty string returns empty tuples" do
      {graphemes, offsets} = Unicode.graphemes_with_byte_offsets("")
      assert tuple_size(graphemes) == 0
      assert tuple_size(offsets) == 0
    end

    test "mixed ASCII and multi-byte" do
      # "héllo" — é at index 1 is 2 bytes
      {_graphemes, offsets} = Unicode.graphemes_with_byte_offsets("héllo")
      assert elem(offsets, 0) == 0
      # h is 1 byte
      assert elem(offsets, 1) == 1
      # é is 2 bytes, so next starts at 3
      assert elem(offsets, 2) == 3
      assert elem(offsets, 3) == 4
      assert elem(offsets, 4) == 5
    end
  end

  # ── grapheme_index_to_byte_offset/3 ──────────────────────────────────────

  describe "grapheme_index_to_byte_offset/3" do
    test "ASCII: index equals byte offset" do
      {_, offsets} = Unicode.graphemes_with_byte_offsets("hello")
      assert Unicode.grapheme_index_to_byte_offset(offsets, 0, 5) == 0
      assert Unicode.grapheme_index_to_byte_offset(offsets, 4, 5) == 4
    end

    test "multi-byte: maps grapheme index to correct byte offset" do
      {_, offsets} = Unicode.graphemes_with_byte_offsets("a🥨b")
      assert Unicode.grapheme_index_to_byte_offset(offsets, 0, 6) == 0
      assert Unicode.grapheme_index_to_byte_offset(offsets, 1, 6) == 1
      assert Unicode.grapheme_index_to_byte_offset(offsets, 2, 6) == 5
    end

    test "past-end index clamps to text byte size" do
      {_, offsets} = Unicode.graphemes_with_byte_offsets("abc")
      assert Unicode.grapheme_index_to_byte_offset(offsets, 10, 3) == 3
    end
  end

  # ── byte_offset_to_grapheme_index/2 ──────────────────────────────────────

  describe "byte_offset_to_grapheme_index/2" do
    test "ASCII: byte offset equals grapheme index" do
      {_, offsets} = Unicode.graphemes_with_byte_offsets("hello")
      assert Unicode.byte_offset_to_grapheme_index(offsets, 0) == 0
      assert Unicode.byte_offset_to_grapheme_index(offsets, 4) == 4
    end

    test "multi-byte: maps byte offset to grapheme index" do
      {_, offsets} = Unicode.graphemes_with_byte_offsets("a🥨b")
      assert Unicode.byte_offset_to_grapheme_index(offsets, 0) == 0
      assert Unicode.byte_offset_to_grapheme_index(offsets, 1) == 1
      assert Unicode.byte_offset_to_grapheme_index(offsets, 5) == 2
    end

    test "mid-grapheme byte offset returns the grapheme it falls within" do
      # "a🥨b" — bytes 2,3,4 are inside the emoji (grapheme index 1)
      {_, offsets} = Unicode.graphemes_with_byte_offsets("a🥨b")
      assert Unicode.byte_offset_to_grapheme_index(offsets, 2) == 1
      assert Unicode.byte_offset_to_grapheme_index(offsets, 3) == 1
      assert Unicode.byte_offset_to_grapheme_index(offsets, 4) == 1
    end

    test "past-end byte offset returns last grapheme index" do
      {_, offsets} = Unicode.graphemes_with_byte_offsets("abc")
      assert Unicode.byte_offset_to_grapheme_index(offsets, 99) == 2
    end
  end

  # ── byte_offset_for/3 ────────────────────────────────────────────────────

  describe "byte_offset_for/3" do
    test "single line" do
      assert Unicode.byte_offset_for(["hello"], 0, 3) == 3
    end

    test "multi-line accounts for newline bytes" do
      assert Unicode.byte_offset_for(["hello", "world"], 1, 3) == 9
      # "hello" = 5 bytes + 1 newline = 6, then col 3 = offset 9
    end

    test "first line, first col" do
      assert Unicode.byte_offset_for(["abc", "def"], 0, 0) == 0
    end

    test "multi-byte lines" do
      # "café" is 5 bytes
      assert Unicode.byte_offset_for(["café", "xyz"], 1, 2) == 8
      # 5 + 1 (newline) + 2 = 8
    end
  end

  describe "position_at_byte_offset/2" do
    test "maps byte offsets across lines and multibyte graphemes" do
      lines = ["café", "a🥨b"]

      assert Unicode.position_at_byte_offset(lines, 0) == {0, 0}
      assert Unicode.position_at_byte_offset(lines, 3) == {0, 3}
      assert Unicode.position_at_byte_offset(lines, 6) == {1, 0}
      assert Unicode.position_at_byte_offset(lines, 7) == {1, 1}
      assert Unicode.position_at_byte_offset(lines, 11) == {1, 2}
    end

    test "clamps offsets past the document to the last line" do
      assert Unicode.position_at_byte_offset(["one", "two"], 99) == {1, 0}
      assert Unicode.position_at_byte_offset([], 0) == {0, 0}
    end
  end

  # ── last_grapheme_byte_offset/1 ──────────────────────────────────────────

  describe "last_grapheme_byte_offset/1" do
    test "empty string returns 0" do
      assert Unicode.last_grapheme_byte_offset("") == 0
    end

    test "single ASCII char returns 0" do
      assert Unicode.last_grapheme_byte_offset("a") == 0
    end

    test "ASCII string returns length - 1" do
      assert Unicode.last_grapheme_byte_offset("hello") == 4
    end

    test "trailing multi-byte char" do
      # "café" — é is 2 bytes (bytes 3-4), last grapheme starts at byte 3
      assert Unicode.last_grapheme_byte_offset("café") == 3
    end

    test "emoji at end" do
      # "hi🥨" — emoji starts at byte 2
      assert Unicode.last_grapheme_byte_offset("hi🥨") == 2
    end

    test "single emoji returns 0" do
      assert Unicode.last_grapheme_byte_offset("🥨") == 0
    end
  end

  # ── prev_grapheme_byte_offset/2 ──────────────────────────────────────────

  describe "prev_grapheme_byte_offset/2" do
    test "at position 0 returns 0" do
      assert Unicode.prev_grapheme_byte_offset("hello", 0) == 0
    end

    test "ASCII: previous is col - 1" do
      assert Unicode.prev_grapheme_byte_offset("hello", 3) == 2
    end

    test "after multi-byte char returns start of that char" do
      # "aé" — é starts at byte 1, is 2 bytes, so byte 3 is past it
      # prev of byte 3 should be byte 1
      assert Unicode.prev_grapheme_byte_offset("aéb", 3) == 1
    end

    test "after emoji returns start of emoji" do
      # "a🥨b" — emoji at byte 1, 4 bytes, b at byte 5
      assert Unicode.prev_grapheme_byte_offset("a🥨b", 5) == 1
    end
  end

  # ── next_grapheme_byte_offset/2 ──────────────────────────────────────────

  describe "next_grapheme_byte_offset/2" do
    test "ASCII: next is col + 1" do
      assert Unicode.next_grapheme_byte_offset("hello", 0) == 1
      assert Unicode.next_grapheme_byte_offset("hello", 3) == 4
    end

    test "on multi-byte char skips past it" do
      # "café" — é at byte 3, 2 bytes wide
      assert Unicode.next_grapheme_byte_offset("café", 3) == 5
    end

    test "on emoji skips 4 bytes" do
      # "a🥨b" — emoji at byte 1, 4 bytes
      assert Unicode.next_grapheme_byte_offset("a🥨b", 1) == 5
    end

    test "at last grapheme returns byte_size" do
      assert Unicode.next_grapheme_byte_offset("abc", 2) == 3
    end
  end

  # ── grapheme_at/2 ────────────────────────────────────────────────────────

  describe "grapheme_at/2" do
    test "ASCII character" do
      assert Unicode.grapheme_at("hello", 0) == "h"
      assert Unicode.grapheme_at("hello", 4) == "o"
    end

    test "multi-byte character" do
      assert Unicode.grapheme_at("café", 3) == "é"
    end

    test "emoji" do
      assert Unicode.grapheme_at("a🥨b", 1) == "🥨"
    end

    test "out of bounds returns nil" do
      assert Unicode.grapheme_at("hello", 5) == nil
      assert Unicode.grapheme_at("hello", 99) == nil
    end

    test "empty string returns nil" do
      assert Unicode.grapheme_at("", 0) == nil
    end
  end

  # ── clamp_to_grapheme_boundary/2 ─────────────────────────────────────────

  describe "clamp_to_grapheme_boundary/2" do
    test "on grapheme boundary returns same offset" do
      assert Unicode.clamp_to_grapheme_boundary("café", 0) == 0
      assert Unicode.clamp_to_grapheme_boundary("café", 3) == 3
    end

    test "mid-grapheme clamps to start of grapheme" do
      # "a🥨b" — bytes 2,3,4 are mid-emoji, should clamp to 1
      assert Unicode.clamp_to_grapheme_boundary("a🥨b", 2) == 1
      assert Unicode.clamp_to_grapheme_boundary("a🥨b", 3) == 1
      assert Unicode.clamp_to_grapheme_boundary("a🥨b", 4) == 1
    end

    test "at byte 0 returns 0" do
      assert Unicode.clamp_to_grapheme_boundary("hello", 0) == 0
    end

    test "past end of 2-byte char clamps correctly" do
      # "aé" — é starts at 1, is 2 bytes. Byte 2 is mid-é? No, byte 2 is past é.
      # Actually é = <<195, 169>>, so byte 1 = start, byte 2 = mid-grapheme
      assert Unicode.clamp_to_grapheme_boundary("aé", 2) == 1
    end
  end

  # ── grapheme_col/2 ───────────────────────────────────────────────────────

  describe "grapheme_col/2" do
    test "ASCII: byte col equals grapheme col" do
      assert Unicode.grapheme_col("hello", 0) == 0
      assert Unicode.grapheme_col("hello", 3) == 3
    end

    test "multi-byte: byte col maps to smaller grapheme col" do
      # "café" — byte 4 is grapheme 3 (é start)
      assert Unicode.grapheme_col("café", 3) == 3
      # Actually wait: c=0, a=1, f=2, é=3 (byte 3). grapheme_col counts graphemes before byte 3.
      # Bytes 0-2 contain c,a,f = 3 graphemes. So grapheme_col("café", 3) = 3. Correct.
    end

    test "after emoji" do
      # "a🥨b" — b is at byte 5, grapheme index 2
      assert Unicode.grapheme_col("a🥨b", 5) == 2
    end

    test "at 0 returns 0" do
      assert Unicode.grapheme_col("anything", 0) == 0
    end
  end

  # ── display_col/2 ───────────────────────────────────────────────────────

  describe "display_col/2" do
    test "ASCII: display col equals byte col equals grapheme col" do
      assert Unicode.display_col("hello", 0) == 0
      assert Unicode.display_col("hello", 3) == 3
      assert Unicode.display_col("hello", 5) == 5
    end

    test "CJK: each character contributes 2 display columns" do
      # "你好世界" — 3 bytes each, 2 display cols each
      assert Unicode.display_col("你好世界", 0) == 0
      assert Unicode.display_col("你好世界", 3) == 2
      assert Unicode.display_col("你好世界", 6) == 4
      assert Unicode.display_col("你好世界", 9) == 6
      assert Unicode.display_col("你好世界", 12) == 8
    end

    test "emoji: 2 display columns" do
      # "🎉" is 4 bytes, 2 display cols
      assert Unicode.display_col("🎉x", 0) == 0
      assert Unicode.display_col("🎉x", 4) == 2
      assert Unicode.display_col("🎉x", 5) == 3
    end

    test "combining mark: 0 additional display columns" do
      # "e\u0301" (é via combining acute) = 3 bytes total, 1 display col
      text = "e\u0301x"
      assert Unicode.display_col(text, 0) == 0
      # After the base grapheme "e\u0301" (3 bytes) → 1 display col
      assert Unicode.display_col(text, 3) == 1
      # After "x" (1 byte) → 2 display cols
      assert Unicode.display_col(text, 4) == 2
    end

    test "mixed ASCII and CJK" do
      # "hi你" — h(1 byte/1 col), i(1 byte/1 col), 你(3 bytes/2 cols)
      assert Unicode.display_col("hi你", 0) == 0
      assert Unicode.display_col("hi你", 1) == 1
      assert Unicode.display_col("hi你", 2) == 2
      assert Unicode.display_col("hi你", 5) == 4
    end

    test "at 0 always returns 0" do
      assert Unicode.display_col("anything", 0) == 0
      assert Unicode.display_col("你好", 0) == 0
    end

    test "pure ASCII: display_col matches grapheme_col for all positions" do
      text = "hello world"

      for byte_col <- 0..byte_size(text) do
        assert Unicode.display_col(text, byte_col) == Unicode.grapheme_col(text, byte_col),
               "Mismatch at byte_col=#{byte_col}"
      end
    end
  end

  describe "display_col_to_byte/2" do
    test "ASCII display columns map to byte boundaries" do
      assert Unicode.display_col_to_byte("hello", 0) == 0
      assert Unicode.display_col_to_byte("hello", 3) == 3
      assert Unicode.display_col_to_byte("hello", 5) == 5
    end

    test "wide grapheme trailing edge maps after the grapheme" do
      assert Unicode.display_col_to_byte("你好世界", 2) == byte_size("你")
      assert Unicode.display_col_to_byte("你好世界", 4) == byte_size("你好")
    end

    test "display column inside a wide grapheme maps to the grapheme start" do
      assert Unicode.display_col_to_byte("你好", 1) == 0
      assert Unicode.display_col_to_byte("a你b", 2) == byte_size("a")
    end

    test "past the end clamps to byte_size" do
      assert Unicode.display_col_to_byte("a你", 99) == byte_size("a你")
    end
  end

  # ── truncate_display_width/2 and pad_display_trailing/2 ──────────────────

  describe "display-width truncation helpers" do
    test "truncate_display_width respects wide grapheme widths" do
      assert Unicode.truncate_display_width("你好world", 5) == "你好w"
      assert Unicode.display_width(Unicode.truncate_display_width("你好world", 5)) == 5
    end

    test "truncate_display_width never splits a wide grapheme" do
      assert Unicode.truncate_display_width("你", 1) == ""
      assert Unicode.truncate_display_width("你a", 3) == "你a"
    end

    test "pad_display_trailing pads to the requested display width" do
      padded = Unicode.pad_display_trailing("你", 3)

      assert Unicode.display_width(padded) == 3
      assert padded == "你 "
    end

    test "pad_display_trailing truncates before padding" do
      padded = Unicode.pad_display_trailing("你好", 3)

      assert Unicode.display_width(padded) == 3
      assert padded == "你 "
    end
  end

  # ── byte_col_for_grapheme/2 ──────────────────────────────────────────────

  describe "byte_col_for_grapheme/2" do
    test "ASCII: grapheme col equals byte col" do
      assert Unicode.byte_col_for_grapheme("hello", 0) == 0
      assert Unicode.byte_col_for_grapheme("hello", 3) == 3
    end

    test "multi-byte: grapheme col maps to larger byte col" do
      # "a🥨b" — grapheme 2 (b) is at byte 5
      assert Unicode.byte_col_for_grapheme("a🥨b", 2) == 5
    end

    test "at 0 returns 0" do
      assert Unicode.byte_col_for_grapheme("anything", 0) == 0
    end
  end

  # ── Round-trip consistency ───────────────────────────────────────────────

  describe "round-trip consistency" do
    test "grapheme_index → byte_offset → grapheme_index" do
      text = "héllo🥨wörld"
      {_, offsets} = Unicode.graphemes_with_byte_offsets(text)

      for i <- 0..(tuple_size(offsets) - 1) do
        byte_off = Unicode.grapheme_index_to_byte_offset(offsets, i, byte_size(text))
        assert Unicode.byte_offset_to_grapheme_index(offsets, byte_off) == i
      end
    end

    test "grapheme_col and byte_col_for_grapheme are inverses" do
      text = "a🥨café🎉x"

      # Walk each grapheme and verify round-trip
      {graphemes, offsets} = Unicode.graphemes_with_byte_offsets(text)

      for i <- 0..(tuple_size(graphemes) - 1) do
        byte_col = elem(offsets, i)
        g_col = Unicode.grapheme_col(text, byte_col)

        assert Unicode.byte_col_for_grapheme(text, g_col) == byte_col,
               "round-trip failed for grapheme #{i} (#{elem(graphemes, i)}): " <>
                 "byte_col=#{byte_col} → g_col=#{g_col} → byte=#{Unicode.byte_col_for_grapheme(text, g_col)}"
      end
    end

    test "prev and next are inverses for all grapheme boundaries" do
      text = "a🥨é"
      {_, offsets} = Unicode.graphemes_with_byte_offsets(text)

      # For each grapheme after the first, prev(next_start) should give current start
      for i <- 1..(tuple_size(offsets) - 1) do
        current = elem(offsets, i)
        prev = Unicode.prev_grapheme_byte_offset(text, current)
        assert prev == elem(offsets, i - 1)
      end

      # For each grapheme before the last, next(current) should give next start
      for i <- 0..(tuple_size(offsets) - 2) do
        current = elem(offsets, i)
        next = Unicode.next_grapheme_byte_offset(text, current)
        assert next == elem(offsets, i + 1)
      end
    end
  end

  @spec dynamic_term(term()) :: term()
  defp dynamic_term(value), do: value
end
