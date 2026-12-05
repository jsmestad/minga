defmodule Minga.Mode.CommandTest do
  @moduledoc false
  use ExUnit.Case, async: true

  alias Minga.Mode.Command
  alias Minga.Mode.CommandState

  @enter 13
  @escape 27

  # Build a fresh command-mode state (as injected by the editor).
  defp fresh_state(input \\ ""), do: CommandState.new(input)

  # ── Typing characters ────────────────────────────────────────────────────────

  describe "typing printable characters" do
    test "typing a letter appends it to input" do
      assert {:continue, %{input: "w"}} = Command.handle_key({?w, 0}, fresh_state())
    end

    test "successive characters accumulate in input" do
      {:continue, s1} = Command.handle_key({?w, 0}, fresh_state())
      {:continue, s2} = Command.handle_key({?q, 0}, s1)
      assert s2.input == "wq"
    end

    test "typing a space appends it to input" do
      assert {:continue, %{input: "e "}} = Command.handle_key({?\s, 0}, fresh_state("e"))
    end

    test "typing a digit appends it to input" do
      assert {:continue, %{input: "4"}} = Command.handle_key({?4, 0}, fresh_state())
    end
  end

  # ── Backspace ────────────────────────────────────────────────────────────────

  describe "Backspace (DEL 127)" do
    test "removes last character from a non-empty input" do
      assert {:continue, %{input: "w"}} = Command.handle_key({127, 0}, fresh_state("wq"))
    end

    test "transitions to normal when input becomes empty" do
      assert {:transition, :normal, _} = Command.handle_key({127, 0}, fresh_state("w"))
    end

    test "transitions to normal on backspace with already-empty input" do
      assert {:transition, :normal, _} = Command.handle_key({127, 0}, fresh_state(""))
    end
  end

  describe "Backspace (BS 8)" do
    test "removes last character from a non-empty input" do
      assert {:continue, %{input: "w"}} = Command.handle_key({8, 0}, fresh_state("wq"))
    end

    test "transitions to normal when input becomes empty" do
      assert {:transition, :normal, _} = Command.handle_key({8, 0}, fresh_state("w"))
    end
  end

  # ── Escape ───────────────────────────────────────────────────────────────────

  describe "Escape" do
    test "transitions to normal mode without executing" do
      assert {:transition, :normal, _state} = Command.handle_key({@escape, 0}, fresh_state("wq"))
    end

    test "clears the input in the returned state" do
      {:transition, :normal, state} = Command.handle_key({@escape, 0}, fresh_state("wq"))
      assert state.input == ""
    end
  end

  # ── Enter ────────────────────────────────────────────────────────────────────

  describe "Enter" do
    test ":w → execute {:save, []} then transition to normal" do
      result = Command.handle_key({@enter, 0}, fresh_state("w"))
      assert {:execute_then_transition, [{:execute_ex_command, {:save, []}}], :normal, _} = result
    end

    test ":q → execute {:quit, []} then transition to normal" do
      result = Command.handle_key({@enter, 0}, fresh_state("q"))
      assert {:execute_then_transition, [{:execute_ex_command, {:quit, []}}], :normal, _} = result
    end

    test ":q! → execute {:force_quit, []} then transition to normal" do
      result = Command.handle_key({@enter, 0}, fresh_state("q!"))

      assert {:execute_then_transition, [{:execute_ex_command, {:force_quit, []}}], :normal, _} =
               result
    end

    test ":wq → execute {:save_quit, []} then transition to normal" do
      result = Command.handle_key({@enter, 0}, fresh_state("wq"))

      assert {:execute_then_transition, [{:execute_ex_command, {:save_quit, []}}], :normal, _} =
               result
    end

    test ":wqa → execute {:save_quit_all, []} then transition to normal" do
      result = Command.handle_key({@enter, 0}, fresh_state("wqa"))

      assert {:execute_then_transition, [{:execute_ex_command, {:save_quit_all, []}}], :normal, _} =
               result
    end

    test ":cq → execute {:abort_quit, []} then transition to normal" do
      result = Command.handle_key({@enter, 0}, fresh_state("cq"))

      assert {:execute_then_transition, [{:execute_ex_command, {:abort_quit, []}}], :normal, _} =
               result
    end

    test ":cquit → execute {:abort_quit, []} then transition to normal" do
      result = Command.handle_key({@enter, 0}, fresh_state("cquit"))

      assert {:execute_then_transition, [{:execute_ex_command, {:abort_quit, []}}], :normal, _} =
               result
    end

    test ":e filename → execute {:edit, filename} then transition to normal" do
      result = Command.handle_key({@enter, 0}, fresh_state("e README.md"))

      assert {:execute_then_transition, [{:execute_ex_command, {:edit, "README.md"}}], :normal, _} =
               result
    end

    test ":42 → execute {:goto_line, 42} then transition to normal" do
      result = Command.handle_key({@enter, 0}, fresh_state("42"))

      assert {:execute_then_transition, [{:execute_ex_command, {:goto_line, 42}}], :normal, _} =
               result
    end

    test "unknown command → execute {:unknown, raw} then transition to normal" do
      result = Command.handle_key({@enter, 0}, fresh_state("xyz"))

      assert {:execute_then_transition, [{:execute_ex_command, {:unknown, "xyz"}}], :normal, _} =
               result
    end

    test "input is cleared in the state after enter" do
      {:execute_then_transition, _, :normal, new_state} =
        Command.handle_key({@enter, 0}, fresh_state("w"))

      assert new_state.input == ""
    end
  end

  # ── Ignored keys ─────────────────────────────────────────────────────────────

  describe "ignored keys" do
    test "control characters with modifiers are ignored" do
      assert {:continue, state} = Command.handle_key({?a, 4}, fresh_state("w"))
      assert state.input == "w"
    end

    test "arrow up decrements candidate_index" do
      state = CommandState.new("w") |> CommandState.move_candidate(2)
      assert {:continue, new_state} = Command.handle_key({57_352, 0}, state)
      assert new_state.candidate_index == 1
      assert new_state.input == "w"
    end

    test "arrow down increments candidate_index" do
      state = CommandState.new("w")
      assert {:continue, new_state} = Command.handle_key({57_353, 0}, state)
      assert new_state.candidate_index == 1
      assert new_state.input == "w"
    end

    test "tab returns accept_command_candidate action" do
      state = fresh_state("wri")
      assert {:execute, [{:accept_command_candidate}], ^state} = Command.handle_key({9, 0}, state)
    end

    test "⌃J and ⌃K move through the completion list; the retired ⌃N and ⌃P do nothing" do
      state = CommandState.new("w") |> CommandState.move_candidate(2)

      assert {:continue, %CommandState{candidate_index: 3}} =
               Command.handle_key({?j, 0x02}, state)

      assert {:continue, %CommandState{candidate_index: 1}} =
               Command.handle_key({?k, 0x02}, state)

      assert {:continue, ^state} = Command.handle_key({?n, 0x02}, state)
      assert {:continue, ^state} = Command.handle_key({?p, 0x02}, state)
    end

    test "typing a character resets candidate_index to 0" do
      state = CommandState.new("w") |> CommandState.move_candidate(3)
      assert {:continue, new_state} = Command.handle_key({?r, 0}, state)
      assert new_state.input == "wr"
      assert new_state.candidate_index == 0
    end
  end

  describe "command cursor editing" do
    test "arrows stop at the input boundaries, including empty input" do
      for input <- ["", "a", "a😀e\u0301"] do
        state = fresh_state(input)
        length = String.length(input)
        assert state.cursor == length
        assert {:continue, ^state} = Command.handle_key({57_351, 0}, state)

        start =
          Enum.reduce(0..length, state, fn _, acc ->
            {:continue, next} = Command.handle_key({57_350, 0}, acc)
            next
          end)

        assert start.input == input
        assert start.cursor == 0
        assert {:continue, ^start} = Command.handle_key({57_350, 0}, start)
        assert {:continue, moved} = Command.handle_key({57_351, 0}, start)
        assert moved.cursor == min(1, length)
      end
    end

    test "typing inserts before the cursor and backspace deletes before it" do
      state = fresh_state("%s/foo/baz/g")
      {:continue, state} = Command.handle_key({57_350, 0}, state)
      {:continue, state} = Command.handle_key({57_350, 0}, state)
      {:continue, state} = Command.handle_key({127, 0}, state)
      assert state.input == "%s/foo/ba/g"
      assert state.cursor == 9

      {:continue, state} = Command.handle_key({?r, 0}, state)
      assert state.input == "%s/foo/bar/g"
      assert state.cursor == 10

      assert {:execute_then_transition,
              [{:execute_ex_command, {:substitute, :whole_buffer, "foo", "bar", [:global]}}],
              :normal, %{input: "", cursor: 0}} = Command.handle_key({@enter, 0}, state)
    end

    test "backspace at the start preserves nonempty input and command mode" do
      state = fresh_state("w") |> CommandState.move_cursor(:left)
      assert {:continue, ^state} = Command.handle_key({127, 0}, state)
    end

    test "movement and deletion use graphemes instead of bytes or codepoints" do
      state = fresh_state("a👩‍💻e\u0301z")
      assert state.cursor == 4
      {:continue, state} = Command.handle_key({57_350, 0}, state)
      {:continue, state} = Command.handle_key({8, 0}, state)
      assert state.input == "a👩‍💻z"
      assert state.cursor == 2
      {:continue, state} = Command.handle_key({8, 0}, state)
      assert state.input == "az"
      assert state.cursor == 1
    end

    test "a typed combining character joins the preceding grapheme" do
      state = fresh_state("ez") |> CommandState.move_cursor(:left)
      {:continue, state} = Command.handle_key({0x0301, 0}, state)
      assert state.input == "e\u0301z"
      assert state.cursor == 1
    end

    test "backspace resets a selected completion after editing" do
      state = fresh_state("wri") |> CommandState.move_candidate(2)
      {:continue, state} = Command.handle_key({127, 0}, state)
      assert state.input == "wr"
      assert state.cursor == 2
      assert state.candidate_index == 0
    end
  end

  # ── Normal → Command integration via Mode.process ────────────────────────────

  describe "readline keys" do
    test "each readline key edits the input instead of inserting its letter" do
      cases = [
        {?a, "e foo/bar", 0},
        {?e, "e foo/bar", 9},
        {?w, "e ", 2},
        {?u, "", 0}
      ]

      for {letter, input, cursor} <- cases do
        assert {:continue, %CommandState{input: ^input, cursor: ^cursor}} =
                 Command.handle_key({letter, 0x02}, fresh_state("e foo/bar"))
      end
    end

    test "⌃H deletes like backspace and leaves the command line when the input empties" do
      assert {:continue, %CommandState{input: "w"}} =
               Command.handle_key({?h, 0x02}, fresh_state("wq"))

      assert {:transition, :normal, _state} = Command.handle_key({?h, 0x02}, fresh_state("w"))
    end

    test "an edit that changes the input resets the completion selection" do
      state = CommandState.new("e foo") |> CommandState.move_candidate(2)

      assert {:continue, %CommandState{candidate_index: 0}} =
               Command.handle_key({?w, 0x02}, state)

      assert {:continue, %CommandState{candidate_index: 2}} =
               Command.handle_key({?a, 0x02}, state)
    end
  end

  describe "Normal → : → command mode integration" do
    test "pressing : in normal mode transitions to command mode" do
      alias Minga.Mode

      initial = Mode.initial_state()
      {new_mode, _cmds, _state} = Mode.process(:normal, {?:, 0}, initial)
      assert new_mode == :command
    end

    test "typing w then enter emits :save command" do
      alias Minga.Mode

      # Simulate editor injecting CommandState (as the editor does on : transition)
      cmd_state = %CommandState{}

      # Type "w"
      {_mode, _, state2} = Mode.process(:command, {?w, 0}, cmd_state)
      assert state2.input == "w"

      # Press Enter
      {final_mode, cmds, _} = Mode.process(:command, {@enter, 0}, state2)
      assert final_mode == :normal
      assert {:execute_ex_command, {:save, []}} in cmds
    end
  end
end
