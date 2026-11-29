defmodule MingaEditor.Agent.MarkdownHighlightTest do
  use ExUnit.Case, async: true

  alias Minga.Language.Highlight.Span
  alias Minga.Test.LineSpansEncoder
  alias MingaEditor.Agent.MarkdownHighlight

  # A snippet highlighter that colors `def` in `def hello` as a keyword and reports each request.
  defp keyword_highlighter(test_pid, tag) do
    fn language, source, opts ->
      send(test_pid, {tag, language, source, opts})
      {:ok, ["keyword"], LineSpansEncoder.encode([Span.new(0, 3, 0)], source)}
    end
  end

  @theme_syntax %{
    "keyword" => [fg: 0x51AFEF],
    "string" => [fg: 0x98BE65],
    "comment" => [fg: 0x5B6268],
    "variable" => [fg: 0xBBC2CF],
    "function" => [fg: 0xC678DD],
    "markup.link.label" => [fg: 0x61AFEF]
  }

  describe "stylize/2" do
    test "plain text produces single run per line with default fg" do
      text = "Hello world"
      result = MarkdownHighlight.stylize(text, @theme_syntax)

      assert Enum.count(result) == 1
      [{run_text, fg, bg, flags}] = hd(result)
      assert run_text == "Hello world"
      assert fg == 0xBBC2CF
      assert bg == 0
      assert flags == 0
    end

    test "bold text produces run with bold flag and strips markers" do
      text = "**bold text**"
      result = MarkdownHighlight.stylize(text, @theme_syntax)

      assert Enum.count(result) == 1
      line = hd(result)

      bold_run =
        Enum.find(line, fn {_text, _fg, _bg, flags} -> Bitwise.band(flags, 0x01) != 0 end)

      assert bold_run != nil
      {text, _fg, _bg, _flags} = bold_run
      # Regex parser strips the ** markers
      assert text == "bold text"
    end

    test "header strips # markers and applies bold + keyword color" do
      text = "# My Header"
      result = MarkdownHighlight.stylize(text, @theme_syntax)

      assert Enum.count(result) == 1
      [{header_text, fg, _bg, flags}] = hd(result)
      # Regex parser strips the # marker
      assert header_text == "My Header"
      assert fg == 0x51AFEF
      assert Bitwise.band(flags, 0x01) != 0
    end

    test "inline code strips backtick markers and applies code styling" do
      text = "use `GenServer` here"
      result = MarkdownHighlight.stylize(text, @theme_syntax)

      assert Enum.count(result) == 1
      line = hd(result)
      code_run = Enum.find(line, fn {t, _fg, _bg, _flags} -> t == "GenServer" end)
      assert code_run != nil
      {_, fg, bg, flags} = code_run
      assert fg == 0x98BE65
      assert bg == 0x21242B
      assert Bitwise.band(flags, 0x10) != 0
    end

    test "link text strips markdown and carries url metadata" do
      text = "Read [the docs](https://example.com/docs)"
      result = MarkdownHighlight.stylize(text, @theme_syntax)

      line = hd(result)

      link_run =
        Enum.find(line, fn
          {"the docs", _fg, _bg, _flags, _url} -> true
          _ -> false
        end)

      assert {"the docs", 0x61AFEF, 0, flags, "https://example.com/docs"} = link_run
      assert Bitwise.band(flags, 0x04) != 0
      assert Bitwise.band(flags, 0x08) != 0
    end

    test "multiline text produces multiple lines" do
      text = "line one\nline two\nline three"
      result = MarkdownHighlight.stylize(text, @theme_syntax)

      assert Enum.count(result) == 3
    end

    test "fenced code block lines have code styling" do
      text = "```elixir\ndef hello, do: :world\n```"
      result = MarkdownHighlight.stylize(text, @theme_syntax)

      # Three lines: header, code content, footer
      assert Enum.count(result) == 3
      [{_text, _fg, _bg, flags}] = Enum.at(result, 1)
      assert Bitwise.band(flags, 0x10) != 0
    end
  end

  describe "render_blocks/4" do
    test "inline code remains a run flag inside a paragraph block" do
      [block] = MarkdownHighlight.render_blocks("Use `GenServer` here", @theme_syntax, 42)

      assert block.kind == :paragraph
      assert [[{"Use ", _, 0, 0}, {"GenServer", _, _, flags}, {" here", _, 0, 0}]] = block.lines
      assert Bitwise.band(flags, 0x10) != 0
    end

    test "fenced code becomes an explicit complete code block" do
      [_paragraph, code] =
        MarkdownHighlight.render_blocks(
          "In `lib/demo.ex`:\n```elixir\ndef hello\n```",
          @theme_syntax,
          42
        )

      assert code.kind == :code_block
      assert code.language == "elixir"
      assert code.label == "Elixir"
      assert code.target_path == "lib/demo.ex"
      assert code.flags == 0x01
      assert [[{"def hello", _, _, flags}]] = code.lines
      assert Bitwise.band(flags, 0x10) != 0
    end

    test "mixed code cards keep their inferred paths and all rendered block IDs use block order" do
      text = "`lib/first.ex`\n    indented\n```\nfenced\n```\n`lib/fallback.ex`"
      blocks = MarkdownHighlight.render_blocks(text, @theme_syntax, 42)

      assert [
               %{kind: :paragraph},
               %{kind: :code_block, target_path: "lib/first.ex"},
               %{kind: :code_block, target_path: "lib/fallback.ex"},
               %{kind: :paragraph}
             ] = blocks

      expected_ids = Enum.map(0..3, &:erlang.phash2({42, &1}, 4_294_967_296))
      assert Enum.map(blocks, & &1.id) == expected_ids
    end

    test "unclosed fenced code block is semantic streaming code" do
      [code] = MarkdownHighlight.render_blocks("```python\nprint('hi')", @theme_syntax, 99)

      assert code.kind == :code_block
      assert code.language == "python"
      assert code.label == "Python"
      assert code.flags == 0
      assert [[{"print('hi')", _, _, flags}]] = code.lines
      assert Bitwise.band(flags, 0x10) != 0
    end

    test "a complete code card is highlighted as a snippet and painted from its line records" do
      text = "```elixir\ndef hello\n```"
      highlighter = keyword_highlighter(self(), :highlight_requested)

      [code] = MarkdownHighlight.render_blocks(text, @theme_syntax, 99, highlighter: highlighter)

      assert_received {:highlight_requested, "elixir", "def hello", opts}
      assert opts[:timeout]

      keyword_run =
        code.lines |> hd() |> Enum.find(fn {text, _fg, _bg, _flags} -> text == "def" end)

      assert {"def", 0x51AFEF, _, flags} = keyword_run
      assert Bitwise.band(flags, 0x10) != 0
    end

    test "indented code becomes a complete semantic code card" do
      [code] =
        MarkdownHighlight.render_blocks("    def hello\n    :world", @theme_syntax, 99)

      assert code.kind == :code_block
      assert code.language == ""
      assert code.label == "Code"
      assert code.flags == 0x01
      assert [[{"def hello", _, _, flags}], [{":world", _, _, _}]] = code.lines
      assert Bitwise.band(flags, 0x10) != 0
    end

    test "indented code preserves blank lines in the semantic code card" do
      [code] = MarkdownHighlight.render_blocks("    one\n\n    two", @theme_syntax, 99)

      assert code.kind == :code_block
      assert code.language == ""
      assert code.label == "Code"
      assert code.flags == 0x01
      assert [[{"one", _, _, flags}], [{"", _, _, _}], [{"two", _, _, _}]] = code.lines
      assert Bitwise.band(flags, 0x10) != 0
    end

    test "incomplete semantic code card does not request completed-block highlighting" do
      highlighter = keyword_highlighter(self(), :unexpected_highlight)

      [code] =
        MarkdownHighlight.render_blocks("```elixir\ndef hello", @theme_syntax, 99,
          highlighter: highlighter
        )

      assert code.kind == :code_block
      assert code.flags == 0
      assert [[{"def hello", 0x98BE65, _, flags}]] = code.lines
      assert Bitwise.band(flags, 0x10) != 0
      refute Bitwise.band(flags, 0x01) != 0
      refute_received {:unexpected_highlight, _language, _source, _opts}
    end
  end
end
