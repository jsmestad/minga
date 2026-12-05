defmodule MingaEditor.Input.Router do
  @moduledoc """
  Dispatches key presses through the active shell's overlay and surface
  handler lists.

  `route_key/3` runs only key-local routing: notice preclear, pending-quit
  key handling, shell availability, overlay/surface handler walking,
  keystroke history, and keyboard-specific completion/signature-help updates.

  `dispatch/3` is the full keyboard event convenience wrapper: it captures the
  pre-action snapshot, calls `route_key/3`, then runs universal housekeeping
  through `post_action_housekeeping/2`.
  """

  alias Minga.Buffer
  alias Minga.Editing
  alias Minga.Extension.InvocationContext
  alias MingaEditor
  alias MingaEditor.FocusTree
  alias MingaEditor.FocusTree.Node, as: FocusNode
  alias MingaEditor.KeystrokeHistory
  alias MingaEditor.LspActions
  alias MingaEditor.Shell.Entry
  alias MingaEditor.Shell.Traditional
  alias MingaEditor.Shell.Traditional.BlockedReviewWorkflow
  alias MingaEditor.Shell.Traditional.CodeHoverWorkflow
  alias MingaEditor.Shell.Traditional.HoverPopupWorkflow
  alias MingaEditor.Shell.Traditional.InFileReview
  alias MingaEditor.Shell.Traditional.NoticeWorkflow
  alias MingaEditor.State, as: EditorState
  alias MingaEditor.State.Mouse, as: MouseState

  @typedoc "Pre-action snapshot for housekeeping comparisons."
  @type snapshot :: %{
          old_buffer: pid() | nil,
          old_mode: atom(),
          old_cursor: {non_neg_integer(), non_neg_integer()} | nil
        }

  @typep mouse_event :: %{
           row: integer(),
           col: integer(),
           button: atom(),
           mods: non_neg_integer(),
           event_type: atom(),
           click_count: pos_integer()
         }

  @doc """
  Captures a snapshot of the editor state before an action runs.

  Call this before dispatching any action (key press, mouse event, GUI action)
  and pass the result to `post_action_housekeeping/2` afterward.
  """
  @spec capture_snapshot(EditorState.t()) :: snapshot()
  def capture_snapshot(state) do
    %{
      old_buffer: state.workspace.buffers.active,
      old_mode: Editing.mode(state),
      old_cursor: safe_cursor(state.workspace.buffers.active)
    }
  end

  @doc """
  Dispatches a full key press event and runs universal post-action housekeeping.
  """
  @spec dispatch(EditorState.t(), non_neg_integer(), non_neg_integer()) :: EditorState.t()
  def dispatch(state, codepoint, modifiers) do
    snapshot = capture_snapshot(state)

    state
    |> route_key(codepoint, modifiers)
    |> post_action_housekeeping(snapshot)
  end

  @doc """
  Returns the first shell handler that claims a key, discarding its returned state.

  Like dispatch, this invokes handlers, including their effects. It is a test
  oracle, not a side-effect-free ownership query for the render path.
  """
  @spec claiming_handler(EditorState.t(), non_neg_integer(), non_neg_integer()) :: module() | nil
  def claiming_handler(%EditorState{} = state, codepoint, modifiers) do
    state = MingaEditor.Shell.Workflow.ensure_available(state)

    %{overlay: handlers} =
      MingaEditor.Shell.Runtime.module(state.shell_runtime).input_handlers(state)

    case find_claiming_handler(handlers, state, codepoint, modifiers) do
      {:claimed, handler} ->
        handler

      {:passthrough, state} ->
        %{surface: handlers} =
          MingaEditor.Shell.Runtime.module(state.shell_runtime).input_handlers(state)

        case find_claiming_handler(handlers, state, codepoint, modifiers) do
          {:claimed, handler} -> handler
          {:passthrough, _state} -> nil
        end
    end
  end

  defp find_claiming_handler([], state, _codepoint, _modifiers), do: {:passthrough, state}

  defp find_claiming_handler([handler | rest], state, codepoint, modifiers) do
    case invoke_key_handler(handler, state, codepoint, modifiers) do
      {:handled, _state} -> {:claimed, handler_module(handler)}
      {:passthrough, state} -> find_claiming_handler(rest, state, codepoint, modifiers)
    end
  end

  defp handler_module({handler, _source}), do: handler
  defp handler_module(handler) when is_atom(handler), do: handler

  @doc """
  Dispatches a decoded paste event to the focused input owner and runs universal post-action housekeeping.
  """
  @spec dispatch_paste(EditorState.t(), String.t()) :: EditorState.t()
  def dispatch_paste(state, text) do
    snapshot = capture_snapshot(state)

    state
    |> route_paste(text)
    |> post_action_housekeeping(snapshot)
  end

  @doc """
  Routes a decoded paste event through shell-provided handlers without universal housekeeping.
  """
  @spec route_paste(EditorState.t(), String.t()) :: EditorState.t()
  def route_paste(state, text) do
    state = NoticeWorkflow.acknowledge(state)

    if state.session.pending_quit do
      state
    else
      dispatch_paste_split(state, text)
    end
  end

  @doc """
  Routes a key press through shell-provided handlers without universal housekeeping.
  """
  @spec route_key(EditorState.t(), non_neg_integer(), non_neg_integer()) :: EditorState.t()
  def route_key(state, codepoint, modifiers),
    do: route_key(state, codepoint, modifiers, {0, false})

  @doc "Routes a key with the identity and visibility of the request that Tasks displayed."
  @spec route_key(
          EditorState.t(),
          non_neg_integer(),
          non_neg_integer(),
          {non_neg_integer(), boolean()}
        ) ::
          EditorState.t()
  def route_key(state, codepoint, modifiers, tasks_offer) do
    # Ctrl-G owns explicit notice dismissal in Interrupt. Every other keyboard
    # command acknowledges an ordinary notice before any handler runs.
    state =
      state
      |> InFileReview.resume_ready()
      |> BlockedReviewWorkflow.before_key(codepoint, modifiers)
      |> preclear_notice(codepoint, modifiers)

    # The quit prompt takes s, d and Escape; every other key is ignored while it shows.
    if state.session.pending_quit do
      answer_quit_prompt(state, codepoint, modifiers)
    else
      route_key_normal(state, codepoint, modifiers, tasks_offer)
    end
  end

  @spec preclear_notice(EditorState.t(), non_neg_integer(), non_neg_integer()) :: EditorState.t()
  defp preclear_notice(state, 7, 0), do: state
  defp preclear_notice(state, _codepoint, _modifiers), do: NoticeWorkflow.acknowledge(state)

  @spec answer_quit_prompt(EditorState.t(), non_neg_integer(), non_neg_integer()) ::
          EditorState.t()
  defp answer_quit_prompt(state, codepoint, 0) do
    case MingaEditor.State.QuitPrompt.key_choice(codepoint) do
      {:ok, choice} ->
        MingaEditor.Commands.execute(state, MingaEditor.State.QuitPrompt.command(choice))

      :ignore ->
        state
    end
  end

  defp answer_quit_prompt(state, _codepoint, _modifiers), do: state

  @spec route_key_normal(
          EditorState.t(),
          non_neg_integer(),
          non_neg_integer(),
          {non_neg_integer(), boolean()}
        ) ::
          EditorState.t()
  defp route_key_normal(state, codepoint, modifiers, tasks_offer) do
    old_mode = Editing.mode(state)
    was_inserting = Editing.inserting?(state)
    record? = not MingaEditor.PromptUI.sensitive_input?(state)

    # A key the open leader panel takes (a group, a command, Backspace) types nothing, and neither does a key that
    # leaves a leader panel open (the terminal's space leader starts one), so neither arms completion. A key the panel
    # does not know passes through and types, and arms completion as usual.
    leader_key? = leader_panel_takes?(state, {codepoint, modifiers})

    state
    |> dispatch_split(codepoint, modifiers, tasks_offer)
    |> record_keystroke(codepoint, modifiers, old_mode, record?)
    |> then(fn state ->
      if leader_key? or leader_panel_open?(state),
        do: state,
        else: maybe_handle_completion(state, was_inserting, codepoint, modifiers)
    end)
  end

  @spec leader_panel_takes?(EditorState.t(), Minga.Keymap.Bindings.key()) :: boolean()
  defp leader_panel_takes?(
         %{
           shell_runtime: %{
             state: %{whichkey: %MingaEditor.State.WhichKey{node: node, owner: :leader}}
           }
         },
         key
       )
       when node != nil,
       do: panel_key?(key) or Minga.Keymap.Bindings.lookup(node, key) != :not_found

  defp leader_panel_takes?(_state, _key), do: false

  # The panel's own keys: Escape (with any modifiers) closes it, and Backspace goes up a level.
  @spec panel_key?(Minga.Keymap.Bindings.key()) :: boolean()
  defp panel_key?({27, _modifiers}), do: true
  defp panel_key?({127, 0}), do: true
  defp panel_key?(_key), do: false

  @spec leader_panel_open?(EditorState.t()) :: boolean()
  defp leader_panel_open?(%{
         shell_runtime: %{
           state: %{whichkey: %MingaEditor.State.WhichKey{node: node, owner: :leader}}
         }
       }),
       do: node != nil

  defp leader_panel_open?(_state), do: false

  @spec dispatch_split(
          EditorState.t(),
          non_neg_integer(),
          non_neg_integer(),
          {non_neg_integer(), boolean()}
        ) ::
          EditorState.t()
  defp dispatch_split(%EditorState{} = state, codepoint, modifiers, tasks_offer) do
    dispatch_to_handlers(state, fn
      MingaEditor.Input.TasksDrawer, state ->
        MingaEditor.Input.TasksDrawer.handle_key(state, codepoint, modifiers, tasks_offer)

      {MingaEditor.Input.TasksDrawer, source}, state ->
        InvocationContext.with_source(source, fn ->
          MingaEditor.Input.TasksDrawer.handle_key(state, codepoint, modifiers, tasks_offer)
        end)

      handler, state ->
        invoke_key_handler(handler, state, codepoint, modifiers)
    end)
  end

  @spec dispatch_paste_split(EditorState.t(), String.t()) :: EditorState.t()
  defp dispatch_paste_split(%EditorState{} = state, text) do
    dispatch_to_handlers(state, &invoke_paste_handler(&1, &2, text))
  end

  @typep handler_invocation ::
           (MingaEditor.Input.dispatch_handler(), EditorState.t() ->
              MingaEditor.Input.Handler.result())

  @spec dispatch_to_handlers(EditorState.t(), handler_invocation()) :: EditorState.t()
  defp dispatch_to_handlers(state, invoke) do
    state = MingaEditor.Shell.Workflow.ensure_available(state)

    %{overlay: overlays} =
      MingaEditor.Shell.Runtime.module(state.shell_runtime).input_handlers(state)

    case walk_handlers(overlays, state, invoke) do
      {:handled, next} ->
        next

      {:passthrough, next} ->
        %{surface: surface} =
          MingaEditor.Shell.Runtime.module(next.shell_runtime).input_handlers(next)

        {_result, next} = walk_handlers(surface, next, invoke)
        next
    end
  end

  @doc """
  Universal post-action housekeeping shared by all input paths (keyboard,
  mouse, GUI actions).

  Runs selection range cleanup, document highlight scheduling, inlay hint
  scheduling, and render. Call after any action that mutates editor state.

  Render even when buffer text is unchanged. A mode transition can change what the user sees.
  """
  @spec post_action_housekeeping(EditorState.t(), snapshot()) :: EditorState.t()
  def post_action_housekeeping(state, snapshot) do
    state
    |> InFileReview.resume_ready()
    |> MingaEditor.Shell.Traditional.TaskReviewWorkflow.sync_cursor()
    |> CodeHoverWorkflow.reconcile_source()
    |> HoverPopupWorkflow.clear_finished_act_prefix()
    |> maybe_clear_selection_ranges(snapshot.old_mode)
    |> maybe_schedule_document_highlight(snapshot.old_buffer, snapshot.old_cursor)
    |> LspActions.schedule_inlay_hints_on_scroll()
    |> MingaEditor.do_render()
  end

  @spec maybe_handle_completion(EditorState.t(), boolean(), non_neg_integer(), non_neg_integer()) ::
          EditorState.t()
  defp maybe_handle_completion(
         %EditorState{shell_runtime: %{entry: %Entry{module: Traditional}}} = state,
         was_inserting,
         codepoint,
         modifiers
       ),
       do: MingaEditor.do_maybe_handle_completion(state, was_inserting, codepoint, modifiers)

  defp maybe_handle_completion(state, _was_inserting, _codepoint, _modifiers), do: state

  # Clears selection range state when leaving visual mode by any means.
  # This ensures the stored selection range chain doesn't linger after
  # the user exits visual mode (Escape, entering normal mode, switching buffers).
  @spec maybe_clear_selection_ranges(EditorState.t(), atom()) :: EditorState.t()
  defp maybe_clear_selection_ranges(
         %EditorState{lsp: %{selection_ranges: ranges}} = state,
         old_mode
       )
       when old_mode == :visual and ranges != nil do
    if Editing.mode(state) != :visual do
      %{state | lsp: MingaEditor.State.LSP.clear_selection_ranges(state.lsp)}
    else
      state
    end
  end

  defp maybe_clear_selection_ranges(state, _old_mode), do: state

  # Schedules a debounced document highlight request when the cursor moves
  # in normal mode. Clears highlights on buffer switch or mode change.
  # Only schedules when the cursor actually moved (avoids timer churn on
  # keystrokes that don't change position, like failed motions or `zz`).
  @spec maybe_schedule_document_highlight(
          EditorState.t(),
          pid() | nil,
          {non_neg_integer(), non_neg_integer()} | nil
        ) :: EditorState.t()
  defp maybe_schedule_document_highlight(state, old_buffer, old_cursor)

  # Buffer changed: clear highlights
  defp maybe_schedule_document_highlight(
         %EditorState{workspace: %{buffers: %{active: current}}} = state,
         old_buffer,
         _old_cursor
       )
       when current != old_buffer do
    LspActions.clear_document_highlights(state)
  end

  # Normal mode, no buffer: no-op
  defp maybe_schedule_document_highlight(
         %EditorState{workspace: %{buffers: %{active: nil}}} = state,
         _old_buffer,
         _old_cursor
       ) do
    state
  end

  # Same buffer: check mode and cursor
  defp maybe_schedule_document_highlight(state, _old_buffer, old_cursor) do
    if Editing.mode(state) != :normal do
      # Not normal mode: clear highlights
      LspActions.clear_document_highlights(state)
    else
      # Normal mode with a live buffer: schedule only if cursor moved
      new_cursor = safe_cursor(state.workspace.buffers.active)

      if new_cursor != old_cursor do
        state = LspActions.schedule_document_highlight(state)
        LspActions.schedule_inlay_hints_on_scroll(state)
      else
        state
      end
    end
  end

  @spec safe_cursor(pid() | nil) :: {non_neg_integer(), non_neg_integer()} | nil
  defp safe_cursor(nil), do: nil

  defp safe_cursor(buf) do
    Buffer.cursor(buf)
  catch
    :exit, _ -> nil
  end

  @doc """
  Dispatches a mouse event through the focus tree.

  Hit-testing resolves `(row, col)` to the deepest visible node. Dispatch starts at that node's handler and bubbles to ancestors when a handler returns `{:passthrough, state}`. Scroll-wheel events start at the deepest scrollable node under the cursor, so hover location controls scrolling independently of keyboard focus.
  """
  @spec dispatch_mouse(
          EditorState.t(),
          integer(),
          integer(),
          atom(),
          non_neg_integer(),
          atom(),
          pos_integer()
        ) :: EditorState.t()
  def dispatch_mouse(
        %{workspace: %{mouse: %MouseState{drag: {:active, _}}}} = state,
        row,
        col,
        :left,
        mods,
        event_type,
        click_count
      )
      when event_type in [:drag, :release] do
    direct_mouse(state, row, col, :left, mods, event_type, click_count)
  end

  def dispatch_mouse(
        %{workspace: %{mouse: %MouseState{resize: {:active, _}}}} = state,
        row,
        col,
        :left,
        mods,
        event_type,
        click_count
      )
      when event_type in [:drag, :release] do
    direct_mouse(state, row, col, :left, mods, event_type, click_count)
  end

  def dispatch_mouse(state, -1, -1, :none, 0, :motion, _click_count),
    do: MingaEditor.Mouse.clear_cmd_hover_link(state)

  def dispatch_mouse(state, row, col, _button, _mods, _event_type, _click_count)
      when row < 0 or col < 0 do
    state
  end

  def dispatch_mouse(state, row, col, button, mods, event_type, click_count) do
    state = MingaEditor.Shell.Workflow.ensure_available(state)

    event = %{
      row: row,
      col: col,
      button: button,
      mods: mods,
      event_type: event_type,
      click_count: click_count
    }

    state
    |> FocusTree.get()
    |> mouse_path(row, col, button)
    |> dispatch_mouse_path(state, event)
  end

  defp direct_mouse(state, row, col, button, mods, event_type, click_count) do
    state = MingaEditor.Shell.Workflow.ensure_available(state)
    MingaEditor.Mouse.handle(state, row, col, button, mods, event_type, click_count)
  end

  @spec mouse_path(FocusTree.t(), integer(), integer(), atom()) :: FocusTree.path()
  defp mouse_path(tree, row, col, button)
       when button in [:wheel_down, :wheel_up, :wheel_left, :wheel_right] do
    case FocusTree.scroll_path(tree, row, col) do
      [] -> FocusTree.hit_path(tree, row, col)
      path -> path
    end
  end

  defp mouse_path(tree, row, col, _button), do: FocusTree.hit_path(tree, row, col)

  @spec dispatch_mouse_path(FocusTree.path(), EditorState.t(), mouse_event()) :: EditorState.t()
  defp dispatch_mouse_path(path, state, event) do
    Enum.reduce_while(path, state, fn node, acc ->
      case dispatch_mouse_to_node(node, acc, event) do
        {:handled, new_state} -> {:halt, new_state}
        {:passthrough, new_state} -> {:cont, new_state}
      end
    end)
  end

  @spec dispatch_mouse_to_node(FocusNode.t(), EditorState.t(), mouse_event()) ::
          MingaEditor.Input.Handler.result()
  defp dispatch_mouse_to_node(%FocusNode{handler: nil}, state, _event) do
    {:passthrough, state}
  end

  defp dispatch_mouse_to_node(%FocusNode{handler: handler, source: source} = node, state, event) do
    Code.ensure_loaded(handler)

    with_invocation_source(source, fn ->
      call_mouse_handler(handler, node, state, event)
    end)
  end

  @spec call_mouse_handler(module(), FocusNode.t(), EditorState.t(), mouse_event()) ::
          MingaEditor.Input.Handler.result()
  defp call_mouse_handler(handler, node, state, event) do
    if function_exported?(handler, :handle_mouse_at_node, 8) do
      handler.handle_mouse_at_node(
        state,
        node,
        event.row,
        event.col,
        event.button,
        event.mods,
        event.event_type,
        event.click_count
      )
    else
      call_legacy_mouse_handler(handler, state, event)
    end
  end

  @spec call_legacy_mouse_handler(module(), EditorState.t(), mouse_event()) ::
          MingaEditor.Input.Handler.result()
  defp call_legacy_mouse_handler(handler, state, event) do
    if function_exported?(handler, :handle_mouse, 7) do
      handler.handle_mouse(
        state,
        event.row,
        event.col,
        event.button,
        event.mods,
        event.event_type,
        event.click_count
      )
    else
      {:passthrough, state}
    end
  end

  @spec with_invocation_source(
          Minga.Extension.ContributionCleanup.contribution_source() | nil,
          (-> result)
        ) :: result
        when result: var
  defp with_invocation_source(nil, fun), do: fun.()
  defp with_invocation_source(source, fun), do: InvocationContext.with_source(source, fun)

  @spec walk_handlers(
          [MingaEditor.Input.dispatch_handler()],
          EditorState.t(),
          handler_invocation()
        ) ::
          MingaEditor.Input.Handler.result()
  defp walk_handlers([], state, _invoke), do: {:passthrough, state}

  defp walk_handlers([handler | rest], state, invoke) do
    case invoke.(handler, state) do
      {:handled, _state} = result -> result
      {:passthrough, next} -> walk_handlers(rest, next, invoke)
    end
  end

  @spec invoke_paste_handler(
          MingaEditor.Input.dispatch_handler(),
          EditorState.t(),
          String.t()
        ) :: MingaEditor.Input.Handler.result()
  defp invoke_paste_handler({handler, source}, state, text) do
    Code.ensure_loaded!(handler)

    InvocationContext.with_source(source, fn ->
      call_paste_handler(handler, state, text)
    end)
  end

  defp invoke_paste_handler(handler, state, text) when is_atom(handler) do
    Code.ensure_loaded!(handler)
    call_paste_handler(handler, state, text)
  end

  @spec call_paste_handler(module(), EditorState.t(), String.t()) ::
          MingaEditor.Input.Handler.result()
  defp call_paste_handler(handler, state, text) do
    if function_exported?(handler, :handle_paste, 2) do
      handler.handle_paste(state, text)
    else
      {:passthrough, state}
    end
  end

  @spec invoke_key_handler(
          MingaEditor.Input.dispatch_handler(),
          EditorState.t(),
          non_neg_integer(),
          non_neg_integer()
        ) :: MingaEditor.Input.Handler.result()
  defp invoke_key_handler({handler, source}, state, codepoint, modifiers) do
    Code.ensure_loaded!(handler)

    InvocationContext.with_source(source, fn ->
      call_key_handler(handler, state, codepoint, modifiers)
    end)
  end

  defp invoke_key_handler(handler, state, codepoint, modifiers) when is_atom(handler) do
    Code.ensure_loaded!(handler)
    call_key_handler(handler, state, codepoint, modifiers)
  end

  @spec call_key_handler(module(), EditorState.t(), non_neg_integer(), non_neg_integer()) ::
          MingaEditor.Input.Handler.result()
  defp call_key_handler(handler, state, codepoint, modifiers) do
    if function_exported?(handler, :handle_key, 3) do
      handler.handle_key(state, codepoint, modifiers)
    else
      {:passthrough, state}
    end
  end

  @spec record_keystroke(EditorState.t(), non_neg_integer(), non_neg_integer(), atom(), boolean()) ::
          EditorState.t()
  defp record_keystroke(state, _codepoint, _modifiers, _mode_before, false), do: state

  defp record_keystroke(state, codepoint, modifiers, mode_before, true) do
    entry = %KeystrokeHistory.Entry{
      key: {codepoint, modifiers},
      mode_before: mode_before,
      mode_after: Editing.mode(state),
      timestamp: :os.system_time(:millisecond)
    }

    history = MingaEditor.KeystrokeHistory.record(state.interaction.keystroke_history, entry)

    %{
      state
      | interaction:
          MingaEditor.State.Interaction.accept_keystroke_history(state.interaction, history)
    }
  end
end
