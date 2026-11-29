defmodule Minga.Buffer.DocumentChangeTest do
  use ExUnit.Case, async: true
  use ExUnitProperties

  alias Minga.Buffer.Document
  alias Minga.Buffer.DocumentChange
  alias Minga.Buffer.EditDelta
  alias Minga.Buffer.Position

  @limit 1_000_000

  defp change(old, new, limit \\ @limit),
    do: DocumentChange.describe(Document.new(old), Document.new(new), limit)

  # Applies the deltas in order to the old content by their byte ranges, as every consumer of deltas does.
  defp replay(old, deltas) when is_list(deltas), do: Enum.reduce(deltas, old, &apply_one/2)

  defp apply_one(%EditDelta{} = delta, text) do
    binary_part(text, 0, delta.start_byte) <>
      delta.inserted_text <>
      binary_part(text, delta.old_end_byte, byte_size(text) - delta.old_end_byte)
  end

  defp removed_text(text, %EditDelta{} = delta),
    do: binary_part(text, delta.start_byte, delta.old_end_byte - delta.start_byte)

  defp positions(%EditDelta{} = delta),
    do: {delta.start_position, delta.old_end_position, delta.new_end_position}

  describe "describe/3" do
    test "a change on one line is described exactly" do
      assert {:ok, [delta]} = change("one\ntwo\nthree", "one\ntwo!\nthree")

      assert {delta.start_byte, delta.old_end_byte, delta.new_end_byte} == {7, 7, 8}
      assert delta.inserted_text == "!"
      assert positions(delta) == {{1, 3}, {1, 3}, {1, 4}}
    end

    test "lines added and removed carry their line positions" do
      assert {:ok, [added]} = change("a\nb", "a\nx\ny\nb")
      assert positions(added) == {{1, 0}, {1, 0}, {3, 0}}

      assert {:ok, [removed]} = change("a\nx\ny\nb", "a\nb")
      assert positions(removed) == {{1, 0}, {3, 0}, {1, 0}}
    end

    test "changes in two places are two deltas, the later place first, and the lines between are in neither" do
      old = "alpha\nbeta\ngamma\ndelta\nomega"
      new = "Alpha\nbeta\ngamma\ndelta\nomegA!"
      assert {:ok, [last, first]} = change(old, new)

      assert positions(last) == {{4, 0}, {4, 5}, {4, 6}}
      assert positions(first) == {{0, 0}, {1, 0}, {1, 0}}
      assert first.inserted_text == "Alpha\n"
      assert replay(old, [last, first]) == new
    end

    test "lines added in one place and removed in another are each exact" do
      old = "a\nb\nc\nd\ne\nf"
      new = "a\nx\ny\nb\nc\nd\nf"
      assert {:ok, [removal, addition]} = change(old, new)

      # Line "e" goes with the line break before it, so the region is "d\ne" becoming "d".
      assert positions(removal) == {{3, 0}, {4, 1}, {3, 1}}
      assert positions(addition) == {{1, 0}, {1, 0}, {3, 0}}
      assert replay(old, [removal, addition]) == new
    end

    test "the range never splits a code point the two texts share in part" do
      # "é" and "è" share their first byte; "😀" and "😁" share their first three.
      for {old, new} <- [{"aéb", "aèb"}, {"x😀y", "x😁y"}, {"é", "èé"}, {"èé", "é"}, {"日本", "日本語"}] do
        assert {:ok, [delta]} = change(old, new)
        assert String.valid?(delta.inserted_text), "#{old} -> #{new}"
        removed = binary_part(old, delta.start_byte, delta.old_end_byte - delta.start_byte)
        assert String.valid?(removed), "#{old} -> #{new}"
        assert replay(old, [delta]) == new
      end
    end

    test "the same text is unchanged, and a change over the limit is too large" do
      assert change("same", "same") == :unchanged
      assert change("", "") == :unchanged
      assert change("a", "a" <> String.duplicate("x", 11), 10) == :too_large
      assert change("a" <> String.duplicate("x", 11), "a", 10) == :too_large
      assert {:ok, [_delta]} = change("a", "a" <> String.duplicate("x", 10), 10)
    end

    test "a pure insertion or removal of many lines is one exact delta, whatever its size" do
      lines = Enum.map_join(1..5_000, &"line #{&1}\n")

      assert {:ok, [added]} = change("top\nend", "top\n" <> lines <> "end")
      assert positions(added) == {{1, 0}, {1, 0}, {5_001, 0}}

      assert {:ok, [removed]} = change("top\n" <> lines <> "end", "top\nend")
      assert positions(removed) == {{1, 0}, {5_001, 0}, {1, 0}}
    end

    test "a range that needs splitting is described up to the line bound and too large past it" do
      alternate = fn count ->
        old = Enum.map_join(1..count, &"line #{&1}\n")

        new =
          Enum.map_join(1..count, fn n ->
            if rem(n, 2) == 1, do: "LINE #{n}\n", else: "line #{n}\n"
          end)

        {old, new}
      end

      # 127 lines on each side: every other line changed, 64 regions.
      {old, new} = alternate.(127)
      assert {:ok, deltas} = change(old, new)
      assert Enum.count(deltas) == 64
      assert replay(old, deltas) == new

      {old, new} = alternate.(131)
      assert change(old, new) == :too_large
      assert change(new, old) == :too_large
    end

    property "a change and its reverse are exact inverses, and agree on what is too large" do
      # Few distinct lines, so a line diff has many ways to pair them and could pair differently each way.
      line = StreamData.member_of(["end\n", "}\n", "\n", "a\n", "b\n", "do\n"])
      text = StreamData.map(StreamData.list_of(line, max_length: 40), &Enum.join/1)

      check all(one <- text, other <- text, max_runs: 500) do
        case {change(one, other), change(other, one)} do
          {:unchanged, :unchanged} ->
            assert one == other

          {{:ok, there}, {:ok, back}} ->
            assert replay(one, there) == other
            assert replay(other, back) == one

            # Region for region, what one direction removes the other inserts.
            assert Enum.map(there, &{removed_text(one, &1), &1.inserted_text}) ==
                     Enum.map(back, &{&1.inserted_text, removed_text(other, &1)})

          {:too_large, :too_large} ->
            :ok
        end
      end
    end

    property "replaying the deltas on the old text gives the new text, with positions that match their byte offsets" do
      text = StreamData.string([?a, ?b, ?\n, 0xE9, 0x65E5, 0x1F600], max_length: 30)

      check all(old <- text, new <- text, max_runs: 500) do
        case change(old, new) do
          :unchanged ->
            assert old == new

          :too_large ->
            flunk("a text this small is never too large")

          {:ok, deltas} ->
            assert replay(old, deltas) == new

            # Applied from the end to the start, so each delta names the same place in the old text.
            assert deltas == Enum.sort_by(deltas, & &1.start_byte, :desc)
            old_document = Document.new(old)

            Enum.reduce(deltas, old, fn delta, text ->
              assert String.valid?(delta.inserted_text)
              assert delta.new_end_byte == delta.start_byte + byte_size(delta.inserted_text)
              assert delta.start_position == Position.from_point(old_document, delta.start_byte)

              assert delta.old_end_position ==
                       Position.from_point(old_document, delta.old_end_byte)

              text = apply_one(delta, text)

              assert delta.new_end_position ==
                       Position.from_point(Document.new(text), delta.new_end_byte)

              text
            end)
        end
      end
    end
  end
end
