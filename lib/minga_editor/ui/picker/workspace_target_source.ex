defmodule MingaEditor.UI.Picker.WorkspaceTargetSource do
  @moduledoc """
  Picker source for moving or copying the active file membership to another workspace.

  The target list is snapshotted when the picker opens. The current workspace is excluded from target candidates.
  """

  @behaviour MingaEditor.UI.Picker.Source

  alias Minga.Project.FileRef
  alias MingaEditor.Shell.Traditional.NoticeWorkflow
  alias MingaEditor.State.TabBar
  alias MingaEditor.State.Workspace
  alias MingaEditor.UI.Picker.Context
  alias MingaEditor.UI.Picker.Item
  alias MingaEditor.WorkspaceWorkflow

  @type operation :: :move | :copy
  @type target_context :: %{
          operation: operation(),
          source_workspace_id: non_neg_integer(),
          file_ref: FileRef.t()
        }

  @impl true
  @spec title() :: String.t()
  def title, do: "Select workspace"

  @impl true
  @spec candidates(Context.t()) :: [Item.t()]
  def candidates(%Context{tab_bar: %TabBar{} = tab_bar, picker_ui: %{context: context}}) do
    operation = Map.fetch!(context, :operation)
    source_workspace_id = Map.fetch!(context, :source_workspace_id)
    file_ref = Map.fetch!(context, :file_ref)

    tab_bar.workspaces
    |> Enum.reject(&(&1.id == source_workspace_id))
    |> Enum.map(&target_item(&1, operation, source_workspace_id, file_ref))
  end

  def candidates(_context), do: []

  @impl true
  @spec on_select(Item.t(), term()) :: term()
  def on_select(%Item{id: {:target, context}}, state) do
    apply_transfer(context, state)
  end

  def on_select(_item, state), do: state

  @spec target_item(Workspace.t(), operation(), non_neg_integer(), FileRef.t()) :: Item.t()
  defp target_item(
         %Workspace{} = workspace,
         operation,
         source_workspace_id,
         %FileRef{} = file_ref
       ) do
    %Item{
      id:
        {:target,
         %{
           operation: operation,
           source_workspace_id: source_workspace_id,
           destination_workspace_id: workspace.id,
           file_ref: file_ref
         }},
      label: workspace.label,
      description: target_description(workspace),
      annotation: target_annotation(workspace),
      icon_color: workspace.color
    }
  end

  @spec target_description(Workspace.t()) :: String.t()
  defp target_description(%Workspace{kind: :manual, files: files}),
    do: "Project workspace • #{Enum.count(files)} file(s)"

  defp target_description(%Workspace{kind: :agent, files: files}),
    do: "Agent workspace • #{Enum.count(files)} file(s)"

  @spec target_annotation(Workspace.t()) :: String.t()
  defp target_annotation(%Workspace{kind: :manual}), do: "project"
  defp target_annotation(%Workspace{kind: :agent}), do: "agent"

  @spec apply_transfer(map(), term()) :: term()
  defp apply_transfer(%{operation: :copy} = context, state), do: do_copy(context, state)

  defp apply_transfer(%{operation: :move} = context, state), do: do_move(context, state)

  @spec do_copy(map(), term()) :: term()
  defp do_copy(context, state) do
    case fetch_transfer_workspaces(state, context) do
      {:ok, tab_bar, _source, destination} ->
        copy_to_destination(context, state, tab_bar, destination)

      {:error, message} ->
        NoticeWorkflow.publish(state, message)
    end
  end

  @spec copy_to_destination(map(), term(), TabBar.t(), Workspace.t()) :: term()
  defp copy_to_destination(context, state, tab_bar, destination) do
    file_ref = Map.fetch!(context, :file_ref)

    if Workspace.has_file?(destination, file_ref) do
      NoticeWorkflow.publish(
        state,
        "`#{FileRef.display_label(file_ref)}` is already in `#{destination.label}`"
      )
    else
      tab_bar =
        TabBar.add_workspace_file(tab_bar, destination.id, file_ref)

      state
      |> WorkspaceWorkflow.install_tab_bar(tab_bar)
      |> NoticeWorkflow.publish(
        "Copied `#{FileRef.display_label(file_ref)}` to `#{destination.label}`"
      )
    end
  end

  @spec do_move(map(), term()) :: term()
  defp do_move(context, state) do
    case fetch_transfer_workspaces(state, context) do
      {:ok, tab_bar, source, destination} ->
        file_ref = Map.fetch!(context, :file_ref)
        source = Workspace.remove_file(source, file_ref)

        tab_bar =
          tab_bar
          |> TabBar.accept_workspace(source)
          |> TabBar.add_workspace_file(destination.id, file_ref)

        state
        |> WorkspaceWorkflow.install_tab_bar(tab_bar)
        |> NoticeWorkflow.publish(
          "Moved `#{FileRef.display_label(file_ref)}` to `#{destination.label}`"
        )

      {:error, message} ->
        NoticeWorkflow.publish(state, message)
    end
  end

  @spec fetch_transfer_workspaces(term(), map()) ::
          {:ok, TabBar.t(), Workspace.t(), Workspace.t()} | {:error, String.t()}
  defp fetch_transfer_workspaces(
         %{shell_runtime: %{state: %{tab_bar: %TabBar{} = tab_bar}}},
         context
       ) do
    source_id = Map.fetch!(context, :source_workspace_id)
    destination_id = Map.fetch!(context, :destination_workspace_id)

    case {TabBar.get_workspace(tab_bar, source_id), TabBar.get_workspace(tab_bar, destination_id)} do
      {%Workspace{} = source, %Workspace{} = destination} -> {:ok, tab_bar, source, destination}
      {nil, _destination} -> {:error, "Source workspace no longer exists"}
      {_source, nil} -> {:error, "Destination workspace no longer exists"}
    end
  end

  defp fetch_transfer_workspaces(_state, _context), do: {:error, "No workspace tab bar"}
end
