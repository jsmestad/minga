defmodule Minga.Storyboard.SessionParserTest do
  @moduledoc """
  Every storyboard session runs the real tree-sitter parser (#4036): it starts highlighted, and an edit is parsed again, the way it is in the app.
  """

  use ExUnit.Case, async: true

  alias Minga.Test.Storyboard.Registry
  alias Minga.Test.Storyboard.Session

  @moduletag :storyboard

  test "a session starts with the parser's highlights applied" do
    session = Registry.drive("edit.plain")
    assert Session.highlight_span_count(session) > 0
    Session.stop(session)
  end

  test "a settled session already has its parse's fold ranges (#4314)" do
    session = Registry.drive("edit.plain")
    state = Minga.Test.EditorCase.editor_state(session.ctx)
    window = Map.fetch!(state.workspace.windows.map, state.workspace.windows.active)

    assert MingaEditor.HighlightSync.fold_ranges(state, window) != [],
           "the session settled before the parse's fold ranges arrived; its frames draw no fold marks"

    Session.stop(session)
  end

  test "an edit reaches the shared parser, which highlights the new text" do
    session = Registry.drive("edit.plain")
    original = session |> buffer_text() |> byte_size()
    assert highlighted_extent(session) <= original

    session = Session.press(session, "G o : o k esc")
    assert byte_size(buffer_text(session)) > original

    assert eventually(fn -> highlighted_extent(session) > original end),
           "the new line was never highlighted; the session's edits do not reach the shared parser"

    Session.stop(session)
  end

  test "a captured frame waits for the parse of an edit made outside the keys" do
    session = Registry.drive("edit.plain", rendering: :enabled)
    original = session |> buffer_text() |> byte_size()

    # The scripted agent edits the buffer directly, after the session settled; the parse of it arrives asynchronously.
    state = Minga.Test.EditorCase.editor_state(session.ctx)
    :ok = Minga.Buffer.append(state.workspace.buffers.active, "\n:ok\n")
    assert byte_size(buffer_text(session)) > original

    session = Session.await_frame(session)

    assert highlighted_extent(session) > original,
           "the frame was ready before the edit's parse arrived, so the edited line would render without syntax"

    Session.stop(session)
  end

  defp buffer_text(session) do
    state = Minga.Test.EditorCase.editor_state(session.ctx)
    Minga.Buffer.content(state.workspace.buffers.active)
  end

  # The end of the last highlighted span, in bytes: it moves past the old text only after a parse of the edit.
  # The line store follows each edit, so its lines are the buffer's lines.
  defp highlighted_extent(session) do
    state = Minga.Test.EditorCase.editor_state(session.ctx)

    case state
         |> MingaEditor.HighlightSync.get_active_highlight()
         |> MingaEditor.UI.Highlight.syntax()
         |> Minga.Buffer.Syntax.line_store() do
      nil ->
        0

      store ->
        text = Minga.Buffer.content(state.workspace.buffers.active)

        {:ok, spans} =
          Minga.Language.Highlight.LineSpans.expand(
            Minga.Language.Highlight.LineSpans.lines(store),
            text
          )

        spans |> Enum.map(& &1.end_byte) |> Enum.max(fn -> 0 end)
    end
  end

  # The parser answers asynchronously; poll the observable state with a deadline instead of sleeping a fixed time.
  defp eventually(check, deadline \\ System.monotonic_time(:millisecond) + 5_000) do
    cond do
      check.() ->
        true

      System.monotonic_time(:millisecond) > deadline ->
        false

      true ->
        receive do
        after
          10 -> eventually(check, deadline)
        end
    end
  end
end
