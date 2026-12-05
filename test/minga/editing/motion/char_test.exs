defmodule Minga.Editing.Motion.CharTest do
  use ExUnit.Case, async: true
  use ExUnitProperties

  alias Minga.Buffer.Document
  alias Minga.Editing.Motion

  defp buf(text), do: Document.new(text)

  describe "find_char_forward/3" do
    test "finds character on current line" do
      b = buf("hello world")
      assert Motion.find_char_forward(b, {0, 0}, "o") == {0, 4}
    end

    test "returns original position when char not found" do
      b = buf("hello")
      assert Motion.find_char_forward(b, {0, 0}, "z") == {0, 0}
    end
  end

  describe "find_char_backward/3" do
    test "finds character backward on current line" do
      b = buf("hello world")
      assert Motion.find_char_backward(b, {0, 7}, "o") == {0, 4}
    end

    test "returns original position when char not found" do
      b = buf("hello")
      assert Motion.find_char_backward(b, {0, 4}, "z") == {0, 4}
    end
  end

  describe "till_char_forward/3" do
    test "moves to one before the char" do
      b = buf("hello world")
      assert Motion.till_char_forward(b, {0, 0}, "o") == {0, 3}
    end

    test "returns original position when char not found" do
      b = buf("hello")
      assert Motion.till_char_forward(b, {0, 0}, "z") == {0, 0}
    end
  end

  describe "till_char_backward/3" do
    test "moves to one after the char" do
      b = buf("hello world")
      assert Motion.till_char_backward(b, {0, 7}, "o") == {0, 5}
    end

    test "returns original position when char not found" do
      b = buf("hello")
      assert Motion.till_char_backward(b, {0, 4}, "z") == {0, 4}
    end
  end

  property "find and till select the requested occurrence before applying placement" do
    check all(
            middle <- list_of(member_of(["é", "a", "界", "🙂"]), max_length: 30),
            count <- integer(1..8),
            kind <- member_of([:initial, :repeat])
          ) do
      graphemes = ["界" | middle] ++ ["🙂"]
      offsets = Enum.scan([0 | Enum.map(graphemes, &byte_size/1)], &+/2)
      doc = buf(Enum.join(graphemes))
      last = length(graphemes) - 1

      targets =
        for {"é", index} <- Enum.with_index(graphemes), do: index

      for {find, till, origin, matches, step} <- [
            {:f, :t, 0, targets, -1},
            {:F, :T, last, Enum.reverse(targets), 1}
          ] do
        start = {0, Enum.at(offsets, origin)}

        till_matches =
          if kind == :repeat and count == 1 do
            Enum.reject(matches, &(&1 == origin - step))
          else
            matches
          end

        found =
          case Enum.at(matches, count - 1) do
            nil -> start
            target -> {0, Enum.at(offsets, target)}
          end

        stopped =
          case Enum.at(till_matches, count - 1) do
            nil -> start
            target -> {0, Enum.at(offsets, target + step)}
          end

        assert Motion.find_char(doc, start, find, "é", count, kind) == found
        assert Motion.find_char(doc, start, till, "é", count, kind) == stopped
      end
    end
  end

  describe "match_bracket/2" do
    test "returns original position when no parser match is available" do
      b = buf("(hello)")
      assert Motion.match_bracket(b, {0, 0}) == {0, 0}
    end
  end
end
