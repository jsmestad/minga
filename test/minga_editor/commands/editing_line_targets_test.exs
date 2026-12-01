defmodule MingaEditor.Commands.EditingLineTargetsTest do
  use ExUnit.Case, async: true

  import MingaEditor.CommandStateHelpers

  alias Minga.Buffer.Process, as: BufferProcess
  alias Minga.Language.Highlight.InjectionRange
  alias MingaEditor.Commands.Editing
  alias MingaEditor.State.Parser, as: ParserState

  test "counted indentation stops at EOF and keeps the cursor on the same text" do
    buffer = start_buffer("first\nsecond\nthird")
    BufferProcess.set_option(buffer, :tab_width, 2)
    BufferProcess.set_option(buffer, :indent_with, :spaces)
    BufferProcess.move_to(buffer, {1, 3})
    state = command_state(buffer)

    assert Editing.execute(state, {:indent_lines, 9}) == state
    assert BufferProcess.content(buffer) == "first\n  second\n  third"
    assert BufferProcess.cursor(buffer) == {1, 5}
  end

  test "a backward motion dedents both endpoints and adjusts the cursor" do
    buffer = start_buffer("\tfirst\n\tsecond\n\tthird")
    BufferProcess.move_to(buffer, {1, 4})
    state = command_state(buffer)

    assert Editing.execute(state, {:dedent_motion, :document_start}) == state
    assert BufferProcess.content(buffer) == "first\nsecond\n\tthird"
    assert BufferProcess.cursor(buffer) == {1, 3}
  end

  test "a characterwise selection comments whole lines using the first line's injected prefix" do
    buffer = start_buffer("outside\n  alpha\n  beta\nuntouched", filetype: :elixir)
    BufferProcess.move_to(buffer, {2, 4})
    state = buffer |> command_state() |> with_visual_selection({1, 5}, :char)

    injection =
      InjectionRange.new(
        BufferProcess.byte_offset_for_line(buffer, 1),
        BufferProcess.byte_offset_for_line(buffer, 2),
        "javascript"
      )

    deliver_injection_ranges(buffer, [injection])

    assert Editing.execute(state, :comment_visual_selection) == state
    assert BufferProcess.content(buffer) == "outside\n  // alpha\n  // beta\nuntouched"
  end

  test "commenting a line inside nested embedded languages uses the innermost language's comment" do
    # CSS in the <style> of an HTML block in Markdown.
    # The ranges are in the order the parser sends them: deepest first.
    text = "<div>\n<style>\np { color: red; }\n</style>\n</div>\n\nAfter.\n"
    buffer = start_buffer(text, filetype: :markdown)
    css_start = BufferProcess.byte_offset_for_line(buffer, 2)
    html_end = BufferProcess.byte_offset_for_line(buffer, 5)

    ranges = [
      InjectionRange.new(css_start, BufferProcess.byte_offset_for_line(buffer, 3), "css"),
      InjectionRange.new(0, html_end, "html")
    ]

    deliver_injection_ranges(buffer, ranges)
    BufferProcess.move_to(buffer, {2, 0})
    state = command_state(buffer)
    assert Editing.execute(state, :comment_line) == state

    assert BufferProcess.content(buffer) |> String.split("\n") |> Enum.at(2) ==
             "/* p { color: red; }"

    # The ranges describe the text before that comment; the buffer reads the first line through the edit.
    BufferProcess.move_to(buffer, {0, 0})
    assert Editing.execute(state, :comment_line) == state
    assert BufferProcess.content(buffer) |> String.split("\n") |> Enum.at(0) == "<!-- <div>"
  end

  test "a missing motion target neither registers the buffer with the parser nor edits or moves the cursor" do
    buffer = start_buffer("  word\n  tail", filetype: :text)
    BufferProcess.move_to(buffer, {0, 2})
    state = command_state(buffer)
    state = %{state | parser: ParserState.new(__MODULE__)}

    for command <- [:indent_motion, :dedent_motion, :reindent_motion, :comment_motion] do
      result = Editing.execute(state, {command, :match_bracket})

      # Motions never register a buffer (#4552); only file events do.
      assert result.parser == state.parser
      assert BufferProcess.content(buffer) == "  word\n  tail"
      assert BufferProcess.cursor(buffer) == {0, 2}
    end
  end

  test "reindenting a word edits its line and moves the cursor to the first nonblank" do
    buffer = start_buffer("  parent\nchild\nleaf", filetype: :text)
    BufferProcess.move_to(buffer, {1, 3})
    state = command_state(buffer)
    state = %{state | parser: ParserState.new(__MODULE__)}

    assert Editing.execute(state, {:reindent_text_object, :inner, :word}) == state
    assert BufferProcess.content(buffer) == "  parent\n  child\nleaf"
    assert BufferProcess.cursor(buffer) == {1, 2}
  end

  # The ranges of one completed parse of the buffer's current text, as the parser delivers them.
  defp deliver_injection_ranges(buffer, ranges) do
    generation = make_ref()
    {_version, sequence} = BufferProcess.sync_revision(buffer)
    parse = {generation, 1, sequence}
    lines = List.to_tuple(List.duplicate("", BufferProcess.line_count(buffer)))

    for delivery <- [
          {:registered, generation},
          {:result, parse, {:line_spans, lines}},
          {:result, parse, {:injections, ranges}},
          {:result, parse, :parse_complete}
        ],
        do: :ok = BufferProcess.deliver_syntax(buffer, delivery)
  end
end
