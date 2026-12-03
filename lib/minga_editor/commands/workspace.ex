# credo:disable-for-this-file Credo.Check.Refactor.Nesting
# credo:disable-for-this-file Credo.Check.Readability.PreferImplicitTry

defmodule MingaEditor.Commands.Workspace do
  @moduledoc """
  Workspace navigation and management commands.

  All navigation commands route through `EditorState.switch_tab/2` so
  the outgoing tab's context is snapshotted and the incoming tab's
  context is restored. Never mutate `tab_bar.active_id` directly.
  """

  use MingaEditor.Commands.Provider

  alias Minga.Buffer
  alias MingaEditor.Shell.Traditional.NoticeWorkflow
  alias MingaEditor.Shell.Traditional.TaskReviewWorkflow
  alias Minga.Project.FileRef
  alias MingaEditor.Agent.DraftWorkflow
  alias MingaEditor.Commands.AgentSession
  alias MingaEditor.State, as: EditorState
  alias MingaEditor.State.Tab.File, as: TabFile
  alias MingaEditor.State.TabBar
  alias MingaEditor.State.Workspace, as: WorkspaceModel
  alias MingaEditor.State.Workspace.Agent, as: WorkspaceAgent
  alias MingaEditor.WorkspaceWorkflow

  @type state :: EditorState.t()

  @doc "Switch to the next workspace's first tab."
  @spec workspace_next(state()) :: state()
  def workspace_next(%{shell_runtime: %{state: %{tab_bar: %TabBar{} = tb}}} = state) do
    switch_via_workspace(state, TabBar.next_agent_workspace(tb))
  end

  @doc "Switch to the previous workspace's first tab."
  @spec workspace_prev(state()) :: state()
  def workspace_prev(%{shell_runtime: %{state: %{tab_bar: %TabBar{} = tb}}} = state) do
    switch_via_workspace(state, TabBar.prev_agent_workspace(tb))
  end

  @doc "Switch to the first manual workspace tab."
  @spec switch_to_manual_workspace(state()) :: state()
  def switch_to_manual_workspace(%{shell_runtime: %{state: %{tab_bar: %TabBar{} = tb}}} = state) do
    case TabBar.tabs_in_workspace(tb, 0) do
      [first | _] -> MingaEditor.TabWorkflow.switch(state, first.id)
      [] -> state
    end
  end

  @doc "Toggle between manual workspace tabs and the last agent workspace."
  @spec workspace_toggle(state()) :: state()
  def workspace_toggle(%{shell_runtime: %{state: %{tab_bar: %TabBar{} = tb}}} = state) do
    current_ws = TabBar.active_workspace_id(tb)
    target_workspace_id = if current_ws == 0, do: last_agent_id(tb), else: 0
    target_tb = TabBar.switch_to_workspace(tb, target_workspace_id)
    switch_via_workspace(state, target_tb)
  end

  @doc """
  Close the active workspace and migrate its tabs to the manual workspace.

  The manual workspace (id 0) cannot be closed.
  """
  @spec workspace_close(state()) :: state()
  def workspace_close(%{shell_runtime: %{state: %{tab_bar: %TabBar{} = tb}}} = state) do
    case DraftWorkflow.before_close(state, :active) do
      {:ok, state} -> close_workspace(state, tb)
      {:error, state} -> state
    end
  end

  @doc "Open the workspace picker."
  @spec workspace_list(state()) :: state()
  def workspace_list(state) do
    MingaEditor.PickerUI.open(state, MingaEditor.UI.Picker.WorkspaceSource)
  end

  @doc "Open a workspace picker to move the active file membership."
  @spec workspace_move_file(state()) :: state()
  def workspace_move_file(state) do
    open_workspace_target_picker(state, :move)
  end

  @doc "Open a workspace picker to copy the active file membership."
  @spec workspace_copy_file(state()) :: state()
  def workspace_copy_file(state) do
    open_workspace_target_picker(state, :copy)
  end

  @doc "Open the icon picker for the active workspace."
  @spec workspace_set_icon(state()) :: state()
  def workspace_set_icon(state) do
    MingaEditor.PickerUI.open(state, MingaEditor.UI.Picker.WorkspaceIconSource)
  end

  @doc """
  Rename the active workspace.

  GUI: the inline TextField in the group indicator handles rename
  natively (double-click or context menu). This keyboard path opens the
  prompt UI with the current name prefilled, which works in both TUI
  (minibuffer) and GUI (native prompt rendering).
  """
  @spec workspace_rename(state()) :: state()
  def workspace_rename(%{shell_runtime: %{state: %{tab_bar: %TabBar{} = tb}}} = state) do
    ws = TabBar.active_workspace(tb)
    current_name = if ws, do: ws.label, else: ""

    MingaEditor.PromptUI.open(state, MingaEditor.UI.Prompt.WorkspaceRename, default: current_name)
  end

  @doc "Jump to workspace by number (1-based, 0 = manual workspace)."
  @spec workspace_goto(state(), non_neg_integer()) :: state()
  def workspace_goto(%{shell_runtime: %{state: %{tab_bar: %TabBar{}}}} = state, 0) do
    switch_to_manual_workspace(state)
  end

  def workspace_goto(%{shell_runtime: %{state: %{tab_bar: %TabBar{} = tb}}} = state, number) do
    case Enum.at(agent_workspaces(tb), number - 1) do
      nil -> state
      %{id: id} -> switch_via_workspace(state, TabBar.switch_to_workspace(tb, id))
    end
  end

  @doc "Jump directly to a workspace by id."
  @spec workspace_goto_by_id(state(), non_neg_integer()) :: state()
  def workspace_goto_by_id(
        %{shell_runtime: %{state: %{tab_bar: %TabBar{} = tb}}} = state,
        workspace_id
      ) do
    switch_via_workspace(state, TabBar.switch_to_workspace(tb, workspace_id))
  end

  @spec open_workspace_target_picker(state(), :move | :copy) :: state()
  defp open_workspace_target_picker(
         %{shell_runtime: %{state: %{tab_bar: %TabBar{} = tb}}} = state,
         operation
       ) do
    with {:ok, file_ref} <- active_file_ref(state, tb),
         :ok <- other_workspace_available?(tb) do
      MingaEditor.PickerUI.open(state, MingaEditor.UI.Picker.WorkspaceTargetSource, %{
        operation: operation,
        source_workspace_id: TabBar.active_workspace_id(tb),
        file_ref: file_ref
      })
    else
      {:error, message} when is_binary(message) ->
        NoticeWorkflow.publish(state, message)
    end
  end

  defp open_workspace_target_picker(state, _operation),
    do: NoticeWorkflow.publish(state, "No workspace tab bar")

  @spec active_file_ref(state(), TabBar.t()) :: {:ok, FileRef.t()} | {:error, String.t()}
  defp active_file_ref(%{workspace: %{buffers: %{active: active}}} = state, %TabBar{} = tb) do
    file_tree = state.workspace.file_tree

    case TabBar.active(tb) do
      %{kind: :file, payload: %TabFile{file_ref: %FileRef{} = file_ref}} -> {:ok, file_ref}
      %{kind: :file} -> active_buffer_file_ref(active, file_tree.project_root)
      _tab -> {:error, "Move and copy file require a file tab"}
    end
  end

  @spec active_buffer_file_ref(pid() | nil, String.t() | nil) ::
          {:ok, FileRef.t()} | {:error, String.t()}
  defp active_buffer_file_ref(active, project_root) when is_pid(active) do
    case Buffer.file_path(active) do
      path when is_binary(path) -> {:ok, path_file_ref_or_buffer(project_root, path, active)}
      _path -> {:ok, FileRef.from_buffer(active)}
    end
  catch
    :exit, _ -> {:error, "No active file"}
  end

  defp active_buffer_file_ref(_active, _project_root), do: {:error, "No active file"}

  @spec path_file_ref_or_buffer(String.t() | nil, String.t(), pid()) :: FileRef.t()
  defp path_file_ref_or_buffer(project_root, path, active) when is_binary(project_root) do
    case FileRef.from_path(project_root, path) do
      {:ok, file_ref} -> file_ref
      {:error, :outside_project} -> FileRef.from_buffer(active)
    end
  end

  defp path_file_ref_or_buffer(_project_root, _path, active), do: FileRef.from_buffer(active)

  @spec other_workspace_available?(TabBar.t()) :: :ok | {:error, String.t()}
  defp other_workspace_available?(%TabBar{} = tb) do
    active_workspace_id = TabBar.active_workspace_id(tb)

    if Enum.any?(tb.workspaces, &(&1.id != active_workspace_id)) do
      :ok
    else
      {:error, "No other workspaces"}
    end
  end

  @spec close_workspace(state(), TabBar.t()) :: state()
  defp close_workspace(state, tb) do
    workspace_id = TabBar.active_workspace_id(tb)

    case TabBar.get_workspace(tb, workspace_id) do
      %WorkspaceModel{kind: :agent} = workspace ->
        close_agent_workspace(state, tb, workspace, workspace_id)

      _manual_or_missing ->
        state
    end
  end

  @spec close_agent_workspace(state(), TabBar.t(), WorkspaceModel.agent(), non_neg_integer()) ::
          state()
  defp close_agent_workspace(state, tb, workspace, workspace_id) do
    if workspace_session_alive?(workspace) and not WorkspaceModel.remote?(workspace) do
      NoticeWorkflow.publish(
        state,
        "Stop the agent session before closing this workspace"
      )
    else
      stop_workspace_session(workspace)
      remove_workspace_and_sync_agent_ui(state, tb, workspace_id)
    end
  end

  @spec remove_workspace_and_sync_agent_ui(state(), TabBar.t(), non_neg_integer()) :: state()
  defp remove_workspace_and_sync_agent_ui(state, tb, workspace_id) do
    state
    |> WorkspaceWorkflow.install_tab_bar(
      MingaEditor.State.TabBar.remove_workspace(tb, workspace_id)
    )
    |> MingaEditor.TabWorkflow.sync_active_workspace_agent_ui()
    |> EditorState.prune_buffer_identities()
  end

  @spec workspace_session_alive?(WorkspaceModel.t()) :: boolean()
  defp workspace_session_alive?(%WorkspaceModel{payload: %WorkspaceAgent{session: session}})
       when is_pid(session) do
    Process.alive?(session)
  end

  defp workspace_session_alive?(_workspace), do: false

  @spec stop_workspace_session(WorkspaceModel.t() | nil) :: :ok
  defp stop_workspace_session(%WorkspaceModel{payload: %WorkspaceAgent{session: session}})
       when is_pid(session) do
    AgentSession.stop_session_pid(session)
    :ok
  end

  defp stop_workspace_session(_workspace), do: :ok

  # Takes a TabBar with a potentially new active_id from a workspace switch.
  # Routes through EditorState.switch_tab so snapshots and restores happen properly.
  # No-op if the active tab didn't change.
  @spec switch_via_workspace(state(), TabBar.t()) :: state()
  defp switch_via_workspace(state, %TabBar{active_id: new_id}) do
    if is_nil(new_id) or new_id == state.shell_runtime.state.tab_bar.active_id do
      state
    else
      MingaEditor.TabWorkflow.switch(state, new_id)
    end
  end

  # Find the last (most recently added) agent workspace id.
  @spec last_agent_id(TabBar.t()) :: non_neg_integer()
  defp last_agent_id(%TabBar{} = tb) do
    case Enum.at(agent_workspaces(tb), -1) do
      nil -> 0
      ws -> ws.id
    end
  end

  @spec agent_workspaces(TabBar.t()) :: [MingaEditor.State.Workspace.t()]
  defp agent_workspaces(%TabBar{workspaces: workspaces}) do
    Enum.filter(workspaces, &(&1.kind == :agent))
  end

  command(:workspace_next, "Next workspace", execute: &workspace_next/1)
  command(:workspace_prev, "Previous workspace", execute: &workspace_prev/1)

  command(:workspace_next_agent, "Next agent workspace", execute: &workspace_next/1)

  command(:manual_workspace, "Switch to manual workspace", execute: &switch_to_manual_workspace/1)
  command(:workspace_toggle, "Toggle last workspace", execute: &workspace_toggle/1)
  command(:workspace_close, "Close workspace", execute: &workspace_close/1)
  command(:workspace_list, "List workspaces", execute: &workspace_list/1)

  command(:task_review, "Review task changes",
    execute: &TaskReviewWorkflow.open/1,
    requires_buffer: false
  )

  command(:task_review_keep, "Keep change", execute: &TaskReviewWorkflow.decide(&1, :keep))
  command(:task_review_reject, "Reject change", execute: &TaskReviewWorkflow.decide(&1, :reject))
  command(:task_review_diff, "Toggle inline diff", execute: &TaskReviewWorkflow.toggle_diff/1)

  command(:task_review_keep_all, "Keep all changes",
    execute: &TaskReviewWorkflow.confirm_keep_all/1
  )

  command(:task_review_next, "Next change", execute: &TaskReviewWorkflow.navigate(&1, :next))

  command(:task_review_previous, "Previous change",
    execute: &TaskReviewWorkflow.navigate(&1, :previous)
  )

  command(:task_review_jump, "Go to change", execute: &TaskReviewWorkflow.jump/1)
  command(:task_review_close, "Close review", execute: &TaskReviewWorkflow.close/1)
  command(:task_review_escape, "Dismiss review or preview", execute: &TaskReviewWorkflow.escape/1)

  command(:quickfix_next, "Next quickfix location",
    execute: &MingaEditor.QuickfixWorkflow.step(&1, :next)
  )

  command(:quickfix_previous, "Previous quickfix location",
    execute: &MingaEditor.QuickfixWorkflow.step(&1, :previous)
  )

  command(:workspace_move_file, "Move file to workspace…", execute: &workspace_move_file/1)
  command(:workspace_copy_file, "Copy file to workspace…", execute: &workspace_copy_file/1)
  command(:workspace_rename, "Rename workspace", execute: &workspace_rename/1)
  command(:workspace_set_icon, "Set workspace icon", execute: &workspace_set_icon/1)

  numbered_commands(:workspace_goto, 1..9, "Workspace",
    argument: :number,
    execute: &workspace_goto/2
  )
end
