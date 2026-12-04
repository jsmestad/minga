defmodule MingaEditor.Agent.ToolEventWorkflow do
  @moduledoc """
  Applies tool-family agent events to the foreground agent surface.

  Updates the editor's running-tool projection from correlated Session events.
  """

  alias MingaEditor.Agent.Activity
  alias MingaEditor.Agent.UIState
  alias MingaEditor.Shell.Traditional.Workflow, as: TraditionalWorkflow
  alias MingaEditor.State, as: EditorState

  @typep tool_end :: MingaAgent.Event.ToolEnd.t()

  @doc "Applies a tool-start event to running activity."
  @spec started(EditorState.t(), String.t(), String.t(), map()) :: EditorState.t()
  def started(%EditorState{} = state, tool_call_id, name, args) do
    state
    |> update_running_tools(&Activity.start_tool(&1, tool_call_id, name, args))
    |> MingaEditor.schedule_render(16)
  end

  @doc "Applies the completed tool's outcome and leaves other calls running."
  @spec ended(EditorState.t(), tool_end()) :: EditorState.t()
  def ended(%EditorState{} = state, %MingaAgent.Event.ToolEnd{} = event) do
    state
    |> update_running_tools(&Activity.finish_tool(&1, event.tool_call_id))
    |> MingaEditor.schedule_render(16)
  end

  @doc "Clears interrupted tool activity."
  @spec interrupted(EditorState.t(), String.t()) :: EditorState.t()
  def interrupted(%EditorState{} = state, tool_call_id) do
    state
    |> update_running_tools(&Activity.finish_tool(&1, tool_call_id))
    |> MingaEditor.schedule_render(16)
  end

  @doc "Installs the latest tool-authored todo plan and schedules a render."
  @spec todo_plan_updated(EditorState.t(), [MingaAgent.TodoItem.t()]) :: EditorState.t()
  def todo_plan_updated(%EditorState{} = state, todos) when is_list(todos) do
    state
    |> update_activity(&Activity.set_todos(&1, todos))
    |> MingaEditor.schedule_render(16)
  end

  @spec update_running_tools(EditorState.t(), (Activity.t() -> Activity.t())) :: EditorState.t()
  defp update_running_tools(state, transition) do
    ui = state.workspace.agent_ui
    activity = transition.(ui.activity)

    state
    |> TraditionalWorkflow.install_agent_ui(UIState.replace_activity(ui, activity))
    |> TraditionalWorkflow.install_agent_tool(Activity.active_tool_name(activity))
  end

  @spec update_activity(EditorState.t(), (Activity.t() -> Activity.t())) :: EditorState.t()
  defp update_activity(state, fun) when is_function(fun, 1) do
    TraditionalWorkflow.install_agent_ui(
      state,
      (fn ui -> UIState.replace_activity(ui, fun.(ui.activity)) end).(state.workspace.agent_ui)
    )
  end
end
