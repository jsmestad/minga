defmodule MingaEditor.UI.Prompt.NewTask do
  @moduledoc """
  The "New task ›" prompt, opened with `c` in the tasks drawer.

  The goal becomes the task's name and first prompt. The conversation opens
  beside source unless started from the Project Home action. Escape cancels
  and leaves the previous surface in place.

  The task runs on the model of the conversation in front when it has one, so a model picked there carries over; otherwise it runs on the configured default.
  """

  @behaviour MingaEditor.UI.Prompt.Handler

  alias MingaEditor.Agent.{TaskWorkflow, UIState}
  alias MingaEditor.Shell.Traditional.NoticeWorkflow
  alias MingaEditor.Shell.Traditional.TasksDrawerWorkflow
  alias MingaEditor.State
  alias MingaEditor.State.Conversations

  @impl true
  @spec label() :: String.t()
  def label, do: "New task › "

  @impl true
  @spec on_submit(String.t(), State.t()) :: State.t()
  def on_submit(text, state), do: on_submit(text, state, nil)

  @impl true
  @spec on_submit(String.t(), State.t(), map() | nil) :: State.t()
  def on_submit(text, state, context) do
    case String.trim(text) do
      "" ->
        NoticeWorkflow.publish(state, "A task needs a goal: type what Minga should do")

      goal ->
        {state, row, conversation} =
          TaskWorkflow.admit(state, goal,
            model: UIState.model_selection(state.workspace.agent_ui)
          )

        state = state |> TasksDrawerWorkflow.select_row(row) |> TasksDrawerWorkflow.close()

        if match?(%{background: true}, context),
          do: state,
          else: Conversations.open_in_split(state, conversation)
    end
  end
end
