defmodule MingaEditor.BufferFileIdentityTest do
  use ExUnit.Case, async: true

  alias Minga.Buffer.Process, as: BufferProcess
  alias Minga.Project.FileRef
  alias MingaEditor.BufferFileIdentity
  alias MingaEditor.Session.State, as: SessionState
  alias MingaEditor.Shell.Runtime
  alias MingaEditor.Shell.Traditional.State, as: TraditionalState
  alias MingaEditor.State, as: EditorState
  alias MingaEditor.State.Buffers
  alias MingaEditor.State.FileTree
  alias MingaEditor.State.Tab
  alias MingaEditor.State.Tab.Context, as: TabContext
  alias MingaEditor.State.TabBar

  @moduletag :tmp_dir

  test "rebinds every matching tab and workspace reference to the project path", %{tmp_dir: root} do
    path = Path.join(root, "renamed.ex")
    File.write!(path, "")
    buffer = start_supervised!({BufferProcess, file_path: path})
    buffer_ref = FileRef.from_buffer(buffer)

    context = %TabContext{
      present_fields: [:buffers],
      buffers: %Buffers{active: buffer, list: [buffer]}
    }

    first =
      Tab.new_file(1, "scratch")
      |> Tab.set_file_ref(buffer_ref)
      |> Tab.set_context(context)

    tab_bar = TabBar.new(first, root)
    {tab_bar, second} = TabBar.insert(tab_bar, :file, "second snapshot")

    second =
      second
      |> Tab.set_file_ref(buffer_ref)
      |> Tab.set_context(context)

    tab_bar =
      tab_bar
      |> TabBar.accept_tab(second)
      |> TabBar.add_workspace_file(0, buffer_ref)

    state = %EditorState{
      workspace: %SessionState{
        buffers: %Buffers{active: buffer, list: [buffer]},
        file_tree: %FileTree{project_root: root}
      },
      shell_runtime: Runtime.new(Runtime.default_entry(), %TraditionalState{tab_bar: tab_bar})
    }

    rebound = BufferFileIdentity.rebind(state, buffer, path)
    rebound_tab_bar = rebound.shell_runtime.state.tab_bar
    {:ok, expected} = FileRef.from_path(root, path)

    assert Enum.all?(rebound_tab_bar.tabs, &FileRef.equal?(&1.payload.file_ref, expected))

    assert Enum.any?(
             TabBar.get_workspace(rebound_tab_bar, 0).files,
             &FileRef.equal?(&1, expected)
           )

    assert Enum.all?(tab_bar.tabs, &FileRef.equal?(&1.payload.file_ref, buffer_ref))
  end

  test "falls back to buffer identity when the path is outside the project", %{tmp_dir: dir} do
    root = Path.join(dir, "project")
    File.mkdir!(root)
    path = Path.join(dir, "outside.ex")
    File.write!(path, "")
    buffer = start_supervised!({BufferProcess, file_path: path})
    tab = Tab.new_file(1, "scratch") |> Tab.set_file_ref(FileRef.from_buffer(buffer))
    tab_bar = TabBar.new(tab, root)

    state = %EditorState{
      workspace: %SessionState{file_tree: %FileTree{project_root: root}},
      shell_runtime: Runtime.new(Runtime.default_entry(), %TraditionalState{tab_bar: tab_bar})
    }

    rebound = BufferFileIdentity.rebind(state, buffer, path)

    assert %FileRef{kind: :buffer, buffer_pid: ^buffer} =
             TabBar.active(rebound.shell_runtime.state.tab_bar).payload.file_ref
  end
end
