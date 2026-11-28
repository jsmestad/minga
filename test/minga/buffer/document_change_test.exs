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

  # Applies a delta to the old content by its byte range, as every consumer of a delta does.
  defp replay(old, %EditDelta{} = delta) do
    binary_part(old, 0, delta.start_byte) <>
      delta.inserted_text <>
      binary_part(old, delta.old_end_byte, byte_size(old) - delta.old_end_byte)
  end

  describe "describe/3" do
    test "one changed place is described exactly" do
      assert {:ok, delta} = change("one\ntwo\nthree", "one\ntwo!\nthree")

      assert {delta.start_byte, delta.old_end_byte, delta.new_end_byte} == {7, 7, 8}
      assert delta.inserted_text == "!"
      assert delta.start_position == {1, 3}
      assert delta.old_end_position == {1, 3}
      assert delta.new_end_position == {1, 4}
    end

    test "lines added and removed carry their line positions" do
      assert {:ok, added} = change("a\nb", "a\nx\ny\nb")

      assert {added.start_position, added.old_end_position, added.new_end_position} ==
               {{1, 0}, {1, 0}, {3, 0}}

      assert {:ok, removed} = change("a\nx\ny\nb", "a\nb")

      assert {removed.start_position, removed.old_end_position, removed.new_end_position} ==
               {{1, 0}, {3, 0}, {1, 0}}
    end

    test "changes in two places become one delta that spans them" do
      old = "alpha\nbeta\ngamma"
      assert {:ok, delta} = change(old, "Alpha\nbeta\ngammA")

      assert delta.start_byte == 0
      assert delta.old_end_byte == byte_size(old)
      assert replay(old, delta) == "Alpha\nbeta\ngammA"
    end

    test "the range never splits a code point the two texts share in part" do
      # "é" and "è" share their first byte; "😀" and "😁" share their first three.
      for {old, new} <- [{"aéb", "aèb"}, {"x😀y", "x😁y"}, {"é", "èé"}, {"èé", "é"}, {"日本", "日本語"}] do
        assert {:ok, delta} = change(old, new)
        assert String.valid?(delta.inserted_text), "#{old} -> #{new}"

        assert String.valid?(
                 binary_part(old, delta.start_byte, delta.old_end_byte - delta.start_byte)
               )

        assert replay(old, delta) == new
      end
    end

    test "the same text is unchanged, and a change over the limit is too large" do
      assert change("same", "same") == :unchanged
      assert change("", "") == :unchanged
      assert change("a", "a" <> String.duplicate("x", 11), 10) == :too_large
      assert change("a" <> String.duplicate("x", 11), "a", 10) == :too_large
      assert {:ok, _delta} = change("a", "a" <> String.duplicate("x", 10), 10)
    end

    property "replaying the delta on the old text gives the new text, with positions that match its byte offsets" do
      text = StreamData.string([?a, ?b, ?\n, 0xE9, 0x65E5, 0x1F600], max_length: 24)

      check all(old <- text, new <- text, max_runs: 500) do
        case change(old, new) do
          :unchanged ->
            assert old == new

          {:ok, delta} ->
            assert replay(old, delta) == new
            assert String.valid?(delta.inserted_text)
            assert delta.new_end_byte == delta.start_byte + byte_size(delta.inserted_text)

            old_document = Document.new(old)
            assert delta.start_position == Position.from_point(old_document, delta.start_byte)
            assert delta.old_end_position == Position.from_point(old_document, delta.old_end_byte)

            assert delta.new_end_position ==
                     Position.from_point(Document.new(new), delta.new_end_byte)
        end
      end
    end
  end
end
