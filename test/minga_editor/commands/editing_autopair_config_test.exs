defmodule MingaEditor.Commands.EditingAutopairConfigTest do
  use ExUnit.Case, async: true

  alias Minga.Test.HighlightFixture
  alias Minga.Buffer.EditDelta
  alias Minga.Buffer.Process, as: BufferProcess
  alias Minga.Config.Options
  alias Minga.Language.Highlight.Span
  alias MingaEditor
  alias MingaEditor.Commands.Editing
  alias MingaEditor.State.Highlighting
  alias MingaEditor.UI.Highlight

  setup do
    %{options_server: start_supervised!({Options, name: nil})}
  end

  defp command_state(buffer, highlight) do
    %MingaEditor.State{
      frontend: %MingaEditor.State.Frontend{port_manager: nil},
      parser: %MingaEditor.State.Parser{
        highlighting: Highlighting.set_highlights(%Highlighting{}, %{buffer => highlight})
      },
      workspace: %MingaEditor.Session.State{
        buffers: %MingaEditor.State.Buffers{active: buffer, list: [buffer]},
        editing: MingaEditor.VimState.new()
      }
    }
  end

  test "global autopair_block config disables block insertion without touching the buffer option",
       %{options_server: options_server} do
    assert {:ok, false} = Options.set(options_server, :autopair_block, false)

    {:ok, buffer} =
      BufferProcess.start_link(
        content: "def run do",
        filetype: :elixir,
        options_server: options_server
      )

    BufferProcess.move_to(buffer, {0, byte_size("def run do")})

    Editing.execute(command_state(buffer, Highlight.new()), :insert_newline)

    assert BufferProcess.get_option(buffer, :autopair_block) == false
    assert BufferProcess.content(buffer) == "def run do\n"
  end

  test "per-filetype autopair_block config disables block insertion without touching the buffer option",
       %{options_server: options_server} do
    assert {:ok, true} = Options.set(options_server, :autopair_block, true)

    assert {:ok, false} =
             Options.set_for_filetype(options_server, :elixir, :autopair_block, false)

    {:ok, buffer} =
      BufferProcess.start_link(
        content: "def run do",
        filetype: :elixir,
        options_server: options_server
      )

    BufferProcess.move_to(buffer, {0, byte_size("def run do")})

    Editing.execute(command_state(buffer, Highlight.new()), :insert_newline)

    assert BufferProcess.get_option(buffer, :autopair_block) == false
    assert BufferProcess.content(buffer) == "def run do\n"
  end

  test "Enter and its automatically inserted block closer use the local CRLF separator", %{
    options_server: options_server
  } do
    assert {:ok, true} = Options.set(options_server, :autopair_block, true)

    buffer =
      start_supervised!(
        {BufferProcess,
         content: "def run do\r\n", filetype: :elixir, options_server: options_server}
      )

    BufferProcess.move_to(buffer, {0, byte_size("def run do")})
    Editing.execute(command_state(buffer, Highlight.new()), :insert_newline)

    assert BufferProcess.content(buffer) == "def run do\r\n  \r\nend\r\n"
    assert BufferProcess.cursor(buffer) == {1, 2}
  end

  test "inside a multibyte document comment, a closer skips and an opener inserts once", %{
    options_server: options_server
  } do
    assert {:ok, true} = Options.set(options_server, :autopair, true)
    content = "é\n# )"

    buffer =
      start_supervised!(
        {BufferProcess, content: content, filetype: :elixir, options_server: options_server}
      )

    highlight =
      Highlight.new()
      |> Highlight.put_names(["comment"])
      |> HighlightFixture.with_spans([Span.new(byte_size("é\n"), byte_size(content), 0)], content)

    state = command_state(buffer, highlight)
    BufferProcess.move_to(buffer, {1, 2})
    Editing.execute(state, {:insert_char, ")"})
    assert BufferProcess.content(buffer) == content
    assert BufferProcess.cursor(buffer) == {1, 3}

    BufferProcess.move_to(buffer, {1, 0})
    Editing.execute(state, {:insert_char, "("})
    assert BufferProcess.content(buffer) == "é\n(# )"
    assert BufferProcess.cursor(buffer) == {1, 1}
  end

  test "Enter before whitespace checks the opener byte, not the cursor byte", %{
    options_server: options_server
  } do
    assert {:ok, true} = Options.set(options_server, :autopair_block, true)

    buffer =
      start_supervised!(
        {BufferProcess, content: "# do ", filetype: :elixir, options_server: options_server}
      )

    highlight =
      Highlight.new()
      |> Highlight.put_names(["comment"])
      |> HighlightFixture.with_spans([Span.new(0, byte_size("# do"), 0)], "# do ")

    BufferProcess.move_to(buffer, {0, 4})
    Editing.execute(command_state(buffer, highlight), :insert_newline)
    assert BufferProcess.content(buffer) == "# do\n "
    assert BufferProcess.cursor(buffer) == {1, 0}
  end

  describe "inside a multi-line comment or an injected region" do
    setup %{options_server: options_server} do
      assert {:ok, true} = Options.set(options_server, :autopair, true)
      :ok
    end

    defp typed_open_paren(options_server, content, spans, position) do
      buffer =
        start_supervised!(
          {BufferProcess, content: content, filetype: :elixir, options_server: options_server},
          id: make_ref()
        )

      highlight =
        Highlight.new()
        |> Highlight.put_names(["comment", "keyword", "string"])
        |> HighlightFixture.with_spans(spans, content)

      BufferProcess.move_to(buffer, position)
      Editing.execute(command_state(buffer, highlight), {:insert_char, "("})
      BufferProcess.content(buffer)
    end

    test "a comment that started lines above is read from its start", %{options_server: server} do
      content = "x = 1\n/* a\n b */"
      comment = [Span.new(6, byte_size(content), 0)]
      assert typed_open_paren(server, content, comment, {2, 1}) == "x = 1\n/* a\n (b */"

      # A comment capture whose text does not open with a delimiter is code, so the pair is typed.
      content = "x = 1\nvalue\n b"
      not_comment = [Span.new(6, byte_size(content), 0)]
      assert typed_open_paren(server, content, not_comment, {2, 1}) == "x = 1\nvalue\n ()b"
    end

    test "an injected comment wins inside its region only", %{options_server: server} do
      content = "f(\"# a\n b\") x"
      outer = Span.new(0, byte_size(content), 1)
      injected = Span.new(3, byte_size("f(\"# a\n b"), 0, 0, 1)

      assert typed_open_paren(server, content, [outer, injected], {1, 1}) == "f(\"# a\n (b\") x"
      assert typed_open_paren(server, content, [outer, injected], {1, 4}) == "f(\"# a\n b\")() x"
    end
  end

  describe "on a line typed inside a heredoc before its parse result" do
    @moduledoc_text ~s(defmodule A do\n  @moduledoc """\n  Docs\n  """\nend\n)

    # The heredoc runs from its opening quotes on line 1 to its closing quotes on line 3.
    # The highlight is the result for the text before the edit; the edit opens a new line after "  Docs" and
    # reaches the highlight as a buffer change, as typing does before the next result.
    defp typed_in_heredoc(options_server, line_text) do
      content = @moduledoc_text
      {open, 3} = :binary.match(content, "\"\"\"")

      heredoc =
        Span.new(open, byte_size(~s(defmodule A do\n  @moduledoc """\n  Docs\n  """)), 0)

      at = byte_size("defmodule A do\n  @moduledoc \"\"\"\n  Docs")

      buffer =
        start_supervised!(
          {BufferProcess, content: content, filetype: :elixir, options_server: options_server},
          id: make_ref()
        )

      BufferProcess.move_to(buffer, {2, 6})
      :ok = BufferProcess.insert_text(buffer, "\n" <> line_text)
      typed = EditDelta.insertion(at, {2, 6}, "\n" <> line_text, {3, byte_size(line_text)})

      highlight =
        Highlight.new()
        |> Highlight.put_names(["string"])
        |> HighlightFixture.with_spans([heredoc], content, 1)
        |> Highlight.apply_buffer_change(typed, 2)

      {buffer, command_state(buffer, highlight)}
    end

    test "an opening paren is typed alone", %{options_server: options_server} do
      assert {:ok, true} = Options.set(options_server, :autopair, true)
      {buffer, state} = typed_in_heredoc(options_server, "  ")

      Editing.execute(state, {:insert_char, "("})
      assert BufferProcess.lines(buffer, 3, 1) == ["  ("]
    end

    test "Enter after do inserts no end", %{options_server: options_server} do
      assert {:ok, true} = Options.set(options_server, :autopair_block, true)
      {buffer, state} = typed_in_heredoc(options_server, "  do")

      Editing.execute(state, :insert_newline)
      refute BufferProcess.content(buffer) =~ "end\n  \"\"\""
      assert BufferProcess.lines(buffer, 4, 2) == ["  ", "  \"\"\""]
    end
  end
end
