defmodule MingaEditor.Shell.Traditional.TasksDrawerWorkflow do
  @moduledoc """
  Opens, closes and drives the tasks drawer (`*minga-tasks*`).

  Stable row IDs select and navigate tasks; decisions must also name the exact request shown by the frontend. The Session still owns the final approval check.

  The drawer shows its list, or one task's request diff (`=`) or output (`o`); `q` and `esc` step back from a view to the list, and from the list close the drawer. Stopping a task (`x`) asks first. Opening the drawer from a notification arms it: single-letter actions are ignored for 300 ms, so a letter typed in a file cannot answer an approval.

  Inspect opens a task's conversation or a foreground child beside its own conversation. Review opens today's pending reviews until the review buffer (#4051) replaces it.
  """

  alias MingaAgent.Session
  alias MingaAgent.SessionManager
  alias MingaEditor.Agent.Arrival
  alias MingaEditor.Agent.PendingApproval
  alias MingaEditor.Agent.ErrorWords
  alias MingaEditor.Agent.SubagentPeekWorkflow
  alias MingaEditor.Agent.TaskWorkflow
  alias MingaEditor.Agent.Tasks
  alias MingaEditor.Agent.Tasks.Entry
  alias MingaEditor.FocusOwner
  alias MingaEditor.RenderModel.UI.TasksDrawerBuilder
  alias MingaEditor.Shell.Runtime
  alias MingaEditor.Shell.Traditional.ActMenu
  alias MingaEditor.Shell.Traditional.ActMenuWorkflow
  alias MingaEditor.Shell.Traditional.Drawers
  alias MingaEditor.Shell.Traditional.NoticeWorkflow
  alias MingaEditor.Shell.Traditional.OutputDrawerWorkflow
  alias MingaEditor.Shell.Traditional.State, as: TraditionalState
  alias MingaEditor.Shell.Traditional.TaskReviewWorkflow
  alias MingaEditor.State, as: EditorState
  alias MingaEditor.State.Conversations

  @typedoc "How an approval is answered."
  @type decision :: TaskWorkflow.decision()

  @typedoc "A drawer command, as the `:tasks` keymap scope names it."
  @type command ::
          :tasks_next
          | :tasks_prev
          | :tasks_approve
          | :tasks_approve_session
          | :tasks_approve_turn
          | :tasks_deny
          | :tasks_show_diff
          | :tasks_new
          | :tasks_retry
          | :tasks_output
          | :tasks_inspect
          | :tasks_stop
          | :tasks_open
          | :tasks_next_change
          | :tasks_act_menu
          | :tasks_prev_change
          | :tasks_back

  @type child_inspect :: {String.t(), pid(), SessionManager.foreground_identity()}
  @type presented :: {non_neg_integer(), boolean()}

  @arming_ms 300

  @decisions %{
    tasks_approve: :approve,
    tasks_approve_session: :approve_session,
    tasks_approve_turn: :approve_turn,
    tasks_deny: :reject
  }

  defguardp request_action?(command)
            when is_map_key(@decisions, command) or command == :tasks_show_diff

  # A click names the key its control shows.
  @click_commands %{
    "y" => :tasks_approve,
    "a" => :tasks_approve_session,
    "t" => :tasks_approve_turn,
    "n" => :tasks_deny,
    "=" => :tasks_show_diff,
    "r" => :tasks_retry,
    "o" => :tasks_output,
    "i" => :tasks_inspect,
    "x" => :tasks_stop,
    "↩" => :tasks_open,
    "c" => :tasks_new,
    "q" => :tasks_back
  }

  # Single letters that act; arming ignores them, never movement or esc.
  @letters [
    :tasks_approve,
    :tasks_approve_session,
    :tasks_approve_turn,
    :tasks_deny,
    :tasks_show_diff,
    :tasks_new,
    :tasks_retry,
    :tasks_output,
    :tasks_inspect,
    :tasks_stop,
    :tasks_open
  ]

  @doc "True while the tasks drawer is on screen and has the keyboard."
  @spec focused?(EditorState.t()) :: boolean()
  def focused?(%EditorState{shell_runtime: %Runtime{state: %TraditionalState{} = shell}}),
    do: shell |> TraditionalState.drawers() |> Drawers.focused?(:tasks)

  def focused?(%EditorState{}), do: false

  @doc """
  `SPC a a`: opens the drawer with the keyboard, or closes it when it already has the keyboard.

  A drawer on screen without the keyboard takes it back instead of closing.
  """
  @spec toggle(EditorState.t()) :: EditorState.t()
  def toggle(%EditorState{} = state) do
    if focused?(state), do: close(state), else: open(state)
  end

  @doc """
  Opens the drawer with the keyboard. A drawer that was not on screen opens on the first task that needs you, so its keys answer it at once; a drawer already on screen keeps its selection.
  """
  @spec open(EditorState.t()) :: EditorState.t()
  def open(%EditorState{} = state) do
    needs_you = if Drawers.showing?(drawers(state), :tasks), do: nil, else: first_needs_you(state)

    state
    |> leave_text_entry()
    |> update(fn shell ->
      shell = TraditionalState.open_tasks_drawer(shell)
      if needs_you, do: TraditionalState.select_task_row(shell, needs_you), else: shell
    end)
  end

  @doc "Keeps the row already shown when a background admission changes the task order."
  @spec keep_presented_selection(EditorState.t(), EditorState.t()) :: EditorState.t()
  def keep_presented_selection(
        %EditorState{shell_runtime: %Runtime{state: %TraditionalState{} = shell}} = next,
        previous
      ) do
    drawer = drawers(previous)

    if Drawers.showing?(drawer, :tasks) do
      case selected(previous) do
        row when is_binary(row) and row != drawer.selected ->
          shell = TraditionalState.select_task_row(shell, row)
          %{next | shell_runtime: Runtime.install_traditional_state(next.shell_runtime, shell)}

        _remembered_or_empty ->
          next
      end
    else
      next
    end
  end

  def keep_presented_selection(next, _previous), do: next

  @doc """
  Opens the drawer on the task `session`, for a notification. Single-letter actions are ignored for the first 300 ms.
  """
  @spec open_on(EditorState.t(), pid()) :: EditorState.t()
  def open_on(%EditorState{} = state, session) when is_pid(session),
    do: open_armed(state, row_for(state.agent_connection.tasks, session))

  @doc """
  Opens the drawer for a click on the "needs you" alert `alert`, on the task it was posted for, as `open_on/2` does.

  The click acts on nothing: the row shows the task as it is now, answered or not. An alert for a task Minga no longer follows opens the drawer on the first task that needs you.
  """
  @spec open_alert(EditorState.t(), <<_::128>>) :: EditorState.t()
  def open_alert(%EditorState{} = state, <<_::128>> = alert) do
    case Tasks.alerted_session(state.agent_connection.tasks, alert) do
      {:ok, session} -> open_on(state, session)
      :error -> open_armed(state, first_needs_you(state))
    end
  end

  @spec open_armed(EditorState.t(), String.t() | nil) :: EditorState.t()
  defp open_armed(state, row) do
    state
    |> leave_text_entry()
    |> update(fn shell ->
      shell
      |> TraditionalState.open_tasks_drawer()
      |> TraditionalState.select_task_row(row)
      |> TraditionalState.arm_drawer(now() + @arming_ms)
    end)
  end

  @doc "Closes the drawer; the drawer it replaced comes back, or the keyboard returns to the window."
  @spec close(EditorState.t()) :: EditorState.t()
  def close(%EditorState{} = state) do
    update(state, fn shell ->
      offer = OutputDrawerWorkflow.offer_on_uncover(shell, :tasks)
      TraditionalState.close_tasks_drawer(shell, offer)
    end)
  end

  @doc "Remembers the start of a two-key binding (`]h`), or clears it with nil."
  @spec await_key(EditorState.t(), Minga.Keymap.Bindings.node_t() | nil) :: EditorState.t()
  def await_key(%EditorState{} = state, prefix),
    do: update(state, &TraditionalState.await_drawer_key(&1, prefix))

  @doc "The start of a two-key binding the drawer is waiting to finish, or nil."
  @spec awaited_key(EditorState.t()) :: Minga.Keymap.Bindings.node_t() | nil
  def awaited_key(%EditorState{} = state), do: drawers(state).prefix

  @doc "Selects a row by its identity without moving the keyboard."
  @spec select_row(EditorState.t(), String.t()) :: EditorState.t()
  def select_row(%EditorState{} = state, row_id) when is_binary(row_id),
    do: update(state, &TraditionalState.select_task_row(&1, row_id))

  @doc """
  Runs one drawer command from a key, on the selected row.

  What a command does depends on what the drawer shows: a pending stop takes only its answer, a diff answers its own request and scrolls, an output retries and scrolls, and the list does everything. While the drawer is arming, single letters are ignored.
  """
  @spec run(EditorState.t(), command(), presented()) :: EditorState.t()
  def run(state, command, presented \\ {0, false})

  def run(%EditorState{} = state, :tasks_act_menu, {offer, _visible?}),
    do: state |> refresh_view() |> open_act_menu(:selected, offer)

  def run(%EditorState{} = state, command, offer) do
    if command in @letters and arming?(state) do
      state
    else
      state = state |> forget_vanished_stop() |> refresh_view()
      dispatch_key(state, drawers(state), command, target_row(state, command), offer)
    end
  end

  @spec dispatch_key(EditorState.t(), Drawers.t(), command(), String.t() | nil, presented()) ::
          EditorState.t()
  defp dispatch_key(
         state,
         %Drawers{pending: {:stop, row, target, offer}},
         :tasks_approve,
         _,
         {offer, true}
       ),
       do: state |> confirm_stop(nil) |> stop(row, target)

  defp dispatch_key(state, %Drawers{pending: {:stop, _, _, offer}}, :tasks_deny, _, {offer, _}),
    do: confirm_stop(state, nil)

  defp dispatch_key(state, %Drawers{pending: {:stop, _, _, _}}, command, _, _offer)
       when command != :tasks_back,
       do: state

  defp dispatch_key(state, %Drawers{view: {:diff, row, offer}}, command, _, {offer, true})
       when is_map_key(@decisions, command),
       do: act_on_approval(state, row, command, offer)

  defp dispatch_key(state, %Drawers{view: :list}, command, row, {offer, visible?})
       when request_action?(command),
       do:
         if(visible? or command == :tasks_show_diff,
           do: act_on_approval(state, row, command, offer),
           else: state
         )

  defp dispatch_key(state, drawer, command, row, _offer),
    do: dispatch(state, drawer, command, row)

  @doc """
  Applies a click from the drawer: `focus` (a click on empty space) gives the drawer the keyboard, `select` selects the row, a key the row shows runs its command on that row, and `q` steps back or closes. A click names the row it was on, so it acts on that task even if rows moved since the frame it saw.
  """
  @spec click(EditorState.t(), String.t(), String.t(), presented()) :: EditorState.t()
  def click(state, row, action, presented \\ {0, false})

  def click(%EditorState{} = state, "", "focus", _offer), do: focus(state)
  def click(%EditorState{} = state, row, "select", _offer), do: select(state, row)

  def click(%EditorState{} = state, row, key, offer) when is_map_key(@click_commands, key) do
    click_command(state, row, Map.fetch!(@click_commands, key), offer)
  end

  def click(%EditorState{} = state, _row, _action, _offer), do: state

  @spec click_command(EditorState.t(), String.t(), command(), presented()) ::
          EditorState.t()
  defp click_command(state, row, command, {offer, visible?}) when request_action?(command) do
    state = state |> forget_vanished_stop() |> refresh_view()
    drawer = drawers(state)

    if (visible? or command == :tasks_show_diff) and Drawers.showing?(drawer, :tasks) and
         drawer.view == :list and
         not stop_on_row?(drawer.pending, row) do
      act_on_approval(state, row, command, offer, select?: true)
    else
      state
    end
  end

  defp click_command(state, "", command, _offer) do
    state = state |> forget_vanished_stop() |> refresh_view()
    dispatch(state, drawers(state), command, nil)
  end

  defp click_command(state, row, command, _offer) do
    state = refresh_view(state)
    drawer = drawers(state)

    inspectable? =
      command != :tasks_inspect or (Drawers.showing?(drawer, :tasks) and drawer.view == :list)

    if inspectable? and row in row_ids(state) do
      state = state |> forget_vanished_stop() |> leave_other_stop(row) |> select(row)
      dispatch(state, drawers(state), command, row)
    else
      state
    end
  end

  @spec stop_on_row?(Drawers.pending_stop() | nil, String.t()) :: boolean()
  defp stop_on_row?({:stop, row, _target, _offer}, row), do: true
  defp stop_on_row?(_pending, _row), do: false

  @doc "Opens the offered task menu, or first reveals an approval on a collapsed row."
  @spec open_act_menu(EditorState.t(), String.t() | :selected, non_neg_integer()) ::
          EditorState.t()
  def open_act_menu(state, :selected, offer) do
    case selected(state) do
      nil -> state
      row -> open_act_menu(state, row, offer)
    end
  end

  def open_act_menu(state, id, offer) do
    drawer = drawers(state)

    if Drawers.showing?(drawer, :tasks) and drawer.view == :list and is_nil(drawer.pending) do
      shell = Runtime.state(state.shell_runtime)

      model =
        TasksDrawerBuilder.build(
          state.agent_connection.tasks,
          drawer,
          now(),
          false,
          TraditionalState.tasks_cover_title(shell)
        )

      case Enum.find(model.rows, &(&1.id == id)) do
        %{approval_offer: ^offer} = row -> open_row_offer(state, row, entry(state, id))
        _stale -> NoticeWorkflow.publish(state, "The task changed. Open the act menu again.")
      end
    else
      state
    end
  end

  @spec open_row_offer(EditorState.t(), Minga.RenderModel.UI.TasksDrawer.Row.t(), Entry.t() | nil) ::
          EditorState.t()
  defp open_row_offer(state, %{approval_offer: 0} = row, %Entry{approval: %PendingApproval{}}),
    do: select(state, row.id)

  defp open_row_offer(state, %{detail: [request]} = row, %Entry{
         pid: pid,
         approval: %PendingApproval{approval: %{target: target}, offer: offer}
       }) do
    lead = [
      {"This request", "y", "Approve once", "y", "Runs this tool call once", false,
       {:task_approval, :approve}},
      {"This request", "n", "Deny", "n", "Does not run this tool call", true,
       {:task_approval, :reject}}
    ]

    choices = [
      {"This task", "=", "Show diff", "=", "", false, {:task, "="}},
      {"This request", "t", "Trust this turn", "t", "Allows future calls in this turn", true,
       {:task_approval, :approve_turn}},
      {"This request", "a", "Trust this session", "a", "Allows future calls in this session",
       true, {:task_approval, :approve_session}}
    ]

    menu =
      ActMenu.new(request, :minga, nil, {:task, row.id, {pid, target, offer}}, lead, choices)

    ActMenuWorkflow.replace(state, menu)
  end

  defp open_row_offer(state, row, _entry) do
    choices =
      Enum.map(row.actions, fn {key, label} ->
        {"This task", key, label, key, "", key == "x", {:task, key}}
      end)

    lead = [{"This task", "↩", "Open task", "↩", "", false, {:task, "↩"}}]
    role = if row.state == :failed, do: :failure, else: :neutral
    offer = ActMenu.new(row.title, role, nil, {:task, row.id, nil}, lead, choices)
    ActMenuWorkflow.replace(state, offer)
  end

  @spec dispatch(EditorState.t(), Drawers.t(), command(), String.t() | nil) :: EditorState.t()
  defp dispatch(state, %Drawers{pending: {:stop, _, _, _}}, :tasks_back, _selected),
    do: confirm_stop(state, nil)

  defp dispatch(state, %Drawers{pending: {:stop, _, _, _}}, _command, _selected), do: state

  defp dispatch(state, %Drawers{view: view} = drawers, command, _selected)
       when view != :list and command in [:tasks_next, :tasks_prev],
       do:
         scroll(
           state,
           drawers,
           view_lines(state, view),
           if(command == :tasks_next, do: 1, else: -1)
         )

  defp dispatch(state, %Drawers{view: view}, :tasks_back, _selected) when view != :list,
    do: show(state, :list)

  defp dispatch(state, %Drawers{view: {:diff, _, _} = view, offset: offset}, command, _selected)
       when command in [:tasks_next_change, :tasks_prev_change],
       do: jump_change(state, view_lines(state, view), offset, command)

  defp dispatch(state, %Drawers{view: {:output, row}}, :tasks_retry, _selected),
    do: state |> show(:list) |> retry(row)

  defp dispatch(state, %Drawers{view: {:output, row}, offset: offset}, :tasks_open, _selected),
    do: open_reference(state, row, offset)

  defp dispatch(state, %Drawers{view: view}, _command, _selected) when view != :list, do: state

  defp dispatch(state, %Drawers{} = drawers, :tasks_open, nil) do
    if row_ids(state) == [], do: empty_step(state, drawers, :tasks_open), else: state
  end

  defp dispatch(state, %Drawers{}, :tasks_open, row), do: open_row(state, row)

  defp dispatch(state, %Drawers{} = drawers, command, _selected)
       when command in [:tasks_next, :tasks_prev] do
    if row_ids(state) == [],
      do: empty_step(state, drawers, command),
      else: move(state, if(command == :tasks_next, do: 1, else: -1))
  end

  defp dispatch(state, %Drawers{}, :tasks_back, _selected), do: close(state)
  defp dispatch(state, %Drawers{}, :tasks_new, _selected), do: new_task(state)

  defp dispatch(state, %Drawers{}, :tasks_output, row),
    do: show_if_task(state, row, {:output, row})

  defp dispatch(state, %Drawers{}, :tasks_retry, row), do: retry(state, row)
  defp dispatch(state, %Drawers{}, :tasks_stop, row), do: ask_stop(state, row)
  defp dispatch(state, %Drawers{}, :tasks_inspect, row), do: inspect_row(state, row)
  defp dispatch(state, %Drawers{}, _change, _row), do: state

  # A drawer with no tasks shows its empty state: j/k move between its next steps and ↩ runs the selected one.
  @spec empty_step(EditorState.t(), Drawers.t(), :tasks_next | :tasks_prev | :tasks_open) ::
          EditorState.t()
  defp empty_step(state, %Drawers{empty_selected: index}, :tasks_open) do
    case Enum.at(TasksDrawerBuilder.empty_commands(), index) do
      nil -> state
      :agent_new_task -> new_task(state)
      command -> state |> MingaEditor.Commands.execute(command) |> command_state()
    end
  end

  defp empty_step(state, %Drawers{empty_selected: index}, command) do
    delta = if command == :tasks_next, do: 1, else: -1
    target = clamp(index + delta, length(TasksDrawerBuilder.empty_commands()))
    update(state, &TraditionalState.select_drawer_empty_action(&1, target))
  end

  @spec command_state(EditorState.t() | {EditorState.t(), term()}) :: EditorState.t()
  defp command_state({%EditorState{} = state, _follow_up}), do: state
  defp command_state(%EditorState{} = state), do: state

  @doc "Moves the selection `delta` rows down (positive) or up (negative), stopping at the ends."
  @spec move(EditorState.t(), integer()) :: EditorState.t()
  def move(%EditorState{} = state, delta) when is_integer(delta) do
    ids = TasksDrawerBuilder.row_ids(state.agent_connection.tasks)
    current = selected(state)
    index = Enum.find_index(ids, &(&1 == current)) || 0
    target = Enum.at(ids, clamp(index + delta, length(ids)))
    update(state, &TraditionalState.select_task_row(&1, target))
  end

  @doc "Gives the keyboard back to the window in front; the drawer stays on screen. For a conversation another surface brought forward."
  @spec release(EditorState.t()) :: EditorState.t()
  def release(%EditorState{} = state), do: update(state, &TraditionalState.blur_drawer/1)

  @doc "Gives the drawer the keyboard without changing its selection, for a click on its empty space."
  @spec focus(EditorState.t()) :: EditorState.t()
  def focus(%EditorState{} = state) do
    if Drawers.showing?(drawers(state), :tasks),
      do: state |> leave_text_entry() |> update(&TraditionalState.focus_drawer/1),
      else: state
  end

  @doc "Selects a row by its identity and gives the drawer the keyboard, for a click."
  @spec select(EditorState.t(), String.t()) :: EditorState.t()
  def select(%EditorState{} = state, row_id) when is_binary(row_id) do
    state
    |> leave_text_entry()
    |> update(fn shell ->
      shell |> TraditionalState.focus_drawer() |> TraditionalState.select_task_row(row_id)
    end)
  end

  @spec act_on_approval(
          EditorState.t(),
          String.t() | nil,
          command(),
          non_neg_integer(),
          keyword()
        ) ::
          EditorState.t()
  defp act_on_approval(state, row, command, offer, opts \\ []) do
    case TasksDrawerBuilder.approval_for(state.agent_connection.tasks, row, offer) do
      %Entry{} = entry ->
        state = if opts[:select?], do: state |> leave_other_stop(row) |> select(row), else: state
        perform_approval_action(state, entry, row, command, offer)

      nil ->
        state
    end
  end

  @spec perform_approval_action(EditorState.t(), Entry.t(), String.t(), command(), pos_integer()) ::
          EditorState.t()
  defp perform_approval_action(state, _entry, row, :tasks_show_diff, offer),
    do: show(state, {:diff, row, offer})

  defp perform_approval_action(
         state,
         %Entry{pid: pid, approval: %{approval: %{target: target}}},
         _,
         command,
         _
       ) do
    state
    |> TaskWorkflow.answer_presented(pid, target, Map.fetch!(@decisions, command))
    |> refresh_view()
  end

  # Reconcile against what the builder presents, without carrying input
  # identity over from an invalidated diff.
  @spec refresh_view(EditorState.t()) :: EditorState.t()
  defp refresh_view(state) do
    view = drawers(state).view

    case TasksDrawerBuilder.current_view(state.agent_connection.tasks, view) do
      ^view -> state
      current -> show(state, current)
    end
  end

  @spec show_if_task(EditorState.t(), String.t() | nil, Drawers.view()) :: EditorState.t()
  defp show_if_task(state, row, view) do
    case entry(state, row) do
      %Entry{} -> show(state, view)
      nil -> state
    end
  end

  @spec show(EditorState.t(), Drawers.view()) :: EditorState.t()
  defp show(state, view), do: update(state, &TraditionalState.show_drawer_view(&1, view))

  # The offset stays on a line of the view, so moving back answers at once and ↩ reads the lines on screen.
  @spec scroll(EditorState.t(), Drawers.t(), [String.t()], integer()) :: EditorState.t()
  defp scroll(state, %Drawers{offset: offset}, lines, delta) do
    target = (offset + delta) |> min(max(length(lines) - 1, 0)) |> max(0)
    update(state, &TraditionalState.scroll_drawer(&1, target))
  end

  @spec view_lines(EditorState.t(), Drawers.view()) :: [String.t()]
  defp view_lines(state, {:diff, row, offer}) do
    state.agent_connection.tasks
    |> TasksDrawerBuilder.approval_for(row, offer)
    |> TasksDrawerBuilder.diff_lines()
  end

  defp view_lines(state, {:output, row}),
    do: state |> entry(row) |> TasksDrawerBuilder.output_lines()

  # ]h and [h step between runs of added or removed lines.
  @spec jump_change(EditorState.t(), [String.t()], non_neg_integer(), command()) ::
          EditorState.t()
  defp jump_change(state, lines, offset, command) do
    starts = change_starts(lines)

    target =
      case command do
        :tasks_next_change -> Enum.find(starts, &(&1 > offset))
        :tasks_prev_change -> starts |> Enum.filter(&(&1 < offset)) |> List.last()
      end

    if target, do: update(state, &TraditionalState.scroll_drawer(&1, target)), else: state
  end

  # ↩ in the output opens the first file:line at or below the top of the view, so a failure's location is one key away.
  @file_line ~r/([\w.\/-]+\.\w+):(\d+)/

  @spec open_reference(EditorState.t(), String.t(), non_neg_integer()) :: EditorState.t()
  defp open_reference(state, row, offset) do
    reference =
      case entry(state, row) do
        %Entry{} = entry ->
          entry
          |> TasksDrawerBuilder.output_lines()
          |> Enum.drop(offset)
          |> Enum.find_value(&Regex.run(@file_line, &1, capture: :all_but_first))

        nil ->
          nil
      end

    case reference do
      [path, line] ->
        root = MingaEditor.Input.InlineOverlay.project_root(state)
        uri = Minga.LSP.SyncServer.path_to_uri(Path.expand(path, root))

        state
        |> close()
        |> MingaEditor.LspActions.open_location(uri, max(String.to_integer(line) - 1, 0), 0)

      nil ->
        NoticeWorkflow.publish(state, "No file:line in this output")
    end
  end

  # ── Task actions ─────────────────────────────────────────────────────────

  @doc "Opens the \"New task ›\" prompt over the drawer, so the new task appears selected when it starts."
  @spec new_task(EditorState.t()) :: EditorState.t()
  def new_task(%EditorState{} = state) do
    state = if focused?(state), do: state, else: open(state)

    state
    |> Arrival.cancel_child_inspect()
    |> MingaEditor.PromptUI.open(MingaEditor.UI.Prompt.NewTask)
  end

  # Retry asks the session again: a waiting retry runs now, and a failed or stopped turn continues.
  @spec retry(EditorState.t(), String.t() | nil) :: EditorState.t()
  defp retry(state, row) do
    case entry(state, row) do
      %Entry{pid: pid} = entry when node(pid) == node() ->
        retry_entry(state, entry)

      %Entry{} ->
        NoticeWorkflow.publish(state, "Retry a remote task from its own conversation")

      nil ->
        state
    end
  end

  @spec retry_entry(EditorState.t(), Entry.t()) :: EditorState.t()
  defp retry_entry(state, %Entry{pid: pid} = entry) do
    case Entry.state(entry) do
      :waiting ->
        :ok = Session.abort(pid)
        continued(state, Session.continue(pid))

      retryable when retryable in [:failed, :stopped] ->
        continued(state, Session.continue(pid))

      _other ->
        NoticeWorkflow.publish(state, "Only a waiting, failed or stopped task can be retried")
    end
  catch
    :exit, _reason -> NoticeWorkflow.publish(state, "That task's session is not running")
  end

  @spec continued(EditorState.t(), :ok | {:error, term()}) :: EditorState.t()
  defp continued(state, :ok), do: state

  defp continued(state, {:error, reason}),
    do: NoticeWorkflow.publish(state, "Could not retry the task: #{ErrorWords.describe(reason)}")

  @spec ask_stop(EditorState.t(), String.t() | nil) :: EditorState.t()
  defp ask_stop(state, row) do
    case entry(state, row) do
      %Entry{stop_target: {_session_id, _request_id} = target} ->
        confirm_stop(state, {row, target})

      %Entry{} ->
        NoticeWorkflow.publish(state, "This task is not running")

      nil ->
        state
    end
  end

  @spec confirm_stop(EditorState.t(), {String.t(), {String.t(), String.t()}} | nil) ::
          EditorState.t()
  defp confirm_stop(state, row), do: update(state, &TraditionalState.confirm_drawer_stop(&1, row))

  # The stop names the exact turn the task showed when you pressed x, so a turn that ended since is left alone. The
  # conversation in front stops through its own path, which keeps the draft; another task's queued input goes back
  # into that task's draft.
  @spec stop(EditorState.t(), String.t(), {String.t(), String.t()}) :: EditorState.t()
  defp stop(state, row, target) do
    case entry(state, row) do
      %Entry{pid: pid} when node(pid) == node() ->
        if MingaEditor.State.Conversations.session(state) == pid,
          do: MingaEditor.Commands.Agent.stop_displayed_turn(state, target),
          else: stopped(state, Session.stop_turn(pid, target))

      %Entry{} ->
        NoticeWorkflow.publish(state, "Stop a remote task from its own conversation")

      nil ->
        state
    end
  catch
    :exit, _reason -> NoticeWorkflow.publish(state, "That task's session is not running")
  end

  # The session keeps queued input across a stop and sends it after the next turn.
  @spec stopped(EditorState.t(), :ok | {:error, :stale_turn}) :: EditorState.t()
  defp stopped(state, :ok),
    do: NoticeWorkflow.publish(state, "Stopped. Queued messages stay queued.")

  defp stopped(state, {:error, :stale_turn}),
    do: NoticeWorkflow.publish(state, "That task is no longer running")

  @spec open_row(EditorState.t(), String.t() | nil) :: EditorState.t()
  defp open_row(state, row) do
    case TasksDrawerBuilder.owner_for(state.agent_connection.tasks, row) do
      %Entry{} = entry ->
        if Entry.state(entry) == :done and entry == entry(state, row),
          do: review(state, entry),
          else: open_conversation(state, entry)

      nil ->
        state
    end
  end

  @spec inspect_row(EditorState.t(), String.t() | nil) :: EditorState.t()
  defp inspect_row(state, row) do
    case TasksDrawerBuilder.inspect_target(state.agent_connection.tasks, row) do
      %Entry{} = entry -> open_conversation(state, entry)
      {session, child} -> inspect_child(state, {row, session, child})
      nil -> state
    end
  end

  @spec inspect_child(EditorState.t(), child_inspect()) :: EditorState.t()
  defp inspect_child(state, {_row, session, {id, _invocation}} = target) do
    case Conversations.fetch(state, id) do
      {:ok, %{session: ^session}} ->
        next = state |> Conversations.open_in_split(id) |> focus()

        case Arrival.defer_child_inspect(next, target) do
          {:ok, waiting} -> waiting
          :not_waiting -> finish_child_inspect(next, target, :ready)
        end

      _unavailable ->
        child_parent_unavailable(state)
    end
  end

  @doc "Completes the selected row's Inspect only while the same drawer action still owns focus."
  @spec finish_child_inspect(EditorState.t(), child_inspect(), :ready | :unavailable) ::
          EditorState.t()
  def finish_child_inspect(%EditorState{} = state, {row, session, child}, outcome) do
    with %Drawers{selected: ^row, view: :list, pending: nil} <- drawers(state),
         {^session, ^child} <-
           TasksDrawerBuilder.inspect_target(state.agent_connection.tasks, row) do
      case FocusOwner.derive(state) do
        %{surface: :tasks} -> open_selected_child(state, child, outcome)
        _elsewhere -> state
      end
    else
      _stale -> state
    end
  end

  @spec open_selected_child(
          EditorState.t(),
          SessionManager.foreground_identity(),
          :ready | :unavailable
        ) :: EditorState.t()
  defp open_selected_child(state, child, :ready) do
    case SubagentPeekWorkflow.inspect_current(state, child) do
      {:ok, opened} -> opened |> close() |> update(&TraditionalState.blur_drawer/1)
      {:error, :unavailable} -> child_parent_unavailable(state)
    end
  end

  defp open_selected_child(state, _child, :unavailable), do: child_parent_unavailable(state)

  @spec child_parent_unavailable(EditorState.t()) :: EditorState.t()
  defp child_parent_unavailable(state),
    do:
      NoticeWorkflow.publish(
        state,
        "Cannot open this subagent's parent conversation in this window"
      )

  @doc "Opens the exact task's conversation workspace and reviews its changes."
  @spec review(EditorState.t(), Entry.t()) :: EditorState.t()
  def review(%EditorState{} = state, %Entry{pid: pid, task_id: task} = entry) do
    if Conversations.id_for_session(state, pid) do
      focused = open_conversation(state, entry)

      case focused.workspace.agent_ui.connection do
        %{target: %{session: ^pid, session_id: ^task}} when is_binary(task) ->
          TaskReviewWorkflow.open(focused)

        _unavailable ->
          NoticeWorkflow.publish(focused, "That task's review is not connected")
      end
    else
      NoticeWorkflow.publish(state, "That task has no review in this window")
    end
  end

  @doc "Closes the drawer and opens the task's exact conversation split."
  @spec open_conversation(EditorState.t(), Entry.t()) :: EditorState.t()
  def open_conversation(%EditorState{} = state, %Entry{pid: pid, task_id: task}) do
    case Conversations.fetch(state, task) do
      {:ok, %{session: session, remote_session: remote}}
      when session == pid or (is_nil(remote) and is_pid(pid) and node(pid) == node()) ->
        state
        |> close()
        |> update(&TraditionalState.blur_drawer/1)
        |> MingaEditor.Commands.Agent.open_session(task)

      :error when is_binary(task) and is_pid(pid) and node(pid) == node() ->
        state |> close() |> MingaEditor.Commands.Agent.open_session(task)

      _unavailable ->
        NoticeWorkflow.publish(state, "That task's conversation is unavailable")
    end
  end

  # ── Helpers ──────────────────────────────────────────────────────────────

  @doc "Where each run of added or removed lines begins in a diff, for `]h` and `[h`."
  @spec change_starts([String.t()]) :: [non_neg_integer()]
  def change_starts(lines) do
    lines
    |> Enum.with_index()
    |> Enum.chunk_by(fn {line, _index} -> changed?(line) end)
    |> Enum.flat_map(fn
      [{line, index} | _run] -> if changed?(line), do: [index], else: []
    end)
  end

  @spec changed?(String.t()) :: boolean()
  defp changed?(line), do: String.starts_with?(line, ["+", "-"])

  # An action acts on the row you selected; when that row is gone it does nothing rather than act on another task.
  # Movement, closing and starting a task need no row.
  @spec target_row(EditorState.t(), command()) :: String.t() | nil
  defp target_row(state, command)
       when command in [:tasks_next, :tasks_prev, :tasks_back, :tasks_new],
       do: selected(state)

  defp target_row(state, _command) do
    ids = row_ids(state)

    case drawers(state).selected do
      nil -> List.first(ids)
      row -> if row in ids, do: row, else: nil
    end
  end

  # A stop question about a row that is gone is dropped, so the drawer never waits on a question it no longer shows.
  @spec forget_vanished_stop(EditorState.t()) :: EditorState.t()
  defp forget_vanished_stop(state) do
    case drawers(state).pending do
      {:stop, row, _target, _offer} ->
        if row in row_ids(state), do: state, else: confirm_stop(state, nil)

      nil ->
        state
    end
  end

  # A click on another row leaves the stop question unanswered; it never confirms it.
  @spec leave_other_stop(EditorState.t(), String.t()) :: EditorState.t()
  defp leave_other_stop(state, row_id) do
    case drawers(state).pending do
      {:stop, ^row_id, _target, _offer} -> state
      {:stop, _other, _target, _offer} -> confirm_stop(state, nil)
      nil -> state
    end
  end

  # The drawer takes keys only in Normal state, so it leaves the composer, Insert and Visual first.
  @spec leave_text_entry(EditorState.t()) :: EditorState.t()
  defp leave_text_entry(
         %EditorState{workspace: %{agent_ui: %{panel: %{input_focused: true}}}} = state
       ),
       do: MingaEditor.Commands.Agent.scope_unfocus_input(state)

  defp leave_text_entry(%EditorState{workspace: %{editing: %{mode: mode}}} = state)
       when mode in [:insert, :replace, :visual],
       do: %{
         state
         | workspace: MingaEditor.Session.State.transition_mode(state.workspace, :normal)
       }

  defp leave_text_entry(state), do: state

  @spec row_ids(EditorState.t()) :: [String.t()]
  defp row_ids(state), do: TasksDrawerBuilder.row_ids(state.agent_connection.tasks)

  @spec first_needs_you(EditorState.t()) :: String.t() | nil
  defp first_needs_you(state) do
    Enum.find(row_ids(state), fn row ->
      case entry(state, row) do
        %Entry{} = entry -> Entry.state(entry) == :needs_you
        nil -> false
      end
    end)
  end

  @spec entry(EditorState.t(), String.t() | nil) :: Entry.t() | nil
  defp entry(state, row), do: TasksDrawerBuilder.entry_for(state.agent_connection.tasks, row)

  @spec row_for(Tasks.t(), pid()) :: String.t() | nil
  defp row_for(tasks, session) do
    case Tasks.fetch(tasks, session) do
      {:ok, %Entry{seq: seq}} -> "t#{seq}"
      :error -> nil
    end
  end

  @spec selected(EditorState.t()) :: String.t() | nil
  defp selected(state) do
    TasksDrawerBuilder.selected_id(
      Tasks.tree(state.agent_connection.tasks),
      drawers(state).selected
    )
  end

  @spec arming?(EditorState.t()) :: boolean()
  defp arming?(state), do: state |> drawers() |> Drawers.arming?(now())

  @spec drawers(EditorState.t()) :: Drawers.t()
  defp drawers(%EditorState{shell_runtime: %Runtime{state: %TraditionalState{} = shell}}),
    do: TraditionalState.drawers(shell)

  defp drawers(%EditorState{}), do: %Drawers{}

  @spec clamp(integer(), non_neg_integer()) :: non_neg_integer()
  defp clamp(_index, 0), do: 0
  defp clamp(index, count), do: index |> max(0) |> min(count - 1)

  # The terminal reserves the drawer's rows, so a change in what is on screen changes the layout.
  @spec update(EditorState.t(), (TraditionalState.t() -> TraditionalState.t())) ::
          EditorState.t()
  defp update(
         %EditorState{shell_runtime: %Runtime{state: %TraditionalState{} = shell}} = state,
         fun
       ) do
    state = Arrival.cancel_child_inspect(state)

    %{state | shell_runtime: Runtime.install_traditional_state(state.shell_runtime, fun.(shell))}
    |> MingaEditor.Layout.invalidate()
  end

  defp update(%EditorState{} = state, _fun), do: state

  @spec now() :: integer()
  defp now, do: System.os_time(:millisecond)
end
