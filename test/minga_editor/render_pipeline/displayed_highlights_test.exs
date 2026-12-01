defmodule MingaEditor.RenderPipeline.DisplayedHighlightsTest do
  @moduledoc """
  `MingaEditor.RenderPipeline.Intent.displayed_highlights/1`: each displayed buffer paints from its parser highlight with its semantic layer attached, which costs one field per buffer however many spans either store holds (#4475).
  """

  use ExUnit.Case, async: true

  alias Minga.Language.Highlight.LineSpans
  alias Minga.Language.Highlight.Span
  alias Minga.Test.HighlightFixture
  alias MingaEditor.RenderPipeline.{ContentHelpers, Input, Intent, TestHelpers}
  alias MingaEditor.Renderer.{BufferChanges, State, Submission}
  alias MingaEditor.State.{Highlighting, LSP, Parser}
  alias MingaEditor.UI.{Highlight, Theme}

  @text String.duplicate("x", 64)

  setup do
    editor = TestHelpers.base_state(filetype: :text)
    buffer = editor.workspace.buffers.active

    syntax =
      Highlight.new()
      |> Highlight.put_names(["keyword"])
      |> HighlightFixture.with_spans([Span.new(0, 3, 0)], @text)

    editor = editor |> put_syntax(buffer, syntax) |> put_semantic(buffer, [[{4, 7}]])
    %{editor: editor, buffer: buffer, syntax: syntax, intent: Intent.from_editor_state(editor)}
  end

  test "attaching the layers costs the same however many lines and spans they hold", %{
    editor: editor,
    buffer: buffer
  } do
    costs =
      for count <- [10, 40_000] do
        spans = for i <- 0..(count - 1), do: Span.new(i * 4, i * 4 + 3, 0)
        text = Enum.map_join(1..count, "\n", fn _ -> "xxx" end)

        syntax =
          Highlight.new()
          |> Highlight.put_names(["keyword"])
          |> HighlightFixture.with_spans(spans, text)

        semantic = for _ <- 1..count, do: [{0, 3}]

        intent =
          editor
          |> put_syntax(buffer, syntax)
          |> put_semantic(buffer, semantic)
          |> Intent.from_editor_state()

        assert Highlight.has_line_spans?(Intent.displayed_highlights(intent)[buffer])
        :erlang.garbage_collect()
        {:reductions, before_count} = Process.info(self(), :reductions)
        Intent.displayed_highlights(intent)
        {:reductions, after_count} = Process.info(self(), :reductions)
        after_count - before_count
      end

    [small, large] = costs
    assert large <= small * 2
  end

  test "two windows share one highlight and a hidden buffer has none", %{
    intent: intent,
    buffer: buffer
  } do
    window = intent.windows[intent.window_layout.active]
    shown = Intent.displayed_highlights(%{intent | windows: %{1 => window, 2 => window}})
    assert Map.keys(shown) == [buffer]
    assert Intent.displayed_highlights(%{intent | windows: %{}}) == %{}
  end

  test "the parser highlight paints with the buffer's semantic layer attached, its own names untouched",
       %{
         editor: editor,
         intent: intent,
         buffer: buffer,
         syntax: syntax
       } do
    shown = Intent.displayed_highlights(intent)[buffer]
    assert shown == Highlight.with_semantic(syntax, editor.lsp.semantic_tokens[buffer])
    assert Highlight.capture_names(shown) == {"keyword"}

    replaced = put_semantic(editor, buffer, [[{8, 11}]])
    shown = Intent.displayed_highlights(Intent.from_editor_state(replaced))[buffer]
    assert [%{start_col: 8}] = LineSpans.records(shown.semantic.store, 0)
  end

  test "clearing one source leaves the other, and clearing both leaves nothing to paint", %{
    editor: editor,
    buffer: buffer,
    syntax: syntax
  } do
    no_semantic = %{editor | lsp: LSP.clear_semantic_tokens(editor.lsp, buffer)}
    assert Intent.displayed_highlights(Intent.from_editor_state(no_semantic))[buffer] == syntax

    no_syntax = %{editor | parser: Parser.retire_buffer(editor.parser, buffer)}
    semantic_only = Intent.displayed_highlights(Intent.from_editor_state(no_syntax))[buffer]
    assert Highlight.capture_names(semantic_only) == {}
    assert semantic_only.semantic == editor.lsp.semantic_tokens[buffer]

    empty = %{no_syntax | lsp: LSP.clear_semantic_tokens(editor.lsp, buffer)}
    assert Intent.displayed_highlights(Intent.from_editor_state(empty))[buffer] == nil
  end

  test "a semantic-only buffer paints on the frame's theme, and an installed theme change takes effect",
       %{
         editor: editor,
         intent: intent,
         buffer: buffer
       } do
    theme = Theme.get!(:one_light)
    original = Intent.displayed_highlights(intent)[buffer]

    rethemed = %{
      editor
      | parser:
          Parser.accept_highlighting(
            editor.parser,
            Highlighting.retheme_all(editor.parser.highlighting, theme)
          )
    }

    themed = Intent.displayed_highlights(Intent.from_editor_state(rethemed))[buffer]
    refute themed.face_registry == original.face_registry

    semantic_only =
      Intent.from_editor_state(%{editor | parser: Parser.retire_buffer(editor.parser, buffer)})

    original = Intent.displayed_highlights(semantic_only)[buffer]

    themed =
      Intent.displayed_highlights(%{semantic_only | frame: %{semantic_only.frame | theme: theme}})[
        buffer
      ]

    refute themed.face_registry == original.face_registry
  end

  test "face overrides apply to the displayed highlight", %{intent: intent, buffer: buffer} do
    {renderer, input} = BufferChanges.prepare(State.new([]), intent)
    registry = Highlight.new(%{"@lsp.type.variable" => [fg: 0x123456]}).face_registry
    changed = %{intent | frame: %{intent.frame | face_override_registries: %{buffer => registry}}}
    {_renderer, next} = BufferChanges.prepare(renderer, changed)
    assert next.composed_highlights[buffer] == input.composed_highlights[buffer]
    highlight = ContentHelpers.window_highlight(next, next.windows.map[next.windows.active])
    assert highlight.face_registry == registry
  end

  test "an older immutable attempt paints from its own sources after a newer submission", %{
    editor: editor,
    intent: intent,
    buffer: buffer
  } do
    {state, first, _admission} = State.receive_submission(State.new([]), Submission.full(intent))
    {state, old} = BufferChanges.prepare(state, first)

    latest = editor |> put_semantic(buffer, [[{8, 11}]]) |> Intent.from_editor_state()
    {state, latest, _admission} = State.receive_submission(state, Submission.full(latest))
    {state, current} = BufferChanges.prepare(state, latest)
    refute current.composed_highlights[buffer] == old.composed_highlights[buffer]
    {state, retried} = BufferChanges.prepare(state, first)
    assert retried.composed_highlights[buffer] == old.composed_highlights[buffer]
    assert state.semantic_tokens == latest.frame.semantic_tokens
  end

  test "headless construction uses the same displayed highlights", %{
    editor: editor,
    intent: intent
  } do
    {_state, input} = BufferChanges.prepare(State.new([]), intent)
    assert Input.from_editor_state(editor).composed_highlights == input.composed_highlights
  end

  defp put_syntax(editor, buffer, syntax) do
    highlighting = Highlighting.put_highlight(editor.parser.highlighting, buffer, syntax)
    %{editor | parser: Parser.accept_highlighting(editor.parser, highlighting)}
  end

  # One semantic result: a list of `{start_col, end_col}` tokens for each line.
  defp put_semantic(editor, buffer, lines) do
    lines =
      lines
      |> Enum.map(fn tokens ->
        for {start_col, end_col} <- tokens,
            into: <<>>,
            do: LineSpans.line_record(start_col, end_col, 0, 0, 2)
      end)
      |> List.to_tuple()

    %{
      editor
      | lsp: LSP.accept_semantic_tokens(editor.lsp, buffer, {"@lsp.type.variable"}, lines, 0)
    }
  end
end
