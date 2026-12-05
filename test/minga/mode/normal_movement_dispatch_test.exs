defmodule Minga.Mode.NormalMovementDispatchTest do
  @moduledoc """
  Layer 0 key dispatch coverage for normal-mode movement and scroll bindings.

  These tests classify the key-to-command behavior that used to live in editor GenServer movement tests. They assert `Minga.Mode.process/3` command tuples directly, without starting buffers or an editor.
  """
  use ExUnit.Case, async: true

  alias Minga.Keymap.Defaults
  alias Minga.Mode

  @ctrl 0x02
  @arrow_left 57_350
  @arrow_right 57_351
  @arrow_up 57_352
  @arrow_down 57_353

  describe "Layer 0 pure key dispatch — movement commands" do
    test "normal movement keys return command tuples" do
      assert_commands(?h, [:move_left])
      assert_commands(?j, [:move_down])
      assert_commands(?k, [:move_up])
      assert_commands(?l, [:move_right])
      assert_commands(?0, [:move_to_line_start])
      assert_commands(?$, [:move_to_line_end])
    end

    test "arrow keys return movement command tuples" do
      assert_commands(@arrow_left, [:move_left])
      assert_commands(@arrow_right, [:move_right])
      assert_commands(@arrow_up, [:move_up])
      assert_commands(@arrow_down, [:move_down])
    end

    test "unknown normal-mode keys are ignored" do
      assert Mode.process(:normal, {57_376, 0}, Mode.initial_state()) ==
               {:normal, [], Mode.initial_state()}
    end
  end

  describe "Layer 0 pure key dispatch — count prefixes" do
    test "count prefixes expand the next movement command" do
      {:normal, [], state} = Mode.process(:normal, {?3, 0}, Mode.initial_state())

      assert Mode.process(:normal, {?l, 0}, state) ==
               {:normal, [:move_right, :move_right, :move_right], Mode.initial_state()}
    end

    test "count prefixes expand vertical movement commands" do
      {:normal, [], state} = Mode.process(:normal, {?2, 0}, Mode.initial_state())

      assert Mode.process(:normal, {?j, 0}, state) ==
               {:normal, [:move_down, :move_down], Mode.initial_state()}
    end

    test "count before a leader sequence is discarded instead of multiplying commands" do
      {:normal, [], counted} = Mode.process(:normal, {?3, 0}, leader_state())
      {:normal, leader_start_commands, leader} = Mode.process(:normal, {32, 0}, counted)
      {:normal, progress_commands, leader} = Mode.process(:normal, {?w, 0}, leader)
      {:normal, split_commands, finished} = Mode.process(:normal, {?v, 0}, leader)

      assert match?([{:leader_start, _node}], leader_start_commands)
      assert match?([{:leader_progress, _node}], progress_commands)
      assert split_commands == [:leader_cancel, :split_vertical]
      assert finished.count == nil
      assert finished.leader_node == nil
    end

    test "count before a prefix-trie command is discarded instead of multiplying the command" do
      {:normal, [], counted} = Mode.process(:normal, {?3, 0}, Mode.initial_state())
      {:normal, [], prefix} = Mode.process(:normal, {?g, 0}, counted)

      assert Mode.process(:normal, {?d, 0}, prefix) ==
               {:normal, [:goto_definition], Mode.initial_state()}
    end

    test "Escape cancels a counted prefix before the next normal command" do
      {:normal, [], counted} = Mode.process(:normal, {?2, 0}, Mode.initial_state())
      {:normal, [], prefixed} = Mode.process(:normal, {?g, 0}, counted)
      {:normal, [], cancelled} = Mode.process(:normal, {27, 0}, prefixed)

      assert cancelled == Mode.initial_state()

      assert Mode.process(:normal, {?j, 0}, cancelled) ==
               {:normal, [:move_down], Mode.initial_state()}
    end

    test "gg consumes a count as a target line instead of repeating the prefix command" do
      {:normal, [], counted} = Mode.process(:normal, {?5, 0}, Mode.initial_state())
      {:normal, [], prefix} = Mode.process(:normal, {?g, 0}, counted)

      assert Mode.process(:normal, {?g, 0}, prefix) ==
               {:normal, [{:goto_line, 5}], Mode.initial_state()}
    end
  end

  describe "Layer 0 pure key dispatch — page and viewport scroll commands" do
    test "ctrl page keys return scroll command tuples" do
      assert_commands(?d, @ctrl, [:half_page_down])
      assert_commands(?u, @ctrl, [:half_page_up])
      assert_commands(?f, @ctrl, [:page_down])
      assert_commands(?b, @ctrl, [:page_up])
      assert_commands(?e, @ctrl, [:scroll_down_line])
      assert_commands(?y, @ctrl, [:scroll_up_line])
    end

    test "z-prefixed scroll keys return viewport positioning commands" do
      {:normal, [], state} = Mode.process(:normal, {?z, 0}, Mode.initial_state())

      assert Mode.process(:normal, {?z, 0}, state) ==
               {:normal, [:scroll_center], Mode.initial_state()}

      {:normal, [], state} = Mode.process(:normal, {?z, 0}, Mode.initial_state())

      assert Mode.process(:normal, {?t, 0}, state) ==
               {:normal, [:scroll_cursor_top], Mode.initial_state()}

      {:normal, [], state} = Mode.process(:normal, {?z, 0}, Mode.initial_state())

      assert Mode.process(:normal, {?b, 0}, state) ==
               {:normal, [:scroll_cursor_bottom], Mode.initial_state()}
    end
  end

  describe "Layer 0 pure key dispatch — find-char commands" do
    test "find-char keys wait for a target and return tagged command tuples" do
      assert_find_char(?f, :f)
      assert_find_char(?F, :F)
      assert_find_char(?t, :t)
      assert_find_char(?T, :T)
    end

    test "Escape cancels a pending find, its count and a chosen register, and shows nothing pending" do
      for prefix <- [?f, ?F, ?t, ?T] do
        {:normal, [], waiting} =
          Mode.process(:normal, {prefix, 0}, %{Mode.initial_state() | count: 3})

        assert Mode.pending_keys(:normal, waiting) == "3" <> <<prefix::utf8>>

        assert {:normal, [{:select_register, "\""}], cancelled} =
                 Mode.process(:normal, {27, 0}, waiting)

        assert Mode.pending_keys(:normal, cancelled) == ""
      end
    end

    test "a key that cannot be a find target cancels the find instead of leaving it pending" do
      for key <- [{13, 0}, {?a, @ctrl}, {@arrow_left, 0}] do
        {:normal, [], waiting} = Mode.process(:normal, {?F, 0}, Mode.initial_state())
        assert {:normal, [], cancelled} = Mode.process(:normal, key, waiting)
        assert Mode.pending_keys(:normal, cancelled) == ""
      end
    end

    test "repeat find keys return repeat command tuples" do
      assert_commands(?;, [{:repeat_find_char, 1}])
      assert_commands(?,, [{:repeat_find_char_reverse, 1}])
    end
  end

  defp leader_state do
    %{Mode.initial_state() | leader_trie: Defaults.leader_trie()}
  end

  defp assert_commands(codepoint, expected_commands),
    do: assert_commands(codepoint, 0, expected_commands)

  defp assert_commands(codepoint, mods, expected_commands) do
    assert Mode.process(:normal, {codepoint, mods}, Mode.initial_state()) ==
             {:normal, expected_commands, Mode.initial_state()}
  end

  defp assert_find_char(prefix, direction) do
    {:normal, [], state} = Mode.process(:normal, {prefix, 0}, Mode.initial_state())

    assert Mode.process(:normal, {?a, 0}, state) ==
             {:normal, [{:find_char, direction, "a", 1}], Mode.initial_state()}
  end
end
