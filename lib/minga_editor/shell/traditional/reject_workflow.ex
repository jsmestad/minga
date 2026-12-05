defmodule MingaEditor.Shell.Traditional.RejectWorkflow do
  @moduledoc """
  `SPC a d` and `SPC a u`: a reject restores the file on disk, and `SPC a u` rejects a task in every file it edited, open or not (ADR-0012, decision 6).

  A buffer writes its file on a reject only when it has nothing unsaved, so a reject never writes your unsaved text. So `SPC a d` in a buffer with unsaved edits asks "Save <file> and reject the change? (y/n)", and `SPC a u` with unsaved files asks "Save N files and reject the task? (y/n)". `y` drops the task's edits parked on those buffers (and stops a task that is still running), saves through the normal save path, then rejects. A save that stops at its own prompt, or fails, stops the reject for that file.

  `SPC a u` rejects file by file through `Minga.Buffer.TaskReject`: the buffers you have open and the files of the project's review index. The file you pressed it in goes last, deciding exactly the changes the prompt named, and only when every other file succeeded, so pressing `SPC a u` there again finishes the task. *Messages* names each file that was not rejected and why.
  """

  @behaviour MingaEditor.Effect

  alias Minga.Buffer
  alias Minga.Buffer.Process, as: BufferProcess
  alias Minga.Buffer.TaskReject
  alias Minga.Core.Plural
  alias Minga.Session.ReviewIndex
  alias MingaAgent.Session, as: AgentSession
  alias MingaEditor.Agent.Tasks
  alias MingaEditor.Commands.BufferManagement
  alias MingaEditor.Effect.{Outcome, Policy, Request}
  alias MingaEditor.EffectScheduler
  alias MingaEditor.FocusOwner
  alias MingaEditor.Handlers.BufferRegistry
  alias MingaEditor.MessageLog
  alias MingaEditor.PromptUI
  alias MingaEditor.Session.State, as: SessionState
  alias MingaEditor.Shell.Runtime
  alias MingaEditor.Shell.Traditional.InFileReview
  alias MingaEditor.Shell.Traditional.NoticeWorkflow
  alias MingaEditor.State, as: EditorState
  alias MingaEditor.State.Windows
  alias MingaEditor.UI.Prompt.RejectTask
  alias MingaEditor.UI.Prompt.SaveAndRejectChange
  alias MingaEditor.Window

  @typep origin ::
           {MingaEditor.State.Tab.id() | nil, Minga.RenderModel.UI.FocusOwner.t(), pid() | nil,
            Path.t() | nil, Minga.Buffer.Document.position() | nil}
  @enforce_keys [:offer, :task, :count, :buffers, :origin, :generation, :options]
  defstruct @enforce_keys

  @type t :: %__MODULE__{
          offer: TaskReject.offer(),
          task: Minga.Buffer.UndoHistory.task(),
          count: pos_integer(),
          buffers: [pid()],
          origin: origin(),
          generation: non_neg_integer(),
          options: [TaskReject.option()]
        }

  @typedoc "The `SPC a d` decision to run once the buffer is saved: its selection and how Vim state settles after it."
  @type change_request ::
          {Buffer.Process.review_selection(), MingaEditor.VimState.PendingKeep.continuation()}

  @typedoc "A confirmed `SPC a d` in a buffer with unsaved edits."
  @type change_context :: %{
          buffer: pid(),
          tasks: [String.t()],
          request: change_request()
        }

  @typedoc "A confirmed `SPC a u`: the task, the buffer it was pressed in with the exact target the prompt named, and the files to save first."
  @type task_context :: %{
          task: Minga.Buffer.UndoHistory.task(),
          origin: origin(),
          offer: TaskReject.offer(),
          entries: [TaskReject.entry()],
          options: [TaskReject.option()],
          count: pos_integer(),
          unsaved: [TaskReject.offer()],
          saved: %{optional(pid()) => TaskReject.offer()},
          not_saved: [{pid(), term()}]
        }

  # ── SPC a d ─────────────────────────────────────────────────────────────

  @doc "Rejects the change `selection` names, asking to save the buffer first when it has unsaved edits."
  @spec reject_change(EditorState.t(), pid(), change_request()) :: EditorState.t()
  def reject_change(state, buffer, {selection, continuation} = request) do
    case unsaved_file?(buffer) && Buffer.prepare_review(buffer, selection) do
      {:ok, target, _scope, _count} ->
        PromptUI.open(state, SaveAndRejectChange,
          kind: :confirm,
          label: SaveAndRejectChange.label(file_name(state, buffer)),
          context: %{buffer: buffer, tasks: Buffer.review_target_tasks(target), request: request}
        )

      _clean_or_nothing_to_reject ->
        InFileReview.decide(state, buffer, selection, :reject, continuation)
    end
  catch
    :exit, _reason -> unavailable(state)
  end

  @doc "`y` on the save prompt of `SPC a d`: drops the task's parked edits on the buffer, saves it, then rejects."
  @spec confirm_change(EditorState.t(), change_context()) :: EditorState.t()
  def confirm_change(state, %{buffer: buffer, tasks: tasks} = context),
    do: BufferManagement.save_then(state, buffer, {__MODULE__, :change_saved, [context]}, tasks)

  @doc "Runs after `SPC a d`'s save: rejects the change once the file is saved, or names why it was not saved."
  @spec change_saved(EditorState.t(), :saved | {:not_saved, term()}, change_context()) ::
          EditorState.t()
  def change_saved(state, :saved, %{buffer: buffer, request: {selection, continuation}}),
    do: InFileReview.decide(state, buffer, selection, :reject, continuation)

  def change_saved(state, {:not_saved, reason}, %{buffer: buffer}),
    do:
      not_saved(
        state,
        "Nothing rejected: #{file_name(state, buffer)} #{not_saved_reason(reason)}.",
        reason
      )

  # ── SPC a u ─────────────────────────────────────────────────────────────

  @doc "Offers to reject the task that edited `buffer` most recently, in every file it edited."
  @spec reject_task(EditorState.t(), pid()) :: EditorState.t()
  def reject_task(%EditorState{effect_scheduler: nil} = state, _buffer), do: unavailable(state)

  def reject_task(state, buffer) do
    case BufferProcess.prepare_task_reject(buffer, :latest) do
      {:ok, offer, task, count} -> observe(state, offer, task, count)
      :empty -> NoticeWorkflow.publish(state, "No Minga changes to reject in this buffer")
    end
  catch
    :exit, _reason -> unavailable(state)
  end

  @spec observe(
          EditorState.t(),
          TaskReject.offer(),
          Minga.Buffer.UndoHistory.task(),
          pos_integer()
        ) ::
          EditorState.t()
  defp observe(state, offer, task, count) do
    effect = %__MODULE__{
      offer: offer,
      task: task,
      count: count,
      buffers: BufferRegistry.buffer_inventory(state),
      origin: origin(state),
      generation: state.interaction.generation,
      options: [
        skip: [offer.buffer],
        events_registry: state.extension_surfaces.events_registry,
        acquire_opts: MingaEditor.State.Session.swap_opts(state.session)
      ]
    }

    request = Request.new(effect, :reject_task_scope, Policy.latest_wins(), timeout_ms: 30_000)

    case EffectScheduler.schedule(state.effect_scheduler, request) do
      {:ok, _, _} -> state
      {:error, _reason} -> NoticeWorkflow.publish(state, "Could not inspect the task's changes.")
    end
  end

  @impl true
  @spec run(t()) :: {:ok, {task_context(), TaskReject.scope()}}
  def run(%__MODULE__{} = effect) do
    scope = scope(effect)
    unsaved = for %{unsaved?: true} = offer <- [effect.offer | scope.entries], do: offer

    context = %{
      origin: effect.origin,
      task: effect.task,
      offer: effect.offer,
      count: scope.changes,
      entries: scope.entries,
      options: effect.options,
      unsaved: unsaved,
      saved: %{},
      not_saved: []
    }

    {:ok, {context, scope}}
  end

  @spec scope(t()) :: TaskReject.scope()
  defp scope(%__MODULE__{task: {:minga, :untasked}, offer: offer, count: count}),
    do: %{changes: count, files: file_count(offer), complete?: true, entries: []}

  defp scope(%__MODULE__{origin: {_, _, _, root, _cursor}} = effect) do
    scope = TaskReject.scope(effect.task, effect.buffers ++ index_files(root), effect.options)

    %{
      scope
      | changes: scope.changes + effect.count,
        files: scope.files + file_count(effect.offer)
    }
  end

  @spec file_count(TaskReject.offer()) :: 0 | 1
  defp file_count(offer), do: if(is_binary(offer.path), do: 1, else: 0)

  @impl true
  @spec apply(EditorState.t(), Outcome.t()) :: {EditorState.t(), Outcome.t()}
  def apply(state, %Outcome{request: %{effect: effect}} = outcome) do
    if Outcome.terminal?(outcome) and not current_observation?(state, effect) do
      {state, Outcome.stale(outcome, :reject_origin_changed)}
    else
      {install_offer(state, outcome.value), outcome}
    end
  end

  @spec current_observation?(EditorState.t(), t()) :: boolean()
  defp current_observation?(state, effect) do
    state.interaction.generation == effect.generation and
      not PromptUI.open?(state) and origin(state) == effect.origin and
      current_offer?(effect.offer)
  end

  @spec current_offer?(TaskReject.offer()) :: boolean()
  defp current_offer?(offer) do
    BufferProcess.task_reject_current?(offer.buffer, offer)
  catch
    :exit, _reason -> false
  end

  @impl true
  @spec render?(Outcome.t()) :: boolean()
  def render?(%Outcome{value: {status, _}}) when status in [:completed, :failed], do: true
  def render?(%Outcome{}), do: false

  @spec install_offer(EditorState.t(), Outcome.value()) :: EditorState.t()
  defp install_offer(state, {:completed, {context, scope}}) do
    title =
      case task_id(context.task) do
        nil -> nil
        id -> Tasks.title_for(state.agent_connection.tasks, id)
      end

    PromptUI.open(state, RejectTask,
      kind: :review_confirm,
      label: RejectTask.label(context.task, title, scope, length(context.unsaved)),
      context: context
    )
  end

  defp install_offer(state, {:failed, _reason}),
    do: NoticeWorkflow.publish(state, "Could not inspect the task's changes.")

  defp install_offer(state, _value), do: state

  @spec origin(EditorState.t()) :: origin()
  defp origin(state) do
    tab =
      case Runtime.traditional_tab_bar(state.shell_runtime) do
        %{active_id: active_id} -> active_id
        _ -> nil
      end

    cursor =
      case Windows.active_struct(state.workspace.windows) do
        %Window{cursor: position} -> position
        _ -> nil
      end

    {tab, FocusOwner.derive(state), state.workspace.buffers.active,
     SessionState.project_root(state.workspace), cursor}
  end

  @doc """
  `y` on the `SPC a u` prompt. With unsaved files, it stops the task if it is still running, drops its parked edits, and saves the files one by one before it rejects.
  """
  @spec confirm_task(EditorState.t(), task_context()) :: EditorState.t()
  def confirm_task(state, context) do
    if origin(state) == context.origin and current_offer?(context.offer) do
      if context.unsaved != [], do: stop_running(state, context.task)
      save_next(state, context)
    else
      NoticeWorkflow.publish(state, "Nothing rejected: the changes moved; run SPC a u again.")
    end
  end

  @doc "Runs after each of `SPC a u`'s saves: saves the next unsaved file, then rejects the task in every file."
  @spec task_saved(
          EditorState.t(),
          {:saved, TaskReject.offer()} | {:not_saved, term()},
          task_context()
        ) :: EditorState.t()
  def task_saved(state, {:saved, offer}, %{unsaved: [_saved | rest]} = context) do
    save_next(state, %{
      context
      | unsaved: rest,
        saved: Map.put(context.saved, offer.buffer, offer)
    })
  end

  def task_saved(state, {:not_saved, reason}, %{unsaved: [offer | rest]} = context),
    do:
      save_next(state, %{
        context
        | unsaved: rest,
          not_saved: [{offer.buffer, reason} | context.not_saved]
      })

  @spec save_next(EditorState.t(), task_context()) :: EditorState.t()
  defp save_next(state, %{unsaved: []} = context), do: reject_everywhere(state, context)

  defp save_next(state, %{unsaved: [offer | _rest], task: task} = context) do
    then = {__MODULE__, :task_saved, [context]}
    BufferManagement.save_then_reject(state, offer, then, List.wrap(task_id(task)))
  end

  @spec reject_everywhere(EditorState.t(), task_context()) :: EditorState.t()
  defp reject_everywhere(state, %{offer: origin, not_saved: not_saved} = context) do
    skipped = Enum.map(not_saved, &elem(&1, 0))
    options = Keyword.put(context.options, :skip, skipped)

    entries =
      Enum.map(context.entries, fn
        {:unavailable, _} = result -> result
        offer -> Map.get(context.saved, offer.buffer, offer)
      end)

    {last, held} =
      cond do
        origin.buffer in skipped -> {nil, []}
        not_saved != [] -> {nil, [{origin.path, :held}]}
        true -> {Map.get(context.saved, origin.buffer, origin), []}
      end

    results = TaskReject.decide(entries, last, options)
    report(state, context, results ++ held, not_saved)
  end

  @spec report(EditorState.t(), task_context(), [TaskReject.result()], [{pid(), term()}]) ::
          EditorState.t()
  defp report(state, context, results, not_saved) do
    rejected = for {_path, {:rejected, _steps}} <- results, do: :ok
    failed = Enum.reject(results, &match?({_path, {:rejected, _steps}}, &1))

    failures =
      Enum.map(failed, fn {path, outcome} -> "#{display(state, path)} (#{why(outcome)})" end) ++
        Enum.map(not_saved, fn {buffer, reason} ->
          "#{file_name(state, buffer)} (#{not_saved_reason(reason)})"
        end)

    task_name = RejectTask.task_label(context.task)

    cond do
      failures == [] and match?([{_path, {:rejected, _steps}}], results) ->
        NoticeWorkflow.publish(
          state,
          "Rejected #{Plural.count(context.count, "change", "changes")}"
        )

      failures == [] ->
        files = Plural.count(length(rejected), "file", "files")
        NoticeWorkflow.publish(state, "Rejected #{task_name} in #{files}")

      match?([_one], failures) and match?([{_path, _outcome}], results) and rejected == [] ->
        [{_path, outcome}] = results
        NoticeWorkflow.publish(state, single_refusal(outcome))

      true ->
        line = "Did not reject #{task_name} in " <> Enum.join(failures, ", ") <> "."
        state = MessageLog.append_to_store(state, line, :warning)
        NoticeWorkflow.publish(state, summary(task_name, rejected, failures))
    end
  end

  # Only the file you pressed it in was involved; the buffer already wrote its own line to *Messages*.
  @spec single_refusal(TaskReject.outcome()) :: String.t()
  defp single_refusal({:blocked, :you}), do: "Nothing rejected. Your edit overlaps this task."

  defp single_refusal({:error, :stale_review}),
    do: "Nothing rejected. The changes moved. Open Reject all again."

  defp single_refusal({:error, {:blocked, {:overlaps, _key}}}),
    do: "Nothing rejected. A later Minga task rewrote this task's text. See *Messages*."

  defp single_refusal(outcome), do: "Nothing rejected: #{why(outcome)}"

  @spec summary(String.t(), [:ok], [String.t()]) :: String.t()
  defp summary(_task_name, [], _failures), do: "Nothing rejected. See *Messages*."

  defp summary(task_name, rejected, failures) do
    total = Plural.count(length(rejected) + length(failures), "file", "files")
    "Rejected #{task_name} in #{length(rejected)} of #{total}. See *Messages*."
  end

  @spec why(TaskReject.outcome()) :: String.t()
  defp why(:held), do: "kept until the other files are rejected; run SPC a u here again"
  defp why(:deleted_text_lost), do: "Minga deleted it and its text was not kept after a restart"
  defp why({:blocked, :you}), do: "your edit holds it"
  defp why({:error, :stale_review}), do: "the changes moved; run SPC a u again"
  defp why({:error, :unsaved_edits}), do: "it has unsaved edits"
  defp why({:error, {:blocked, {:overlaps, _key}}}), do: "a later Minga task rewrote its text"
  defp why({:error, reason}), do: inspect(reason)

  @spec not_saved_reason(term()) :: String.t()
  defp not_saved_reason(:file_changed), do: "was not saved: the file changed on disk"
  defp not_saved_reason(:formatter_failed), do: "was not saved: the formatter failed"
  defp not_saved_reason(:changed_during_format), do: "was not saved: it changed during formatting"
  defp not_saved_reason(:buffer_closed), do: "was not saved: the buffer closed"
  defp not_saved_reason(reason), do: "was not saved: #{inspect(reason)}"

  @spec index_files(Path.t() | nil) :: [String.t()]
  defp index_files(root) when is_binary(root), do: ReviewIndex.files(root)
  defp index_files(nil), do: []

  # The task stops before anything is saved or rejected, so it cannot write a file the reject has already passed.
  # The stop returns once the turn's tool workers are gone and its parked edits dropped, which is the halt the reject
  # waits for (ADR-0012, decision 6).
  @spec stop_running(EditorState.t(), Minga.Buffer.UndoHistory.task()) :: :ok
  defp stop_running(state, {:minga, id}) when is_binary(id) do
    case Tasks.stoppable_task(state.agent_connection.tasks, id) do
      {session, target} ->
        # minga:allow-blocking — SPC a u's y must not reject until the task has halted (ADR-0012, decision 6).
        _stopped = AgentSession.stop_turn(session, target)
        :ok

      nil ->
        :ok
    end
  catch
    :exit, _reason -> :ok
  end

  defp stop_running(_state, _untasked), do: :ok

  @spec task_id(Minga.Buffer.UndoHistory.task()) :: String.t() | nil
  defp task_id({:minga, id}) when is_binary(id), do: id
  defp task_id(_untasked), do: nil

  @spec unsaved_file?(pid()) :: boolean()
  defp unsaved_file?(buffer), do: Buffer.dirty?(buffer) and Buffer.file_path(buffer) != nil

  @spec not_saved(EditorState.t(), String.t(), term()) :: EditorState.t()
  defp not_saved(state, line, :file_changed) do
    # The save's own warning stays on screen; the reason goes to *Messages*.
    MessageLog.append_to_store(state, line, :warning)
  end

  defp not_saved(state, line, _reason), do: NoticeWorkflow.publish(state, line)

  @spec file_name(EditorState.t(), pid()) :: String.t()
  defp file_name(state, buffer), do: display(state, Buffer.file_path(buffer))

  @spec display(EditorState.t(), String.t() | nil) :: String.t()
  defp display(_state, nil), do: "[no file]"

  defp display(state, path) do
    case SessionState.project_root(state.workspace) do
      root when is_binary(root) -> Path.relative_to(path, root)
      nil -> Path.basename(path)
    end
  end

  @spec unavailable(EditorState.t()) :: EditorState.t()
  defp unavailable(state),
    do: NoticeWorkflow.publish(state, "Nothing rejected. The original buffer is unavailable.")
end
