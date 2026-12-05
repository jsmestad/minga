defmodule MingaEditor.KeyDispatch do
  @moduledoc """
  Core key dispatch logic for the editor.

  Routes key presses through the Mode FSM, records changes for dot repeat
  and macros, guards read-only buffers, adjusts mode transitions, fires
  hooks, and dispatches resulting commands.

  Extracted from `MingaEditor` to reduce GenServer module size.
  """

  alias Minga.Buffer
  alias Minga.Command
  alias Minga.Config
  alias Minga.Editing, as: CoreEditing

  alias Minga.Editing.Model.Vim, as: VimModel
  alias MingaEditor.ChangeRecorder
  alias MingaEditor.ChangeTracking
  alias MingaEditor.Commands
  alias MingaEditor.Editing
  alias MingaEditor.MacroReplay
  alias MingaEditor.MacroRecorder
  alias MingaEditor.MinibufferData
  alias MingaEditor.ModeTransitions
  alias MingaEditor.State, as: EditorState
  alias MingaEditor.Shell.Traditional.InFileReview
  alias MingaEditor.Shell.Traditional.ToolPrompts
  alias MingaEditor.Shell.Traditional.ToolPromptWorkflow
  alias MingaEditor.Shell.Traditional.WhichKeyWorkflow
  alias Minga.Keymap
  alias Minga.Keymap.Bindings
  alias Minga.Mode

  @doc """
  Processes a key press through the Mode FSM and dispatches commands.

  This is the central key handling function called by `Input.ModeFSM`.
  It runs the key through `Mode.process/3`, records for dot repeat and
  macros, guards read-only transitions, adjusts mode state, and runs
  all resulting commands.
  """
  @spec handle_key(EditorState.t(), non_neg_integer(), non_neg_integer()) :: EditorState.t()
  def handle_key(state, codepoint, modifiers) do
    case InFileReview.defer_key(state, codepoint, modifiers) do
      {:held, state} -> state
      :independent -> dispatch_vim_key(state, codepoint, modifiers)
    end
  end

  @doc "Cancels unfinished Vim input before another surface takes over."
  @spec cancel_pending(EditorState.t()) :: EditorState.t()
  def cancel_pending(%EditorState{workspace: %{editing: %{mode: :operator_pending}}} = state) do
    # Go through the mode so macro recording and dot-repeat see the operator cancel.
    dispatch_vim_key(state, 27, 0)
  end

  def cancel_pending(
        %EditorState{workspace: %{editing: %{mode: :normal, mode_state: mode_state}}} = state
      ) do
    state = clear_pending_change_keys(state)

    case Mode.clear_pending(mode_state) do
      ^mode_state ->
        state

      next ->
        state
        |> Editing.update_mode_state(fn _ -> next end)
        |> MacroReplay.record_cancellation()
    end
  end

  def cancel_pending(%EditorState{} = state),
    do: Editing.update_mode_state(state, &Mode.clear_pending/1)

  @spec clear_pending_change_keys(EditorState.t()) :: EditorState.t()
  defp clear_pending_change_keys(state) do
    case Editing.change_recorder(state) do
      %ChangeRecorder{pending_keys: []} -> state
      recorder -> Editing.set_change_recorder(state, ChangeRecorder.clear_pending(recorder))
    end
  end

  @spec dispatch_vim_key(EditorState.t(), non_neg_integer(), non_neg_integer()) :: EditorState.t()
  defp dispatch_vim_key(state, codepoint, modifiers) do
    key = {codepoint, modifiers}
    old_mode = CoreEditing.mode(state)

    # Route through EditingModel.Vim, which delegates to Mode.process/3.
    # This proves the EditingModel abstraction under real load. When CUA
    # (#306) arrives, this call site dispatches through the active editing
    # model instead of hardcoding Vim.
    mode_state = populate_mode_tries(Editing.mode_state(state), old_mode, state)
    vim_state = VimModel.from_editor(old_mode, mode_state)
    {new_mode, commands, new_vim_state} = VimModel.process_key(vim_state, key)
    {_, new_mode_state} = VimModel.to_editor(new_vim_state)

    {new_mode, commands, new_mode_state, state, executed?} =
      admit_operator(new_mode, commands, new_mode_state, state)

    # Record keys for dot repeat, unless we're currently replaying.
    state = ChangeTracking.maybe_record_change(state, old_mode, new_mode, commands, key)

    # Record keys into macro register if actively recording (and not replaying).
    state = MacroReplay.maybe_record_key(state, key, commands)

    # Guard: block mutating mode transitions on read-only buffers.
    # Covers insert, replace, and operator-pending for mutating operators
    # (delete, change, indent, dedent, reindent, comment). Yank is allowed
    # because it doesn't modify the buffer.
    {new_mode, commands, new_mode_state, state} =
      guard_read_only(new_mode, commands, new_mode_state, state)

    # When transitioning INTO visual or command mode, adjust mode_state.
    new_mode_state =
      ModeTransitions.adjust(new_mode_state, old_mode, new_mode, state)

    # Stamp the active buffer's filetype onto mode state so mode modules
    # can resolve filetype-scoped bindings without a side-channel lookup.
    new_mode_state = set_mode_filetype(new_mode_state, state)

    base_state = %{
      state
      | workspace:
          MingaEditor.Session.State.transition_mode(state.workspace, new_mode, new_mode_state)
    }

    # Fire mode change hook and break undo coalescing.
    if old_mode != new_mode do
      if not executed? and is_pid(base_state.workspace.buffers.active),
        do: Buffer.break_undo_coalescing(base_state.workspace.buffers.active)

      Minga.Events.broadcast(
        :mode_changed,
        %Minga.Events.ModeEvent{old: old_mode, new: new_mode},
        base_state.extension_surfaces.events_registry
      )
    end

    base_state =
      base_state
      |> sync_command_completion_overlay(old_mode, new_mode)
      |> WhichKeyWorkflow.sync_mode_prefix(mode_state, new_mode_state)

    after_commands = execute_pending_commands(base_state, commands, old_mode, executed?)

    # Clean up mode_state if we've transitioned back to Normal.
    # Skip if a command changed the mode (e.g. substitute confirm, search).
    result =
      if new_mode == :normal and old_mode != :normal and
           CoreEditing.mode(after_commands) == :normal do
        case Editing.mode_state(after_commands) do
          %Mode.State{} -> after_commands
          _ -> Editing.update_mode_state(after_commands, fn _ -> Mode.initial_state() end)
        end
      else
        after_commands
      end

    # When leaving :tool_confirm, check if more tools were queued during
    # the session and re-enter :tool_confirm to prompt for them.
    prompts = ToolPromptWorkflow.prompts(result)
    pending = ToolPrompts.queue(prompts)

    if old_mode == :tool_confirm and CoreEditing.mode(result) == :normal and pending != [] do
      ms = ToolPromptWorkflow.confirm_state(pending, ToolPrompts.declined(prompts))

      %{
        result
        | workspace:
            MingaEditor.Session.State.transition_mode(result.workspace, :tool_confirm, ms)
      }
    else
      result
    end
  end

  @spec execute_pending_commands(EditorState.t(), [Mode.command()], Mode.mode(), boolean()) ::
          EditorState.t()
  defp execute_pending_commands(state, _commands, _old_mode, true), do: state

  defp execute_pending_commands(state, commands, old_mode, false) do
    motion_origin = replay_motion_origin(state, old_mode, commands)

    commands
    |> Enum.reduce(state, fn cmd, acc ->
      if MingaEditor.FocusOwner.admits_buffer_edit_command?(acc, cmd),
        do: dispatch_command(acc, cmd),
        else: acc
    end)
    |> abort_stationary_motion(motion_origin)
  end

  @doc """
  Dispatches a single command through the command registry and advice system.
  """
  @spec dispatch_command(EditorState.t(), Mode.command()) :: EditorState.t()
  def dispatch_command(state, cmd) do
    cmd_name = command_name(cmd)

    Config.wrap_with_advice(cmd_name, &execute_admitted_command(&1, cmd)).(state)
  end

  @doc "Executes a deferred semantic command whose input owner already admitted and advised it."
  @spec execute_admitted_command(EditorState.t(), Mode.command()) :: EditorState.t()
  def execute_admitted_command(state, cmd) do
    case Commands.execute(state, cmd) do
      {next, {:dot_repeat, count}} -> ChangeTracking.replay_last_change(next, count)
      {next, {:replay_macro, register, count}} -> MacroReplay.replay(next, register, count)
      next -> next
    end
  end

  # Directional moves fail when they cannot move at all. Test the complete
  # counted command, not each repetition: 3j can succeed by moving only one row.
  # Absolute motions (0, $, gg, etc.) can succeed without changing position.
  @spec replay_motion_origin(EditorState.t(), Mode.mode(), [Mode.command()]) ::
          {pid(), Buffer.position()} | nil
  defp replay_motion_origin(
         %{workspace: %{buffers: %{active: buf}, editing: %{mode: :normal}}} = state,
         :normal,
         [command | _] = commands
       )
       when is_pid(buf) and
              command in [
                :move_left,
                :move_right,
                :move_up,
                :move_down,
                :move_logical_up,
                :move_logical_down
              ] do
    if MacroRecorder.replaying?(Editing.macro_recorder(state)) and
         Enum.all?(commands, &(&1 == command)) do
      {buf, Buffer.cursor(buf)}
    end
  end

  defp replay_motion_origin(_state, _old_mode, _commands), do: nil

  @spec abort_stationary_motion(EditorState.t(), {pid(), Buffer.position()} | nil) ::
          EditorState.t()
  defp abort_stationary_motion(state, {buf, origin}) do
    if state.workspace.buffers.active == buf and Buffer.cursor(buf) == origin,
      do: MacroReplay.abort(state),
      else: state
  end

  defp abort_stationary_motion(state, nil), do: state

  @spec admit_operator(
          Mode.mode(),
          [Mode.command()],
          Mode.state(),
          EditorState.t()
        ) :: {Mode.mode(), [Mode.command()], Mode.state(), EditorState.t(), boolean()}
  defp admit_operator(
         :normal,
         [],
         mode_state,
         %{workspace: %{editing: %{mode: :operator_pending, mode_state: %{pending_find: dir}}}} =
           state
       )
       when dir != nil do
    {:normal, [], mode_state, Editing.reset_active_register(state), false}
  end

  defp admit_operator(
         new_mode,
         [command],
         mode_state,
         %{workspace: %{editing: %{mode: :operator_pending}, buffers: %{active: buf}}} = state
       )
       when is_pid(buf) do
    case Commands.Helpers.prepare_operator_command(buf, state, command) do
      {:no_motion, state} ->
        state = Editing.reset_active_register(state)

        state =
          case command do
            {_, {:char_search_repeat, _, _}} -> abort_operator_replay(state)
            _ -> state
          end

        {:normal, [], Mode.initial_state(), state, false}

      {{_, {:char_search, _, _, _, _}} = prepared, state} ->
        admit_committed_operator(new_mode, prepared, mode_state, state)

      {{name, motion} = prepared, state}
      when name in [:delete_motion, :change_motion, :yank_motion] and
             motion in [:document_start, :document_end, :line_start, :first_non_blank] ->
        admit_committed_operator(new_mode, prepared, mode_state, state)

      {{name, {:goto_line, _}} = prepared, state}
      when name in [:delete_motion, :change_motion, :yank_motion] ->
        admit_committed_operator(new_mode, prepared, mode_state, state)

      {{name, :around, {:word, _count}} = prepared, state}
      when name in [:delete_text_object, :change_text_object, :yank_text_object] ->
        admit_committed_operator(new_mode, prepared, mode_state, state)

      {prepared, state} ->
        admit_counted_line_end(new_mode, [prepared], mode_state, state)
    end
  end

  defp admit_operator(new_mode, commands, mode_state, state),
    do: admit_counted_line_end(new_mode, commands, mode_state, state)

  # These operators commit inside advised execution before we record the key
  # or announce Insert. The pending mode is retained on a rejected commit.
  @spec admit_committed_operator(Mode.mode(), Mode.command(), Mode.state(), EditorState.t()) ::
          {Mode.mode(), [Mode.command()], Mode.state(), EditorState.t(), boolean()}
  defp admit_committed_operator(new_mode, command, mode_state, state) do
    name = elem(command, 0)
    pending_state = Editing.mode_state(state)

    execute = fn advised_state ->
      result =
        case advised_state.workspace.buffers.active do
          nil -> {:error, advised_state}
          buf -> apply_advised_operator(buf, advised_state, command)
        end

      case result do
        {:ok, committed} ->
          install_mode(committed, new_mode, mode_state)

        {:error, rejected} ->
          install_mode(rejected, :operator_pending, pending_state)
      end
    end

    state = Config.wrap_with_advice(name, execute).(state)

    case CoreEditing.mode(state) do
      :operator_pending ->
        state = state |> Editing.reset_active_register() |> abort_operator_replay()
        {:normal, [], Mode.initial_state(), state, false}

      mode ->
        {mode, [command], Editing.mode_state(state), state, true}
    end
  end

  @spec apply_advised_operator(pid(), EditorState.t(), Mode.command()) ::
          {:ok, EditorState.t()} | {:error, EditorState.t()}
  defp apply_advised_operator(buf, state, {:delete_motion, motion}),
    do: Commands.Helpers.apply_committed_operator(buf, state, motion, :delete)

  defp apply_advised_operator(buf, state, {:change_motion, motion}),
    do: Commands.Helpers.apply_committed_operator(buf, state, motion, :change)

  defp apply_advised_operator(buf, state, {:yank_motion, motion}),
    do: Commands.Helpers.apply_committed_operator(buf, state, motion, :yank)

  defp apply_advised_operator(buf, state, {name, :around, {:word, count}}) do
    action =
      case name do
        :delete_text_object -> :delete
        :change_text_object -> :change
        :yank_text_object -> :yank
      end

    Commands.Helpers.apply_committed_operator(buf, state, {:around_word, count}, action)
  end

  defp apply_advised_operator(buf, state, {name, search}),
    do: Commands.Editing.apply_char_line_operator(buf, state, search, name)

  @spec install_mode(EditorState.t(), Mode.mode(), Mode.state()) :: EditorState.t()
  defp install_mode(state, mode, mode_state) do
    %{
      state
      | workspace: MingaEditor.Session.State.transition_mode(state.workspace, mode, mode_state)
    }
  end

  @spec abort_operator_replay(EditorState.t()) :: EditorState.t()
  defp abort_operator_replay(state),
    do: state |> ChangeTracking.abort_replay() |> MacroReplay.abort()

  defp admit_counted_line_end(new_mode, commands, mode_state, state) do
    if counted_line_end_command?(commands) and counted_line_end_on_last_line?(state) do
      {:normal, [], Mode.initial_state(), Editing.reset_active_register(state), false}
    else
      {new_mode, commands, mode_state, state, false}
    end
  end

  @spec counted_line_end_command?([Mode.command()]) :: boolean()
  defp counted_line_end_command?([
         {operator, :line_end, _count}
       ])
       when operator in [
              :change_motion_counted,
              :delete_motion_counted,
              :yank_motion_counted
            ],
       do: true

  defp counted_line_end_command?(_commands), do: false

  @spec counted_line_end_on_last_line?(EditorState.t()) :: boolean()
  defp counted_line_end_on_last_line?(%{workspace: %{buffers: %{active: nil}}}), do: false

  defp counted_line_end_on_last_line?(%{workspace: %{buffers: %{active: buf}}}) do
    {line, _col} = Buffer.cursor(buf)
    line == Buffer.line_count(buf) - 1
  end

  @spec command_name(Mode.command()) :: atom()
  defp command_name(cmd) when is_atom(cmd), do: cmd
  defp command_name(cmd) when is_tuple(cmd), do: elem(cmd, 0)
  defp command_name(cmd) when is_list(cmd), do: :multi
  defp command_name(_cmd), do: :unknown

  # Checks whether the buffer in the active window is read-only.
  # Prefers the active window's buffer over state.workspace.buffers.active, since popup
  # windows may display a different buffer than the one tracked in the
  # buffers struct.
  @spec active_buffer_read_only?(EditorState.t()) :: boolean()
  defp active_buffer_read_only?(state) do
    # When the agent input is focused, the target buffer is the prompt
    # buffer (which is writable), not the read-only chat buffer.
    if state.workspace.agent_ui.panel.input_focused do
      false
    else
      check_window_buffer_read_only(state)
    end
  end

  @spec check_window_buffer_read_only(EditorState.t()) :: boolean()
  defp check_window_buffer_read_only(
         %{workspace: %{windows: %{map: map, active: active_id}}} = state
       ) do
    buf =
      case Map.fetch(map, active_id) do
        {:ok, %{content: {:buffer, buffer}}} -> buffer
        {:ok, _semantic_window} -> nil
        :error -> state.workspace.buffers.active
      end

    buf != nil and Buffer.read_only?(buf)
  catch
    :exit, _ -> false
  end

  # ── Read-only guard for mode transitions ──────────────────────────────────

  @read_only_msg "Buffer is read-only"

  @spec guard_read_only(Mode.mode(), [Mode.command()], Mode.state(), EditorState.t()) ::
          {Mode.mode(), [Mode.command()], Mode.state(), EditorState.t()}
  defp guard_read_only(mode, commands, mode_state, state)
       when mode in [:insert, :replace] do
    if active_buffer_read_only?(state) do
      {:normal, [], Mode.initial_state(),
       MingaEditor.Shell.Traditional.NoticeWorkflow.publish(state, @read_only_msg)}
    else
      {mode, commands, mode_state, state}
    end
  end

  defp guard_read_only(:operator_pending, commands, mode_state, state) do
    if mutating_operator?(mode_state) and active_buffer_read_only?(state) do
      {:normal, [], Mode.initial_state(),
       MingaEditor.Shell.Traditional.NoticeWorkflow.publish(state, @read_only_msg)}
    else
      {:operator_pending, commands, mode_state, state}
    end
  end

  defp guard_read_only(mode, commands, mode_state, state) do
    {mode, commands, mode_state, state}
  end

  @mutating_operators [:delete, :change, :indent, :dedent, :reindent, :comment]

  @spec mutating_operator?(Mode.state()) :: boolean()
  defp mutating_operator?(%Minga.Mode.OperatorPendingState{operator: op}),
    do: op in @mutating_operators

  defp mutating_operator?(_), do: false

  # ── Filetype stamping ──────────────────────────────────────────────────────

  @spec set_mode_filetype(Mode.state(), EditorState.t()) :: Mode.state()
  defp set_mode_filetype(%{filetype: _} = mode_state, state) do
    filetype = active_filetype(state)
    %{mode_state | filetype: filetype}
  end

  defp set_mode_filetype(mode_state, _state), do: mode_state

  @spec active_filetype(EditorState.t()) :: atom()
  defp active_filetype(%{workspace: %{buffers: %{active: nil}}}), do: :text

  defp active_filetype(%{workspace: %{buffers: %{active: buf}}}) do
    Buffer.filetype(buf)
  catch
    :exit, _ -> :text
  end

  # ── Command completion overlay lifecycle ──────────────────────────────────

  @doc false
  @spec refresh_command_completion(EditorState.t()) :: EditorState.t()
  def refresh_command_completion(state),
    do: sync_command_completion_overlay(state, :command, :command)

  @spec sync_command_completion_overlay(EditorState.t(), Mode.mode(), Mode.mode()) ::
          EditorState.t()
  defp sync_command_completion_overlay(state, _old_mode, :command) do
    ms = Editing.mode_state(state)
    {candidates, total} = MinibufferData.complete_ex_command(ms.input)
    selected = MinibufferData.clamp_index(ms.candidate_index, length(candidates))

    payload =
      MingaEditor.Shell.Traditional.ModalWorkflow.new_command_completion_payload(
        state,
        candidates: candidates,
        selected: selected,
        filter_text: ms.input,
        total: total
      )

    MingaEditor.Shell.Traditional.ModalWorkflow.open(state, {:command_completion, payload})
  end

  defp sync_command_completion_overlay(state, :command, new_mode) when new_mode != :command do
    case state.shell_runtime.state.modal do
      {:command_completion, _} -> MingaEditor.Shell.Traditional.ModalWorkflow.close(state)
      _ -> state
    end
  end

  defp sync_command_completion_overlay(state, _old_mode, _new_mode), do: state

  # ── Mode trie population ──────────────────────────────────────────────────
  # Populates leader_trie, normal_bindings, and mode_trie on the mode state
  # so Mode FSM modules (Layer 0) never need to call the Keymap GenServer
  # (Layer 1) directly.

  @spec populate_mode_tries(Mode.state(), Mode.mode(), EditorState.t()) :: Mode.state()
  defp populate_mode_tries(%Minga.Mode.State{} = mode_state, mode, state) do
    %{
      mode_state
      | leader_trie: fetch_leader_trie(state),
        normal_bindings: fetch_normal_bindings(state),
        mode_trie: fetch_mode_trie(state, mode, active_filetype(state))
    }
  end

  defp populate_mode_tries(%{mode_trie: _} = mode_state, mode, state) do
    %{mode_state | mode_trie: fetch_mode_trie(state, mode, active_filetype(state))}
  end

  defp populate_mode_tries(mode_state, _mode, _state), do: mode_state

  @spec fetch_leader_trie(EditorState.t()) :: Minga.Keymap.Bindings.node_t()
  defp fetch_leader_trie(state) do
    state.interaction.keymap_server
    |> Keymap.leader_trie()
    |> add_gui_only_leader_bindings(state)
  catch
    :exit, _ ->
      Minga.Log.warning(:config, "leader_trie unavailable; falling back to defaults")
      Keymap.default_leader_trie() |> add_gui_only_leader_bindings(state)
  end

  @spec add_gui_only_leader_bindings(Bindings.node_t(), EditorState.t()) :: Bindings.node_t()
  defp add_gui_only_leader_bindings(trie, state) do
    if MingaEditor.Frontend.gui?(state.frontend.capabilities) and
         match?({:ok, _}, Command.lookup(:git_diff_toggle_layout)) do
      trie
      |> promote_default_diff_binding_for_gui()
      |> bind_gui_side_by_side_if_missing()
    else
      trie
    end
  end

  @spec promote_default_diff_binding_for_gui(Bindings.node_t()) :: Bindings.node_t()
  defp promote_default_diff_binding_for_gui(%Bindings.Node{} = trie) do
    case Bindings.lookup_sequence(trie, [{?g, 0}, {?d, 0}]) do
      {:command, :git_diff_file, _description} ->
        trie
        |> Bindings.unbind([{?g, 0}, {?d, 0}])
        |> Bindings.bind_prefix([{?g, 0}, {?d, 0}], "Diff")
        |> Bindings.bind([{?g, 0}, {?d, 0}, {?f, 0}], :git_diff_file, "View diff")

      _ ->
        trie
    end
  end

  @spec bind_gui_side_by_side_if_missing(Bindings.node_t()) :: Bindings.node_t()
  defp bind_gui_side_by_side_if_missing(%Bindings.Node{} = trie) do
    case Bindings.lookup_sequence(trie, [{?g, 0}, {?d, 0}, {?s, 0}]) do
      :not_found ->
        Bindings.bind(
          trie,
          [{?g, 0}, {?d, 0}, {?s, 0}],
          :git_diff_toggle_layout,
          "Toggle side-by-side diff"
        )

      _ ->
        trie
    end
  end

  @spec fetch_normal_bindings(EditorState.t()) :: %{
          Minga.Keymap.Bindings.key() => {atom(), String.t()}
        }
  defp fetch_normal_bindings(state) do
    Keymap.normal_bindings(state.interaction.keymap_server)
  catch
    :exit, _ ->
      Minga.Log.warning(:config, "normal_bindings unavailable; falling back to defaults")
      Keymap.default_normal_bindings()
  end

  @spec fetch_mode_trie(EditorState.t(), Mode.mode(), atom()) ::
          Minga.Keymap.Bindings.node_t() | nil
  defp fetch_mode_trie(state, mode, filetype) when mode in [:insert, :visual] do
    keymap_server = state.interaction.keymap_server
    global = Keymap.mode_trie(keymap_server, mode)
    ft = Minga.Keymap.Active.filetype_mode_trie(keymap_server, filetype, mode)
    merge_tries(global, ft)
  catch
    :exit, _ ->
      Minga.Log.warning(:config, "mode_trie unavailable for #{inspect(mode)}; using nil")
      nil
  end

  defp fetch_mode_trie(_state, _mode, _filetype), do: nil

  # Merges filetype-specific bindings on top of global mode bindings.
  # Filetype bindings override global ones on conflict (same key).
  @spec merge_tries(Minga.Keymap.Bindings.node_t(), Minga.Keymap.Bindings.node_t()) ::
          Minga.Keymap.Bindings.node_t()
  defp merge_tries(base, %{children: ft_children}) when map_size(ft_children) == 0, do: base

  defp merge_tries(base, %{children: ft_children}) do
    Enum.reduce(ft_children, base, fn {key, %{command: cmd, description: desc}}, acc ->
      if cmd do
        Minga.Keymap.Bindings.bind(acc, [key], cmd, desc || "")
      else
        acc
      end
    end)
  end
end
