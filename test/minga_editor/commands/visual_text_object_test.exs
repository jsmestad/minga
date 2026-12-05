defmodule MingaEditor.Commands.VisualTextObjectTest do
  use ExUnit.Case, async: true

  alias Minga.Buffer.Process, as: BufferProcess
  alias Minga.Mode.VisualState
  alias MingaEditor.Commands.Visual
  alias MingaEditor.State, as: EditorState
  alias MingaEditor.Session.State, as: SessionState

  defp start_buffer(content) do
    start_supervised!({BufferProcess, content: content})
  end

  defp build_state(buf, anchor \\ {0, 0}) do
    state = %EditorState{
      frontend: %MingaEditor.State.Frontend{port_manager: nil},
      workspace: %SessionState{buffers: %MingaEditor.State.Buffers{active: buf, list: [buf]}}
    }

    then(state, fn state ->
      %{
        state
        | workspace:
            then(state.workspace, fn workspace ->
              MingaEditor.Session.State.transition_mode(workspace, :visual, %VisualState{
                visual_anchor: anchor,
                visual_type: :char
              })
            end)
      }
    end)
  end

  describe "visual around-word text object" do
    for {label, content, cursor, remaining, deleted} <- [
          {"within a row", "one   two three", {0, 4}, "one three", "   two"},
          {"across rows", "one  \n  two three", {0, 4}, "one three", "  \n  two"},
          {"from an empty row", "one\n\ntwo three", {1, 0}, "one\n three", "\ntwo"}
        ] do
      test "vaw on blanks #{label} selects the following word" do
        buf = start_buffer(unquote(content))
        BufferProcess.move_to(buf, unquote(cursor))
        state = build_state(buf, unquote(cursor))

        selected = Visual.execute(state, {:visual_text_object, :around, :word})
        result = Visual.execute(selected, :delete_visual_selection)

        assert BufferProcess.content(buf) == unquote(remaining)

        assert MingaEditor.State.Registers.get(result.workspace.editing.reg, "") ==
                 {unquote(deleted), :charwise}
      end
    end

    test "vaw with no following object leaves the existing visual selection intact" do
      buf = start_buffer("one   ")
      BufferProcess.move_to(buf, {0, 4})
      state = build_state(buf, {0, 3})

      result = Visual.execute(state, {:visual_text_object, :around, :word})

      assert result.workspace.editing.mode_state.visual_anchor == {0, 3}
      assert result.workspace.editing.mode_state.visual_type == :char
      assert BufferProcess.cursor(buf) == {0, 4}
    end
  end

  describe "visual delimiter text objects" do
    test "inner selection on a nested opener preserves the surrounding pair" do
      buf = start_buffer("(a (b) c)")
      BufferProcess.move_to(buf, {0, 3})
      state = build_state(buf, {0, 3})

      selected = Visual.execute(state, {:visual_text_object, :inner, {:paren, "(", ")"}})
      result = Visual.execute(selected, :delete_visual_selection)

      assert BufferProcess.content(buf) == "(a () c)"
      assert MingaEditor.State.Registers.get(result.workspace.editing.reg, "") == {"b", :charwise}
    end

    test "an empty inner pair does not replace the existing visual selection with delimiters" do
      buf = start_buffer("(a () c)")
      BufferProcess.move_to(buf, {0, 3})
      state = build_state(buf, {0, 2})

      selected = Visual.execute(state, {:visual_text_object, :inner, {:paren, "(", ")"}})

      assert selected.workspace.editing.mode_state.visual_anchor == {0, 2}
      assert BufferProcess.cursor(buf) == {0, 3}
    end
  end

  describe "visual paragraph and sentence text objects" do
    test "vip selects the current paragraph range as linewise" do
      buf = start_buffer("one\ntwo\n\nthree")
      BufferProcess.move_to(buf, {1, 1})
      state = build_state(buf)

      new_state = Visual.execute(state, {:visual_text_object, :inner, :paragraph})

      assert new_state.workspace.editing.mode_state.visual_anchor == {0, 0}
      assert new_state.workspace.editing.mode_state.visual_type == :line
      assert BufferProcess.cursor(buf) == {1, 2}
    end

    test "vap selects the paragraph plus trailing blank line" do
      buf = start_buffer("one\ntwo\n\nthree")
      BufferProcess.move_to(buf, {0, 1})
      state = build_state(buf)

      new_state = Visual.execute(state, {:visual_text_object, :around, :paragraph})

      assert new_state.workspace.editing.mode_state.visual_anchor == {0, 0}
      assert new_state.workspace.editing.mode_state.visual_type == :line
      assert BufferProcess.cursor(buf) == {2, 0}
    end

    test "vis selects the current sentence range" do
      buf = start_buffer("First. Second sentence!")
      BufferProcess.move_to(buf, {0, 10})
      state = build_state(buf)

      new_state = Visual.execute(state, {:visual_text_object, :inner, :sentence})

      assert new_state.workspace.editing.mode_state.visual_anchor == {0, 7}
      assert BufferProcess.cursor(buf) == {0, 22}
    end

    test "vas selects the sentence plus trailing whitespace" do
      buf = start_buffer("Hello.   Bye.")
      BufferProcess.move_to(buf, {0, 1})
      state = build_state(buf)

      new_state = Visual.execute(state, {:visual_text_object, :around, :sentence})

      assert new_state.workspace.editing.mode_state.visual_anchor == {0, 0}
      assert BufferProcess.cursor(buf) == {0, 8}
    end

    test "vas on whitespace selects the following sentence" do
      buf = start_buffer("Hello.   Bye.")
      BufferProcess.move_to(buf, {0, 7})
      state = build_state(buf)

      new_state = Visual.execute(state, {:visual_text_object, :around, :sentence})

      assert new_state.workspace.editing.mode_state.visual_anchor == {0, 6}
      assert BufferProcess.cursor(buf) == {0, 12}
    end

    test "vip then delete removes whole lines linewise" do
      buf = start_buffer("one\ntwo\n\nthree")
      BufferProcess.move_to(buf, {1, 1})
      state = build_state(buf)

      selected = Visual.execute(state, {:visual_text_object, :inner, :paragraph})
      new_state = Visual.execute(selected, :delete_visual_selection)

      assert BufferProcess.content(buf) == "\nthree"

      assert MingaEditor.State.Registers.get(new_state.workspace.editing.reg, "") ==
               {"one\ntwo\n", :linewise}
    end
  end
end
