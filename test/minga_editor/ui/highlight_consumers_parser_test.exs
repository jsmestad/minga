defmodule MingaEditor.UI.HighlightConsumersParserTest do
  @moduledoc """
  Every reader of syntax highlighting outside buffer windows, fed by the real parser (#4475, slice 3).

  Each test pins what its consumer shows for a real parse, by the theme's color for a capture or by the result it must give: hover popup code blocks, agent chat code cards, both sides of a diff review, the scope that comment-aware editing reads (block comments over several lines, injected regions) and the prettify-symbols conceals.
  """

  # async: false: the tests open the real minga-parser OS process through the parser manager's Port.
  use ExUnit.Case, async: false

  alias Minga.Core.WidthOracle.Monospace
  alias Minga.Parser.Manager
  alias Minga.RenderModel.Window.RowSlotAllocator
  alias MingaAgent.Markdown
  alias MingaEditor.Agent.DiffReview
  alias MingaEditor.Agent.MarkdownHighlight
  alias MingaEditor.Agent.ReviewHighlights
  alias MingaEditor.Agent.View.Preview
  alias MingaEditor.HoverPopup.SyntaxHighlight
  alias MingaEditor.RenderModel.Window.ReviewLayout
  alias MingaEditor.RenderModel.Window.ReviewProjection
  alias MingaEditor.UI.Highlight
  alias MingaEditor.UI.PrettifySymbols
  alias MingaEditor.UI.Theme

  @moduletag :parser_binary
  @moduletag timeout: 60_000

  @timeout 10_000

  setup do
    server = Module.concat(__MODULE__, "Parser#{System.unique_integer([:positive])}")
    start_supervised!({Minga.Parser.Pool, name: server})
    theme = Theme.get!(:minga_default)
    %{server: server, theme: theme, highlighter: highlighter(server)}
  end

  defp highlighter(server) do
    fn language, source, opts ->
      Manager.highlight_source(
        language,
        source,
        Keyword.merge(opts, server: server, timeout: @timeout)
      )
    end
  end

  defp parsed(server, language, source) do
    {:ok, names, result} =
      Manager.highlight_source(language, source, server: server, timeout: @timeout)

    Highlight.new() |> Highlight.put_names(names) |> Highlight.put_snippet_lines(result)
  end

  defp fg(theme, name),
    do: MingaEditor.UI.Face.Registry.style_for(Highlight.from_theme(theme).face_registry, name).fg

  test "a hover popup code block is colored by capture", %{theme: theme, highlighter: highlighter} do
    markdown = "Docs\n\n```elixir\ndefmodule Foo do\n  # note\n  def bar, do: \"s\"\nend\n```\n"

    lines =
      markdown
      |> Markdown.parse()
      |> SyntaxHighlight.enhance(theme, highlighter: highlighter, timeout: @timeout)

    colored =
      for {segments, :code} <- lines,
          {text, {:syntax, face}} <- segments,
          do: {text, face.fg}

    assert {"defmodule", fg(theme, "keyword.function")} in colored
    assert {"# note", fg(theme, "comment")} in colored
    assert {"\"s\"", fg(theme, "string")} in colored
  end

  test "an agent chat code card is colored by capture", %{theme: theme, highlighter: highlighter} do
    text = "Here:\n```elixir\ndefmodule Foo do\n  # note\n  def bar, do: \"s\"\nend\n```"

    [_paragraph, code] =
      MarkdownHighlight.render_blocks(text, theme.syntax, 1, highlighter: highlighter)

    runs = for line <- code.lines, {run_text, run_fg, _bg, _flags} <- line, do: {run_text, run_fg}
    assert {"defmodule", fg(theme, "keyword.function")} in runs
    assert {"# note", fg(theme, "comment")} in runs
    assert {"\"s\"", fg(theme, "string")} in runs
  end

  test "both sides of a diff review are colored from their own text", %{
    server: server,
    theme: theme
  } do
    before = "defmodule Demo do\n  def old, do: :old\n  # kept\nend\n"
    after_content = "defmodule Demo do\n  def new, do: \"new\"\n  # kept\nend\n"
    review = DiffReview.new("lib/demo.ex", before, after_content)
    {:planned, store, requests} = ReviewHighlights.plan(ReviewHighlights.new(), review)

    store =
      Enum.reduce(requests, store, fn {key, language, source}, store ->
        result =
          language
          |> Manager.highlight_source(source, server: server, timeout: @timeout)
          |> ReviewHighlights.pack_result()

        {:accepted, store} = ReviewHighlights.complete(store, key, result)
        store
      end)

    layout = ReviewLayout.new(80, %Monospace{}, theme, 4, ReviewHighlights.sides(store))
    preview = Preview.set_diff(Preview.new(), review)

    {:ok, projection, _allocator, nil} =
      ReviewProjection.refresh(nil, preview, :scope, layout, RowSlotAllocator.new(), 1)

    color_at = fn row_text, col ->
      row = Enum.find(projection.rows, &(&1.text == row_text))
      Enum.find_value(row.spans, &(&1.start_col <= col and col < &1.end_col and &1.fg))
    end

    assert color_at.("-   def old, do: :old", byte_size("-   def old, do: ")) ==
             fg(theme, "string.special.symbol")

    assert color_at.("+   def new, do: \"new\"", byte_size("+   def new, do: ")) ==
             fg(theme, "string")

    assert color_at.("    # kept", 4) == fg(theme, "comment")
    assert color_at.("+   def new, do: \"new\"", 4) == fg(theme, "keyword.function")
  end

  test "scope reads a block comment from its start lines above, and an injected region's own captures",
       %{
         server: server
       } do
    c = "int x = 1; /* one\n   two\n   three */ int y = \"s\";\n"
    hl = parsed(server, "c", c)

    assert scope(hl, c, {1, 4}) == :comment
    assert scope(hl, c, {2, 4}) == :comment
    assert scope(hl, c, {0, 1}) == :code
    assert scope(hl, c, {2, 20}) == :string

    markdown = "Text\n\n```elixir\n# inside\nx = \"str\"\n```\n"
    md = parsed(server, "markdown", markdown)

    assert scope(md, markdown, {3, 3}) == :comment
    assert scope(md, markdown, {4, 6}) == :string
    assert scope(md, markdown, {4, 0}) == :code
  end

  test "an Elixir doc string is Markdown: inline code takes the Markdown face, prose keeps the documentation face",
       %{server: server, theme: theme} do
    source = """
    defmodule Shop do
      defmodule Cart do
        @doc \"\"\"
        # Totals

        Sums the items with `Enum.sum/1`.

        ```elixir
        Cart.total(%{items: [1]}) == "one"
        ```
        \"\"\"
        def total(cart), do: Enum.sum(cart.items)
      end
    end
    """

    {:ok, names, result} =
      Manager.highlight_source("elixir", source, server: server, timeout: @timeout)

    hl =
      theme
      |> Highlight.from_theme()
      |> Highlight.put_names(names)
      |> Highlight.put_snippet_lines(result)

    lines = String.split(source, "\n")

    fg_of = fn line, text ->
      Enum.find_value(Highlight.styles_for_line(hl, line, Enum.at(lines, line), nil), fn {segment,
                                                                                          face} ->
        if segment == text, do: face.fg
      end)
    end

    assert fg(theme, "markup.raw") != fg(theme, "comment.documentation")
    assert fg_of.(5, "`Enum.sum/1`") == fg(theme, "markup.raw")
    assert fg_of.(5, "    Sums the items with ") == fg(theme, "comment.documentation")

    # A four-column heredoc indent is not a Markdown code block: the heading is a heading.
    assert scope(hl, source, {3, 6}) == :comment
    assert scope(hl, source, {5, 10}) == :comment
    assert scope(hl, source, {5, 26}) == :code
    assert scope(hl, source, {8, 34}) == :string
  end

  test "prettify conceals the operators the parser captures, not the same text in a string", %{
    server: server
  } do
    source = "x |> f(fn a -> a end)\ny = \"->\"\n"
    buffer = start_supervised!({Minga.Buffer, content: source, filetype: :elixir})
    hl = parsed(server, "elixir", source)

    assert {:replace, conceals} = PrettifySymbols.prepare(buffer, hl, :elixir)

    assert Enum.sort(conceals) == [
             {{0, 2}, {0, 4}, "▷"},
             {{0, 7}, {0, 9}, "λ"},
             {{0, 12}, {0, 14}, "→"}
           ]
  end

  defp scope(hl, source, {line, col}) do
    lines = source |> String.split("\n") |> List.to_tuple()

    Highlight.scope_at(hl, {line, col}, fn index ->
      if index < tuple_size(lines), do: elem(lines, index)
    end)
  end
end
