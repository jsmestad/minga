defmodule MingaEditor.Agent.MarkdownHighlight do
  @moduledoc """
  Converts agent assistant messages to styled text runs for the GUI.

  Uses a hybrid approach:
  - **Regex-based Markdown parser** for structure (headers, bold, italic,
    inline code, lists, blockquotes, rules). This strips syntax markers
    so the GUI shows clean rendered text, not raw `**` or `##`.
  - **Tree-sitter highlights** overlaid on fenced code block content. This
    gives per-language syntax highlighting (Elixir, Python, etc.) inside
    code blocks, which the regex parser can't do.

  The regex path always runs. Tree-sitter is layered on top for complete
  code blocks only when the parser returns their highlights in time.
  """

  alias Minga.Parser.Manager, as: ParserManager
  alias MingaAgent.Markdown
  alias Minga.RenderModel.UI.AgentChat.MarkdownBlock
  alias MingaEditor.UI.Highlight

  @typedoc "A single styled text run: {text, fg_rgb, bg_rgb, flags} or {text, fg_rgb, bg_rgb, flags, url}."
  @type styled_run ::
          {String.t(), non_neg_integer(), non_neg_integer(), non_neg_integer()}
          | {String.t(), non_neg_integer(), non_neg_integer(), non_neg_integer(), String.t()}

  @typedoc "A line of styled runs."
  @type styled_line :: [styled_run()]

  @typedoc "All styled lines for a message."
  @type styled_lines :: [styled_line()]

  # Flag bits for the protocol encoding
  @flag_bold 0x01
  @flag_italic 0x02
  @flag_underline 0x04
  @flag_link 0x08
  @flag_code 0x10
  @snippet_highlight_timeout_ms 50

  @type highlighter_result ::
          {:ok, [String.t()], Minga.Language.Highlight.LineSpans.lines()}
          | :unsupported
          | :timeout
          | :unavailable
          | {:error, term()}
          | nil

  @type highlighter :: (String.t(), String.t(), keyword() -> highlighter_result())

  @typep render_context :: %{
           theme_syntax: map(),
           message_id: non_neg_integer(),
           highlighter: highlighter()
         }

  @doc """
  Converts assistant message text to semantic markdown blocks for GUI code-card rendering.

  Inline code remains a styled-run flag inside paragraph/list/heading runs. Fenced code becomes an explicit `MarkdownBlock` code block; frontends should render cards from this block kind, not from `0x10`. A complete code block is highlighted as a snippet by `:highlighter` (default `Minga.Parser.Manager.highlight_source/3`).
  """
  @spec render_blocks(String.t(), map(), non_neg_integer(), keyword()) :: [MarkdownBlock.t()]
  def render_blocks(text, theme_syntax, message_id, opts \\ [])
      when is_binary(text) and is_list(opts) do
    highlighter = Keyword.get(opts, :highlighter, &ParserManager.highlight_source/3)
    context = %{theme_syntax: theme_syntax, message_id: message_id, highlighter: highlighter}

    text |> Markdown.parse_blocks() |> render_parsed_blocks(context, 0, [])
  end

  @spec render_parsed_blocks(
          [Markdown.block()],
          render_context(),
          non_neg_integer(),
          [MarkdownBlock.t()]
        ) :: [MarkdownBlock.t()]
  defp render_parsed_blocks([], _context, _block_index, acc), do: Enum.reverse(acc)

  defp render_parsed_blocks([block | rest], context, block_index, acc) do
    rendered = render_block(block, block_id(context.message_id, block_index), context)
    render_parsed_blocks(rest, context, block_index + 1, [rendered | acc])
  end

  @spec render_block(Markdown.block(), non_neg_integer(), render_context()) :: MarkdownBlock.t()
  defp render_block(%{kind: :paragraph, lines: lines}, id, context) do
    theme_syntax = context.theme_syntax
    MarkdownBlock.paragraph(id, Enum.map(lines, &inline_line_to_runs(&1, theme_syntax)))
  end

  defp render_block(%{kind: :heading, level: level, text: heading}, id, context) do
    line = [{heading, header_fg(context.theme_syntax), 0, @flag_bold}]
    MarkdownBlock.heading(id, level, [line])
  end

  defp render_block(
         %{kind: :list_item, indent: indent, ordered: ordered?, ordinal: ordinal, text: text},
         id,
         context
       ) do
    prefix = if ordered?, do: "#{ordinal}. ", else: "• "
    line = String.duplicate("  ", indent) <> prefix <> text

    MarkdownBlock.list_item(id, indent, ordered?, ordinal, [
      inline_line_to_runs(line, context.theme_syntax)
    ])
  end

  defp render_block(%{kind: :blockquote, lines: lines}, id, context) do
    theme_syntax = context.theme_syntax

    rendered =
      Enum.map(lines, fn line ->
        [
          {"│ ", comment_fg(theme_syntax), 0, @flag_italic}
          | inline_line_to_runs(line, theme_syntax)
        ]
      end)

    MarkdownBlock.blockquote(id, rendered)
  end

  defp render_block(%{kind: :rule}, id, _context), do: MarkdownBlock.rule(id)

  defp render_block(%{kind: :spacer, height: height}, id, _context),
    do: MarkdownBlock.spacer(id, height)

  defp render_block(
         %{
           kind: :code_block,
           language: language,
           lines: lines,
           complete?: complete?,
           target_path: target_path
         },
         id,
         context
       ) do
    label = code_label(language)
    rendered_lines = code_lines_to_runs(lines, complete?, context, language)
    MarkdownBlock.code_block(id, language, label, target_path, complete?, rendered_lines)
  end

  @spec inline_line_to_runs(String.t(), map()) :: styled_line()
  defp inline_line_to_runs(line, theme_syntax) do
    line
    |> Markdown.parse_inline()
    |> Enum.map(fn {segment, style} -> style_to_run(segment, style, theme_syntax) end)
  end

  @spec code_lines_to_runs([String.t()], boolean(), render_context(), String.t()) ::
          [styled_line()]
  defp code_lines_to_runs(lines, false, context, _language) do
    plain_code_lines_to_runs(lines, context.theme_syntax)
  end

  defp code_lines_to_runs(lines, true, context, language) do
    theme_syntax = context.theme_syntax

    case snippet_highlight(lines, language, theme_syntax, context.highlighter) do
      %Highlight{} = snippet -> highlighted_snippet_lines_to_runs(lines, snippet, theme_syntax)
      nil -> plain_code_lines_to_runs(lines, theme_syntax)
    end
  end

  @spec plain_code_lines_to_runs([String.t()], map()) :: [styled_line()]
  defp plain_code_lines_to_runs(lines, theme_syntax) do
    Enum.map(lines, fn line ->
      [{line, code_fg(theme_syntax), code_bg(theme_syntax), @flag_code}]
    end)
  end

  @spec snippet_highlight([String.t()], String.t(), map(), highlighter()) :: Highlight.t() | nil
  defp snippet_highlight(_lines, "", _theme_syntax, _highlighter), do: nil

  defp snippet_highlight(lines, language, theme_syntax, highlighter) do
    source = Enum.join(lines, "\n")

    case highlighter.(language, source, timeout: @snippet_highlight_timeout_ms) do
      {:ok, names, highlighted} when is_list(names) and is_tuple(highlighted) ->
        theme_syntax
        |> Highlight.new()
        |> Highlight.put_names(names)
        |> Highlight.put_snippet_lines(highlighted)

      _result ->
        nil
    end
  rescue
    _error -> nil
  catch
    :exit, _reason -> nil
    _kind, _reason -> nil
  end

  # The snippet is the block's lines joined by newlines, so block line `n` is snippet line `n`.
  @spec highlighted_snippet_lines_to_runs([String.t()], Highlight.t(), map()) :: [styled_line()]
  defp highlighted_snippet_lines_to_runs(lines, highlight, theme_syntax) do
    {runs, _next} =
      Enum.map_reduce(lines, {0, 0}, fn line, {index, byte_offset} ->
        segments = Highlight.styles_for_line(highlight, index, line, byte_offset, nil)

        {highlighted_segments_to_runs(segments, line, theme_syntax),
         {index + 1, byte_offset + byte_size(line) + 1}}
      end)

    runs
  end

  @spec highlighted_segments_to_runs([Highlight.styled_segment()], String.t(), map()) ::
          styled_line()
  defp highlighted_segments_to_runs(segments, original_line, theme_syntax) do
    case segments do
      [{^original_line, %Minga.Core.Face{fg: nil}}] ->
        [{original_line, code_fg(theme_syntax), code_bg(theme_syntax), @flag_code}]

      _ ->
        Enum.map(segments, &segment_to_run(&1, code_bg(theme_syntax)))
    end
  end

  @spec code_label(String.t()) :: String.t()
  defp code_label(""), do: "Code"
  defp code_label("elixir"), do: "Elixir"
  defp code_label("ex"), do: "Elixir"
  defp code_label("python"), do: "Python"
  defp code_label("py"), do: "Python"
  defp code_label("swift"), do: "Swift"
  defp code_label("go"), do: "Go"
  defp code_label("rust"), do: "Rust"
  defp code_label("sh"), do: "Shell"
  defp code_label("bash"), do: "Shell"
  defp code_label("zsh"), do: "Shell"
  defp code_label("javascript"), do: "JavaScript"
  defp code_label("js"), do: "JavaScript"
  defp code_label("typescript"), do: "TypeScript"
  defp code_label("ts"), do: "TypeScript"

  defp code_label(language) do
    language
    |> String.split(~r/[\s,]/, parts: 2)
    |> hd()
    |> String.trim()
    |> case do
      "" -> "Code"
      value -> String.capitalize(value)
    end
  end

  @spec block_id(non_neg_integer(), non_neg_integer()) :: non_neg_integer()
  defp block_id(message_id, block_index),
    do: :erlang.phash2({message_id, block_index}, 4_294_967_296)

  @doc """
  Converts assistant message text to styled runs for the GUI.

  Uses the regex-based Markdown parser for structure, which strips the syntax markers.
  """
  @spec stylize(String.t(), map()) :: styled_lines()
  def stylize(text, theme_syntax) when is_binary(text) do
    text |> Markdown.parse() |> Enum.map(&style_parsed_line(&1, theme_syntax))
  end

  @spec style_parsed_line(Markdown.parsed_line(), map()) :: styled_line()
  defp style_parsed_line({segments, _line_type}, theme) do
    Enum.map(segments, fn {text, style} -> style_to_run(text, style, theme) end)
  end

  @spec segment_to_run(Highlight.styled_segment(), non_neg_integer()) :: styled_run()
  defp segment_to_run({text, %Minga.Core.Face{} = face}, default_bg) do
    fg = face.fg || 0
    bg = face.bg || default_bg

    flags =
      if(face.bold, do: @flag_bold, else: 0) +
        if(face.italic, do: @flag_italic, else: 0) +
        if(face.underline, do: @flag_underline, else: 0) +
        @flag_code

    {text, fg, bg, flags}
  end

  # ── Regex-based style mapping ──────────────────────────────────────────────

  @spec style_to_run(String.t(), Markdown.style(), map()) :: styled_run()
  defp style_to_run(text, {:link, url}, theme) do
    {fg, bg, flags} = md_style_to_colors({:link, url}, theme)
    {text, fg, bg, flags, url}
  end

  defp style_to_run(text, style, theme) do
    {fg, bg, flags} = md_style_to_colors(style, theme)
    {text, fg, bg, flags}
  end

  @spec md_style_to_colors(Markdown.style(), map()) ::
          {non_neg_integer(), non_neg_integer(), non_neg_integer()}
  defp md_style_to_colors(:bold, theme), do: {default_fg(theme), 0, @flag_bold}
  defp md_style_to_colors(:italic, theme), do: {default_fg(theme), 0, @flag_italic}

  defp md_style_to_colors(:bold_italic, theme),
    do: {default_fg(theme), 0, @flag_bold + @flag_italic}

  defp md_style_to_colors(:code, theme), do: {code_fg(theme), code_bg(theme), @flag_code}

  defp md_style_to_colors({:link, _url}, theme),
    do: {link_fg(theme), 0, @flag_underline + @flag_link}

  defp md_style_to_colors(:code_block, theme), do: {code_fg(theme), 0, 0}

  defp md_style_to_colors({:code_content, _lang}, theme),
    do: {code_fg(theme), code_bg(theme), @flag_code}

  defp md_style_to_colors(:header1, theme), do: {header_fg(theme), 0, @flag_bold}
  defp md_style_to_colors(:header2, theme), do: {header_fg(theme), 0, @flag_bold}
  defp md_style_to_colors(:header3, theme), do: {header_fg(theme), 0, @flag_bold}
  defp md_style_to_colors(:blockquote, theme), do: {comment_fg(theme), 0, @flag_italic}
  defp md_style_to_colors(:list_bullet, theme), do: {default_fg(theme), 0, 0}
  defp md_style_to_colors(:rule, theme), do: {comment_fg(theme), 0, 0}
  defp md_style_to_colors(:plain, theme), do: {default_fg(theme), 0, 0}
  defp md_style_to_colors(_other, theme), do: {default_fg(theme), 0, 0}

  # ── Theme color lookups ────────────────────────────────────────────────────

  @spec default_fg(map()) :: non_neg_integer()
  defp default_fg(theme), do: theme_color(theme, "variable", 0xBBC2CF)

  @spec header_fg(map()) :: non_neg_integer()
  defp header_fg(theme), do: theme_color(theme, "keyword", 0x51AFEF)

  @spec code_fg(map()) :: non_neg_integer()
  defp code_fg(theme), do: theme_color(theme, "string", 0x98BE65)

  @spec code_bg(map()) :: non_neg_integer()
  defp code_bg(theme), do: theme_color(theme, "code_bg", 0x21242B)

  @spec comment_fg(map()) :: non_neg_integer()
  defp comment_fg(theme), do: theme_color(theme, "comment", 0x5B6268)

  @spec link_fg(map()) :: non_neg_integer()
  defp link_fg(theme), do: theme_color(theme, "markup.link.label", 0x61AFEF)

  @spec theme_color(map(), String.t(), non_neg_integer()) :: non_neg_integer()
  defp theme_color(theme, name, default) do
    case Map.get(theme, name) do
      style when is_list(style) -> Keyword.get(style, :fg, default)
      _ -> default
    end
  end
end
