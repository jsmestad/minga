defmodule MingaEditor.Shell.Traditional.RejectWorkflow do
  @moduledoc """
  `SPC a d` and `SPC a u`: a reject restores the file on disk, and `SPC a u` rejects a task in every file it edited, open or not (ADR-0012, decision 6).

  A buffer writes its file on a reject only when it has nothing unsaved, so a reject never writes your unsaved text. So `SPC a d` in a buffer with unsaved edits asks "Save <file> and reject the change? (y/n)", and `SPC a u` with unsaved files asks "Save N files and reject the task? (y/n)". `y` drops the task's edits parked on those buffers (and stops a task that is still running), saves through the normal save path, then rejects. A save that stops at its own prompt, or fails, stops the reject for that file.

  `SPC a u` rejects file by file through `Minga.Buffer.TaskReject`: the buffers you have open and the files of the project's review index. The file you pressed it in goes last, deciding exactly the changes the prompt named, and only when every other file succeeded, so pressing `SPC a u` there again finishes the task. *Messages* names each file that was not rejected and why.
  """

  alias Minga.Buffer
  alias Minga.Buffer.TaskReject
  alias Minga.Core.Plural
  alias Minga.Session.ReviewIndex
  alias MingaAgent.Session, as: AgentSession
  alias MingaEditor.Agent.Tasks
  alias MingaEditor.Commands.BufferManagement
  alias MingaEditor.Handlers.BufferRegistry
  alias MingaEditor.MessageLog
  alias MingaEditor.PromptUI
  alias MingaEditor.Session.State, as: SessionState
  alias MingaEditor.Shell.Traditional.InFileReview
  alias MingaEditor.Shell.Traditional.NoticeWorkflow
  alias MingaEditor.State, as: EditorState
  alias MingaEditor.UI.Prompt.RejectTask
  alias MingaEditor.UI.Prompt.SaveAndRejectChange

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
          buffer: pid(),
          target: Buffer.Process.review_target(),
          count: pos_integer(),
          edited: [pid()],
          unsaved: [pid()],
          not_saved: [{pid(), term()}],
          saved_here?: boolean()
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
  def reject_task(state, buffer) do
    case Buffer.prepare_review(buffer, :latest) do
      :empty ->
        NoticeWorkflow.publish(state, "No Minga changes to reject in this buffer")

      {:ok, target, task, count} ->
        edited = edited_buffers(state, buffer, task)

        context = %{
          task: task,
          buffer: buffer,
          target: target,
          count: count,
          edited: edited,
          unsaved: Enum.filter(edited, &unsaved_file?/1),
          not_saved: []
        }

        context = Map.put(context, :saved_here?, buffer in context.unsaved)

        PromptUI.open(state, RejectTask,
          kind: :confirm,
          label: RejectTask.label(task, count, length(context.unsaved)),
          context: context
        )
    end
  catch
    :exit, _reason -> unavailable(state)
  end

  @doc """
  `y` on the `SPC a u` prompt. With unsaved files, it stops the task if it is still running, drops its parked edits, and saves the files one by one before it rejects.
  """
  @spec confirm_task(EditorState.t(), task_context()) :: EditorState.t()
  def confirm_task(state, %{unsaved: []} = context), do: reject_everywhere(state, context)

  def confirm_task(state, %{task: task} = context) do
    stop_running(state, task)
    save_next(state, context)
  end

  @doc "Runs after each of `SPC a u`'s saves: saves the next unsaved file, then rejects the task in every file."
  @spec task_saved(EditorState.t(), :saved | {:not_saved, term()}, task_context()) ::
          EditorState.t()
  def task_saved(state, :saved, %{unsaved: [_saved | rest]} = context),
    do: save_next(state, %{context | unsaved: rest})

  def task_saved(state, {:not_saved, reason}, %{unsaved: [buffer | rest]} = context),
    do:
      save_next(state, %{
        context
        | unsaved: rest,
          not_saved: [{buffer, reason} | context.not_saved]
      })

  @spec save_next(EditorState.t(), task_context()) :: EditorState.t()
  defp save_next(state, %{unsaved: []} = context), do: reject_everywhere(state, context)

  defp save_next(state, %{unsaved: [buffer | _rest], task: task} = context) do
    then = {__MODULE__, :task_saved, [context]}
    BufferManagement.save_then(state, buffer, then, List.wrap(task_id(task)))
  end

  @spec reject_everywhere(EditorState.t(), task_context()) :: EditorState.t()
  defp reject_everywhere(state, %{task: task, buffer: buffer, not_saved: not_saved} = context) do
    skipped = MapSet.new(not_saved, &elem(&1, 0))

    # The buffer you pressed it in is decided last, through `:last`, or held: never as one of the other files.
    others = Enum.reject(context.edited, &(&1 == buffer or MapSet.member?(skipped, &1)))
    targets = others ++ index_files(state)

    {last, held} =
      cond do
        MapSet.member?(skipped, buffer) -> {nil, []}
        # Another file was not saved, so the task is not done: keep it here, where SPC a u finds it again.
        not_saved != [] -> {nil, [{Buffer.file_path(buffer), :held}]}
        true -> {{buffer, exact_target(context)}, []}
      end

    results =
      TaskReject.run(task, targets,
        last: last,
        skip: [buffer | MapSet.to_list(skipped)],
        events_registry: state.extension_surfaces.events_registry,
        acquire_opts: MingaEditor.State.Session.swap_opts(state.session)
      )

    report(state, context, results ++ held, not_saved)
  end

  # A save may have formatted the buffer, which moves the changes the prompt counted, so after saving it the reject
  # takes the task's changes where they are now.
  @spec exact_target(task_context()) :: Buffer.Process.review_target()
  defp exact_target(%{buffer: buffer, target: target, task: task, saved_here?: true}) do
    case Buffer.prepare_review(buffer, {:task, task}) do
      {:ok, target, _scope, _count} -> target
      _empty_or_error -> target
    end
  end

  defp exact_target(%{target: target}), do: target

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

  # The buffers you have open that hold the task's changes, the one you pressed it in first.
  @spec edited_buffers(EditorState.t(), pid(), Minga.Buffer.UndoHistory.task()) :: [pid()]
  defp edited_buffers(_state, buffer, {:minga, :untasked}), do: [buffer]

  defp edited_buffers(state, buffer, {:minga, id}) do
    others =
      state
      |> BufferRegistry.buffer_inventory()
      |> Enum.reject(&(&1 == buffer))
      |> Enum.filter(&edited_by?(&1, id))

    [buffer | others]
  end

  @spec edited_by?(pid(), String.t()) :: boolean()
  defp edited_by?(buffer, id) do
    Buffer.minga_changes(buffer, id) != []
  catch
    :exit, _reason -> false
  end

  @spec index_files(EditorState.t()) :: [String.t()]
  defp index_files(state) do
    case SessionState.project_root(state.workspace) do
      root when is_binary(root) -> ReviewIndex.files(root)
      nil -> []
    end
  end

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
