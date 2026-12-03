defmodule MingaEditor.UI.Picker.WorkspaceTargetSourceTest do
  use ExUnit.Case, async: true

  alias Minga.Project.FileRef
  alias MingaEditor.Session.State, as: SessionState
  alias MingaEditor.Shell.Runtime
  alias MingaEditor.State, as: EditorState
  alias MingaEditor.State.Tab
  alias MingaEditor.State.TabBar
  alias MingaEditor.State.Workspace
  alias MingaEditor.State.Workspace.Persistence, as: WorkspacePersistence
  alias MingaEditor.Shell.Traditional.State, as: ShellState
  alias MingaEditor.UI.Picker.Context
  alias MingaEditor.UI.Picker.Item
  alias MingaEditor.UI.Picker.WorkspaceTargetSource
  alias MingaEditor.UI.Theme
  alias MingaEditor.Viewport

  @moduletag :tmp_dir

  defp file_ref(root, relative_path \\ "lib/auth.ex") do
    path = Path.join(root, relative_path)
    File.mkdir_p!(Path.dirname(path))
    File.write!(path, "original")
    {:ok, ref} = FileRef.from_path(root, relative_path)
    ref
  end

  defp state_with_workspaces(root, active_workspace_id \\ 0) do
    ref = file_ref(root)

    file_tab =
      Tab.new_file(1, "auth.ex") |> Tab.set_file_ref(ref) |> Tab.set_group(active_workspace_id)

    tb = TabBar.new(file_tab, root)
    {tb, agent_a} = TabBar.add_workspace(tb, "Agent: refactor")
    {tb, agent_b} = TabBar.add_workspace(tb, "Agent: tests")

    tb =
      tb
      |> TabBar.add_workspace_file(0, ref)
      |> TabBar.add_workspace_file(agent_a.id, ref)
      |> TabBar.add_workspace_file(agent_b.id, ref)
      |> TabBar.switch_to(1)

    {%EditorState{
       frontend: %MingaEditor.State.Frontend{port_manager: self()},
       workspace: %SessionState{},
       shell_runtime: Runtime.new(Runtime.default_entry(), %ShellState{tab_bar: tb})
     }, ref, agent_a, agent_b}
  end

  defp picker_context(tab_bar, context) do
    %Context{
      buffers: %MingaEditor.State.Buffers{},
      editing: MingaEditor.VimState.new(),
      search: %MingaEditor.State.Search{},
      viewport: Viewport.new(24, 80),
      tab_bar: tab_bar,
      picker_ui: %{context: context},
      capabilities: %{},
      theme: Theme.get!(:doom_one)
    }
  end

  defp transfer_item(operation, source_id, destination_id, file_ref) do
    %Item{
      id:
        {:target,
         %{
           operation: operation,
           source_workspace_id: source_id,
           destination_workspace_id: destination_id,
           file_ref: file_ref
         }},
      label: "target"
    }
  end

  defp workspace(state, id), do: TabBar.get_workspace(state.shell_runtime.state.tab_bar, id)

  describe "candidates/1" do
    test "excludes the current workspace", %{tmp_dir: root} do
      {state, ref, _agent_a, _agent_b} = state_with_workspaces(root)
      tb = state.shell_runtime.state.tab_bar

      items =
        WorkspaceTargetSource.candidates(
          picker_context(tb, %{operation: :move, source_workspace_id: 0, file_ref: ref})
        )

      assert Enum.map(items, & &1.label) == ["Agent: refactor", "Agent: tests"]
      refute Enum.any?(items, &(&1.label == workspace(state, 0).label))
    end
  end

  describe "on_select/2 copy" do
    test "adds the file to the destination and keeps the source unchanged", %{tmp_dir: root} do
      {state, ref, agent_a, _agent_b} = state_with_workspaces(root)

      state =
        then(state, fn root ->
          shell_state =
            MingaEditor.Shell.Traditional.State.install_tab_bar(
              MingaEditor.Shell.Runtime.state(root.shell_runtime),
              TabBar.remove_workspace_file(state.shell_runtime.state.tab_bar, agent_a.id, ref)
            )

          %{
            root
            | shell_runtime:
                MingaEditor.Shell.Runtime.install_traditional_state(
                  root.shell_runtime,
                  shell_state
                )
          }
        end)

      result = WorkspaceTargetSource.on_select(transfer_item(:copy, 0, agent_a.id, ref), state)

      assert Workspace.has_file?(workspace(result, 0), ref)
      assert Workspace.has_file?(workspace(result, agent_a.id), ref)

      assert {:ok, persisted} =
               WorkspacePersistence.read(WorkspacePersistence.path_for(root, agent_a.id), root)

      assert Workspace.has_file?(persisted, ref)

      assert MingaEditor.Shell.Traditional.NoticeWorkflow.message(result) ==
               "Copied `auth.ex` to `Agent: refactor`"
    end

    test "reports duplicate destination without changing source", %{tmp_dir: root} do
      {state, ref, agent_a, _agent_b} = state_with_workspaces(root)

      result = WorkspaceTargetSource.on_select(transfer_item(:copy, 0, agent_a.id, ref), state)

      assert Workspace.has_file?(workspace(result, 0), ref)
      assert Workspace.has_file?(workspace(result, agent_a.id), ref)

      assert MingaEditor.Shell.Traditional.NoticeWorkflow.message(result) ==
               "`auth.ex` is already in `Agent: refactor`"
    end
  end

  describe "on_select/2 move" do
    test "moves from project workspace to agent workspace", %{tmp_dir: root} do
      {state, ref, agent_a, _agent_b} = state_with_workspaces(root)

      state =
        then(state, fn root ->
          shell_state =
            MingaEditor.Shell.Traditional.State.install_tab_bar(
              MingaEditor.Shell.Runtime.state(root.shell_runtime),
              TabBar.remove_workspace_file(state.shell_runtime.state.tab_bar, agent_a.id, ref)
            )

          %{
            root
            | shell_runtime:
                MingaEditor.Shell.Runtime.install_traditional_state(
                  root.shell_runtime,
                  shell_state
                )
          }
        end)

      result = WorkspaceTargetSource.on_select(transfer_item(:move, 0, agent_a.id, ref), state)

      refute Workspace.has_file?(workspace(result, 0), ref)
      assert Workspace.has_file?(workspace(result, agent_a.id), ref)

      assert MingaEditor.Shell.Traditional.NoticeWorkflow.message(result) ==
               "Moved `auth.ex` to `Agent: refactor`"
    end

    test "moves a file from its agent workspace to the project without changing the file", %{
      tmp_dir: root
    } do
      {state, ref, agent_a, _agent_b} = state_with_workspaces(root, 1)

      result = WorkspaceTargetSource.on_select(transfer_item(:move, agent_a.id, 0, ref), state)

      refute Workspace.has_file?(workspace(result, agent_a.id), ref)
      assert Workspace.has_file?(workspace(result, 0), ref)
      assert File.read!(Path.join(root, "lib/auth.ex")) == "original"
    end
  end
end
