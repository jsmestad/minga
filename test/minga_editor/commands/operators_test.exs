defmodule MingaEditor.Commands.OperatorsTest do
  @moduledoc """
  Layer 0/1 command-state tests for counted line operators (delete_lines_counted, change_lines_counted, yank_lines_counted) in MingaEditor.Commands.Operators.

  Calls `Operators.execute/2` directly on constructed EditorState structs with a real BufferProcess. No Editor GenServer needed.
  """
  use ExUnit.Case, async: true

  alias Minga.Buffer.Process, as: BufferProcess
  alias MingaEditor.Commands.Operators
  alias MingaEditor.State, as: EditorState
  alias MingaEditor.State.Registers
  alias MingaEditor.Session.State, as: SessionState

  defp start_buffer(content) do
    start_supervised!({BufferProcess, content: content})
  end

  defp build_state(buf) do
    %EditorState{
      frontend: %MingaEditor.State.Frontend{port_manager: nil},
      workspace: %SessionState{buffers: %MingaEditor.State.Buffers{active: buf, list: [buf]}}
    }
  end

  defp register_entry(state, name \\ "") do
    Registers.get(state.workspace.editing.reg, name)
  end

  test "counted line-end delete is one undo range" do
    buf = start_buffer("ab\ncd\nef")
    state = build_state(buf)

    Operators.execute(state, {:delete_motion_counted, :line_end, 2})

    assert BufferProcess.content(buf) == "ef"
    assert :ok = BufferProcess.undo(buf)
    assert BufferProcess.content(buf) == "ab\ncd\nef"
  end

  test "line-end yank and delete share the same CRLF content endpoint" do
    buf = start_buffer("alpha\r\nbeta\ngamma\r\n")
    state = build_state(buf)
    BufferProcess.move_to(buf, {0, 1})

    state = Operators.execute(state, {:yank_motion, :line_end})
    assert register_entry(state) == {"lpha", :charwise}
    assert BufferProcess.content(buf) == "alpha\r\nbeta\ngamma\r\n"

    state = Operators.execute(state, {:delete_motion, :line_end})
    assert register_entry(state) == {"lpha", :charwise}
    assert BufferProcess.content(buf) == "a\r\nbeta\ngamma\r\n"
  end

  test "counted yank crosses earlier CRLF but not the target separator" do
    buf = start_buffer("alpha\r\n\r\ngamma\n")
    state = build_state(buf)
    BufferProcess.move_to(buf, {0, 1})

    state = Operators.execute(state, {:yank_motion_counted, :line_end, 2})
    assert register_entry(state) == {"lpha\r\n", :charwise}
    assert BufferProcess.content(buf) == "alpha\r\n\r\ngamma\n"
  end

  # ── delete_lines_counted ───────────────────────────────────────────────

  describe "delete_lines_counted" do
    test "1 (dd) deletes the current line" do
      buf = start_buffer("hello\nworld\nfoo")
      state = build_state(buf)

      new_state = Operators.execute(state, {:delete_lines_counted, 1})

      assert BufferProcess.content(buf) == "world\nfoo"
      assert register_entry(new_state) == {"hello\n", :linewise}
    end

    test "2dd deletes two lines from cursor" do
      buf = start_buffer("aaa\nbbb\nccc\nddd")
      state = build_state(buf)

      new_state = Operators.execute(state, {:delete_lines_counted, 2})

      assert BufferProcess.content(buf) == "ccc\nddd"
      assert register_entry(new_state) == {"aaa\nbbb\n", :linewise}
    end

    test "3dd deletes three lines from cursor" do
      buf = start_buffer("line1\nline2\nline3\nline4\nline5")
      state = build_state(buf)

      new_state = Operators.execute(state, {:delete_lines_counted, 3})

      assert BufferProcess.content(buf) == "line4\nline5"
      assert register_entry(new_state) == {"line1\nline2\nline3\n", :linewise}
    end

    test "2dd from middle line deletes that line and next" do
      buf = start_buffer("aaa\nbbb\nccc\nddd")
      BufferProcess.move_to(buf, {1, 0})
      state = build_state(buf)

      new_state = Operators.execute(state, {:delete_lines_counted, 2})

      assert BufferProcess.content(buf) == "aaa\nddd"
      assert register_entry(new_state) == {"bbb\nccc\n", :linewise}
    end

    test "count exceeding buffer clamps to last line" do
      buf = start_buffer("aaa\nbbb")
      state = build_state(buf)

      new_state = Operators.execute(state, {:delete_lines_counted, 5})

      assert BufferProcess.content(buf) == ""
      assert register_entry(new_state) == {"aaa\nbbb\n", :linewise}
    end

    test "dd on single line clears buffer" do
      buf = start_buffer("only line")
      state = build_state(buf)

      new_state = Operators.execute(state, {:delete_lines_counted, 1})

      assert BufferProcess.content(buf) == ""
      assert register_entry(new_state) == {"only line\n", :linewise}
    end

    test "deleted text goes to unnamed register, not yank register 0" do
      buf = start_buffer("aaa\nbbb\nccc")
      state = build_state(buf)

      new_state = Operators.execute(state, {:delete_lines_counted, 2})

      assert register_entry(new_state, "") == {"aaa\nbbb\n", :linewise}
      assert register_entry(new_state, "0") == nil
    end

    test "cursor on last line with count > 1 deletes only that line" do
      buf = start_buffer("aaa\nbbb\nccc")
      BufferProcess.move_to(buf, {2, 0})
      state = build_state(buf)

      new_state = Operators.execute(state, {:delete_lines_counted, 3})

      assert BufferProcess.content(buf) == "aaa\nbbb"
      assert register_entry(new_state) == {"ccc\n", :linewise}
    end
  end

  # ── change_lines_counted ───────────────────────────────────────────────

  describe "change_lines_counted" do
    test "cc clears current line" do
      buf = start_buffer("hello\nworld\nfoo")
      state = build_state(buf)

      new_state = Operators.execute(state, {:change_lines_counted, 1})

      content = BufferProcess.content(buf)
      refute String.contains?(content, "hello")
      assert String.contains?(content, "world")
      assert register_entry(new_state) == {"hello\n", :linewise}
    end

    test "2cc deletes both lines, register has both" do
      buf = start_buffer("aaa\nbbb\nccc\nddd")
      state = build_state(buf)

      new_state = Operators.execute(state, {:change_lines_counted, 2})

      content = BufferProcess.content(buf)
      refute String.contains?(content, "aaa")
      refute String.contains?(content, "bbb")
      assert String.contains?(content, "ccc")
      assert register_entry(new_state) == {"aaa\nbbb\n", :linewise}
    end
  end

  # ── yank_lines_counted ────────────────────────────────────────────────

  describe "yank_lines_counted" do
    test "yy yanks current line without modifying buffer" do
      buf = start_buffer("hello\nworld")
      state = build_state(buf)

      new_state = Operators.execute(state, {:yank_lines_counted, 1})

      assert BufferProcess.content(buf) == "hello\nworld"
      assert register_entry(new_state) == {"hello\n", :linewise}
    end

    test "2yy yanks two lines without modifying buffer" do
      buf = start_buffer("aaa\nbbb\nccc")
      state = build_state(buf)

      new_state = Operators.execute(state, {:yank_lines_counted, 2})

      assert BufferProcess.content(buf) == "aaa\nbbb\nccc"
      assert register_entry(new_state) == {"aaa\nbbb\n", :linewise}
    end

    test "yank stores in both unnamed and yank register 0" do
      buf = start_buffer("aaa\nbbb\nccc")
      state = build_state(buf)

      new_state = Operators.execute(state, {:yank_lines_counted, 2})

      assert register_entry(new_state, "") == {"aaa\nbbb\n", :linewise}
      assert register_entry(new_state, "0") == {"aaa\nbbb\n", :linewise}
    end

    test "yank count exceeding buffer clamps to last line" do
      buf = start_buffer("aaa\nbbb")
      state = build_state(buf)

      new_state = Operators.execute(state, {:yank_lines_counted, 5})

      assert BufferProcess.content(buf) == "aaa\nbbb"
      assert register_entry(new_state) == {"aaa\nbbb\n", :linewise}
    end
  end

  # ── paragraph text object operators ─────────────────────────────────────────

  describe "paragraph text object operators" do
    test "dip deletes the current paragraph linewise" do
      buf = start_buffer("one\ntwo\n\nthree")
      BufferProcess.move_to(buf, {1, 0})
      state = build_state(buf)

      new_state = Operators.execute(state, {:delete_text_object, :inner, :paragraph})

      assert BufferProcess.content(buf) == "\nthree"
      assert register_entry(new_state) == {"one\ntwo\n", :linewise}
    end

    test "yap yanks paragraph plus trailing blank line as linewise" do
      buf = start_buffer("one\ntwo\n\nthree")
      BufferProcess.move_to(buf, {0, 0})
      state = build_state(buf)

      new_state = Operators.execute(state, {:yank_text_object, :around, :paragraph})

      assert BufferProcess.content(buf) == "one\ntwo\n\nthree"
      assert register_entry(new_state) == {"one\ntwo\n\n", :linewise}
      assert register_entry(new_state, "0") == {"one\ntwo\n\n", :linewise}
    end

    test "cip clears the current line instead of deleting all selected lines" do
      buf = start_buffer("one\ntwo\n\nthree")
      BufferProcess.move_to(buf, {1, 0})
      state = build_state(buf)

      new_state = Operators.execute(state, {:change_text_object, :inner, :paragraph})

      assert BufferProcess.content(buf) == "\n\nthree"
      assert register_entry(new_state) == {"one\ntwo\n", :linewise}
    end

    test "cap on a blank separator line prefers the following paragraph" do
      buf = start_buffer("one\n\nthree\n\nfour")
      BufferProcess.move_to(buf, {1, 0})
      state = build_state(buf)

      new_state = Operators.execute(state, {:change_text_object, :around, :paragraph})

      assert BufferProcess.content(buf) == "one\n\n\nfour"
      assert register_entry(new_state) == {"three\n\n", :linewise}
    end

    test "dap on a blank separator line deletes the following paragraph linewise" do
      buf = start_buffer("one\n\nthree\n\nfour")
      BufferProcess.move_to(buf, {1, 0})
      state = build_state(buf)

      new_state = Operators.execute(state, {:delete_text_object, :around, :paragraph})

      assert BufferProcess.content(buf) == "one\n\nfour"
      assert register_entry(new_state) == {"three\n\n", :linewise}
    end
  end

  # ── sentence text object operators ───────────────────────────────────────────

  describe "sentence text object operators" do
    test "dis on leading whitespace selects the whole sentence" do
      buf = start_buffer("  Hello. Bye.")
      BufferProcess.move_to(buf, {0, 0})
      state = build_state(buf)

      new_state = Operators.execute(state, {:delete_text_object, :inner, :sentence})

      assert BufferProcess.content(buf) == " Bye."
      assert register_entry(new_state) == {"  Hello.", :charwise}
    end

    test "cis on leading whitespace selects the whole sentence and enters insert" do
      buf = start_buffer("  Hello. Bye.")
      BufferProcess.move_to(buf, {0, 0})
      state = build_state(buf)

      new_state = Operators.execute(state, {:change_text_object, :inner, :sentence})

      assert BufferProcess.content(buf) == " Bye."
      assert register_entry(new_state) == {"  Hello.", :charwise}
    end

    test "das on trailing whitespace is a no-op" do
      buf = start_buffer("Hello.   ")
      BufferProcess.move_to(buf, {0, 7})
      state = build_state(buf)

      new_state = Operators.execute(state, {:delete_text_object, :around, :sentence})

      assert BufferProcess.content(buf) == "Hello.   "
      assert register_entry(new_state) == nil
    end

    test "yas on trailing whitespace is a no-op" do
      buf = start_buffer("Hello.   ")
      BufferProcess.move_to(buf, {0, 7})
      state = build_state(buf)

      new_state = Operators.execute(state, {:yank_text_object, :around, :sentence})

      assert BufferProcess.content(buf) == "Hello.   "
      assert register_entry(new_state) == nil
    end
  end
end
