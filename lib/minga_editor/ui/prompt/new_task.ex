defmodule MingaEditor.UI.Prompt.NewTask do
  @moduledoc """
  The "New task ›" prompt, opened with `c` in the tasks drawer.

  The goal becomes the task's name and first prompt. The conversation opens
  beside source unless started from the Project Home action. Escape cancels
  and leaves the previous surface in place.

  The task runs on the model of the conversation in front when it has one, so a model picked there carries over; otherwise it runs on the configured default.
  """

  @behaviour MingaEditor.UI.Prompt.Handler

  alias MingaEditor.Agent.UIState
  alias MingaEditor.Commands.AgentSession
  alias MingaEditor.Shell.Traditional.NoticeWorkflow
  alias MingaEditor.Shell.Traditional.TasksDrawerWorkflow
  alias MingaEditor.State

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
        id = make_ref()
        {state, row} = MingaEditor.Agent.TaskWorkflow.start(state, id, goal)

        state
        |> TasksDrawerWorkflow.select_row(row)
        |> TasksDrawerWorkflow.close()
        |> AgentSession.start_conversation(
          background: match?(%{background: true}, context),
          follow_up: {:prompt, goal, id},
          model: UIState.model_selection(state.workspace.agent_ui)
        )
    end
  end
end
