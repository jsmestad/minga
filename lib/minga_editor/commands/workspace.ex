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
  alias MingaAgent.ProjectView
  alias MingaEditor.Agent.DraftWorkflow
  alias MingaEditor.Agent.EditPublication
  alias MingaEditor.Commands.AgentSession
  alias MingaEditor.State, as: EditorState
  alias MingaEditor.State.Tab.File, as: TabFile
  alias MingaEditor.State.TabBar
  alias MingaEditor.State.Workspace, as: WorkspaceModel
  alias MingaEditor.State.Workspace.Agent, as: WorkspaceAgent
  alias MingaEditor.State.WorkspaceReview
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
    workspace = TabBar.active_workspace(tb)

    if workspace_closure_requires_review?(workspace) do
      NoticeWorkflow.publish(
        state,
        workspace_close_confirmation_copy(workspace)
      )
    else
      close_active_workspace(state)
    end
  end

  @doc "Keeps the active workspace open after a draft close prompt."
  @spec workspace_close_keep(state()) :: state()
  def workspace_close_keep(state) do
    NoticeWorkflow.publish(state, "Keeping workspace open")
  end

  @doc "Shows the active workspace draft summary."
  @spec workspace_review_drafts(state()) :: state()
  def workspace_review_drafts(%{shell_runtime: %{state: %{tab_bar: %TabBar{} = tb}}} = state) do
    workspace_id = TabBar.active_workspace_id(tb)

    case TabBar.get_workspace(tb, workspace_id) do
      %WorkspaceModel{} = workspace ->
        case review_drafts_workspace(workspace) do
          {:ok, updated} ->
            state =
              WorkspaceWorkflow.install_tab_bar(
                state,
                MingaEditor.State.TabBar.accept_workspace(tb, updated)
              )

            NoticeWorkflow.publish(
              state,
              review_status_copy(updated)
            )

          {:error, reason} ->
            NoticeWorkflow.publish(
              state,
              "Workspace review transition failed: #{inspect(reason)}"
            )
        end

      nil ->
        NoticeWorkflow.publish(state, "No active workspace")
    end
  end

  @doc "Promotes reviewed workspace drafts into the project root."
  @spec workspace_promote(state()) :: state()
  def workspace_promote(state) do
    update_active_workspace_review(state, &promote_workspace/1)
  end

  @doc "Publishes the staged agent edits of the active (or only staged) agent workspace to disk."
  @spec agent_edits_publish(state()) :: state()
  def agent_edits_publish(state), do: EditPublication.publish(state, :active)

  @doc "Discards the staged agent edits of the active (or only staged) agent workspace."
  @spec agent_edits_discard(state()) :: state()
  def agent_edits_discard(state), do: EditPublication.discard(state, :active)

  @doc "Discards workspace drafts and conflicts."
  @spec workspace_discard(state()) :: state()
  def workspace_discard(state) do
    update_active_workspace_review(state, &discard_workspace/1)
  end

  @doc "Attempts to resolve conflicts after the user has chosen final content."
  @spec workspace_resolve_conflicts(state()) :: state()
  def workspace_resolve_conflicts(state) do
    update_active_workspace_review(state, &promote_workspace/1)
  end

  @doc "Discards drafts and then closes the active workspace."
  @spec workspace_discard_and_close(state()) :: state()
  def workspace_discard_and_close(%{shell_runtime: %{state: %{tab_bar: %TabBar{} = tb}}} = state) do
    case DraftWorkflow.before_close(state, :active) do
      {:ok, state} -> discard_and_close(state, tb)
      {:error, state} -> state
    end
  end

  @spec discard_and_close(state(), TabBar.t()) :: state()
  defp discard_and_close(state, tb) do
    workspace_id = TabBar.active_workspace_id(tb)

    case TabBar.get_workspace(tb, workspace_id) do
      %WorkspaceModel{} = workspace ->
        if workspace_session_alive?(workspace) do
          NoticeWorkflow.publish(
            state,
            "Stop the agent session before closing this workspace"
          )
        else
          case discard_workspace(workspace) do
            {:ok, updated} ->
              state =
                WorkspaceWorkflow.install_tab_bar(
                  state,
                  MingaEditor.State.TabBar.accept_workspace(tb, updated)
                )

              close_discarded_active_workspace(state)

            {:error, reason} ->
              NoticeWorkflow.publish(
                state,
                "Workspace review transition failed: #{inspect(reason)}"
              )
          end
        end

      nil ->
        NoticeWorkflow.publish(state, "No active workspace")
    end
  end

  @doc "Open the workspace picker."
  @spec workspace_list(state()) :: state()
  def workspace_list(state) do
    MingaEditor.PickerUI.open(state, MingaEditor.UI.Picker.WorkspaceSource)
  end

  @doc "Open the pending workspace reviews picker."
  @spec workspace_pending_reviews(state()) :: state()
  def workspace_pending_reviews(state) do
    MingaEditor.PickerUI.open(state, MingaEditor.UI.Picker.PendingReviewsSource)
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

  @spec close_active_workspace(state()) :: state()
  defp close_active_workspace(%{shell_runtime: %{state: %{tab_bar: %TabBar{} = tb}}} = state) do
    # Staged edits come from the view's diff; the review state can still read :clean.
    with {:ok, state} <- DraftWorkflow.before_close(state, :active),
         {:ok, state} <- EditPublication.before_close(state, TabBar.active_workspace_id(tb)) do
      close_workspace(state, tb)
    else
      {_refused, state} -> state
    end
  end

  @spec close_workspace(state(), TabBar.t()) :: state()
  defp close_workspace(state, tb) do
    workspace_id = TabBar.active_workspace_id(tb)

    case TabBar.get_workspace(tb, workspace_id) do
      %WorkspaceModel{payload: %WorkspaceAgent{project_view: %ProjectView{}}} = workspace ->
        close_project_view_workspace(state, tb, workspace, workspace_id)

      %WorkspaceModel{} = workspace ->
        close_standard_workspace(state, tb, workspace, workspace_id)

      nil ->
        state
    end
  end

  @spec close_project_view_workspace(state(), TabBar.t(), WorkspaceModel.t(), non_neg_integer()) ::
          state()
  defp close_project_view_workspace(state, tb, workspace, workspace_id) do
    if workspace_session_alive?(workspace) do
      NoticeWorkflow.publish(
        state,
        "Stop the agent session before closing this workspace"
      )
    else
      case project_view_changed_files(workspace) do
        {:ok, []} ->
          case MingaEditor.WorkspaceWorkflow.close_project_view(workspace) do
            :ok ->
              remove_workspace_and_sync_agent_ui(state, tb, workspace_id)

            {:error, reason} ->
              keep_workspace_open_after_close_failure(
                state,
                tb,
                workspace,
                workspace.review.changed_files,
                reason
              )
          end

        {:ok, files} ->
          keep_workspace_open_after_close_failure(
            state,
            tb,
            workspace,
            files,
            :project_view_dirty
          )

        {:error, reason} ->
          keep_workspace_open_after_close_failure(
            state,
            tb,
            workspace,
            workspace.review.changed_files,
            reason
          )
      end
    end
  end

  @spec close_standard_workspace(state(), TabBar.t(), WorkspaceModel.t(), non_neg_integer()) ::
          state()
  defp close_standard_workspace(state, tb, workspace, workspace_id) do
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

  @spec close_discarded_active_workspace(state()) :: state()
  defp close_discarded_active_workspace(
         %{shell_runtime: %{state: %{tab_bar: %TabBar{} = tb}}} = state
       ) do
    workspace_id = TabBar.active_workspace_id(tb)

    case TabBar.get_workspace(tb, workspace_id) do
      %WorkspaceModel{} = workspace ->
        if workspace_session_alive?(workspace) do
          NoticeWorkflow.publish(
            state,
            "Stop the agent session before closing this workspace"
          )
        else
          case MingaEditor.WorkspaceWorkflow.close_project_view(workspace) do
            :ok ->
              remove_workspace_and_sync_agent_ui(state, tb, workspace_id)

            {:error, reason} ->
              keep_workspace_open_after_close_failure(
                state,
                tb,
                workspace,
                workspace.review.changed_files,
                reason
              )
          end
        end

      nil ->
        state
    end
  end

  @spec workspace_session_alive?(WorkspaceModel.t()) :: boolean()
  defp workspace_session_alive?(%WorkspaceModel{payload: %WorkspaceAgent{session: session}})
       when is_pid(session) do
    Process.alive?(session)
  end

  defp workspace_session_alive?(_workspace), do: false

  @spec keep_workspace_open_after_close_failure(
          state(),
          TabBar.t(),
          WorkspaceModel.t(),
          [FileRef.t()],
          term()
        ) :: state()
  defp keep_workspace_open_after_close_failure(state, tb, workspace, files, reason) do
    review = WorkspaceReview.mark_needs_review(workspace.review, files, reason)

    updated_workspace =
      workspace
      |> WorkspaceModel.set_agent_status(:error)
      |> WorkspaceModel.set_review(review)

    state
    |> WorkspaceWorkflow.install_tab_bar(
      MingaEditor.State.TabBar.accept_workspace(tb, updated_workspace)
    )
    |> NoticeWorkflow.publish("Workspace close failed: #{inspect(reason)}")
  end

  @spec workspace_closure_requires_review?(WorkspaceModel.t() | nil) :: boolean()
  defp workspace_closure_requires_review?(%WorkspaceModel{} = workspace),
    do: WorkspaceModel.review_pending?(workspace)

  defp workspace_closure_requires_review?(nil), do: false

  @spec workspace_close_confirmation_copy(WorkspaceModel.t()) :: String.t()
  defp workspace_close_confirmation_copy(%WorkspaceModel{review: review}) do
    "Workspace has #{WorkspaceReview.draft_count(review)} draft file(s) and #{WorkspaceReview.conflict_count(review)} conflict file(s). Actions: Keep workspace, Review drafts, Discard drafts and close. Dirty buffers are separate and are not discarded here."
  end

  @spec update_active_workspace_review(
          state(),
          (WorkspaceModel.t() ->
             {:ok, WorkspaceModel.t()}
             | {:review_fork, WorkspaceModel.t(), String.t()}
             | {:error, term()})
        ) :: state()
  defp update_active_workspace_review(
         %{shell_runtime: %{state: %{tab_bar: %TabBar{} = tb}}} = state,
         fun
       )
       when is_function(fun, 1) do
    workspace_id = TabBar.active_workspace_id(tb)
    workspace = TabBar.get_workspace(tb, workspace_id)
    apply_workspace_review_update(state, tb, workspace_id, workspace, fun)
  end

  @spec apply_workspace_review_update(
          state(),
          TabBar.t(),
          non_neg_integer(),
          WorkspaceModel.t() | nil,
          (WorkspaceModel.t() ->
             {:ok, WorkspaceModel.t()}
             | {:review_fork, WorkspaceModel.t(), String.t()}
             | {:error, term()})
        ) :: state()
  defp apply_workspace_review_update(state, tb, workspace_id, %WorkspaceModel{} = workspace, fun) do
    workspace
    |> fun.()
    |> put_workspace_review_result(state, tb, workspace_id)
  end

  defp apply_workspace_review_update(state, _tb, _workspace_id, nil, _fun) do
    NoticeWorkflow.publish(state, "No active workspace")
  end

  @spec put_workspace_review_result(
          {:ok, WorkspaceModel.t()}
          | {:review_fork, WorkspaceModel.t(), String.t()}
          | {:error, term()},
          state(),
          TabBar.t(),
          non_neg_integer()
        ) :: state()
  defp put_workspace_review_result({:review_fork, updated, path}, state, tb, workspace_id) do
    {:ok, updated}
    |> put_workspace_review_result(state, tb, workspace_id)
    |> MingaEditor.Effects.AgentReview.schedule(path)
  end

  defp put_workspace_review_result({:ok, updated}, state, tb, _workspace_id) do
    WorkspaceWorkflow.install_tab_bar(
      state,
      MingaEditor.State.TabBar.accept_workspace(tb, updated)
    )
  end

  defp put_workspace_review_result({:error, reason}, state, _tb, _workspace_id) do
    NoticeWorkflow.publish(
      state,
      "Workspace review transition failed: #{inspect(reason)}"
    )
  end

  @spec review_drafts_workspace(WorkspaceModel.t()) ::
          {:ok, WorkspaceModel.t()} | {:error, term()}
  defp review_drafts_workspace(%WorkspaceModel{} = workspace),
    do: EditPublication.refresh_review(workspace)

  @spec project_view_changed_files(WorkspaceModel.t()) ::
          {:ok, [FileRef.t()]} | {:error, term()}
  defp project_view_changed_files(%WorkspaceModel{
         payload: %WorkspaceAgent{project_view: %ProjectView{} = view}
       }) do
    with {:ok, entries} <- ProjectView.diff(view) do
      {:ok, WorkspaceReview.changed_file_refs(view.project_root, entries)}
    end
  end

  defp project_view_changed_files(%WorkspaceModel{}), do: {:ok, []}

  @spec promote_workspace(WorkspaceModel.t()) :: EditPublication.promote_result()
  defp promote_workspace(%WorkspaceModel{} = workspace), do: EditPublication.promote(workspace)

  @spec discard_workspace(WorkspaceModel.t()) :: {:ok, WorkspaceModel.t()} | {:error, term()}
  defp discard_workspace(
         %WorkspaceModel{payload: %WorkspaceAgent{project_view: %ProjectView{} = view}} =
           workspace
       ) do
    with :ok <- ProjectView.discard(view) do
      WorkspaceModel.transition_review(workspace, :discard)
    end
  end

  defp discard_workspace(%WorkspaceModel{} = workspace),
    do: WorkspaceModel.transition_review(workspace, :discard)

  @spec stop_workspace_session(WorkspaceModel.t() | nil) :: :ok
  defp stop_workspace_session(%WorkspaceModel{payload: %WorkspaceAgent{session: session}})
       when is_pid(session) do
    AgentSession.stop_session_pid(session)
    :ok
  end

  defp stop_workspace_session(_workspace), do: :ok

  @spec review_status_copy(WorkspaceModel.t()) :: String.t()
  defp review_status_copy(%WorkspaceModel{review: %WorkspaceReview{} = review}) do
    base =
      "Workspace drafts: #{WorkspaceReview.draft_count(review)} draft file(s), #{WorkspaceReview.conflict_count(review)} conflict file(s). Dirty buffers are separate."

    case review.last_error do
      nil -> base
      error -> base <> " Last error: #{inspect(error)}"
    end
  end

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
  command(:workspace_close_keep, "Keep workspace", execute: &workspace_close_keep/1)

  command(:workspace_review_drafts, "Review workspace drafts",
    execute: &workspace_review_drafts/1
  )

  command(:workspace_promote, "Promote workspace drafts", execute: &workspace_promote/1)
  command(:workspace_discard, "Discard workspace drafts", execute: &workspace_discard/1)

  command(:agent_edits_publish, "Publish agent edits to disk", execute: &agent_edits_publish/1)

  command(:agent_edits_discard, "Discard unpublished agent edits",
    execute: &agent_edits_discard/1
  )

  command(:agent_edits_decide, "Publish or discard agent edits",
    requires_buffer: false,
    execute: &MingaEditor.PickerUI.open(&1, MingaEditor.UI.Picker.EditPublicationSource)
  )

  command(:workspace_resolve_conflicts, "Resolve workspace conflicts",
    execute: &workspace_resolve_conflicts/1
  )

  command(:workspace_discard_and_close, "Discard drafts and close workspace",
    execute: &workspace_discard_and_close/1
  )

  command(:workspace_list, "List workspaces", execute: &workspace_list/1)
  command(:workspace_pending_reviews, "Pending reviews", execute: &workspace_pending_reviews/1)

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
