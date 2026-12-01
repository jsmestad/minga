defmodule Minga.Language.Highlight.InjectionRangeTest do
  use ExUnit.Case, async: true

  alias Minga.Language.Highlight.InjectionRange

  describe "new/3" do
    test "creates an injection range" do
      range = InjectionRange.new(100, 200, "javascript")
      assert range.start_byte == 100
      assert range.end_byte == 200
      assert range.language == "javascript"
    end
  end

  describe "language_at/2" do
    test "the innermost of nested ranges decides, in the parser's deepest-first order" do
      # A Markdown HTML block (depth 1) whose <style> holds CSS (depth 2): the parser sends the CSS range first.
      ranges = [InjectionRange.new(13, 32, "css"), InjectionRange.new(0, 48, "html")]

      assert InjectionRange.language_at(ranges, 14) == "css"
      assert InjectionRange.language_at(ranges, 2) == "html"
      assert InjectionRange.language_at(ranges, 60) == nil
    end

    test "a range holds its start byte and not its end byte" do
      ranges = [InjectionRange.new(10, 20, "javascript")]

      assert InjectionRange.language_at(ranges, 10) == "javascript"
      assert InjectionRange.language_at(ranges, 19) == "javascript"
      assert InjectionRange.language_at(ranges, 20) == nil
      assert InjectionRange.language_at([], 10) == nil
    end
  end

  describe "@enforce_keys" do
    test "requires all three fields" do
      assert_raise ArgumentError, fn ->
        struct!(InjectionRange, %{start_byte: 0, end_byte: 10})
      end
    end
  end
end
