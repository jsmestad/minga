defmodule MingaEditor.TabWorkflow do
  @moduledoc """
  External and presentation workflow around pure root tab transitions.

  Ordinary tab navigation restores source and window focus. A named conversation keeps its UI outside the tab.
  """

  alias MingaEditor.Agent.ConversationWorkflow
  alias MingaEditor.HighlightSync
  alias MingaEditor.NativeIPC.NavigationFinalizer
  alias MingaEditor.Shell.Runtime
  alias MingaEditor.Shell.Traditional.InFileReview
  alias MingaEditor.Shell.Traditional.ModalWorkflow
  alias MingaEditor.Shell.Traditional.State, as: TraditionalState
  alias MingaEditor.Shell.Traditional.TaskReviewWorkflow
  alias MingaEditor.Shell.Traditional.Workflow, as: TraditionalWorkflow
  alias MingaEditor.Shell.Workflow, as: ShellWorkflow
  alias MingaEditor.State, as: EditorState
  alias MingaEditor.State.Agent, as: AgentState
  alias MingaEditor.State.Tab
  alias MingaEditor.State.TabBar
  alias MingaEditor.UI.Picker.AgentChecklistSource
  alias MingaEditor.UI.Picker.AgentDraftAttachmentSource
  alias MingaEditor.UI.Picker.AgentHistorySource
  alias MingaEditor.UI.Picker.AgentRetainedOutputSource
  alias MingaEditor.WorkspaceWorkflow

  @opaque staged_switch ::
            {:unchanged, EditorState.t()}
            | {:switched, EditorState.t(), EditorState.t(), Tab.t(), pid() | nil}

  @doc "Switches tabs and performs the external work requested by the pure transition result."
  @spec switch(EditorState.t(), Tab.id()) :: EditorState.t()
  def switch(%EditorState{} = state, target_id) do
    state = ShellWorkflow.ensure_available(state)

    case switch_target(state, target_id) do
      :unchanged ->
        case Runtime.active_tab(state.shell_runtime) do
          %Tab{id: ^target_id} -> ConversationWorkflow.rejoin_focused(state)
          _tab -> state
        end

      :accepted ->
        old_buffer = state.workspace.buffers.active

        {transitioned, {:switched, %Tab{}}} = EditorState.switch_tab(state, target_id)

        transitioned =
          transitioned
          |> finish_switch()
          |> HighlightSync.ensure_active_buffer_presentation(old_buffer)

        state
        |> WorkspaceWorkflow.persist_changes(transitioned)
        |> InFileReview.resume_ready()
        |> TaskReviewWorkflow.resume()
    end
  end

  @doc "Shows project Home without transferring the conversation's presentation into a tab."
  @spec leave_to_home(EditorState.t()) :: EditorState.t()
  def leave_to_home(%EditorState{} = state) do
    state
    |> ShellWorkflow.ensure_available()
    |> EditorState.show_home()
    |> MingaEditor.Agent.ConnectionSetup.retire_prompt()
  end

  @doc "Stages the pure root transition for an already validated tab target."
  @spec stage_switch(EditorState.t(), Tab.id()) :: staged_switch()
  def stage_switch(%EditorState{} = state, target_id) do
    case switch_target(state, target_id) do
      :unchanged ->
        {:unchanged, state}

      :accepted ->
        old_buffer = state.workspace.buffers.active

        {transitioned, {:switched, %Tab{} = target}} =
          EditorState.switch_tab(state, target_id)

        {:switched, state, transitioned, target, old_buffer}
    end
  end

  @doc "Returns the effect-free state produced by a staged tab switch."
  @spec staged_state(staged_switch()) :: EditorState.t()
  def staged_state({:unchanged, state}), do: state
  def staged_state({:switched, _base, state, _target, _old_buffer}), do: state

  @doc "Runs the presentation and persistence effects for an accepted staged switch."
  @spec commit_staged_switch(staged_switch(), EditorState.t()) :: EditorState.t()
  def commit_staged_switch({:unchanged, _staged_state}, %EditorState{} = accepted_state),
    do: accepted_state

  def commit_staged_switch(
        {:switched, persistence_base, _staged_state, _target, old_buffer},
        %EditorState{} = accepted_state
      ) do
    accepted_state
    |> NavigationFinalizer.run(:tab_presentation, &finish_switch/1)
    |> NavigationFinalizer.run(
      :tab_highlight,
      &HighlightSync.ensure_active_buffer_presentation(&1, old_buffer)
    )
    |> NavigationFinalizer.run(
      :workspace_persistence,
      &WorkspaceWorkflow.persist_changes(persistence_base, &1)
    )
  end

  @doc "Restores a context and synchronizes its workspace-backed agent presentation."
  @spec restore_context(EditorState.t(), Tab.context() | Tab.legacy_context()) :: EditorState.t()
  def restore_context(%EditorState{} = state, context) when is_map(context) do
    old_buffer = state.workspace.buffers.active

    state
    |> EditorState.restore_tab_context(context)
    |> finish_restore(old_buffer)
  end

  @doc "Restores the exact replacement after a tab closes and installs its presentation."
  @spec restore_after_close(EditorState.t(), Tab.t()) :: EditorState.t()
  def restore_after_close(%EditorState{} = state, %Tab{} = target) do
    old_buffer = state.workspace.buffers.active

    state
    |> EditorState.restore_tab_after_close(target)
    |> finish_restore(old_buffer)
  end

  @spec finish_restore(EditorState.t(), pid() | nil) :: EditorState.t()
  defp finish_restore(state, old_buffer) do
    state
    |> ConversationWorkflow.rejoin_focused()
    |> MingaEditor.Agent.SubagentPeekWorkflow.resume_in_workspace()
    |> HighlightSync.ensure_active_buffer_presentation(old_buffer)
    |> TaskReviewWorkflow.resume()
  end

  @spec finish_switch(EditorState.t()) :: EditorState.t()
  defp finish_switch(state) do
    state
    |> ConversationWorkflow.rejoin_focused()
    |> ModalWorkflow.dismiss_if_stale()
    |> TraditionalWorkflow.install_agent_spinner_stop()
    |> MingaEditor.Agent.SubagentPeekWorkflow.resume_in_workspace()
    |> AgentHistorySource.dismiss_if_stale()
    |> AgentChecklistSource.dismiss_if_stale()
    |> AgentDraftAttachmentSource.dismiss_if_stale()
    |> AgentRetainedOutputSource.dismiss_if_stale()
    |> maybe_restart_incoming_spinner()
  end

  @spec switch_target(EditorState.t(), Tab.id()) :: :accepted | :unchanged
  defp switch_target(
         %EditorState{shell_runtime: %Runtime{state: %TraditionalState{} = shell_state}},
         target_id
       ) do
    case TraditionalState.tab_bar(shell_state) do
      %TabBar{active_id: ^target_id} ->
        :unchanged

      %TabBar{} = tab_bar ->
        case TabBar.get(tab_bar, target_id) do
          %Tab{} -> :accepted
          nil -> :unchanged
        end

      nil ->
        :unchanged
    end
  end

  defp switch_target(%EditorState{}, _target_id), do: :unchanged

  @spec maybe_restart_incoming_spinner(EditorState.t()) :: EditorState.t()
  defp maybe_restart_incoming_spinner(
         %EditorState{shell_runtime: %Runtime{state: %TraditionalState{} = shell_state}} = state
       ) do
    agent = TraditionalState.agent(shell_state)

    if AgentState.busy?(agent) and agent.spinner_timer == nil do
      TraditionalWorkflow.install_agent_spinner_start(state)
    else
      state
    end
  end

  defp maybe_restart_incoming_spinner(%EditorState{} = state), do: state
end
