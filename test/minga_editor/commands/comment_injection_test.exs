defmodule MingaEditor.Commands.CommentInjectionTest do
  @moduledoc """
  Comment toggling in a file with embedded languages comments with the language at the cursor in the current text (#4568).

  The buffer keeps the injection ranges of its last parse and reads the toggled line through the edits made since, so a toggle right after an edit that moved an embedded block uses the block's language, before the next parse of the edited text lands. The parser is the suite's shared storyboard parser, which `test/test_helper.exs` starts once before any async test.
  """

  use Minga.Test.EditorCase, async: true

  alias Minga.Buffer

  # The shared parser runs priv/minga-parser; test/test_helper.exs excludes this tag when the binary is missing.
  @moduletag :parser_binary

  @shared_parser Minga.Test.Storyboard.Parser

  @elixir_doc """
  defmodule Cart do
    @doc \"\"\"
    Sums the cart.

    ```elixir
    Cart.total(cart)
    ```
    \"\"\"
    def total(cart), do: cart
  end
  """

  @markdown_fence """
  # Notes

  ```elixir
  x = 1
  ```

  After.
  """

  @heex_sigil """
  defmodule Page do
    def render(assigns) do
      ~H\"\"\"
      <p>hello</p>
      \"\"\"
    end
  end
  """

  # {case, file name, text, the 0-based line of the embedded block toggled, its language, the comment it gets}
  @cases [
    {"a Markdown fence in an Elixir @doc block", "cart.ex", @elixir_doc, 4, "markdown", "<!-- "},
    {"Elixir code in a Markdown fence", "notes.md", @markdown_fence, 3, "elixir", "# "},
    {"a ~H HEEx sigil", "page.ex", @heex_sigil, 3, "heex", "<%!-- "}
  ]

  for {name, file, text, line, language, prefix} <- @cases do
    @tag file_name: file, text: text, block_line: line, language: language, prefix: prefix
    test "gcc right after a line typed above the block uses the block's comment: #{name}", tag do
      ctx = open_file(tag.file_name, tag.text)
      %{block_line: line, language: language, prefix: prefix} = tag

      wait_until(ctx, fn _state -> Buffer.language_at_line(ctx.buffer, line) == language end,
        message: "the parse never reported the #{language} region"
      )

      # The typed line moves the block down one line and past the end of every region of the text the parse read, so
      # an unmoved region would name another language. The toggle follows in the same burst, ahead of a new parse.
      send_keys_sync(ctx, "ggO#{String.duplicate("t", 200)}<Esc>#{line + 2}Ggcc")

      toggled = ctx |> buffer_content() |> String.split("\n") |> Enum.at(line + 1)
      expected = String.split(tag.text, "\n") |> Enum.at(line)
      indent = String.length(expected) - String.length(String.trim_leading(expected))

      assert toggled ==
               String.slice(expected, 0, indent) <> prefix <> String.trim_leading(expected)
    end
  end

  defp open_file(name, content) do
    dir =
      Path.join(
        System.tmp_dir!(),
        "minga_comment_injection_#{System.unique_integer([:positive])}"
      )

    File.mkdir_p!(dir)
    on_exit(fn -> File.rm_rf!(dir) end)
    path = Path.join(dir, name)
    File.write!(path, content)

    start_editor(content, file_path: path, parser_manager: @shared_parser)
  end
end
