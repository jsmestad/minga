defmodule Minga.Mode.Normal do
  @moduledoc """
  Vim Normal mode key handler.

  In Normal mode, keys are interpreted as commands — motions, operators, or
  keys that enter other modes. Digit keys `1`–`9` (and `0` after a count has
  started) accumulate a repeat count stored in the FSM state. The accumulated
  count is applied by the `Minga.Mode` dispatcher when an `:execute` result
  is returned.

  ## Leader key sequences

  Pressing **SPC** (space) enters leader mode. Subsequent keys are looked up in
  the `Minga.Keymap.Defaults` leader trie:

  * **Prefix match** — continue accumulating (`SPC f` waits for `f`, `s`, …).
    The editor starts (or resets) a 300 ms which-key timer. When the timer fires
    the editor shows a popup with the available continuations.
  * **Command match** — the bound command is executed and leader mode ends.
  * **No match** — leader mode is cancelled.

  The FSM state carries `:leader_node` (current trie node, `nil` when not in
  leader mode), `:leader_keys` (list of formatted key strings accumulated so
  far, for status-bar display) and `:leader_stack` (the nodes above the current
  one, innermost first).

  * **Backspace** goes up one level (`SPC a` back to `SPC`), so which-key stays
    open on the parent group. At `SPC` itself it closes which-key.

  ## Supported keys

  | Key      | Action                                 |
  |----------|----------------------------------------|
  | `SPC`    | Enter leader key mode                  |
  | `i`      | Transition to Insert mode              |
  | `a`      | Move right, transition to Insert       |
  | `A`      | Move to line end, transition to Insert |
  | `I`      | Move to line start, transition to Insert |
  | `o`      | Insert line below, transition to Insert |
  | `O`      | Insert line above, transition to Insert |
  | `h`      | Move left                              |
  | `j`      | Move down                              |
  | `k`      | Move up                                |
  | `l`      | Move right                             |
  | `0`      | Move to line start (when no count) or continue count |
  | `1`–`9`  | Accumulate count prefix                |
  | `d`      | Enter operator-pending (delete)        |
  | `c`      | Enter operator-pending (change)        |
  | `y`      | Enter operator-pending (yank)          |
  | `p`      | Paste after cursor                     |
  | `P`      | Paste before cursor                    |
  | `w`      | Word forward                           |
  | `b`      | Word backward                          |
  | `e`      | Word end                               |
  | `$`      | Line end                               |
  | `^`      | First non-blank                        |
  | `G`      | Document end                           |
  | `Escape` | Clear count prefix / cancel leader     |
  | `Ctrl+d`  | Half-page down                       |
  | `Ctrl+u`  | Half-page up                         |
  | `Ctrl+f`  | Full page down                       |
  | `Ctrl+b`  | Full page up                         |
  | Arrow keys | Move in corresponding direction     |
  """

  @behaviour Minga.Mode

  import Bitwise

  alias Minga.Keymap.Bindings
  alias Minga.Mode
  alias Minga.Mode.DescribeKey
  alias Minga.Mode.State, as: ModeState

  # Special codepoints
  @escape 27
  @tab 9
  @space 32
  @backspace 127

  # Modifier flags (mirrors MingaEditor.Frontend.Protocol)
  @ctrl 0x02
  @alt 0x04
  @cmd 0x08

  # Normal-mode prefix trie (g, z, [, ]) — must be defined before handle_key
  @prefix_trie Minga.Keymap.NormalPrefixes.trie()

  # Arrow key codepoints sent by libvaxis
  @arrow_up 57_352
  @arrow_down 57_353
  @arrow_left 57_350
  @arrow_right 57_351

  @impl Mode
  @doc """
  Handles a key event in Normal mode.

  Returns a `t:Minga.Mode.result/0` indicating the FSM transition and
  any commands to execute.
  """
  @spec handle_key(Mode.key(), Mode.state()) :: Mode.result()

  # ── Describe key (SPC h k) ───────────────────────────────────────────────
  # Must be before leader key handling so SPC in describe-key mode doesn't
  # trigger the normal leader sequence.

  # Escape cancels describe-key
  def handle_key({@escape, _mods}, %ModeState{describe_key: %DescribeKey{}} = state) do
    {:continue, %{state | describe_key: nil}}
  end

  # SPC while in describe-key (not already walking leader trie) → start walking leader trie
  def handle_key(
        {@space, 0},
        %ModeState{describe_key: %DescribeKey{leader_node: nil}} = state
      ) do
    {:continue,
     %{state | describe_key: %DescribeKey{leader_node: state.leader_trie, keys: ["SPC"]}}}
  end

  # Key while walking leader trie in describe-key mode
  def handle_key(
        key,
        %ModeState{describe_key: %DescribeKey{leader_node: node, keys: dk_keys}} = state
      )
      when is_map(node) do
    formatted = Bindings.format_key(key)
    keys_so_far = [formatted | dk_keys]

    case Bindings.lookup(node, key) do
      {:command, command} ->
        child = node.children[key]
        description = child.description || ""
        key_str = keys_so_far |> Enum.reverse() |> Enum.join(" ")

        {:execute, {:describe_key_result, key_str, command, description},
         %{state | describe_key: nil}}

      {:prefix, sub_node} ->
        {:continue,
         %{state | describe_key: %DescribeKey{leader_node: sub_node, keys: keys_so_far}}}

      :not_found ->
        key_str = keys_so_far |> Enum.reverse() |> Enum.join(" ")
        {:execute, {:describe_key_not_found, key_str}, %{state | describe_key: nil}}
    end
  end

  # Any other key while in describe-key (not leader) → look up in normal bindings
  def handle_key(key, %ModeState{describe_key: %DescribeKey{}} = state) do
    formatted = Bindings.format_key(key)

    case Map.fetch(state.normal_bindings, key) do
      {:ok, {command, description}} ->
        {:execute, {:describe_key_result, formatted, command, description},
         %{state | describe_key: nil}}

      :error ->
        {:execute, {:describe_key_not_found, formatted}, %{state | describe_key: nil}}
    end
  end

  # ── Leader key handling ───────────────────────────────────────────────────

  # SPC pressed while not in leader mode → start leader sequence.
  def handle_key({@space, 0}, %ModeState{leader_node: nil} = state) do
    new_state = %{
      state
      | leader_node: state.leader_trie,
        leader_keys: ["SPC"],
        leader_stack: [],
        prefix_node: nil,
        prefix_keys: []
    }

    {:execute, {:leader_start, state.leader_trie}, new_state, :preserve_count}
  end

  # SPC pressed while already in leader mode: if the current node has a
  # space binding, execute it (enables SPC SPC); otherwise cancel and restart.
  # Close which-key before the selected command opens its own surface.
  def handle_key({@space, 0}, %ModeState{leader_node: node} = state) when is_map(node) do
    case Bindings.lookup(node, {@space, 0}) do
      {:command, command} ->
        new_state = %{state | leader_node: nil, leader_keys: [], leader_stack: []}
        execute_discarding_count([:leader_cancel, command], new_state)

      {:prefix, sub_node} ->
        execute_discarding_count(
          {:leader_progress, sub_node},
          descend(state, {@space, 0}, sub_node)
        )

      :not_found ->
        new_state = %{
          state
          | leader_node: state.leader_trie,
            leader_keys: ["SPC"],
            leader_stack: []
        }

        execute_discarding_count([:leader_cancel, {:leader_start, state.leader_trie}], new_state)
    end
  end

  # Backspace below the top of a leader sequence goes up one level and keeps
  # which-key open on the parent group (docs/design/surfaces.md, Which-key). At `SPC`
  # itself the stack is empty, so Backspace falls through and cancels.
  def handle_key(
        {@backspace, 0},
        %ModeState{leader_node: node, leader_stack: [parent | stack]} = state
      )
      when is_map(node) do
    new_state = %{
      state
      | leader_node: parent,
        leader_keys: tl(state.leader_keys),
        leader_stack: stack
    }

    {:execute, {:leader_progress, parent}, new_state, :preserve_count}
  end

  # Any other key while in leader mode → walk the trie.
  def handle_key(key, %ModeState{leader_node: node} = state) when is_map(node) do
    case Bindings.lookup(node, key) do
      :not_found ->
        new_state = %{
          state
          | leader_node: nil,
            leader_keys: [],
            leader_stack: [],
            count: nil,
            pending: nil
        }

        execute_discarding_count(:leader_cancel, new_state)

      {:prefix, sub_node} ->
        {:execute, {:leader_progress, sub_node}, descend(state, key, sub_node), :preserve_count}

      {:command, command} when command in [:keep_minga_change, :reject_minga_change] ->
        new_state = %{state | leader_node: nil, leader_keys: [], leader_stack: []}
        execute_discarding_count([:leader_cancel, {command, state.count}], new_state)

      {:command, command} ->
        new_state = %{state | leader_node: nil, leader_keys: [], leader_stack: []}
        execute_discarding_count([:leader_cancel, command], new_state)
    end
  end

  # ── Pending completions ────────────────────────────────────────────────────
  # Placed FIRST (before count prefix and all other handlers) so that any
  # pending multi-key sequence takes priority regardless of which codepoint
  # the user presses next — including 0, digits, or normal motion keys.

  # Complete register selection: " + valid register char
  # Valid: a-z, A-Z, 0, +, _, " (unnamed)
  def handle_key(
        {char, 0},
        %ModeState{pending: :register, count: count} = state
      )
      when is_integer(count) and
             (char in ?a..?z or char in ?A..?Z or char == ?0 or
                char == ?+ or char == ?_ or char == ?") do
    {:execute, {:select_register, <<char::utf8>>}, %{state | pending: nil}, :preserve_count}
  end

  def handle_key({char, 0}, %ModeState{pending: :register} = state)
      when char in ?a..?z or char in ?A..?Z or char == ?0 or
             char == ?+ or char == ?_ or char == ?" do
    {:execute, {:select_register, <<char::utf8>>}, %{state | pending: nil}}
  end

  # Cancel register selection on any other key
  def handle_key(_key, %ModeState{pending: :register} = state) do
    {:continue, %{state | pending: nil}}
  end

  # Complete set-mark: m + {a-z}
  def handle_key({char, 0}, %ModeState{pending: {:mark, :set}} = state)
      when char in ?a..?z do
    {:execute, {:set_mark, <<char::utf8>>}, %{state | pending: nil}}
  end

  # Complete jump-to-mark-line: ' + {a-z}
  def handle_key({char, 0}, %ModeState{pending: {:mark, :jump_line}} = state)
      when char in ?a..?z do
    {:execute, {:jump_to_mark_line, <<char::utf8>>}, %{state | pending: nil}}
  end

  # '' → jump to last jump position (line, first non-blank)
  def handle_key({?', 0}, %ModeState{pending: {:mark, :jump_line}} = state) do
    {:execute, :jump_to_last_pos_line, %{state | pending: nil}}
  end

  # Complete jump-to-mark-exact: ` + {a-z}
  def handle_key({char, 0}, %ModeState{pending: {:mark, :jump_exact}} = state)
      when char in ?a..?z do
    {:execute, {:jump_to_mark_exact, <<char::utf8>>}, %{state | pending: nil}}
  end

  # `` → jump to last jump position (exact position)
  def handle_key({?`, 0}, %ModeState{pending: {:mark, :jump_exact}} = state) do
    {:execute, :jump_to_last_pos_exact, %{state | pending: nil}}
  end

  # Cancel pending mark on any other key
  def handle_key(_key, %ModeState{pending: {:mark, _kind}} = state) do
    {:continue, %{state | pending: nil}}
  end

  # Complete macro register selection: q + {a-z} → start recording
  def handle_key({char, 0}, %ModeState{pending: :macro_register} = state)
      when char in ?a..?z do
    {:execute, {:start_macro_recording, <<char::utf8>>}, %{state | pending: nil}}
  end

  # Cancel macro register selection on any other key
  def handle_key(_key, %ModeState{pending: :macro_register} = state) do
    {:continue, %{state | pending: nil}}
  end

  # Complete macro replay: @ + {a-z} → replay macro
  def handle_key({char, 0}, %ModeState{pending: :macro_replay} = state)
      when char in ?a..?z do
    {:execute, {:replay_macro, <<char::utf8>>, state.count || 1},
     %{state | pending: nil, count: nil}}
  end

  # @@ → replay last macro
  def handle_key({?@, 0}, %ModeState{pending: :macro_replay} = state) do
    {:execute, {:replay_last_macro, state.count || 1}, %{state | pending: nil, count: nil}}
  end

  # Cancel macro replay selection on any other key
  def handle_key(_key, %ModeState{pending: :macro_replay} = state) do
    {:continue, %{state | pending: nil}}
  end

  # ── Complete find-char motion (must be before letter key handlers) ────────

  # When pending find is set (after f/F/t/T), any printable character
  # completes the motion. This must appear before the letter key handlers
  # (i, a, o, etc.) to prevent them from matching first.
  # Kitty and NSEvent functional keys (arrows, Home, F-keys) are not text, so they are not targets.
  def handle_key({codepoint, 0}, %ModeState{pending: {:find, dir}} = state)
      when dir in [:f, :F, :t, :T] and codepoint >= 32 and codepoint != 127 and
             codepoint not in 57_344..57_454 and codepoint not in 0xF700..0xF747 do
    char = <<codepoint::utf8>>
    {:execute, {:find_char, dir, char, state.count || 1}, %{state | pending: nil, count: nil}}
  end

  # Escape cancels the whole pending command: the find, its count, and a chosen register, as in Vim.
  def handle_key({@escape, _mods}, %ModeState{pending: {:find, _dir}} = state) do
    {:execute, {:select_register, "\""}, %{state | pending: nil, count: nil}}
  end

  # Any other key that cannot be a find target (a control key, a key with modifiers) cancels the find.
  def handle_key(_key, %ModeState{pending: {:find, _dir}} = state) do
    {:continue, %{state | pending: nil, count: nil}}
  end

  # ── Normal prefix trie (g, z, [, ]) ──────────────────────────────────────
  # Replaces the old pending_g / pending_z / pending_bracket boolean flags.
  # When a prefix key is pressed, we enter trie-walking mode. The next key
  # is looked up in the trie. Found? Execute. Prefix? Keep walking. Not found? Cancel.

  # Trigger keys: start walking the prefix trie.
  def handle_key({key, 0}, %ModeState{prefix_node: nil} = state)
      when key in [?g, ?z, ?], ?[] do
    case Bindings.lookup(@prefix_trie, {key, 0}) do
      {:prefix, sub_node} ->
        formatted = Bindings.format_key({key, 0})
        {:continue, %{state | prefix_node: sub_node, prefix_keys: [formatted]}}

      {:command, command} ->
        dispatch_prefix_command(command, state)

      :not_found ->
        {:continue, state}
    end
  end

  # Walking the prefix trie: resolve the next key.
  def handle_key(key, %ModeState{prefix_node: node} = state) when is_map(node) do
    case Bindings.lookup(node, key) do
      {:prefix, sub_node} ->
        formatted = Bindings.format_key(key)
        new_keys = [formatted | state.prefix_keys]
        {:continue, %{state | prefix_node: sub_node, prefix_keys: new_keys}}

      {:command, command} ->
        dispatch_prefix_command(command, %{state | prefix_node: nil, prefix_keys: []})

      :not_found ->
        {:continue, Mode.clear_pending(state)}
    end
  end

  # ── Count prefix accumulation ─────────────────────────────────────────────

  # Digits 1-9 always start or extend the count.
  def handle_key({digit, 0}, %ModeState{count: count} = state)
      when digit in ?1..?9 do
    digit_value = digit - ?0
    new_count = if count, do: count * 10 + digit_value, else: digit_value
    {:continue, %{state | count: new_count}}
  end

  # `0` continues an in-progress count; otherwise it's the "go to line start" motion.
  def handle_key({?0, 0}, %ModeState{count: count} = state) when is_integer(count) do
    {:continue, %{state | count: count * 10}}
  end

  def handle_key({?0, 0}, state) do
    {:execute, :move_to_line_start, state}
  end

  # ── Mode transitions ──────────────────────────────────────────────────────

  def handle_key({?i, 0}, state) do
    {:transition, :insert, state}
  end

  def handle_key({?a, 0}, state) do
    {:execute_then_transition, [:move_right], :insert, state}
  end

  def handle_key({?A, 0}, state) do
    {:execute_then_transition, [:move_to_line_end, :move_right], :insert, state}
  end

  def handle_key({?I, 0}, state) do
    {:execute_then_transition, [:move_to_line_start], :insert, state}
  end

  def handle_key({?o, 0}, state) do
    {:execute_then_transition, [:insert_line_below], :insert, state}
  end

  def handle_key({?O, 0}, state) do
    {:execute_then_transition, [:insert_line_above], :insert, state}
  end

  # ── Movements ─────────────────────────────────────────────────────────────

  def handle_key({?h, 0}, state) do
    {:execute, :move_left, state}
  end

  def handle_key({?j, 0}, state) do
    {:execute, :move_down, state}
  end

  def handle_key({?k, 0}, state) do
    {:execute, :move_up, state}
  end

  def handle_key({?l, 0}, state) do
    {:execute, :move_right, state}
  end

  # ⌥h ⌥j ⌥k ⌥l are aliases (docs/design/keys.md): ⌥h is SPC c v, ⌥l is SPC c V, ⌥j is ]n and ⌥k is [n.
  def handle_key({?h, mods}, state) when band(mods, @alt) != 0 do
    {:execute, :selection_expand, state}
  end

  def handle_key({?l, mods}, state) when band(mods, @alt) != 0 do
    {:execute, :selection_shrink, state}
  end

  def handle_key({?j, mods}, state) when band(mods, @alt) != 0 do
    {:execute, :nav_next_sibling, state}
  end

  def handle_key({?k, mods}, state) when band(mods, @alt) != 0 do
    {:execute, :nav_prev_sibling, state}
  end

  # Arrow keys
  def handle_key({@arrow_up, _mods}, state) do
    {:execute, :move_up, state}
  end

  def handle_key({@arrow_down, _mods}, state) do
    {:execute, :move_down, state}
  end

  def handle_key({@arrow_left, _mods}, state) do
    {:execute, :move_left, state}
  end

  def handle_key({@arrow_right, _mods}, state) do
    {:execute, :move_right, state}
  end

  # ── Visual mode entry ─────────────────────────────────────────────────────

  # v → characterwise visual mode.
  # The editor injects the :visual_anchor after the transition.
  def handle_key({?v, 0}, %ModeState{} = state) do
    {:transition, :visual, %Minga.Mode.VisualState{count: state.count, visual_type: :char}}
  end

  # V → linewise visual mode.
  def handle_key({?V, 0}, %ModeState{} = state) do
    {:transition, :visual, %Minga.Mode.VisualState{count: state.count, visual_type: :line}}
  end

  # ── Word / line motions ───────────────────────────────────────────────────

  def handle_key({?w, 0}, state) do
    {:execute, :word_forward, state}
  end

  def handle_key({?b, 0}, state) do
    {:execute, :word_backward, state}
  end

  def handle_key({?e, 0}, state) do
    {:execute, :word_end, state}
  end

  def handle_key({?$, 0}, state) do
    {:execute, :move_to_line_end, state}
  end

  def handle_key({?^, 0}, state) do
    {:execute, :move_to_first_non_blank, state}
  end

  def handle_key({?G, 0}, %ModeState{count: nil} = state) do
    {:execute, :move_to_document_end, state}
  end

  # G with count → go to line N
  def handle_key({?G, 0}, %ModeState{count: count} = state) when is_integer(count) do
    {:execute, {:goto_line, count}, %{state | count: nil}}
  end

  # (g, z, ], [ prefix sequences are handled by the prefix trie above)
  # ── Find-char motions (f/F/t/T) ──────────────────────────────────────────

  def handle_key({?f, 0}, state) do
    {:continue, %{state | pending: {:find, :f}}}
  end

  def handle_key({?F, 0}, state) do
    {:continue, %{state | pending: {:find, :F}}}
  end

  def handle_key({?t, 0}, state) do
    {:continue, %{state | pending: {:find, :t}}}
  end

  def handle_key({?T, 0}, state) do
    {:continue, %{state | pending: {:find, :T}}}
  end

  # ── Repeat find-char (;  ,) ─────────────────────────────────────────────

  def handle_key({?;, 0}, state) do
    {:execute, {:repeat_find_char, state.count || 1}, %{state | count: nil}}
  end

  def handle_key({?,, 0}, state) do
    {:execute, {:repeat_find_char_reverse, state.count || 1}, %{state | count: nil}}
  end

  # ── Bracket matching (%) ─────────────────────────────────────────────────

  def handle_key({?%, 0}, state) do
    {:execute, :match_bracket, state}
  end

  # ── Paragraph motions ({ / }) ────────────────────────────────────────────

  def handle_key({?{, 0}, state) do
    {:execute, :paragraph_backward, state}
  end

  def handle_key({?}, 0}, state) do
    {:execute, :paragraph_forward, state}
  end

  # ── Screen-relative motions (H / M / L) ─────────────────────────────────

  def handle_key({?H, 0}, state) do
    {:execute, {:move_to_screen, :top}, state}
  end

  def handle_key({?M, 0}, state) do
    {:execute, {:move_to_screen, :middle}, state}
  end

  def handle_key({?L, 0}, state) do
    {:execute, {:move_to_screen, :bottom}, state}
  end

  # ── WORD motions (W / B / E) ─────────────────────────────────────────────

  def handle_key({?W, 0}, state) do
    {:execute, :word_forward_big, state}
  end

  def handle_key({?B, 0}, state) do
    {:execute, :word_backward_big, state}
  end

  def handle_key({?E, 0}, state) do
    {:execute, :word_end_big, state}
  end

  # ── Operator entry (d / c / y) ────────────────────────────────────────────

  def handle_key({?d, 0}, %ModeState{count: count} = _state) do
    {:transition, :operator_pending,
     %Minga.Mode.OperatorPendingState{operator: :delete, op_count: count || 1}}
  end

  def handle_key({?c, 0}, %ModeState{count: count} = _state) do
    {:transition, :operator_pending,
     %Minga.Mode.OperatorPendingState{operator: :change, op_count: count || 1}}
  end

  def handle_key({?y, 0}, %ModeState{count: count} = _state) do
    {:transition, :operator_pending,
     %Minga.Mode.OperatorPendingState{operator: :yank, op_count: count || 1}}
  end

  # ── Paste ─────────────────────────────────────────────────────────────────

  def handle_key({?p, 0}, %ModeState{count: count} = state) when is_integer(count) do
    {:execute, {:paste_after, count}, %{state | count: nil}}
  end

  def handle_key({?p, 0}, state) do
    {:execute, :paste_after, state}
  end

  def handle_key({?P, 0}, %ModeState{count: count} = state) when is_integer(count) do
    {:execute, {:paste_before, count}, %{state | count: nil}}
  end

  def handle_key({?P, 0}, state) do
    {:execute, :paste_before, state}
  end

  # ── Page / half-page scrolling ──────────────────────────────────────────────

  # Ctrl+D → half-page down
  def handle_key({?d, mods}, state) when band(mods, @ctrl) != 0 do
    {:execute, :half_page_down, state}
  end

  # Ctrl+U → half-page up
  def handle_key({?u, mods}, state) when band(mods, @ctrl) != 0 do
    {:execute, :half_page_up, state}
  end

  # Ctrl+E → scroll viewport down one line
  def handle_key({?e, mods}, state) when band(mods, @ctrl) != 0 do
    {:execute, :scroll_down_line, state}
  end

  # Ctrl+Y → scroll viewport up one line
  def handle_key({?y, mods}, state) when band(mods, @ctrl) != 0 do
    {:execute, :scroll_up_line, state}
  end

  # Ctrl+F → full page down
  def handle_key({?f, mods}, state) when band(mods, @ctrl) != 0 do
    {:execute, :page_down, state}
  end

  # Ctrl+B → full page up
  def handle_key({?b, mods}, state) when band(mods, @ctrl) != 0 do
    {:execute, :page_up, state}
  end

  # ── Single-key editing commands ────────────────────────────────────────────

  # r — replace char (wait for next char)
  def handle_key({?r, 0}, %ModeState{pending: nil} = state) do
    {:continue, %{state | pending: :replace}}
  end

  # Complete replace with the target character.
  # MUST come before x/X/J/etc. so those codepoints are correctly captured
  # as the replacement target when pending replace is active.
  def handle_key({codepoint, 0}, %ModeState{pending: :replace} = state)
      when codepoint >= 32 do
    char = <<codepoint::utf8>>
    {:execute, {:replace_char, char}, %{state | pending: nil}}
  end

  # x — delete char(s) at cursor (yanks into register)
  # Count is consumed here so the register gets all deleted chars in one entry.
  def handle_key({?x, 0}, %{count: count} = state) do
    {:execute, {:delete_chars_at, count || 1}, %{state | count: nil}}
  end

  # X — delete char(s) before cursor (yanks into register)
  def handle_key({?X, 0}, %{count: count} = state) do
    {:execute, {:delete_chars_before, count || 1}, %{state | count: nil}}
  end

  # J's count names the total number of lines, not the number of joins.
  def handle_key({?J, 0}, %{count: count} = state) do
    {:execute, {:join_lines, count || 2}, %{state | count: nil}}
  end

  # K — hover documentation
  def handle_key({?K, 0}, state) do
    {:execute, :hover, state}
  end

  # ~ — toggle case
  def handle_key({?~, 0}, state) do
    {:execute, :toggle_case, state}
  end

  # s — delete char(s) at cursor, enter Insert mode (substitute char)
  def handle_key({?s, 0}, %{count: count} = state) do
    {:execute_then_transition, [{:delete_chars_at, count || 1}], :insert, %{state | count: nil}}
  end

  # S — clear line and enter Insert mode (substitute line)
  def handle_key({?S, 0}, state) do
    {:execute_then_transition, [:change_line], :insert, state}
  end

  # C — delete from cursor to end of line, enter Insert mode (change to EOL)
  def handle_key({?C, 0}, state) do
    {:execute_then_transition, [{:delete_motion, :line_end}], :insert, state}
  end

  # D — delete from cursor to end of line, stay in Normal mode
  def handle_key({?D, 0}, state) do
    {:execute, {:delete_motion, :line_end}, state}
  end

  # R — enter Replace mode
  def handle_key({?R, 0}, _state) do
    {:transition, :replace, %Minga.Mode.ReplaceState{}}
  end

  # > — enter operator-pending for indent
  def handle_key({?>, 0}, %ModeState{count: count} = _state) do
    {:transition, :operator_pending,
     %Minga.Mode.OperatorPendingState{operator: :indent, op_count: count || 1}}
  end

  # < — enter operator-pending for dedent
  def handle_key({?<, 0}, %ModeState{count: count} = _state) do
    {:transition, :operator_pending,
     %Minga.Mode.OperatorPendingState{operator: :dedent, op_count: count || 1}}
  end

  # = — enter operator-pending for reindent
  def handle_key({?=, 0}, %ModeState{count: count} = _state) do
    {:transition, :operator_pending,
     %Minga.Mode.OperatorPendingState{operator: :reindent, op_count: count || 1}}
  end

  # + — next line first non-blank
  def handle_key({?+, 0}, state) do
    {:execute, :next_line_first_non_blank, state}
  end

  # - — prev line first non-blank
  def handle_key({?-, 0}, state) do
    {:execute, :prev_line_first_non_blank, state}
  end

  # ── Macro recording / replay ─────────────────────────────────────────────

  # q — toggle macro recording or start register selection
  # Note: this is only reached when NOT in pending :macro_register (handled above)
  def handle_key({?q, 0}, state) do
    # If currently recording, this is handled at the editor level via
    # :stop_macro_recording. We emit it as a command.
    {:execute, :toggle_macro_recording, %{state | pending: nil}}
  end

  # @ — start macro replay register selection
  def handle_key({?@, 0}, state) do
    {:continue, %{state | pending: :macro_replay}}
  end

  # ── Dot repeat ──────────────────────────────────────────────────────────

  # Dot repeat carries its own count — pass it as a parameter rather than
  # letting the dispatcher multiply the command via List.duplicate.
  def handle_key({?., 0}, %ModeState{count: count} = state) do
    {:execute, {:dot_repeat, count}, %{state | count: nil}}
  end

  # ── Undo / redo ───────────────────────────────────────────────────────────

  def handle_key({?u, 0}, state) do
    {:execute, :undo, state}
  end

  # ⌘Z aliases u (docs/design/keys.md, rule 5). The macOS app runs Undo from its menu, so this key arrives only from
  # a terminal that reports ⌘.
  def handle_key({?z, @cmd}, state) do
    {:execute, :undo, state}
  end

  def handle_key({?r, mods}, state) when band(mods, @ctrl) != 0 do
    {:execute, :redo, state}
  end

  # ── Jump list ─────────────────────────────────────────────────────────────

  # Ctrl+O → back in the jump list.
  def handle_key({?o, mods}, state) when band(mods, @ctrl) != 0 do
    {:execute, :jump_back, state}
  end

  # Ctrl+I → forward in the jump list. Terminals send Ctrl+I as Tab, so Tab does the same, as in Vim.
  def handle_key({?i, mods}, state) when band(mods, @ctrl) != 0 do
    {:execute, :jump_forward, state}
  end

  def handle_key({@tab, 0}, state) do
    {:execute, :jump_forward, state}
  end

  # ── Register prefix ───────────────────────────────────────────────────────

  # " → start register-selection sequence (completion is in the pending block above)
  def handle_key({?", 0}, state) do
    {:continue, %{state | pending: :register}}
  end

  # ── Marks: starters ───────────────────────────────────────────────────────
  # Completions are near the top (after count prefix) to take priority over
  # regular motion/mode-transition bindings.

  # m → start set-mark sequence
  def handle_key({?m, 0}, state) do
    {:continue, %{state | pending: {:mark, :set}}}
  end

  # ' → start jump-to-mark-line sequence
  def handle_key({?', 0}, state) do
    {:continue, %{state | pending: {:mark, :jump_line}}}
  end

  # ` → start jump-to-mark-exact sequence
  def handle_key({?`, 0}, state) do
    {:continue, %{state | pending: {:mark, :jump_exact}}}
  end

  # ── Escape: already in Normal, clear count and cancel pending state ──
  # Note: escape during a leader sequence is handled by the catch-all leader
  # handler above (line ~204), which clears count and pending :replace in its
  # :not_found branch. No separate clause is needed here.

  def handle_key({@escape, _mods}, %ModeState{pending: :replace} = state) do
    {:continue, %{state | pending: nil, count: nil}}
  end

  # Escape also cancels a chosen register (`"a`), as in Vim, so its echo clears (#4097).
  def handle_key({@escape, _mods}, %ModeState{} = state) do
    {:execute, {:select_register, "\""}, %{state | count: nil}}
  end

  # ── Search ──────────────────────────────────────────────────────────────────

  # / → enter search mode (forward)
  def handle_key({?/, 0}, _state) do
    {:transition, :search, %Minga.Mode.SearchState{direction: :forward}}
  end

  # ? → enter search mode (backward)
  def handle_key({??, 0}, _state) do
    {:transition, :search, %Minga.Mode.SearchState{direction: :backward}}
  end

  # n → search next
  def handle_key({?n, 0}, state) do
    {:execute, :search_next, state}
  end

  # N → search prev
  def handle_key({?N, 0}, state) do
    {:execute, :search_prev, state}
  end

  # * → search word under cursor forward
  def handle_key({?*, 0}, state) do
    {:execute, :search_word_under_cursor_forward, state}
  end

  # # → search word under cursor backward
  def handle_key({?#, 0}, state) do
    {:execute, :search_word_under_cursor_backward, state}
  end

  # ── Command mode entry ────────────────────────────────────────────────────

  # `:` → enter command-line mode.
  def handle_key({?:, 0}, state) do
    {:transition, :command, state}
  end

  # ── Unknown key: no-op ───────────────────────────────────────────────────

  def handle_key(_key, state) do
    {:continue, state}
  end

  # ── Private helpers ──────────────────────────────────────────────────────

  # Dispatches a command from the prefix trie. Most commands are simple
  # :execute results. A few need special handling (mode transitions).
  @spec dispatch_prefix_command(atom() | tuple(), ModeState.t()) :: Mode.result()
  defp dispatch_prefix_command(:enter_comment_operator, state) do
    count = state.count || 1

    {:transition, :operator_pending,
     %Minga.Mode.OperatorPendingState{operator: :comment, op_count: count}}
  end

  defp dispatch_prefix_command(:move_to_document_start, %ModeState{count: count} = state)
       when is_integer(count) do
    {:execute, {:goto_line, count}, %{state | count: nil}}
  end

  defp dispatch_prefix_command(command, state)
       when command in [:next_minga_change, :prev_minga_change] do
    {:execute, {command, state.count || 1}, %{state | count: nil}}
  end

  defp dispatch_prefix_command(command, state) do
    execute_discarding_count(command, state)
  end

  # Steps into a leader group, remembering the node it came from so Backspace can go back.
  @spec descend(ModeState.t(), Bindings.key(), Bindings.node_t()) :: ModeState.t()
  defp descend(%ModeState{} = state, key, sub_node) do
    %{
      state
      | leader_node: sub_node,
        leader_keys: [Bindings.format_key(key) | state.leader_keys],
        leader_stack: [state.leader_node | state.leader_stack]
    }
  end

  @spec execute_discarding_count(Mode.command() | [Mode.command()], ModeState.t()) ::
          Mode.result()
  defp execute_discarding_count(command_or_commands, state) do
    {:execute, command_or_commands, state, :discard_count}
  end
end
