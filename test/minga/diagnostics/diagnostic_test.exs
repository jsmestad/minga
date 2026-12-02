defmodule Minga.Diagnostics.DiagnosticTest do
  use ExUnit.Case, async: true

  alias Minga.Diagnostics.Diagnostic

  defp make_diag(opts \\ []) do
    %Diagnostic{
      range: Keyword.get(opts, :range, %{start_line: 0, start_col: 0, end_line: 0, end_col: 5}),
      severity: Keyword.get(opts, :severity, :error),
      message: Keyword.get(opts, :message, "something went wrong"),
      source: Keyword.get(opts, :source, "test"),
      code: Keyword.get(opts, :code, nil),
      encoding: Keyword.get(opts, :encoding, :utf8)
    }
  end

  describe "covers?/3" do
    test "covers positions inside the range on the hovered line, end exclusive" do
      diag = make_diag(range: %{start_line: 0, start_col: 6, end_line: 0, end_col: 11})
      line = "hello world"

      for {col, expected} <- [{0, false}, {5, false}, {6, true}, {10, true}, {11, false}] do
        assert Diagnostic.covers?(diag, {0, col}, line) == expected
      end

      refute Diagnostic.covers?(diag, {1, 6}, line)
    end

    test "a multi-line range covers its interior lines and stops at its end column" do
      diag = make_diag(range: %{start_line: 1, start_col: 4, end_line: 3, end_col: 2})

      refute Diagnostic.covers?(diag, {1, 3}, "    body")
      assert Diagnostic.covers?(diag, {1, 4}, "    body")
      assert Diagnostic.covers?(diag, {2, 0}, "middle")
      assert Diagnostic.covers?(diag, {3, 1}, "end")
      refute Diagnostic.covers?(diag, {3, 2}, "end")
    end

    test "an empty range covers only its own position" do
      diag = make_diag(range: %{start_line: 0, start_col: 3, end_line: 0, end_col: 3})

      assert Diagnostic.covers?(diag, {0, 3}, "abcdef")
      refute Diagnostic.covers?(diag, {0, 4}, "abcdef")
    end

    test "columns convert from the diagnostic's encoding using the line text" do
      # "🙂" is 2 UTF-16 units and 4 bytes, so UTF-16 column 2 is byte 4.
      diag =
        make_diag(
          range: %{start_line: 0, start_col: 2, end_line: 0, end_col: 5},
          encoding: :utf16
        )

      refute Diagnostic.covers?(diag, {0, 0}, "🙂abc")
      assert Diagnostic.covers?(diag, {0, 4}, "🙂abc")
      refute Diagnostic.covers?(diag, {0, 7}, "🙂abc")
    end
  end

  describe "compare_severity/2" do
    test "error is more severe than warning" do
      assert Diagnostic.compare_severity(:error, :warning) == :lt
    end

    test "warning is more severe than info" do
      assert Diagnostic.compare_severity(:warning, :info) == :lt
    end

    test "info is more severe than hint" do
      assert Diagnostic.compare_severity(:info, :hint) == :lt
    end

    test "equal severities return :eq" do
      assert Diagnostic.compare_severity(:error, :error) == :eq
      assert Diagnostic.compare_severity(:hint, :hint) == :eq
    end

    test "less severe returns :gt" do
      assert Diagnostic.compare_severity(:hint, :error) == :gt
      assert Diagnostic.compare_severity(:info, :warning) == :gt
    end
  end

  describe "position conversion" do
    test "defaults to UTF-8 byte columns" do
      diag = make_diag(range: %{start_line: 0, start_col: 19, end_line: 0, end_col: 32})

      assert diag.encoding == :utf8
      assert Diagnostic.start_position(diag, "\"héllo wörld\" <> undefined_var") == {0, 19}
      assert Diagnostic.end_position(diag, "\"héllo wörld\" <> undefined_var") == {0, 32}
    end

    test "converts UTF-16 offsets to byte columns" do
      diag =
        make_diag(
          range: %{start_line: 0, start_col: 17, end_line: 0, end_col: 30},
          encoding: :utf16
        )

      assert Diagnostic.start_position(diag, "\"héllo wörld\" <> undefined_var") == {0, 19}
      assert Diagnostic.end_position(diag, "\"héllo wörld\" <> undefined_var") == {0, 32}
    end
  end

  describe "more_severe/2" do
    test "returns the more severe of two severities" do
      assert Diagnostic.more_severe(:warning, :error) == :error
      assert Diagnostic.more_severe(:error, :warning) == :error
      assert Diagnostic.more_severe(:info, :hint) == :info
    end

    test "returns either when equal" do
      assert Diagnostic.more_severe(:error, :error) == :error
    end
  end

  describe "sort/1" do
    test "sorts by line number" do
      d1 = make_diag(range: %{start_line: 5, start_col: 0, end_line: 5, end_col: 1})
      d2 = make_diag(range: %{start_line: 1, start_col: 0, end_line: 1, end_col: 1})
      d3 = make_diag(range: %{start_line: 10, start_col: 0, end_line: 10, end_col: 1})

      assert Diagnostic.sort([d1, d2, d3]) == [d2, d1, d3]
    end

    test "sorts by column within same line" do
      d1 = make_diag(range: %{start_line: 1, start_col: 10, end_line: 1, end_col: 15})
      d2 = make_diag(range: %{start_line: 1, start_col: 2, end_line: 1, end_col: 5})

      assert Diagnostic.sort([d1, d2]) == [d2, d1]
    end

    test "sorts by severity within same position (most severe first)" do
      d1 =
        make_diag(
          severity: :warning,
          range: %{start_line: 1, start_col: 0, end_line: 1, end_col: 1}
        )

      d2 =
        make_diag(
          severity: :error,
          range: %{start_line: 1, start_col: 0, end_line: 1, end_col: 1}
        )

      assert Diagnostic.sort([d1, d2]) == [d2, d1]
    end

    test "empty list returns empty" do
      assert Diagnostic.sort([]) == []
    end

    test "single element returns as-is" do
      d = make_diag()
      assert Diagnostic.sort([d]) == [d]
    end
  end
end
