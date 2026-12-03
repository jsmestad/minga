defmodule MingaEditor.UI.Prompt.RejectTask do
  @moduledoc """
  Confirms `SPC a u`: rejecting the task that edited this buffer last, in every file it edited (ADR-0012, decision 6).

  With unsaved files the prompt asks to save them first: "Save N files and reject the task? (y/n)". `MingaEditor.Shell.Traditional.RejectWorkflow` runs the confirmed reject.
  """

  @behaviour MingaEditor.UI.Prompt.Handler

  alias Minga.Buffer.UndoHistory
  alias Minga.Core.Plural
  alias MingaEditor.Shell.Traditional.NoticeWorkflow
  alias MingaEditor.Shell.Traditional.RejectWorkflow
  alias MingaEditor.State, as: EditorState

  @impl true
  @spec label() :: String.t()
  def label, do: "Reject all changes? Your edits stay."

  @doc "The prompt for `task`, with `count` changes in this buffer and `unsaved` files to save first."
  @spec label(UndoHistory.review_scope(), pos_integer(), non_neg_integer()) :: String.t()
  def label(task, count, 0),
    do:
      "Reject #{Plural.count(count, "change", "changes")} from #{task_name(task)}? Your edits stay."

  def label(_task, _count, unsaved),
    do: "Save #{Plural.count(unsaved, "file", "files")} and reject the task? (y/n)"

  @doc "How *Messages* and notices name `task`."
  @spec task_label(UndoHistory.review_scope()) :: String.t()
  def task_label({:minga, :untasked}), do: "Minga's edits without a task"
  def task_label({:minga, id}), do: "task #{short_id(id)}"
  def task_label(:multiple_tasks), do: "the selected tasks"

  @impl true
  @spec on_submit(String.t(), EditorState.t()) :: EditorState.t()
  def on_submit(_text, state), do: unavailable(state)

  @impl true
  @spec on_submit(String.t(), EditorState.t(), map() | nil) :: EditorState.t()
  def on_submit(_text, state, %{task: _task, buffer: _buffer} = context),
    do: RejectWorkflow.confirm_task(state, context)

  def on_submit(text, state, _context), do: on_submit(text, state)

  @spec task_name(UndoHistory.review_scope()) :: String.t()
  defp task_name({:minga, :untasked}), do: "Minga (no task)"
  defp task_name(task), do: task_label(task)

  @spec unavailable(EditorState.t()) :: EditorState.t()
  defp unavailable(state),
    do: NoticeWorkflow.publish(state, "Nothing rejected. The original buffer is unavailable.")

  @spec short_id(String.t()) :: String.t()
  defp short_id(id) do
    case String.split_at(id, 14) do
      {prefix, ""} -> prefix
      {prefix, _rest} -> prefix <> "…"
    end
  end
end
