defmodule Minga.Editing.CommentTest do
  @moduledoc "Tests for pure comment toggling logic."

  use ExUnit.Case, async: true

  alias Minga.Editing.Comment

  # ── comment_prefix/1 ───────────────────────────────────────────────────────

  describe "comment_prefix/1" do
    test "returns the token when given a string" do
      assert Comment.comment_prefix("// ") == "// "
      assert Comment.comment_prefix("# ") == "# "
      assert Comment.comment_prefix("-- ") == "-- "
    end

    test "returns # as fallback when nil" do
      assert Comment.comment_prefix(nil) == "# "
    end
  end

  # ── comment_prefix_in/3 ───────────────────────────────────────────────────

  describe "comment_prefix_in/3" do
    defp stub_token_resolver(:javascript), do: "// "
    defp stub_token_resolver(:html), do: "<!-- "
    defp stub_token_resolver(:elixir), do: "# "
    defp stub_token_resolver(_), do: nil

    test "outside any injected region the buffer's own comment token decides" do
      assert Comment.comment_prefix_in("<!-- ", nil, &stub_token_resolver/1) == "<!-- "
      assert Comment.comment_prefix_in(nil, nil, &stub_token_resolver/1) == "# "
    end

    test "inside an injected region the injected language's comment token decides" do
      assert Comment.comment_prefix_in("<!-- ", "javascript", &stub_token_resolver/1) == "// "
    end

    test "an injected language with no comment token falls back to the default prefix" do
      # The stub knows no comment token for :ok.
      assert Comment.comment_prefix_in("<!-- ", "ok", &stub_token_resolver/1) == "# "
    end

    test "an injected language no module knows falls back to the buffer's own token" do
      # Built at runtime so no module can have created the atom: an atom literal anywhere in the suite would make the
      # name "known" and the result would depend on which test modules loaded first.
      unknown = "unknown_language_#{System.unique_integer([:positive])}"

      assert Comment.comment_prefix_in("<!-- ", unknown, &stub_token_resolver/1) == "<!-- "
    end
  end

  # ── compute_toggle_edits/3 ─────────────────────────────────────────────────

  describe "compute_toggle_edits/3" do
    test "comments a single uncommented line" do
      edits = Comment.compute_toggle_edits(["hello"], "# ", 0)
      assert edits == [{:insert, 0, 0, "# "}]
    end

    test "uncomments a single commented line" do
      edits = Comment.compute_toggle_edits(["# hello"], "# ", 0)
      assert edits == [{:delete, 0, 0, 2}]
    end

    test "comments multiple lines" do
      edits = Comment.compute_toggle_edits(["hello", "world"], "# ", 0)
      assert edits == [{:insert, 1, 0, "# "}, {:insert, 0, 0, "# "}]
    end

    test "uncomments all when all are commented" do
      edits = Comment.compute_toggle_edits(["# hello", "# world"], "# ", 0)
      assert edits == [{:delete, 1, 0, 2}, {:delete, 0, 0, 2}]
    end

    test "comments all when mixed commented/uncommented" do
      edits = Comment.compute_toggle_edits(["# hello", "world"], "# ", 0)
      assert edits == [{:insert, 1, 0, "# "}, {:insert, 0, 0, "# "}]
    end

    test "skips empty lines" do
      edits = Comment.compute_toggle_edits(["hello", "", "world"], "# ", 0)
      assert edits == [{:insert, 2, 0, "# "}, {:insert, 0, 0, "# "}]
    end

    test "preserves indentation by commenting at min indent level" do
      edits = Comment.compute_toggle_edits(["  hello", "    world", "  foo"], "# ", 0)
      # Min indent is 2, so inserts go at col 2
      assert edits == [{:insert, 2, 2, "# "}, {:insert, 1, 2, "# "}, {:insert, 0, 2, "# "}]
    end

    test "uncomments with indentation" do
      edits = Comment.compute_toggle_edits(["  # hello", "  # world"], "# ", 0)
      assert edits == [{:delete, 1, 2, 2}, {:delete, 0, 2, 2}]
    end

    test "returns empty list for all empty lines" do
      assert Comment.compute_toggle_edits(["", ""], "# ", 0) == []
    end

    test "uses correct start_line offset" do
      edits = Comment.compute_toggle_edits(["hello"], "# ", 5)
      assert edits == [{:insert, 5, 0, "# "}]
    end

    test "works with // comment prefix" do
      edits = Comment.compute_toggle_edits(["const x = 5;"], "// ", 0)
      assert edits == [{:insert, 0, 0, "// "}]
    end

    test "works with -- comment prefix" do
      edits = Comment.compute_toggle_edits(["local x = 5"], "-- ", 0)
      assert edits == [{:insert, 0, 0, "-- "}]
    end
  end
end
