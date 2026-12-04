defmodule MingaEditor.Input.AgentPanel do
  @moduledoc """
  Input handler for the agent prompt and side-panel navigation.

  When the agent prompt is focused, this handler owns prompt editing in both editor scope and full agent workspaces. When the side panel is visible in editor scope but the prompt is not focused, it owns panel navigation.

  In insert mode, it handles prompt editing (Enter, Backspace, Ctrl
  combos, arrow keys, @-mention triggers). In normal/visual/
  operator-pending mode, it routes keys through the standard Mode FSM
  by temporarily swapping the active buffer to the prompt buffer.

  Navigation mode (panel visible but input not focused) delegates common
  transcript movement keys to semantic chat scroll state.
  """

  @behaviour MingaEditor.Input.Handler

  @type state :: MingaEditor.Input.Handler.handler_state()

  alias MingaEditor.Agent.UIState
  alias MingaEditor.Commands
  alias MingaEditor.Commands.Agent, as: AgentCommands
  alias MingaEditor.Commands.AgentSubStates
  alias MingaEditor.State, as: EditorState
  alias MingaEditor.State.Buffers
  alias MingaEditor.Input.AgentNav
  alias Minga.Keymap

  @impl true
  @spec handle_key(state(), non_neg_integer(), non_neg_integer()) ::
          MingaEditor.Input.Handler.result()

  def handle_key(state, cp, mods) do
    state.workspace.agent_ui.panel |> route_panel_key(state, cp, mods)
  end

  @impl true
  @spec handle_paste(state(), String.t()) :: MingaEditor.Input.Handler.result()
  def handle_paste(%{workspace: %{keymap_scope: :subagent_peek}} = state, _text),
    do: {:passthrough, state}

  def handle_paste(%{last_conversation: id, workspace: %{keymap_scope: :editor}} = state, _text)
      when is_binary(id),
      do: {:passthrough, state}

  def handle_paste(%{workspace: %{agent_ui: %{panel: %{input_focused: true}}}} = state, text) do
    {:handled, AgentCommands.input_paste(state, text)}
  end

  def handle_paste(state, _text), do: {:passthrough, state}

  @spec route_panel_key(UIState.Panel.t(), EditorState.t(), non_neg_integer(), non_neg_integer()) ::
          MingaEditor.Input.Handler.result()
  # A stale parent composer cannot claim text over a different focused surface.
  defp route_panel_key(_panel, %{workspace: %{keymap_scope: scope}} = state, _cp, _mods)
       when scope in [:file_tree, :subagent_peek],
       do: {:passthrough, state}

  defp route_panel_key(
         _panel,
         %{last_conversation: id, workspace: %{keymap_scope: :editor}} = state,
         _cp,
         _mods
       )
       when is_binary(id),
       do: {:passthrough, state}

  defp route_panel_key(%{visible: true, input_focused: true}, state, cp, mods) do
    # The leader is editor-wide. Its final key may focus another pane, so
    # don't run it while the composer is installed as the active file buffer.
    if Minga.Editing.in_leader?(state) do
      MingaEditor.Input.editing_dispatch_handler(state).handle_key(state, cp, mods)
    else
      {:handled, handle_panel_input(state, cp, mods)}
    end
  end

  defp route_panel_key(%{visible: true}, %{workspace: %{keymap_scope: :editor}} = state, cp, mods) do
    handle_panel_nav(state, cp, mods)
  end

  defp route_panel_key(_panel, state, _cp, _mods), do: {:passthrough, state}

  # ── Panel input mode ────────────────────────────────────────────────────

  @spec handle_panel_input(EditorState.t(), non_neg_integer(), non_neg_integer()) ::
          EditorState.t()
  defp handle_panel_input(state, 27, 0), do: handle_panel_escape(state)

  defp handle_panel_input(state, cp, mods) do
    binding_state = Minga.Editing.binding_state(state)

    if binding_state == :cua or Minga.Editing.inserting?(state) or (cp == 9 and mods == 0) do
      # Resolve commands through the active agent binding state.
      # Normal-mode Tab can navigate Review while the draft remains focused.
      key = {cp, mods}

      case Keymap.resolve_scoped_key(
             :agent,
             binding_state,
             key,
             keymap_server: state.interaction.keymap_server,
             agent_start_remedy: UIState.start_remedy(state.workspace.agent_ui)
           ) do
        {:command, command} ->
          execute_prompt_binding(state, command)

        {:prefix, _node} ->
          # No prefix sequences in insert/CUA mode currently
          state

        :not_found ->
          # Printable chars and @-mention trigger
          handle_panel_self_insert(state, cp, mods)
      end
    else
      # Normal, visual, operator-pending: a failed start's remedy key runs
      # first, then Vim editing targets the prompt buffer.
      dispatch_composer_normal_key(state, cp, mods)
    end
  end

  @doc """
  Dispatches a composer key outside insert mode.

  In Vim Normal mode with no key sequence, count or single-key completion pending, the Agent scope's `:input_normal` trie runs first: `↩` and `⌘↩` send, `⌘.` stops, and a failed start's remedy key runs its remedy. Every other key, and every key while an operator, a count, a single-key completion (`r`, `f`, `q`, `"`) or a leader sequence waits, goes through the Mode FSM targeting the prompt buffer.
  """
  @spec dispatch_composer_normal_key(EditorState.t(), non_neg_integer(), non_neg_integer()) ::
          EditorState.t()
  def dispatch_composer_normal_key(state, cp, mods) do
    case composer_normal_binding(state, {cp, mods}) do
      {:command, command} -> execute_prompt_binding(state, command)
      :not_found -> dispatch_prompt_via_mode_fsm(state, cp, mods)
    end
  end

  @spec composer_normal_binding(EditorState.t(), {non_neg_integer(), non_neg_integer()}) ::
          {:command, atom()} | :not_found
  defp composer_normal_binding(
         %{workspace: %{editing: %{mode: :normal, mode_state: mode_state}}} = state,
         key
       ) do
    if Map.get(mode_state, :pending) == nil and Map.get(mode_state, :count) == nil and
         not Minga.Editing.owns_next_key?(state) do
      case Keymap.resolve_scoped_key(
             :agent,
             :input_normal,
             key,
             keymap_server: state.interaction.keymap_server,
             agent_start_remedy: UIState.start_remedy(state.workspace.agent_ui)
           ) do
        {:command, command} -> {:command, command}
        _prefix_or_unbound -> :not_found
      end
    else
      :not_found
    end
  end

  defp composer_normal_binding(_state, _key), do: :not_found

  @spec handle_panel_escape(EditorState.t()) :: EditorState.t()
  defp handle_panel_escape(state) do
    case Minga.Editing.mode(state) do
      :normal -> AgentCommands.scope_unfocus_input(state)
      _ -> dispatch_prompt_via_mode_fsm(state, 27, 0)
    end
  end

  @spec handle_panel_self_insert(EditorState.t(), non_neg_integer(), non_neg_integer()) ::
          EditorState.t()
  defp handle_panel_self_insert(state, ?@, mods) when Bitwise.band(mods, 0x0E) == 0 do
    AgentCommands.scope_trigger_mention(state)
  end

  defp handle_panel_self_insert(state, ?/, mods) when Bitwise.band(mods, 0x0E) == 0 do
    if AgentSubStates.slash_command_token_at_cursor?(state) do
      AgentCommands.scope_trigger_slash_completion(state)
    else
      state = AgentCommands.input_char(state, "/")
      AgentCommands.scope_trigger_slash_completion(state)
    end
  end

  defp handle_panel_self_insert(state, cp, mods) do
    case Minga.Editing.LineEdit.edit_for_key({cp, mods}) do
      nil -> dispatch_prompt_via_mode_fsm(state, cp, mods)
      edit -> composer_line_edit(state, edit)
    end
  end

  @doc """
  Applies a readline edit to the focused composer's current line.

  The composer is a field you type in, so the readline keys (`⌃U`, `⌃W`, `⌃A`, `⌃E`, `⌃H`, `⌃K`) edit its text in Insert, as they do in every prompt. They are text editing, not keymap bindings (`Minga.Editing.LineEdit`), so they run only when the Agent scope binds nothing for the key.
  """
  @spec composer_line_edit(EditorState.t(), Minga.Editing.LineEdit.edit()) :: EditorState.t()
  def composer_line_edit(state, edit) do
    MingaEditor.Shell.Traditional.Workflow.install_agent_ui(
      state,
      MingaEditor.Agent.PromptBuffer.line_edit(state.workspace.agent_ui, edit)
    )
  end

  @spec execute_prompt_binding(EditorState.t(), atom()) :: EditorState.t()
  defp execute_prompt_binding(state, command) when is_atom(command) do
    case Minga.Command.lookup(command) do
      {:ok, %Minga.Command{requires_buffer: true}} ->
        with_prompt_buffer(state, &MingaEditor.KeyDispatch.dispatch_command(&1, command))

      _not_a_buffer_command ->
        MingaEditor.KeyDispatch.dispatch_command(state, command)
    end
  end

  # The scope trie owns prompt commands, including Normal-mode Tab.
  # Printable characters and @-mentions fall through to the active editing model.

  @spec set_active_buffer_override(EditorState.t(), pid() | nil) :: EditorState.t()
  defp set_active_buffer_override(state, pid) do
    %{
      state
      | workspace:
          MingaEditor.Session.State.set_buffers(
            state.workspace,
            (&Buffers.set_active_override(&1, pid)).(state.workspace.buffers)
          )
    }
  end

  # ── Panel navigation mode ──────────────────────────────────────────────

  @spec handle_panel_nav(EditorState.t(), non_neg_integer(), non_neg_integer()) ::
          {:handled, EditorState.t()} | {:passthrough, EditorState.t()}
  # Pending sequence (leader, operator, describe-key) or open command line,
  # search, or eval prompt: the mode FSM owns the key, so `:qa` types `qa`
  # instead of `q` closing the split, and leader commands run against the
  # real active buffer, not the chat buffer.
  defp handle_panel_nav(state, cp, mods) do
    if Minga.Editing.owns_next_key?(state) do
      {:passthrough, state}
    else
      handle_panel_nav_dispatch(state, cp, mods)
    end
  end

  defp handle_panel_nav_dispatch(state, cp, mods) do
    case panel_nav_key(state, cp, mods) do
      {:panel, new_state} -> {:handled, new_state}
      :delegate -> AgentNav.handle_chat_nav(state, cp, mods)
    end
  end

  @spec panel_nav_key(EditorState.t(), non_neg_integer(), non_neg_integer()) ::
          {:panel, EditorState.t()} | :delegate
  defp panel_nav_key(state, cp, _mods) when cp in [?q, 27] do
    {:panel, AgentCommands.toggle_agent_split(state)}
  end

  defp panel_nav_key(state, ?i, _mods) do
    state =
      MingaEditor.Shell.Traditional.Workflow.install_agent_ui(
        state,
        MingaEditor.Agent.PromptBuffer.set_input_focused(state.workspace.agent_ui, true)
      )

    {:panel,
     %{state | workspace: MingaEditor.Session.State.transition_mode(state.workspace, :insert)}}
  end

  defp panel_nav_key(_state, _cp, _mods), do: :delegate

  # ── Shared helpers ──────────────────────────────────────────────────────

  @doc """
  Routes a key through the active editing model against the prompt buffer.

  The existing scoped buffer override restores the real active buffer afterward.
  The model owns navigation, selection semantics and mode transitions.
  """
  @spec dispatch_prompt_via_mode_fsm(EditorState.t(), non_neg_integer(), non_neg_integer()) ::
          EditorState.t()
  def dispatch_prompt_via_mode_fsm(state, cp, mods) do
    panel = state.workspace.agent_ui.panel
    prompt_pid = panel.prompt_buffer

    if is_pid(prompt_pid) do
      with_prompt_buffer(state, fn scoped ->
        handler = MingaEditor.Input.editing_dispatch_handler(scoped)
        {:handled, updated} = handler.handle_key(scoped, cp, mods)
        updated
      end)
    else
      # No prompt buffer, try scope bindings
      key = {cp, mods}

      case Keymap.resolve_scoped_key(
             :agent,
             :input_normal,
             key,
             keymap_server: state.interaction.keymap_server
           ) do
        {:command, command} -> Commands.execute(state, command)
        {:prefix, _node} -> state
        :not_found -> state
      end
    end
  end

  @doc "Runs a prompt operation through the existing scoped buffer override."
  @spec with_prompt_buffer(EditorState.t(), (EditorState.t() -> EditorState.t())) ::
          EditorState.t()
  def with_prompt_buffer(state, operation) do
    prompt = state.workspace.agent_ui.panel.prompt_buffer

    if is_pid(prompt) do
      marker = Minga.Buffer.inspection_marker(prompt)
      real_active = state.workspace.buffers.active
      state = operation.(set_active_buffer_override(state, prompt))

      state =
        if state.workspace.buffers.active == prompt,
          do: set_active_buffer_override(state, real_active),
          else: state

      {version, _} = marker

      case Minga.Buffer.inspection_marker(prompt) do
        ^marker ->
          state

        {^version, _} ->
          MingaEditor.Agent.PromptInput.follow_cursor(state)

        {_new_version, _} ->
          MingaEditor.Shell.Traditional.Workflow.install_agent_ui(
            state,
            UIState.record_prompt_edit(state.workspace.agent_ui)
          )
      end
    else
      state
    end
  catch
    :exit, _reason -> state
  end
end
