defmodule MingaEditor.Shell.Traditional.TaskReviewWorkflow do
  @moduledoc "Loads one task's review offers off the editor mailbox and mounts their tree beside the file."

  @behaviour MingaEditor.Effect

  alias Minga.Buffer
  alias Minga.Buffer.Process, as: BufferProcess
  alias Minga.Buffer.RenderSnapshot
  alias Minga.Core.Plural
  alias Minga.Events.{BufferChangedEvent, BufferEvent}
  alias Minga.Session.ReviewIndex
  alias Minga.RenderModel.Window, as: RenderWindow
  alias MingaAgent.Session.ConnectionTarget
  alias MingaEditor.Agent.DiffReview
  alias MingaEditor.Agent.EditTimeline
  alias MingaEditor.Agent.TaskReview
  alias MingaEditor.Agent.TaskReview.Presentation, as: ReviewPresentation
  alias MingaEditor.Agent.TaskWorkflow
  alias MingaEditor.Agent.Tasks
  alias MingaEditor.Agent.Tasks.Entry
  alias MingaEditor.Agent.UIState
  alias MingaEditor.Commands.Agent, as: AgentCommands
  alias MingaEditor.Effect.{Outcome, Policy, Request}
  alias MingaEditor.EffectScheduler
  alias MingaEditor.FoldMap
  alias MingaEditor.FocusOwner
  alias MingaEditor.Handlers.BufferRegistry
  alias MingaEditor.Layout
  alias MingaEditor.Mouse.Target.Text, as: TextTarget
  alias MingaEditor.PromptUI
  alias MingaEditor.Quickfix
  alias MingaEditor.QuickfixWorkflow
  alias MingaEditor.Session.State, as: SessionState
  alias MingaEditor.Shell.Runtime
  alias MingaEditor.Shell.Traditional.NoticeWorkflow
  alias MingaEditor.Shell.Traditional.QuickfixDrawerWorkflow
  alias MingaEditor.Shell.Traditional.WhichKeyWorkflow
  alias MingaEditor.State
  alias MingaEditor.State.{Conversation, Conversations}
  alias MingaEditor.State.Tab
  alias MingaEditor.Viewport
  alias MingaEditor.State.Mouse, as: MouseState
  alias MingaEditor.State.Windows
  alias MingaEditor.{Window, WindowFocus, WindowTree}
  alias MingaEditor.UI.Prompt.KeepTaskReview

  @buffer_name "*minga-review*"
  @terminal_review_width 52
  @native_review_width 60
  @empty_review_rows 10

  @type frame_labels :: {title :: String.t(), footer :: String.t(), keys :: String.t()}

  @typep origin :: :manual | :conversation
  @typep pane :: {Buffer.t(), Window.id(), Window.id(), ConnectionTarget.t(), origin()}
  @typep presentation :: {TaskReview.t(), pane()}
  @typep refresh_source :: :all | Buffer.t() | BufferEvent.t()
  @typep source :: {Window.id(), pid()}
  @type source_selection ::
          {Window.id(), pid(), Path.t(), BufferProcess.review_target(), pos_integer(),
           pos_integer()}
  @typep decision_job ::
           {Buffer.t(), BufferProcess.review_target()}
           | {:at, Buffer.t(), Minga.Buffer.UndoHistory.review_location()}
  @typep action ::
           :open
           | :open_with_quickfix
           | {:open_file, String.t()}
           | {:decide, pane() | nil, TaskReview.decision(), [decision_job()]}
           | {:refresh, pane() | nil}
           | {:diff, pane(), TaskReview.entry()}
           | {:source_projection, source_selection(), reference()}
  @typep result ::
           {:opened, TaskReview.t()}
           | {:decided, TaskReview.t(), [{Buffer.t(), term()}]}
           | {:diff, TaskReview.key(), BufferProcess.review_target(), [TaskReview.diff_line()]}
           | {:source_projection, TaskReview.SourceProjection.t() | nil}
  @type t :: %__MODULE__{
          tab: Tab.id(),
          editor: pid(),
          focus_origin: Window.id(),
          target: ConnectionTarget.t(),
          generation: non_neg_integer(),
          mount_epoch: reference() | nil,
          origin: origin(),
          anchor: Window.id(),
          anchor_buffer: Buffer.t(),
          review: TaskReview.t(),
          buffers: [Buffer.t()],
          paths: [String.t()],
          project_root: String.t() | nil,
          file_options: keyword(),
          action: action()
        }
  @enforce_keys [
    :tab,
    :editor,
    :focus_origin,
    :target,
    :generation,
    :mount_epoch,
    :anchor,
    :anchor_buffer,
    :review,
    :buffers,
    :paths,
    :file_options
  ]
  defstruct [
    :tab,
    :editor,
    :focus_origin,
    :target,
    :generation,
    :mount_epoch,
    :anchor,
    :anchor_buffer,
    :review,
    :buffers,
    :paths,
    :file_options,
    project_root: nil,
    origin: :manual,
    action: :open
  ]

  @doc "Refreshes a retained review when returning to its originating tab."
  @spec resume(State.t()) :: State.t()
  def resume(state), do: state |> restyle() |> refresh_for_source(:all)

  @doc "Reconciles a mounted Review when the workspace changes its exact task connection."
  @spec connection_changed(State.t(), MingaAgent.Session.ConnectionSnapshot.t() | nil) ::
          State.t()
  def connection_changed(state, previous) do
    previous_target = if previous, do: previous.target
    current_target = connection_target(state)

    case mounted_review(state.workspace) do
      {review, pane, version, view, source} when previous_target != current_target ->
        workspace =
          SessionState.put_feature_state(
            state.workspace,
            :builtin,
            :task_review,
            {review, pane, version, ReviewPresentation.reoffer(view, next_identity()), source}
          )

        %{state | workspace: workspace}
        |> Layout.invalidate()
        |> refresh_projection()

      _ ->
        state
    end
  end

  @doc "Updates the task summary from a changed entry without observing file histories."
  @spec task_changed(State.t(), Tasks.t(), pid()) :: State.t()
  def task_changed(state, before, session) do
    with {review, {_, _, _, %ConnectionTarget{session: ^session} = target, _} = pane, _, _, _} <-
           mounted_review(state.workspace),
         {:ok, entry} <- Tasks.fetch(state.agent_connection.tasks, session, review.task) do
      if Tasks.fetch(before, session, review.task) != {:ok, entry} and
           review_connection_current?(state, target) do
        display_description(state, pane, review, entry)
      else
        state
      end
    else
      _ -> state
    end
  end

  @spec display_description(State.t(), pane(), TaskReview.t(), Entry.t()) :: State.t()
  defp display_description(state, pane, review, entry) do
    described = describe_entry(state, review, review.root, entry)
    if described != review, do: display(state, pane, described, false), else: state
  end

  @spec review_connection_current?(State.t(), ConnectionTarget.t()) :: boolean()
  defp review_connection_current?(state, target) do
    target == connection_target(state) or
      match?(
        {:ok, %Conversation{ui: %{connection: %{target: ^target}}}},
        Conversations.fetch(state, target.session_id)
      )
  end

  @doc "Repaints an open review after a theme change without replacing its text or moving its cursor."
  @spec restyle(State.t()) :: State.t()
  def restyle(state) do
    case presentation(state) do
      {_, {buffer, _, _, _, _} = pane} ->
        if pane_present?(state, pane) do
          {_, ^pane, _, view, _} = mounted(state.workspace)
          theme = state.appearance.theme
          :ok = Buffer.batch_decorations(buffer, &ReviewPresentation.decorate(&1, view, theme))
        end

      nil ->
        :ok
    end

    state
  catch
    :exit, {:noproc, _call} -> state
  end

  @doc "Reconciles a source whose review history changed without a text edit."
  @spec source_changed(State.t(), BufferEvent.t()) :: State.t()
  def source_changed(state, event), do: refresh_for_source(state, event)

  @doc "Re-observes tracked offers after any edit and inventories a task's first attributed edit."
  @spec source_edited(State.t(), BufferChangedEvent.t()) :: State.t()
  def source_edited(state, %BufferChangedEvent{buffer: buffer, source: source}) do
    task = UIState.task_id(state.workspace.agent_ui)

    case source do
      {:minga, ^task, _} -> refresh_for_source(state, :all)
      _other -> refresh_for_source(state, buffer)
    end
  end

  @doc "Re-observes the committed timeline after a task writes a file not yet in the editor."
  @spec timeline_edited(State.t()) :: State.t()
  def timeline_edited(state), do: refresh_for_source(state, :all)

  @doc "Retries the originating tab after the running effect releases its scheduler slot."
  @spec retry_refresh(State.t(), Tab.id()) :: State.t()
  def retry_refresh(state, tab_id) do
    if tab(state) == tab_id and refresh_needed?(state),
      do: refresh_for_source(state, :all),
      else: state
  end

  @doc "Reports admitted review work and any follow-up refresh waiting for admission."
  @spec pending?(State.t()) :: boolean()
  def pending?(state) do
    (refresh_needed?(state) and not is_nil(refresh_subject(state, :all)) and
       not is_nil(anchor(state))) or
      EffectScheduler.active_activity?(state.effect_scheduler, :task_review) or
      (not is_nil(source_selection(state.workspace)) and
         EffectScheduler.active_activity?(state.effect_scheduler, :task_review_source))
  end

  @spec refresh_for_source(State.t(), refresh_source()) :: State.t()
  defp refresh_for_source(%State{effect_scheduler: nil} = state, _source), do: state

  defp refresh_for_source(state, source) do
    with {review, pane} <- refresh_subject(state, source),
         %Window{content: {:buffer, _}} = window <- anchor(state) do
      effect = %{capture(state, window, review) | action: {:refresh, pane}}

      case EffectScheduler.schedule(state.effect_scheduler, request(effect)) do
        {:ok, _, _} -> mark_refresh(state, false)
        {:error, :queue_full} -> mark_refresh(state, true)
        {:error, reason} -> failure(mark_refresh(state, false), reason)
      end
    else
      _ -> if source == :all, do: mark_refresh(state, false), else: state
    end
  end

  @spec refresh_subject(State.t(), refresh_source()) :: {TaskReview.t(), pane() | nil} | nil
  defp refresh_subject(state, source) do
    task = UIState.task_id(state.workspace.agent_ui)
    target = connection_target(state)
    list = state.interaction.quickfix

    quickfix? =
      list.source == {:task_review, task, tab(state), target} and quickfix_source?(list, source)

    case presentation(state) do
      {%TaskReview{task: ^task} = review, {_, _, _, ^target, _} = pane} ->
        if pending_source?(review, source) or quickfix?, do: {review, pane}

      _ ->
        if quickfix?, do: {current_or_new(state, task), nil}
    end
  end

  @spec quickfix_source?(Quickfix.t(), refresh_source()) :: boolean()
  defp quickfix_source?(_list, :all), do: true
  defp quickfix_source?(list, %BufferEvent{buffer: buffer}), do: quickfix_source?(list, buffer)

  defp quickfix_source?(%Quickfix{} = list, buffer),
    do: Enum.any?(Quickfix.entries(list), &match?({_, _, {:review_unit, ^buffer, _}}, &1))

  @spec refresh_needed?(State.t()) :: boolean()
  defp refresh_needed?(state),
    do: SessionState.get_feature_state(state.workspace, :builtin, :task_review_refresh) == true

  @spec mark_refresh(State.t(), boolean()) :: State.t()
  defp mark_refresh(state, needed?) do
    if refresh_needed?(state) == needed? do
      state
    else
      workspace =
        if needed?,
          do:
            SessionState.put_feature_state(state.workspace, :builtin, :task_review_refresh, true),
          else: SessionState.drop_feature_state(state.workspace, :builtin, :task_review_refresh)

      %{state | workspace: workspace}
    end
  end

  @spec pending_source?(TaskReview.t(), refresh_source()) :: boolean()
  defp pending_source?(_review, :all), do: true

  defp pending_source?(review, %BufferEvent{buffer: buffer, path: path}) do
    pending_source?(review, buffer) or List.keymember?(review.decisions, path, 0)
  end

  defp pending_source?(review, buffer),
    do: Enum.any?(review.pending, &match?({{^buffer, _}, _, _, _, _}, &1))

  @doc "Opens or refreshes the review for the task connected to this workspace."
  @spec open(State.t()) :: State.t()
  def open(%State{} = state), do: open(state, :open)

  @doc "Lists the task's unreviewed changes in the editor's shared quickfix list and shows them in the quickfix drawer."
  @spec open_quickfix(State.t()) :: State.t()
  def open_quickfix(%State{} = state), do: open(state, :open_with_quickfix)

  @doc "Opens the task review on the changed file selected in the edit timeline."
  @spec open_file(State.t(), String.t()) :: State.t()
  def open_file(%State{} = state, path) when is_binary(path), do: open(state, {:open_file, path})

  @spec open(State.t(), :open | :open_with_quickfix | {:open_file, String.t()}) :: State.t()
  defp open(state, intent) do
    focused = Conversations.focused_id(state)

    case connection_target(state) do
      %ConnectionTarget{session_id: task} = target
      when is_binary(task) and (is_nil(focused) or focused == task) ->
        open_for_target(state, focused, target, intent)

      _unconnected ->
        NoticeWorkflow.publish(state, "Open a task and a file to review its changes")
    end
  end

  @spec open_for_target(
          State.t(),
          String.t() | nil,
          ConnectionTarget.t(),
          :open | :open_with_quickfix | {:open_file, String.t()}
        ) :: State.t()
  defp open_for_target(state, focused, target, intent) do
    case review_source(state, focused) do
      %Window{content: {:buffer, _}} = parent ->
        origin = if focused, do: :conversation, else: :manual
        effect = capture(state, parent, current_or_new(state, target.session_id))
        origin = retain_review_origin(state, target, origin)
        schedule(state, %{effect | action: intent, origin: origin})

      _unavailable ->
        NoticeWorkflow.publish(
          state,
          "Open a file in this task's workspace to review its changes"
        )
    end
  end

  @spec review_source(State.t(), String.t() | nil) :: Window.t() | nil
  defp review_source(state, nil), do: anchor(state)

  defp review_source(state, task) do
    windows = state.workspace.windows

    with {_id, %Window{launched_from: source}} when is_integer(source) <-
           Windows.find_conversation(windows, task),
         {:ok, %Window{content: {:buffer, _}} = window} <- Windows.fetch(windows, source) do
      window
    else
      _source_gone -> nil
    end
  end

  @spec retain_review_origin(State.t(), ConnectionTarget.t(), origin()) :: origin()
  defp retain_review_origin(state, target, :manual) do
    case presentation(state) do
      {_, {_, _, _, ^target, origin} = pane} ->
        if pane_present?(state, pane), do: origin, else: :manual

      _ ->
        :manual
    end
  end

  defp retain_review_origin(_state, _target, origin), do: origin

  @doc "Returns the review only when its exact generated buffer has keyboard focus."
  @spec focused(State.t()) :: {TaskReview.t(), {Buffer.t(), Window.id(), Window.id()}} | nil
  def focused(state) do
    case focused_pane(state) do
      {review, {buffer, window, parent, _, _}} -> {review, {buffer, window, parent}}
      nil -> nil
    end
  end

  @doc "Focuses the mounted review only when it belongs to the conversation invoking Tab."
  @spec focus_from_conversation(State.t()) :: State.t()
  def focus_from_conversation(state) do
    case {Conversations.focused_id(state), connection_target(state), presentation(state)} do
      {id, %ConnectionTarget{session_id: id} = target, {_, {_, window, _, target, _} = pane}}
      when is_binary(id) ->
        if pane_present?(state, pane), do: WindowFocus.focus(state, window), else: open(state)

      {id, %ConnectionTarget{session_id: id}, nil} when is_binary(id) ->
        open(state)

      _other ->
        NoticeWorkflow.publish(state, "No Review for this conversation is available")
    end
  end

  @doc "Returns to the exact visible conversation without replacing or closing Review."
  @spec focus_conversation(State.t()) :: State.t()
  def focus_conversation(state) do
    with {_, {_, _, _, %ConnectionTarget{session_id: id, session: session} = target, _}} <-
           focused_pane(state),
         {:ok, %Conversation{session: ^session, ui: %{connection: %{target: ^target}}}} <-
           Conversations.fetch(state, id),
         {window, _} <- Windows.find_conversation(state.workspace.windows, id) do
      WindowFocus.focus(state, window)
    else
      _unavailable -> NoticeWorkflow.publish(state, "That conversation is not open")
    end
  end

  @doc "Returns the selected Review file only for the task that owns the timeline."
  @spec selected_path(SessionState.t(), String.t() | nil) :: String.t() | nil
  def selected_path(%SessionState{} = workspace, task) when is_binary(task) do
    with {%TaskReview{task: ^task} = review, _, _, _, _} <-
           SessionState.get_feature_state(workspace, :builtin, :task_review),
         {_, path, _, _, _} <- TaskReview.selected(review) do
      path
    else
      _ -> nil
    end
  end

  def selected_path(%SessionState{}, nil), do: nil

  @doc "Projects only the selected offer bound to the still-mounted Review and its exact source pane."
  @spec source_selection(SessionState.t()) :: source_selection() | nil
  def source_selection(%SessionState{windows: windows} = workspace) do
    with {review, _pane, {id, buffer}} <- mounted_source(workspace),
         {:ok, %Window{content: {:buffer, ^buffer}}} <- Windows.fetch(windows, id),
         {^buffer, path, offer, index, total} <- TaskReview.selected_position(review) do
      if WindowTree.member?(windows.tree, id), do: {id, buffer, path, offer, index, total}
    else
      _ -> nil
    end
  end

  @doc "The special Review pane's buffer name."
  @spec buffer_name() :: String.t()
  def buffer_name, do: @buffer_name

  @doc "Returns review modeline facts for the focused pane that owns them."
  @spec modeline_review(State.t()) ::
          {TaskReview.t(), :review | :source, source_selection() | nil} | nil
  def modeline_review(%State{workspace: %{windows: windows} = workspace}) do
    case mounted_review(workspace) do
      {review, {_, id, _, _, _}, _, _, _} when id == windows.active ->
        {review, :review, source_selection(workspace)}

      _ ->
        source_modeline(workspace)
    end
  end

  @spec source_modeline(SessionState.t()) ::
          {TaskReview.t(), :source, source_selection() | nil} | nil
  defp source_modeline(%SessionState{windows: windows} = workspace) do
    case mounted_source(workspace) do
      {review, _, {id, buffer}} when id == windows.active ->
        if WindowTree.member?(windows.tree, id) and
             match?({:ok, %Window{content: {:buffer, ^buffer}}}, Windows.fetch(windows, id)),
           do: {review, :source, source_selection(workspace)}

      _ ->
        nil
    end
  end

  @doc "Returns terminal frame labels for the mounted Review and its bound source, not other splits."
  @spec frame_labels(SessionState.t()) :: %{optional(Window.id()) => frame_labels()}
  def frame_labels(%SessionState{windows: windows} = workspace) do
    case mounted_review(workspace) do
      {review, {_, review_window, _, _, _}, _, _, _} ->
        {footer, keys} = ReviewPresentation.footer(review)
        labels = %{review_window => {@buffer_name <> "  Review", footer, keys}}

        with false <- empty_review?(review),
             {_, _, {id, buffer}} <- mounted_source(workspace),
             {:ok, %Window{content: {:buffer, ^buffer}}} <- Windows.fetch(windows, id) do
          Map.put(labels, id, {"", "", ""})
        else
          _ -> labels
        end

      nil ->
        %{}
    end
  end

  @spec mounted_source(SessionState.t()) :: {TaskReview.t(), pane(), source() | nil} | nil
  defp mounted_source(%SessionState{agent_ui: %{connection: connection}} = workspace) do
    case mounted_review(workspace) do
      {review, {_, _, _, target, _} = pane, _, _, source} ->
        if match?(%{target: ^target}, connection), do: {review, pane, source}

      nil ->
        nil
    end
  end

  @spec mounted_review(SessionState.t()) ::
          {TaskReview.t(), pane(), non_neg_integer(), ReviewPresentation.t(), source() | nil}
          | nil
  defp mounted_review(%SessionState{windows: windows} = workspace) do
    with {_, {buffer, id, _, _, _}, _, _, _} = mounted <- mounted(workspace),
         {:ok, %Window{content: {:buffer, ^buffer}}} <- Windows.fetch(windows, id) do
      if WindowTree.member?(windows.tree, id), do: mounted
    else
      _ -> nil
    end
  end

  @doc "Displays the source header only on the window and history revision that own it."
  @spec source_header(source_selection() | nil, Window.id(), pid(), RenderSnapshot.t()) ::
          RenderWindow.review_source() | nil
  def source_header(
        {id, buffer, path, offer, ordinal, total},
        id,
        buffer,
        %RenderSnapshot{file_path: path} = snapshot
      ) do
    if BufferProcess.review_offer_observed?(offer, buffer, snapshot),
      do: %{path: path, ordinal: ordinal, total: total}
  end

  def source_header(_selection, _id, _buffer, %RenderSnapshot{}), do: nil

  @doc "Returns the projection only while its exact source selection is mounted."
  @spec source_projection(SessionState.t()) :: TaskReview.SourceProjection.t() | nil
  def source_projection(workspace) do
    case SessionState.get_feature_state(workspace, :builtin, :task_review_source) do
      {selection, _, %TaskReview.SourceProjection{} = projection} ->
        if selection == source_selection(workspace), do: projection

      _ ->
        nil
    end
  end

  @spec refresh_projection(State.t(), boolean()) :: State.t()
  defp refresh_projection(state, force? \\ false) do
    selection = source_selection(state.workspace)
    prior = SessionState.get_feature_state(state.workspace, :builtin, :task_review_source)

    cond do
      is_nil(selection) ->
        clear_source_projection(state, prior)

      not force? and match?({^selection, _, _}, prior) ->
        state

      is_nil(state.effect_scheduler) ->
        state

      true ->
        {review, _, _, _, _} = mounted(state.workspace)
        {:ok, window} = Windows.fetch(state.workspace.windows, elem(selection, 0))
        token = make_ref()

        effect = %{
          capture(state, window, review)
          | action: {:source_projection, selection, token}
        }

        previous =
          case prior do
            {^selection, _, projection} -> projection
            _ -> nil
          end

        case EffectScheduler.schedule(state.effect_scheduler, request(effect)) do
          {:ok, _, _} ->
            put_source_projection(state, selection, token, previous)

          {:error, reason} ->
            failure(put_source_projection(state, selection, token, nil), reason)
        end
    end
  end

  @spec clear_source_projection(State.t(), term()) :: State.t()
  defp clear_source_projection(state, nil), do: state

  defp clear_source_projection(state, _prior) do
    _ = EffectScheduler.cancel_resource(state.effect_scheduler, {:task_review_source, tab(state)})

    workspace = SessionState.drop_feature_state(state.workspace, :builtin, :task_review_source)
    %{state | workspace: workspace}
  end

  @spec apply_source_projection(State.t(), Outcome.t(), t()) :: {State.t(), Outcome.t()}
  defp apply_source_projection(
         state,
         outcome,
         %{action: {:source_projection, selection, token}} = effect
       ) do
    current = SessionState.get_feature_state(state.workspace, :builtin, :task_review_source)

    if effect.tab == tab(state) and selection == source_selection(state.workspace) and
         match?({^selection, ^token, _}, current) do
      case outcome.value do
        {:completed, {:source_projection, projection}} ->
          {_, _, previous} = current

          projection = retain_projection(previous, projection)

          {put_source_projection(state, selection, token, projection), outcome}

        {:failed, _reason} ->
          {put_source_projection(state, selection, token, nil), outcome}

        _ ->
          {state, outcome}
      end
    else
      {state, Outcome.stale(outcome, :review_source_changed)}
    end
  end

  @spec retain_projection(
          TaskReview.SourceProjection.t() | nil,
          TaskReview.SourceProjection.t() | nil
        ) ::
          TaskReview.SourceProjection.t() | nil
  defp retain_projection(
         %TaskReview.SourceProjection{version: version} = previous,
         %TaskReview.SourceProjection{version: version}
       ),
       do: previous

  defp retain_projection(_previous, projection), do: projection

  @spec put_source_projection(
          State.t(),
          source_selection(),
          reference(),
          TaskReview.SourceProjection.t() | nil
        ) ::
          State.t()
  defp put_source_projection(state, selection, token, projection) do
    workspace =
      SessionState.put_feature_state(
        state.workspace,
        :builtin,
        :task_review_source,
        {selection, token, projection}
      )

    %{state | workspace: workspace}
  end

  @doc """
  Returns the committed logical document and its pane disclosure/selection.

  Body fields use half-open UTF-8 byte ranges within `node.line`; stationary
  chrome fields use reserved line IDs starting at 0xFFFFFFF0, with the same
  range convention relative to their own chrome row, never buffer bytes.
  Document generation identifies the installed rows, while `document.offer`
  identifies the exact selection/inventory shown when a decision was offered.
  Neither is a row identity or a source history revision.
  """
  @spec document(SessionState.t()) ::
          {Window.id(), Buffer.t(), non_neg_integer(), ReviewPresentation.t(), FoldMap.t(),
           TaskReview.key() | nil}
          | nil
  def document(workspace) do
    with {review, {buffer, id, _, target, _}, version, view, _} <- mounted_review(workspace),
         {:ok, window} <- Windows.fetch(workspace.windows, id) do
      view =
        if match?(%{target: ^target}, workspace.agent_ui.connection),
          do: view,
          else: ReviewPresentation.reoffer(view, 0)

      {id, buffer, version, view, window.fold_map, review.selected}
    else
      _ -> nil
    end
  end

  @doc "Accepts measured body fit only for the exact still-mounted Review document and pane."
  @spec fit(State.t(), Window.id(), pos_integer(), pos_integer(), pos_integer()) :: State.t()
  def fit(state, id, generation, columns, rows)
      when columns > 0 and columns <= 0xFFFF and rows > 0 and rows <= 0xFFFF do
    case document(state.workspace) do
      {^id, _, _, %{generation: ^generation}, _, _} ->
        {:ok, window} = Windows.fetch(state.workspace.windows, id)
        fitted = Window.report_content_fit(window, columns, rows)
        %{state | workspace: SessionState.replace_window(state.workspace, id, fitted)}

      _ ->
        state
    end
  end

  def fit(state, _id, _generation, _columns, _rows), do: state

  @doc "Applies an action from an exact committed Review field; stale consent never moves focus."
  @spec press(
          State.t(),
          Window.id(),
          pos_integer(),
          non_neg_integer(),
          non_neg_integer(),
          non_neg_integer()
        ) :: State.t()
  def press(state, window, generation, line, field, offer)
      when line >= 0 and field >= 0 do
    with {review, {buffer, ^window, _, target, _} = pane, _, %{generation: ^generation} = view, _} <-
           mounted(state.workspace),
         {:ok, %Window{content: {:buffer, ^buffer}} = review_window} <-
           Windows.fetch(state.workspace.windows, window),
         action when action != nil <- ReviewPresentation.field_action(view, line, field) do
      if action_offered?(view, action, offer) and
           action_available?(review, view, review_window.fold_map, action) and
           not FoldMap.folded?(review_window.fold_map, line) do
        press_action(state, review, pane, target, action, 1)
      else
        state
      end
    else
      _ -> state
    end
  end

  @doc "Applies a decision key only to the offer actually shown in the focused Review."
  @spec decide_presented(State.t(), Window.id(), pos_integer(), pos_integer(), atom()) ::
          State.t()
  def decide_presented(state, window, generation, offer, command)
      when command in [:task_review_keep, :task_review_reject, :task_review_keep_all] do
    case {focused_current(state), mounted(state.workspace)} do
      {{review, {_, ^window, _, _, _}},
       {_, _, _, %{generation: ^generation, offer: ^offer} = view, _}}
      when is_integer(offer) and offer > 0 ->
        {:ok, review_window} = Windows.fetch(state.workspace.windows, window)

        if Minga.Editing.mode(state) == :normal and
             match?(%{surface: :editor}, FocusOwner.derive(state)) and
             action_available?(review, view, review_window.fold_map, {:command, command}),
           do: activate_decision(state, command),
           else: state

      _ ->
        state
    end
  end

  @doc "Rejects a decision command not accompanied by an exact semantic offer."
  @spec unwitnessed_decision(State.t()) :: State.t()
  def unwitnessed_decision(state),
    do: NoticeWorkflow.publish(state, "Choose a decision on the presented Review")

  @spec activate_decision(State.t(), atom()) :: State.t()
  defp activate_decision(state, :task_review_keep), do: decide(state, :keep)
  defp activate_decision(state, :task_review_reject), do: decide(state, :reject)
  defp activate_decision(state, :task_review_keep_all), do: confirm_keep_all(state)

  @spec action_offered?(ReviewPresentation.t(), ReviewPresentation.action(), non_neg_integer()) ::
          boolean()
  defp action_offered?(view, {:command, command}, offer)
       when command in [
              :task_review_keep,
              :task_review_reject,
              :task_review_keep_all,
              :task_review_jump,
              :task_review_diff
            ],
       do: view.offer == offer and is_integer(offer) and offer > 0

  defp action_offered?(_view, _action, _offer), do: true

  @spec action_available?(
          TaskReview.t(),
          ReviewPresentation.t(),
          FoldMap.t(),
          ReviewPresentation.action()
        ) :: boolean()
  defp action_available?(review, view, folds, {:command, command})
       when command in [:task_review_keep, :task_review_reject, :task_review_diff],
       do: selected_visible?(view, folds, review.selected)

  defp action_available?(review, _view, _folds, {:command, :task_review_keep_all}),
    do: review.pending != [] and review.unavailable == []

  defp action_available?(
         %TaskReview{pending: [], unavailable: [], decisions: [_ | _]},
         _view,
         _folds,
         {:command, :task_review_jump}
       ),
       do: true

  defp action_available?(review, view, folds, {:command, :task_review_jump}),
    do:
      match?({_, _, {_, _}, _, _}, TaskReview.selected(review)) and
        selected_visible?(view, folds, review.selected)

  defp action_available?(_review, _view, _folds, _action), do: true

  @doc "Applies a painted source hit only to the exact mounted buffer revision that advertised it."
  @spec press(State.t(), TextTarget.t(), pos_integer()) :: {:handled, State.t()} | :passthrough
  def press(
        state,
        %TextTarget{
          painted_source?: true,
          buffer: buffer,
          window_id: window,
          source_version: version,
          line: line,
          byte: byte
        },
        click_count
      ) do
    case mounted(state.workspace) do
      {review, {^buffer, ^window, _, _, _} = pane, ^version, view, _} ->
        action = ReviewPresentation.action_at(view.targets, line, byte)
        press_painted_action(state, review, pane, view, line, action, click_count)

      _ ->
        :passthrough
    end
  end

  def press(_state, %TextTarget{}, _click_count), do: :passthrough

  @spec press_painted_action(
          State.t(),
          TaskReview.t(),
          pane(),
          ReviewPresentation.t(),
          non_neg_integer(),
          ReviewPresentation.action() | nil,
          pos_integer()
        ) :: {:handled, State.t()} | :passthrough
  defp press_painted_action(_state, _review, _pane, _view, _line, nil, _count),
    do: :passthrough

  defp press_painted_action(state, _review, _pane, _view, _line, {:command, command}, _count)
       when command in [:task_review_keep, :task_review_reject, :task_review_keep_all],
       do: {:handled, state}

  defp press_painted_action(
         state,
         review,
         {_, window, _, target, _} = pane,
         view,
         line,
         action,
         count
       ) do
    case Windows.fetch(state.workspace.windows, window) do
      {:ok, review_window} ->
        if action_available?(review, view, review_window.fold_map, action) and
             not FoldMap.folded?(review_window.fold_map, line),
           do: {:handled, press_action(state, review, pane, target, action, count)},
           else: {:handled, state}

      _ ->
        :passthrough
    end
  end

  @spec press_action(
          State.t(),
          TaskReview.t(),
          pane(),
          ConnectionTarget.t(),
          ReviewPresentation.action(),
          pos_integer()
        ) :: State.t()
  defp press_action(state, review, {buffer, window, _, _, _} = pane, target, action, click_count) do
    if action_current?(state, review, target, action) and
         Minga.Editing.mode(state) in [:normal, :insert] and
         match?(%{surface: :editor}, FocusOwner.derive(state)) do
      {press, mouse} =
        MouseState.press_buffer_control(
          state.workspace.mouse,
          window,
          buffer,
          action,
          click_count,
          System.monotonic_time(:millisecond)
        )

      state = %{state | workspace: SessionState.set_mouse(state.workspace, mouse)}

      with :first <- press,
           {:ok, focused} <- WindowFocus.focus_buffer_result(state, window, buffer) do
        focused = WhichKeyWorkflow.abandon_sequence(focused)

        workspace =
          focused.workspace
          |> SessionState.transition_mode(:normal)
          |> SessionState.drop_feature_state(:builtin, :task_review_prefix)

        activate_action(%{focused | workspace: workspace}, review, pane, action)
      else
        _ -> state
      end
    else
      state
    end
  end

  # Closing is local to the exact mounted pane; it does not act on its task.
  @spec action_current?(
          State.t(),
          TaskReview.t(),
          ConnectionTarget.t(),
          ReviewPresentation.action()
        ) ::
          boolean()
  defp action_current?(_state, _review, _target, {:command, :task_review_close}), do: true

  defp action_current?(state, review, target, _action) do
    target == connection_target(state) and
      review.task == UIState.task_id(state.workspace.agent_ui)
  end

  @spec activate_action(State.t(), TaskReview.t(), pane(), ReviewPresentation.action()) ::
          State.t()
  defp activate_action(state, review, _pane, {:select, key}) when key == review.selected,
    do: state

  defp activate_action(state, review, pane, {:select, key}),
    do: display(state, pane, TaskReview.select(review, key), false)

  defp activate_action(state, _review, {_, window, _, _, _}, {:disclose, group}) do
    {_, _, _, view, _} = mounted(state.workspace)

    case Map.fetch(view.groups, group) do
      {:ok, range} ->
        state
        |> MingaEditor.Commands.Folding.execute_at_line(window, range.start_line)
        |> sync_cursor()

      :error ->
        state
    end
  end

  defp activate_action(state, review, _pane, {:command, :task_review_quickfix}) do
    list = review_quickfix(state, quickfix_source(state, review), review)
    QuickfixDrawerWorkflow.show(state, list)
  end

  defp activate_action(state, _review, _pane, {:command, command})
       when command in [:task_review_keep, :task_review_reject, :task_review_keep_all],
       do: activate_decision(state, command)

  defp activate_action(state, _review, _pane, {:command, command}),
    do: MingaEditor.Commands.execute(state, command)

  @spec focused_pane(State.t()) :: presentation() | nil
  defp focused_pane(state) do
    case presentation(state) do
      {_, {buffer, window, _, _, _}} = presentation ->
        case Windows.active_struct(state.workspace.windows) do
          %Window{id: ^window, content: {:buffer, ^buffer}} -> presentation
          _ -> nil
        end

      nil ->
        nil
    end
  end

  @spec focused_current(State.t()) :: presentation() | nil
  defp focused_current(state) do
    case focused_pane(state) do
      {review, {_, _, _, target, _}} = presentation ->
        if target == connection_target(state) and
             review.task == UIState.task_id(state.workspace.agent_ui),
           do: presentation

      nil ->
        nil
    end
  end

  @doc "Synchronizes logical Review selection after Vim motion, search, or folding."
  @spec sync_cursor(State.t()) :: State.t()
  def sync_cursor(state) do
    with {review, {buffer, id, _, _, _} = pane} <- focused_current(state),
         {_, ^pane, _, view, _} <- mounted(state.workspace),
         {:ok, window} <- Windows.fetch(state.workspace.windows, id) do
      {line, col} = Buffer.cursor(buffer)
      node = ReviewPresentation.node_at(view, line)
      key = cursor_selection(review, view, window.fold_map, node)
      window = Window.unfold_containing(window, [line])

      workspace =
        SessionState.replace_window(state.workspace, id, Window.set_cursor(window, {line, col}))

      state = %{state | workspace: workspace}

      if key == review.selected do
        state
      else
        display(state, pane, TaskReview.select(review, key), false, node_anchor(node, col))
      end
    else
      _ -> state
    end
  end

  # Moving the text caret through stationary controls or summary text does not
  # pick a different review offer. Only a change (or its signed preview) does.
  # A file header, including the landing row of a newly closed fold, clears it.
  @spec cursor_selection(
          TaskReview.t(),
          ReviewPresentation.t(),
          FoldMap.t(),
          ReviewPresentation.document_node() | nil
        ) :: TaskReview.key() | nil
  defp cursor_selection(_review, _view, _folds, %{id: {:change, key}}), do: key
  defp cursor_selection(_review, _view, _folds, %{parent: {:change, key}}), do: key
  defp cursor_selection(_review, _view, _folds, %{kind: :file}), do: nil

  defp cursor_selection(review, view, folds, _node) do
    if selected_visible?(view, folds, review.selected), do: review.selected
  end

  @spec selected_visible?(ReviewPresentation.t(), FoldMap.t(), TaskReview.key() | nil) ::
          boolean()
  defp selected_visible?(view, folds, key) do
    case Map.fetch(view.changes, key) do
      {:ok, line} -> not FoldMap.folded?(folds, line)
      :error -> false
    end
  end

  @spec navigate(State.t(), :next | :previous) :: State.t()
  def navigate(state, direction) do
    case focused_current(state) do
      {review, pane} -> display(state, pane, TaskReview.navigate(review, direction))
      nil -> state
    end
  end

  @spec decide(State.t(), TaskReview.decision()) :: State.t()
  defp decide(state, decision) do
    with {review, {_, id, _, _, _} = pane} <- focused_current(state),
         {_, ^pane, _, view, _} <- mounted(state.workspace),
         {:ok, %Window{fold_map: folds}} <- Windows.fetch(state.workspace.windows, id),
         {{buffer, _}, _, _, target, _} <- TaskReview.selected(review) do
      if selected_visible?(view, folds, review.selected),
        do: schedule_action(state, review, pane, {:decide, pane, decision, [{buffer, target}]}),
        else: state
    else
      _ -> state
    end
  end

  @doc "Decides the exact review units listed in quickfix, not the other changes on their lines."
  @spec decide_quickfix(State.t(), TaskReview.decision()) :: State.t()
  def decide_quickfix(state, decision) do
    list = state.interaction.quickfix
    tab_id = tab(state)
    task = UIState.task_id(state.workspace.agent_ui)
    target = connection_target(state)

    with {:task_review, ^task, ^tab_id, ^target} <- list.source,
         %Window{content: {:buffer, _}} = parent <- anchor(state),
         [_ | _] = entries <- Quickfix.entries(list) do
      jobs = for {_, _, {:review_unit, buffer, unit}} <- entries, do: {:at, buffer, unit}

      pane =
        case presentation(state) do
          {%TaskReview{task: ^task}, {_, _, _, ^target, _} = pane} -> pane
          _ -> nil
        end

      effect = capture(state, parent, current_or_new(state, task))
      schedule(state, %{effect | action: {:decide, pane, decision, jobs}})
    else
      [] -> NoticeWorkflow.publish(state, "The quickfix list is empty")
      _ -> NoticeWorkflow.publish(state, "The quickfix review belongs to a different task or tab")
    end
  end

  @spec confirm_keep_all(State.t()) :: State.t()
  defp confirm_keep_all(state) do
    case {focused_current(state), mounted(state.workspace)} do
      {{%TaskReview{pending: [_ | _], unavailable: []} = review, pane}, {_, _, _, view, _}} ->
        changes = Plural.count(length(review.pending), "change", "changes")
        files = Plural.count(length(review.all), "file", "files")

        PromptUI.open(state, KeepTaskReview,
          kind: :review_confirm,
          label:
            "Keep all #{changes} in #{files}? Kept changes stay marked until your next commit.",
          context: %{tab: tab(state), offer: view.offer, pane: pane}
        )

      {{%TaskReview{unavailable: [_ | _]}, _}, _} ->
        NoticeWorkflow.publish(
          state,
          "Keep all is unavailable while some files lack review history"
        )

      _ ->
        state
    end
  end

  @spec keep_confirmed(State.t(), map()) :: State.t()
  def keep_confirmed(state, %{tab: tab_id, offer: offer, pane: pane}) do
    case {focused_current(state), mounted(state.workspace)} do
      {{review, ^pane}, {_, ^pane, _, %{offer: ^offer}, _}} when offer > 0 ->
        if tab_id == tab(state),
          do: schedule_action(state, review, pane, {:decide, pane, :keep, review.all}),
          else: NoticeWorkflow.publish(state, "The review changed. Confirm Keep all again.")

      _ ->
        NoticeWorkflow.publish(state, "The review changed. Confirm Keep all again.")
    end
  end

  @spec toggle_diff(State.t()) :: State.t()
  def toggle_diff(state) do
    case focused_current(state) do
      {%TaskReview{inline_diff: {_, _}} = review, pane} ->
        display(state, pane, TaskReview.hide_diff(review))

      {review, pane} ->
        case TaskReview.selected(review) do
          nil -> state
          entry -> schedule_action(state, review, pane, {:diff, pane, entry})
        end

      nil ->
        state
    end
  end

  @doc "Dismisses the inline preview first, otherwise closes the focused review."
  @spec escape(State.t()) :: State.t()
  def escape(state) do
    case {focused_current(state), focused_pane(state)} do
      {{%TaskReview{inline_diff: {_, _}} = review, pane}, _} ->
        display(state, pane, TaskReview.hide_diff(review))

      {_, {_, pane}} ->
        remove_pane(state, pane)

      {_, nil} ->
        state
    end
  end

  @spec jump(State.t()) :: State.t()
  def jump(state) do
    case focused_current(state) do
      {%TaskReview{pending: [], unavailable: [], decisions: [_ | _]}, {_, _, _, target, _}} ->
        reply_to_task(state, target)

      {review, {_, _, parent, target, origin}} ->
        case TaskReview.selected(review) do
          {{_, _}, _, _, _, _} = entry ->
            source = selected_source_id(state, parent)
            jump_to_source(state, source, target, origin, entry)

          nil ->
            NoticeWorkflow.publish(state, "The review location is unavailable")
        end

      nil ->
        NoticeWorkflow.publish(state, "The review location is unavailable")
    end
  end

  @spec selected_source_id(State.t(), Window.id()) :: Window.id()
  defp selected_source_id(state, fallback) do
    case source_selection(state.workspace) do
      {id, _, _, _, _, _} -> id
      nil -> fallback
    end
  end

  @spec jump_to_source(State.t(), Window.id(), ConnectionTarget.t(), origin(), TaskReview.entry()) ::
          State.t()
  defp jump_to_source(state, parent, _target, :manual, {{buffer, unit}, _, _, _, _}) do
    state |> QuickfixWorkflow.jump_unit(parent, buffer, unit) |> bind_source(buffer)
  end

  defp jump_to_source(state, parent, target, :conversation, {{buffer, unit}, path, _, _, _}) do
    case BufferRegistry.present_task_review_source(state, {target, parent}, buffer, path, unit) do
      {:ok, opened} ->
        bind_source(opened, buffer)

      {:error, :conversation_unavailable} ->
        NoticeWorkflow.publish(state, "That task's conversation is no longer available")

      {:error, :review_source_timeout} ->
        NoticeWorkflow.publish(state, "The review source did not respond. Try Enter again.")

      {:error, _reason} ->
        NoticeWorkflow.publish(state, "The review location is unavailable")
    end
  end

  @spec bind_source(State.t(), pid()) :: State.t()
  defp bind_source(state, buffer) do
    with %Window{id: id, content: {:buffer, ^buffer}} <-
           Windows.active_struct(state.workspace.windows),
         {review, pane, version, targets, _} <- mounted(state.workspace) do
      workspace =
        SessionState.put_feature_state(
          state.workspace,
          :builtin,
          :task_review,
          {review, pane, version, targets, {id, buffer}}
        )

      refresh_projection(%{state | workspace: workspace})
    else
      _ -> state
    end
  end

  @spec reply_to_task(State.t(), ConnectionTarget.t()) :: State.t()
  defp reply_to_task(state, %ConnectionTarget{session: session, session_id: id}) do
    case Conversations.fetch(state, id) do
      {:ok, %Conversation{session: ^session}} ->
        opened = state |> close() |> AgentCommands.open_session(id)

        if Conversations.focused_id(opened) == id,
          do: AgentCommands.scope_focus_input(opened),
          else: opened

      _unavailable ->
        NoticeWorkflow.publish(state, "That task's conversation is no longer available")
    end
  end

  @spec close(State.t()) :: State.t()
  def close(state) do
    case focused_pane(state) do
      {_, pane} -> remove_pane(state, pane)
      nil -> state
    end
  end

  @doc "Closes the review pane before its parent split is removed."
  @spec close_for_parent(State.t(), Window.id()) :: State.t()
  def close_for_parent(state, parent) do
    case presentation(state) do
      {_, {_, _, ^parent, _, _} = pane} -> remove_pane(state, pane)
      _ -> state
    end
  end

  @spec remove_pane(State.t(), pane()) :: State.t()
  defp remove_pane(state, {buffer, window, parent, _, _}) do
    case Windows.remove_window(state.workspace.windows, window) do
      {:ok, windows} ->
        close_pane(state, buffer, parent, windows)

      :error ->
        state
    end
  end

  @spec close_pane(State.t(), Buffer.t(), Window.id(), Windows.t()) :: State.t()
  defp close_pane(state, buffer, parent, windows) do
    focused = WindowFocus.focus_surviving_window(state, windows, parent)

    _ =
      EffectScheduler.cancel_resource(
        focused.effect_scheduler,
        {:task_review_source, tab(focused)}
      )

    workspace =
      focused.workspace
      |> SessionState.drop_feature_state(:builtin, :task_review)
      |> SessionState.drop_feature_state(:builtin, :task_review_source)
      |> SessionState.drop_feature_state(:builtin, :task_review_prefix)
      |> SessionState.put_feature_state(:builtin, :task_review_mount_epoch, make_ref())

    DynamicSupervisor.terminate_child(Minga.Buffer.Supervisor, buffer)
    Layout.invalidate(%{focused | workspace: workspace})
  end

  @spec capture(State.t(), Window.t(), TaskReview.t()) :: t()
  defp capture(state, %Window{id: anchor, content: {:buffer, buffer}}, review) do
    timeline = review_timeline(state, review.task)
    root = SessionState.project_root(state.workspace)

    %__MODULE__{
      tab: tab(state),
      editor: self(),
      target: connection_target(state),
      generation: timeline.generation,
      mount_epoch: mount_epoch(state),
      focus_origin: state.workspace.windows.active,
      anchor: anchor,
      anchor_buffer: buffer,
      review: describe_review(state, review, root),
      buffers: [buffer | state.workspace.buffers.list],
      paths: Enum.map(EditTimeline.file_summaries(timeline), &Path.expand(&1.path, root || ".")),
      project_root: root,
      file_options: [
        history_attribution: :caller_managed,
        options_server: state.interaction.options_server,
        events_registry: state.extension_surfaces.events_registry
      ]
    }
  end

  @spec review_timeline(State.t(), String.t()) :: EditTimeline.t()
  defp review_timeline(state, task) do
    case Conversations.fetch(state, task) do
      {:ok, %Conversation{ui: %{edit_timeline: timeline}}} ->
        timeline

      :error ->
        ui = state.workspace.agent_ui
        if UIState.task_id(ui) == task, do: ui.edit_timeline, else: EditTimeline.new()
    end
  end

  @spec schedule_action(State.t(), TaskReview.t(), pane(), action()) :: State.t()
  defp schedule_action(state, review, {_, _, parent, _, _}, action) do
    case Windows.fetch(state.workspace.windows, parent) do
      {:ok, %Window{content: {:buffer, _}} = window} ->
        schedule(state, %{capture(state, window, review) | action: action})

      _ ->
        failure(state, :file_split_unavailable)
    end
  end

  @spec schedule(State.t(), t()) :: State.t()
  defp schedule(%State{effect_scheduler: nil} = state, _effect),
    do: failure(state, :scheduler_unavailable)

  defp schedule(%State{effect_scheduler: scheduler} = state, effect) do
    request = request(effect)

    case EffectScheduler.schedule(scheduler, request) do
      {:ok, _, _} -> state
      {:error, reason} -> failure(state, reason)
    end
  end

  @spec request(t()) :: Request.t()
  defp request(%{action: {:source_projection, _, _}} = effect),
    do:
      Request.new(effect, {:task_review_source, effect.tab}, Policy.latest_wins(),
        timeout_ms: 30_000,
        activity: :task_review_source
      )

  defp request(effect),
    do:
      Request.new(effect, {:task_review, effect.tab}, Policy.fifo(0),
        timeout_ms: 30_000,
        activity: :task_review
      )

  @impl true
  @spec run(t()) :: {:ok, result()} | {:error, term()}
  def run(%__MODULE__{action: :open} = effect) do
    review = inventory(effect)

    review =
      if effect.review.pending == [],
        do: select_anchor_change(review, effect.anchor_buffer),
        else: review

    {:ok, {:opened, review}}
  end

  def run(%__MODULE__{action: :open_with_quickfix} = effect),
    do: {:ok, {:opened, inventory(effect)}}

  def run(%__MODULE__{action: {:open_file, path}} = effect) do
    path = Path.expand(path, effect.project_root || ".")
    review = inventory(effect)

    case Enum.find(review.pending, fn {_, entry_path, _, _, _} -> entry_path == path end) do
      {key, _, _, _, _} = entry ->
        with {:ok, {:diff, ^key, _, lines}} <- preview_entry(entry) do
          review = review |> TaskReview.select(key) |> TaskReview.show_diff(key, lines)
          {:ok, {:opened, review}}
        end

      nil ->
        {:error, :no_pending_change_in_file}
    end
  end

  def run(%__MODULE__{action: {:refresh, _}} = effect),
    do: {:ok, {:opened, inventory(effect)}}

  def run(%__MODULE__{action: {:source_projection, selection, _}}) do
    {:ok, {:source_projection, TaskReview.SourceProjection.fetch(selection)}}
  end

  def run(%__MODULE__{action: {:diff, _, entry}}), do: preview_entry(entry)

  def run(%__MODULE__{action: {:decide, _, decision, jobs}} = effect) do
    failures =
      for job <- jobs,
          {buffer, refusal} = decide_job(job, decision),
          refusal != :ok,
          do: {buffer, refusal}

    {:ok, {:decided, inventory(effect), failures}}
  end

  @spec select_anchor_change(TaskReview.t(), Buffer.t()) :: TaskReview.t()
  defp select_anchor_change(review, buffer) do
    case Enum.find(review.pending, fn {{candidate, _}, _, _, _, _} -> candidate == buffer end) do
      {key, _, _, _, _} -> TaskReview.select(review, key)
      nil -> review
    end
  end

  @spec preview_entry(TaskReview.entry()) :: {:ok, result()} | {:error, term()}
  defp preview_entry({{buffer, _} = key, path, _, target, _}) do
    case Buffer.preview_review(buffer, target) do
      {:ok, before, after_text} ->
        {:ok, {:diff, key, target, diff_lines(DiffReview.new(path, before, after_text))}}

      refusal ->
        {:error, refusal}
    end
  end

  @spec decide_job(decision_job(), TaskReview.decision()) :: {Buffer.t(), term()}
  defp decide_job({:at, buffer, unit}, decision) do
    result =
      case Buffer.prepare_review(buffer, {:review_unit, unit}) do
        {:ok, target, _, _} -> decision_result(decide_buffer(buffer, target, decision))
        _ -> :stale_review
      end

    {buffer, result}
  catch
    :exit, reason -> {buffer, {:buffer_unavailable, reason}}
  end

  defp decide_job({buffer, target}, decision),
    do: {buffer, decision_result(decide_buffer(buffer, target, decision))}

  @spec decision_result(term()) :: term()
  defp decision_result({:ok, _rejected}), do: :ok
  defp decision_result(result), do: result

  @spec decide_buffer(Buffer.t(), BufferProcess.review_target(), TaskReview.decision()) :: term()
  defp decide_buffer(buffer, target, decision) do
    mode = if decision == :reject, do: :reject_preserving_cursor, else: :keep

    Buffer.decide_review(buffer, target, mode)
  catch
    :exit, {:timeout, _details} -> :decision_unresolved
    :exit, reason -> {:buffer_unavailable, reason}
  end

  @spec diff_lines(DiffReview.t() | nil) :: [TaskReview.diff_line()]
  defp diff_lines(nil), do: [{:note, "No visible text differences."}]

  defp diff_lines(%DiffReview{hunks: hunks, after_lines: lines}) do
    Enum.flat_map(hunks, fn hunk ->
      old = Enum.map(hunk.old_lines, &{:removed, &1})
      new = Enum.map(Enum.slice(lines, hunk.start_line, hunk.count), &{:added, &1})
      [{:hunk, Integer.to_string(hunk.start_line + 1)} | old ++ new]
    end)
  end

  @spec inventory(t()) :: TaskReview.t()
  defp inventory(%__MODULE__{buffers: buffers, paths: paths, review: review} = effect) do
    {path_buffers, unavailable} =
      Enum.reduce(paths, {%{}, []}, fn path, {found, unavailable} ->
        case find_file_buffer(path, effect.file_options) do
          {:ok, buffer} ->
            send(effect.editor, {:task_review_source_opened, effect.tab, buffer})
            {Map.put_new(found, buffer, path), unavailable}

          {:error, _reason} ->
            {found, [path | unavailable]}
        end
      end)

    files = Enum.reduce(Map.keys(path_buffers) ++ buffers, MapSet.new(), &MapSet.put(&2, &1))

    observed =
      Enum.reduce(files, {[], unavailable}, fn buffer, acc ->
        observe_file(acc, buffer, path_buffers[buffer], review)
      end)

    {offers, unavailable} = listed_offers(effect, files, observed)
    TaskReview.refresh(review, offers, unavailable)
  end

  # Files the project's review index lists that neither the task's timeline nor an open buffer brought in, such as
  # files Minga changed before a restart that nobody has opened since. Opening one restores its marks from the
  # session store. A file with nothing of this task's in it is closed again, since the index covers every task.
  # The session's start runs the index when the session store is on (`MingaEditor.Session.Recovery`).
  @typep inventory :: {[TaskReview.file_offer()], [Path.t()]}

  @spec listed_offers(t(), MapSet.t(Buffer.t()), inventory()) :: inventory()
  defp listed_offers(%__MODULE__{project_root: root} = effect, seen, observed)
       when is_binary(root) do
    seen_paths = MapSet.new(seen, &safe_file_path/1)

    Enum.reduce(ReviewIndex.files(root), observed, fn path, acc ->
      if MapSet.member?(seen_paths, path), do: acc, else: listed_offer(acc, path, effect)
    end)
  end

  defp listed_offers(_effect, _seen, observed), do: observed

  @spec listed_offer(inventory(), Path.t(), t()) :: inventory()
  defp listed_offer(observed, path, effect) do
    started? = Buffer.pid_for_file(path) == :not_found

    case find_file_buffer(path, effect.file_options) do
      {:ok, buffer} ->
        case observe_buffer(buffer, nil, effect.review) do
          {:ok, {_, _, {[], nil, {0, 0, _}}}} ->
            close_listed(buffer, started?)
            observed

          {:ok, offer} ->
            send(effect.editor, {:task_review_source_opened, effect.tab, buffer})
            {offers, unavailable} = observed
            {[offer | offers], unavailable}

          _unavailable ->
            close_listed(buffer, started?)
            observed
        end

      {:error, _reason} ->
        observed
    end
  end

  @spec close_listed(Buffer.t(), boolean()) :: :ok
  defp close_listed(buffer, true) do
    _result = DynamicSupervisor.terminate_child(Minga.Buffer.Supervisor, buffer)
    :ok
  end

  defp close_listed(_buffer, false), do: :ok

  @spec safe_file_path(Buffer.t()) :: String.t() | nil
  defp safe_file_path(buffer) do
    Buffer.file_path(buffer)
  catch
    :exit, _reason -> nil
  end

  @spec find_file_buffer(String.t(), keyword()) :: {:ok, pid()} | {:error, term()}
  defp find_file_buffer(path, opts) do
    case Buffer.pid_for_file(path) do
      {:ok, buffer} ->
        {:ok, buffer}

      :not_found ->
        MingaEditor.Commands.start_buffer(path, Keyword.fetch!(opts, :options_server), opts)
    end
  end

  @impl true
  @spec apply(State.t(), Outcome.t()) :: {State.t(), Outcome.t()}
  def apply(
        state,
        %Outcome{request: %Request{effect: %{action: {:source_projection, _, _}} = effect}} =
          outcome
      ),
      do: apply_source_projection(state, outcome, effect)

  def apply(state, %Outcome{request: %Request{effect: effect}} = outcome) do
    if Outcome.terminal?(outcome) and effect.tab == tab(state) and refresh_needed?(state) do
      send(self(), {:retry_task_review_refresh, effect.tab})
    end

    if current?(state, effect) do
      case outcome.value do
        {:completed, result} -> apply_completed(state, outcome, effect, result)
        {:failed, :timeout} -> timeout(state, outcome, effect)
        {:failed, reason} -> {failure(state, reason), outcome}
        _ -> {state, outcome}
      end
    else
      state = reconcile_hidden_decision(state, effect, outcome.value)
      {state, Outcome.stale(outcome, :review_context_changed)}
    end
  end

  @spec reconcile_hidden_decision(State.t(), t(), Outcome.value()) :: State.t()
  defp reconcile_hidden_decision(state, effect, {:completed, {:decided, review, _}}) do
    source = {:task_review, review.task, effect.tab, effect.target}

    if state.interaction.quickfix.source == source do
      State.put_quickfix(state, review_quickfix(state, source, review))
    else
      state
    end
  end

  defp reconcile_hidden_decision(state, _effect, _done), do: state

  @spec review_quickfix(State.t(), Quickfix.source(), TaskReview.t()) :: Quickfix.t()
  defp review_quickfix(state, source, review) do
    rows = for location <- TaskReview.locations(review), do: {location, "Minga change"}
    Quickfix.replace(source, ":Minga review", rows, SessionState.project_root(state.workspace))
  end

  @spec timeout(State.t(), Outcome.t(), t()) :: {State.t(), Outcome.t()}
  defp timeout(state, outcome, %{action: {:decide, pane, _, _}} = effect) do
    state =
      NoticeWorkflow.publish(
        state,
        "Some review decisions are unresolved. Refreshing confirmed results."
      )

    followup(state, outcome, effect, {:refresh, pane})
  end

  defp timeout(state, outcome, _effect), do: {failure(state, :timeout), outcome}

  @spec apply_completed(State.t(), Outcome.t(), t(), result()) :: {State.t(), Outcome.t()}
  defp apply_completed(state, outcome, effect, result) do
    generation = review_timeline(state, effect.review.task).generation

    if elem(result, 0) != :diff and generation != effect.generation do
      case {result, effect.action} do
        {{:decided, _, failures}, {:decide, pane, _, _}} ->
          followup(decision_feedback(state, failures), outcome, effect, {:refresh, pane})

        _ ->
          followup(state, outcome, effect, effect.action)
      end
    else
      {install_result(state, effect, result), outcome}
    end
  end

  @spec followup(State.t(), Outcome.t(), t(), action()) :: {State.t(), Outcome.t()}
  defp followup(state, outcome, effect, action) do
    {:ok, anchor} = Windows.fetch(state.workspace.windows, effect.anchor)
    next = %{capture(state, anchor, effect.review) | action: action, origin: effect.origin}

    case EffectScheduler.finalize_and_schedule(state.effect_scheduler, outcome, request(next)) do
      {:ok, _, _} -> {state, outcome}
      {:error, reason} -> {failure(state, reason), Outcome.failed(outcome.request, reason)}
    end
  end

  @spec install_result(State.t(), t(), result()) :: State.t()
  defp install_result(state, %{action: {:refresh, pane}}, {:opened, review}),
    do: publish_inventory(state, review, pane)

  # `:Minga review` lists the unreviewed changes in the quickfix drawer instead of the review pane.
  defp install_result(state, %{action: :open_with_quickfix}, {:opened, review}) do
    list = review_quickfix(state, quickfix_source(state, review), review)
    QuickfixDrawerWorkflow.show(state, list)
  end

  defp install_result(state, effect, {:opened, review}) do
    review = describe_review(state, review, review.root)
    state = mount(state, effect.anchor, review, effect.target, effect.origin)
    publish_quickfix(state, review)
  end

  defp install_result(state, %{action: {:decide, pane, _, _}}, {:decided, review, failures}) do
    state |> publish_inventory(review, pane) |> decision_feedback(failures)
  end

  defp install_result(state, %{action: {:diff, pane, _}}, {:diff, key, target, lines}) do
    case presentation(state) do
      {review, ^pane} ->
        case TaskReview.selected(review) do
          {^key, _, _, ^target, _} ->
            display(state, pane, TaskReview.show_diff(review, key, lines), false)

          _ ->
            state
        end

      _ ->
        state
    end
  end

  @spec publish_inventory(State.t(), TaskReview.t(), pane() | nil) :: State.t()
  defp publish_inventory(state, review, pane) do
    review = describe_review(state, review, review.root)

    state =
      if pane_present?(state, pane) do
        {current, ^pane} = presentation(state)

        refreshed =
          review
          |> retain_current_selection(current)
          |> TaskReview.retain_preview(current)

        if refreshed == current,
          do: refresh_projection(state, true),
          else: display(state, pane, refreshed, false)
      else
        state
      end

    publish_quickfix(state, review)
  end

  @spec retain_current_selection(TaskReview.t(), TaskReview.t()) :: TaskReview.t()
  defp retain_current_selection(review, %TaskReview{pending: []}), do: review
  defp retain_current_selection(review, current), do: TaskReview.select(review, current.selected)

  @spec decision_feedback(State.t(), [{Buffer.t(), term()}]) :: State.t()
  defp decision_feedback(state, failures) do
    case failures do
      [] ->
        state

      [{_buffer, reason} | _] ->
        NoticeWorkflow.publish(
          state,
          "#{length(failures)} file decisions not confirmed: #{inspect(reason)}"
        )
    end
  end

  @impl true
  @spec render?(Outcome.t()) :: boolean()
  def render?(%Outcome{value: {tag, _}}) when tag in [:completed, :failed], do: true
  def render?(%Outcome{}), do: false

  @spec publish_quickfix(State.t(), TaskReview.t()) :: State.t()
  defp publish_quickfix(state, review) do
    source = quickfix_source(state, review)

    if state.interaction.quickfix.source == source do
      State.put_quickfix(state, review_quickfix(state, source, review))
    else
      state
    end
  end

  @spec quickfix_source(State.t(), TaskReview.t()) :: Quickfix.source()
  defp quickfix_source(state, review),
    do: {:task_review, review.task, tab(state), connection_target(state)}

  @spec observe_file(inventory(), Buffer.t(), Path.t() | nil, TaskReview.t()) :: inventory()
  defp observe_file({offers, unavailable} = observed, buffer, path, review) do
    case observe_buffer(buffer, path, review) do
      {:ok, offer} -> {[offer | offers], unavailable}
      {:unavailable, path} -> {offers, [path | unavailable]}
      :skip -> observed
    end
  end

  @spec observe_buffer(Buffer.t(), Path.t() | nil, TaskReview.t()) ::
          {:ok, TaskReview.file_offer()}
          | {:unavailable, Path.t()}
          | :skip
  defp observe_buffer(buffer, path, review) do
    file = Buffer.file_path(buffer) || path

    if is_binary(file) do
      case Buffer.task_review_entries(buffer, review.task) do
        {[], nil, {0, 0, _}} when is_binary(path) ->
          {:unavailable, path}

        offer ->
          {:ok, {buffer, file, offer}}
      end
    else
      :skip
    end
  catch
    :exit, _reason -> if is_binary(path), do: {:unavailable, path}, else: :skip
  end

  @spec current_or_new(State.t(), String.t()) :: TaskReview.t()
  defp current_or_new(state, task) do
    case presentation(state) do
      {%TaskReview{task: ^task} = review, {_, _, _, target, _}}
      when target == state.workspace.agent_ui.connection.target ->
        review

      _ ->
        TaskReview.new(task, "Minga task")
    end
  end

  @spec describe_review(State.t(), TaskReview.t(), Path.t() | nil) :: TaskReview.t()
  defp describe_review(state, review, root) do
    session = state.workspace.agent_ui.connection.target.session

    case Tasks.fetch(state.agent_connection.tasks, session, review.task) do
      {:ok, entry} ->
        describe_entry(state, review, root, entry)

      _ ->
        TaskReview.describe(review, review.title, root, review.status)
    end
  end

  @spec describe_entry(State.t(), TaskReview.t(), Path.t() | nil, Entry.t()) :: TaskReview.t()
  defp describe_entry(state, review, root, entry) do
    age = max(TaskWorkflow.task_time(state) - entry.changed_at, 0)
    TaskReview.describe(review, Entry.title(entry), root, {Entry.state(entry), age})
  end

  @spec connection_target(State.t()) :: ConnectionTarget.t() | nil
  defp connection_target(%State{workspace: %{agent_ui: %{connection: %{target: target}}}}),
    do: target

  defp connection_target(%State{}), do: nil

  @spec current?(State.t(), t()) :: boolean()
  defp current?(state, effect) do
    tab(state) == effect.tab and connection_target(state) == effect.target and
      UIState.task_id(state.workspace.agent_ui) == effect.review.task and
      action_current?(state, effect)
  end

  @spec action_current?(State.t(), t()) :: boolean()
  defp action_current?(state, %{action: action} = effect)
       when action in [:open, :open_with_quickfix] or elem(action, 0) == :open_file do
    state.workspace.windows.active == effect.focus_origin and
      mount_epoch(state) == effect.mount_epoch and
      match?(
        {:ok, %Window{content: {:buffer, buffer}}} when buffer == effect.anchor_buffer,
        Windows.fetch(state.workspace.windows, effect.anchor)
      )
  end

  defp action_current?(state, %{action: action} = effect)
       when elem(action, 0) in [:decide, :refresh] do
    file_anchor? =
      match?(
        {:ok, %Window{content: {:buffer, _}}},
        Windows.fetch(state.workspace.windows, effect.anchor)
      )

    file_anchor? and
      (pane_present?(state, elem(action, 1)) or
         state.interaction.quickfix.source ==
           {:task_review, effect.review.task, effect.tab, effect.target})
  end

  defp action_current?(state, %{action: {:diff, pane, _}}), do: pane_present?(state, pane)

  @spec mount_epoch(State.t()) :: reference() | nil
  defp mount_epoch(state),
    do: SessionState.get_feature_state(state.workspace, :builtin, :task_review_mount_epoch)

  @spec pane_present?(State.t(), pane() | nil) :: boolean()
  defp pane_present?(_state, nil), do: false

  defp pane_present?(state, {buffer, window, _, _, _} = pane) do
    match?({_, ^pane}, presentation(state)) and
      match?(
        {:ok, %Window{content: {:buffer, ^buffer}}},
        Windows.fetch(state.workspace.windows, window)
      )
  end

  @spec anchor(State.t()) :: Window.t() | nil
  defp anchor(state) do
    case presentation(state) do
      {_, {_buffer, _review, parent, _, _}} ->
        case Windows.fetch(state.workspace.windows, parent) do
          {:ok, window} -> window
          :error -> file_window(state)
        end

      _ ->
        file_window(state)
    end
  end

  @spec file_window(State.t()) :: Window.t() | nil
  defp file_window(%{workspace: %{windows: windows}}) do
    case Windows.active_struct(windows) do
      %Window{content: {:buffer, _}} = window -> window
      _ -> Enum.find(Map.values(windows.map), &match?(%Window{content: {:buffer, _}}, &1))
    end
  end

  @spec mount(State.t(), Window.id(), TaskReview.t(), ConnectionTarget.t(), origin()) :: State.t()
  defp mount(state, anchor, review, target, origin) do
    with {current, {buffer, window, _, _, _} = mounted} <- presentation(state),
         {:ok, %Window{content: {:buffer, ^buffer}}} <-
           Windows.fetch(state.workspace.windows, window) do
      pane = {buffer, window, anchor, target, origin}
      display(state, pane, retain_selection(review, pane, current, mounted), :reopen)
    else
      _ -> mount_new(state, anchor, review, target, origin)
    end
  end

  @spec retain_selection(TaskReview.t(), pane(), TaskReview.t(), pane()) :: TaskReview.t()
  defp retain_selection(
         %TaskReview{task: task} = review,
         pane,
         %TaskReview{task: task} = current,
         pane
       ),
       do: retain_current_selection(review, current)

  defp retain_selection(review, _pane, _current, _mounted), do: review

  @spec mount_new(State.t(), Window.id(), TaskReview.t(), ConnectionTarget.t(), origin()) ::
          State.t()
  defp mount_new(state, anchor, review, target, origin) do
    {id, windows} = Windows.allocate_id(state.workspace.windows)
    viewport = state.frontend.terminal_viewport

    with {:ok, tree} <- review_split(state, windows.tree, anchor, id, empty_review?(review)),
         {:ok, buffer} <- start_buffer(state) do
      windows =
        windows
        |> Windows.set_tree(tree)
        |> Windows.add_window(Window.new(id, buffer, viewport.rows, viewport.cols))

      state = %{state | workspace: SessionState.set_windows(state.workspace, windows)}

      state
      |> BufferRegistry.monitor_buffer(buffer)
      |> display({buffer, id, anchor, target, origin}, review)
      |> Layout.invalidate()
    else
      error -> failure(state, error)
    end
  end

  @spec review_split(State.t(), WindowTree.t(), Window.id(), Window.id(), boolean()) ::
          {:ok, WindowTree.t()} | :error
  defp review_split(_state, tree, _anchor, id, true),
    do: {:ok, WindowTree.bottom(tree, id, @empty_review_rows)}

  defp review_split(state, tree, anchor, id, false),
    do:
      WindowTree.split(tree, anchor, :vertical, id, :before, {:capped_half, review_width(state)})

  # The macOS board fits the action labels and longer paths in a wider pane; the terminal board uses 52 cells.
  @spec review_width(State.t()) :: pos_integer()
  defp review_width(%State{frontend: %{capabilities: %{frontend_type: :native_gui}}}),
    do: @native_review_width

  defp review_width(_state), do: @terminal_review_width

  @spec empty_review?(TaskReview.t()) :: boolean()
  defp empty_review?(%TaskReview{pending: [], unavailable: [], decisions: []}), do: true
  defp empty_review?(%TaskReview{}), do: false

  @spec fit_review_split(State.t(), Window.id(), Window.id(), TaskReview.t()) :: State.t()
  defp fit_review_split(state, parent, id, review) do
    empty? = empty_review?(review)

    case presentation(state) do
      {%TaskReview{} = prior, {_, ^id, old_parent, _, _}} ->
        if empty? != empty_review?(prior) or (not empty? and old_parent != parent),
          do: move_review_split(state, parent, id, empty?),
          else: state

      _other ->
        state
    end
  end

  @spec move_review_split(State.t(), Window.id(), Window.id(), boolean()) :: State.t()
  defp move_review_split(state, parent, id, empty?) do
    windows = state.workspace.windows

    with {:ok, siblings} <- WindowTree.close(windows.tree, id),
         {:ok, tree} <- review_split(state, siblings, parent, id, empty?) do
      workspace = SessionState.set_windows(state.workspace, Windows.set_tree(windows, tree))
      Layout.invalidate(%{state | workspace: workspace})
    else
      _ -> state
    end
  end

  @spec start_buffer(State.t()) :: {:ok, Buffer.t()} | {:error, term()}
  defp start_buffer(state) do
    with {:ok, buffer} <-
           DynamicSupervisor.start_child(
             Minga.Buffer.Supervisor,
             {Buffer,
              buffer_name: @buffer_name,
              buffer_type: :nofile,
              content: "",
              read_only: true,
              unlisted: true,
              options_server: state.interaction.options_server}
           ) do
      {:ok, :none} = Buffer.set_option(buffer, :line_numbers, :none)
      {:ok, false} = Buffer.set_option(buffer, :wrap, false)
      {:ok, buffer}
    end
  end

  @spec display(
          State.t(),
          pane(),
          TaskReview.t(),
          boolean() | :reopen,
          {ReviewPresentation.node_id(), non_neg_integer()} | nil
        ) :: State.t()
  defp display(state, {buffer, window, parent, _, _} = pane, review, focus \\ true, anchor \\ nil) do
    state = fit_review_split(state, parent, window, review)
    {:ok, review_window} = Windows.fetch(state.workspace.windows, window)

    {prior, prior_view, prior_source, prior_version} =
      case mounted(state.workspace) do
        {prior, ^pane, version, view, source} -> {prior, view, source, version}
        _ -> {nil, nil, nil, nil}
      end

    {view, revision} = update_review_view(prior, prior_view, review)
    anchor = display_anchor(anchor, prior, prior_view, review, revision, review_window.cursor)
    position = review_position(view, anchor)

    version =
      display_document(buffer, view, position, state.appearance.theme, revision, prior_version)

    review_window =
      if revision in [:rebuilt, :description],
        do: restore_disclosure(review_window, prior_view, view, review.selected),
        else: review_window

    review_window =
      review_window
      |> Window.unfold_containing([elem(position, 0)])
      |> Window.set_cursor(position)

    selected = TaskReview.selected(review)
    prior_selected = if prior, do: TaskReview.selected(prior)

    source =
      if revision == :description,
        do: prior_source,
        else: resolve_source(state.workspace.windows, parent, prior_source, selected)

    workspace =
      state.workspace
      |> SessionState.replace_window(window, review_window)
      |> SessionState.put_feature_state(
        :builtin,
        :task_review,
        {review, pane, version, view, source}
      )

    state = %{state | workspace: workspace}
    state = if source != prior_source, do: Layout.invalidate(state), else: state
    state = if focus == false, do: state, else: WindowFocus.focus(state, window)

    if focus == :reopen or selected != prior_selected or source != prior_source do
      state
      |> reveal_mounted_source(source, selected)
      |> refresh_projection(focus == :reopen)
    else
      refresh_projection(state)
    end
  end

  @typep view_revision :: :rebuilt | :description | :selection | :unchanged

  @spec update_review_view(TaskReview.t() | nil, ReviewPresentation.t() | nil, TaskReview.t()) ::
          {ReviewPresentation.t(), view_revision()}
  defp update_review_view(nil, nil, review), do: rebuild_review_view(review, nil, :rebuilt)

  defp update_review_view(prior, view, review) do
    cond do
      %{prior | selected: review.selected} != review ->
        if TaskReview.describe(prior, review.title, review.root, review.status) == review,
          do: rebuild_review_view(review, view.offer, :description),
          else: rebuild_review_view(review, nil, :rebuilt)

      prior.selected != review.selected ->
        view =
          view
          |> ReviewPresentation.select(review.selected)
          |> ReviewPresentation.reoffer(next_identity())

        {view, :selection}

      true ->
        {view, :unchanged}
    end
  end

  @spec rebuild_review_view(TaskReview.t(), pos_integer() | nil, view_revision()) ::
          {ReviewPresentation.t(), view_revision()}
  defp rebuild_review_view(review, offer, revision) do
    view = ReviewPresentation.build(review)
    view = ReviewPresentation.commit(view, next_identity(), offer || next_identity())
    {view, revision}
  end

  @spec display_anchor(
          {ReviewPresentation.node_id(), non_neg_integer()} | nil,
          TaskReview.t() | nil,
          ReviewPresentation.t() | nil,
          TaskReview.t(),
          view_revision(),
          Buffer.Document.position()
        ) :: {ReviewPresentation.node_id(), non_neg_integer()} | nil
  defp display_anchor(nil, %TaskReview{} = prior, prior_view, review, revision, {line, col}) do
    if revision == :description or (is_nil(review.selected) and prior.pending != []) do
      node_anchor(ReviewPresentation.node_at(prior_view, line), col)
    end
  end

  defp display_anchor(anchor, _prior, _prior_view, _review, _revision, _cursor), do: anchor

  @spec node_anchor(ReviewPresentation.document_node() | nil, non_neg_integer()) ::
          {ReviewPresentation.node_id(), non_neg_integer()} | nil
  defp node_anchor(%{id: id}, col), do: {id, col}
  defp node_anchor(nil, _col), do: nil

  @spec display_document(
          Buffer.t(),
          ReviewPresentation.t(),
          Buffer.Document.position(),
          MingaEditor.UI.Theme.t(),
          view_revision(),
          non_neg_integer() | nil
        ) :: non_neg_integer()
  defp display_document(buffer, view, position, theme, revision, _prior_version)
       when revision in [:rebuilt, :description] do
    :ok =
      Buffer.replace_content_with_decorations(
        buffer,
        view.text,
        &Minga.Core.Decorations.batch(&1, fn decs ->
          ReviewPresentation.decorate(decs, view, theme)
        end),
        cursor: position
      )

    Buffer.version(buffer)
  end

  defp display_document(buffer, view, position, theme, revision, prior_version) do
    if revision == :selection do
      :ok =
        Buffer.batch_decorations(
          buffer,
          &ReviewPresentation.decorate_backgrounds(&1, view, theme)
        )
    end

    :ok = Buffer.move_to(buffer, position)
    prior_version
  end

  @spec next_identity() :: pos_integer()
  defp next_identity, do: System.unique_integer([:positive, :monotonic])

  @spec review_position(
          ReviewPresentation.t(),
          {ReviewPresentation.node_id(), non_neg_integer()} | nil
        ) ::
          Buffer.Document.position()
  defp review_position(view, nil), do: {view.cursor_row, 0}

  defp review_position(view, {id, col}) do
    case Map.fetch(view.by_id, id) do
      {:ok, line} -> {line, col}
      :error -> {view.cursor_row, 0}
    end
  end

  @spec restore_disclosure(
          Window.t(),
          ReviewPresentation.t() | nil,
          ReviewPresentation.t(),
          TaskReview.key() | nil
        ) :: Window.t()
  defp restore_disclosure(window, prior_view, view, selected) do
    selected_line = Map.get(view.changes, selected)
    prior_fold_map = window.fold_map
    old_top = FoldMap.visible_to_buffer(prior_fold_map, window.viewport.top)
    top_node = if prior_view, do: ReviewPresentation.node_at(prior_view, old_top)

    window =
      window
      |> Window.unfold_all()
      |> Window.set_extension_fold_ranges(Map.values(view.groups), [])

    folded =
      Enum.reduce(view.groups, window, fn {id, range}, acc ->
        closed? = previously_closed?(prior_view, id, prior_fold_map)

        selected_group? =
          is_integer(selected_line) and range.start_line <= selected_line and
            selected_line <= range.end_line

        if closed? and not selected_group?,
          do: Window.fold_at(acc, range.start_line, []),
          else: acc
      end)

    restore_review_top(folded, view, top_node)
  end

  @spec previously_closed?(
          ReviewPresentation.t() | nil,
          ReviewPresentation.node_id(),
          FoldMap.t()
        ) ::
          boolean()
  defp previously_closed?(nil, _id, _fold_map), do: true

  defp previously_closed?(prior_view, id, fold_map) do
    case Map.get(prior_view.groups, id) do
      nil -> true
      old -> FoldMap.fold_start?(fold_map, old.start_line)
    end
  end

  @spec restore_review_top(
          Window.t(),
          ReviewPresentation.t(),
          ReviewPresentation.document_node() | nil
        ) ::
          Window.t()
  defp restore_review_top(window, _view, nil), do: window

  defp restore_review_top(window, view, %{id: id}) do
    case Map.fetch(view.by_id, id) do
      {:ok, line} ->
        top = FoldMap.buffer_to_visible(window.fold_map, line)

        viewport =
          if FoldMap.folded?(window.fold_map, line),
            do: Viewport.put_top(window.viewport, top),
            else: Viewport.renumber_top(window.viewport, top)

        Window.set_viewport(window, viewport)

      :error ->
        window
    end
  end

  @spec resolve_source(Windows.t(), Window.id(), source() | nil, TaskReview.entry() | nil) ::
          source() | nil
  defp resolve_source(windows, parent, prior, nil) do
    case Windows.fetch(windows, parent) do
      {:ok, %Window{content: {:buffer, buffer}}} -> {parent, buffer}
      _missing -> prior
    end
  end

  defp resolve_source(windows, parent, prior, {{buffer, _}, _, _, _, _}) do
    preferred =
      case prior do
        {id, ^buffer} -> [id, parent]
        _ -> [parent]
      end

    for_id = fn id ->
      if match?({:ok, %Window{content: {:buffer, ^buffer}}}, Windows.fetch(windows, id)) and
           WindowTree.member?(windows.tree, id),
         do: {id, buffer}
    end

    Enum.find_value(preferred, for_id) ||
      Enum.find_value(WindowTree.leaves(windows.tree), for_id)
  end

  @spec reveal_mounted_source(State.t(), source() | nil, TaskReview.entry() | nil) :: State.t()
  defp reveal_mounted_source(
         %State{workspace: %{windows: %{active: id}}} = state,
         {id, _},
         _entry
       ),
       do: state

  defp reveal_mounted_source(state, {id, buffer}, {{buffer, _}, path, {line, byte}, offer, _}) do
    with {:ok, window} <- Windows.fetch(state.workspace.windows, id),
         %RenderSnapshot{file_path: ^path, lines: [text]} = snapshot <-
           Buffer.render_snapshot(buffer, line, 1) do
      if BufferProcess.review_offer_observed?(offer, buffer, snapshot) do
        window = Window.unfold_containing(window, [line])
        visible_line = FoldMap.buffer_to_visible(window.fold_map, line)
        column = Minga.Core.Unicode.display_col(text, byte)
        viewport = Viewport.scroll_to_cursor(window.viewport, {visible_line, column}, 0)
        window = Window.set_viewport(window, viewport)
        %{state | workspace: SessionState.replace_window(state.workspace, id, window)}
      else
        state
      end
    else
      _unavailable -> state
    end
  catch
    :exit, {:noproc, _} -> state
  end

  defp reveal_mounted_source(state, _source, _entry), do: state

  @spec presentation(State.t()) :: presentation() | nil
  defp presentation(state) do
    case mounted(state.workspace) do
      {review, pane, _, _, _} -> {review, pane}
      nil -> nil
    end
  end

  @spec mounted(SessionState.t()) ::
          {TaskReview.t(), pane(), non_neg_integer(), ReviewPresentation.t(), source() | nil}
          | nil
  defp mounted(workspace), do: SessionState.get_feature_state(workspace, :builtin, :task_review)

  @spec tab(State.t()) :: Tab.id()
  defp tab(state), do: Runtime.state(state.shell_runtime).tab_bar.active_id

  @spec failure(State.t(), term()) :: State.t()
  defp failure(state, :no_pending_change_in_file),
    do: NoticeWorkflow.publish(state, "That file has no pending changes for this task.")

  defp failure(state, reason),
    do: NoticeWorkflow.publish(state, "Task review failed: #{inspect(reason)}")
end
