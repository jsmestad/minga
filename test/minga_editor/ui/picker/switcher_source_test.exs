defmodule MingaEditor.UI.Picker.SwitcherSourceTest do
  @moduledoc "The `SPC ,` switcher reads its sections from live buffers: unsaved edits, and Minga's unreviewed changes under Changed, one sub-header per task."

  use ExUnit.Case, async: true

  alias Minga.Buffer.EditSource
  alias Minga.Buffer.Process, as: BufferProcess
  alias MingaEditor.State.Pins
  alias MingaEditor.UI.Picker.Context
  alias MingaEditor.UI.Picker.SwitcherSource

  @moduletag :tmp_dir

  setup %{tmp_dir: dir} do
    for name <- ~w(minga.ex mine.ex pinned.ex),
        do: File.write!(Path.join(dir, name), "alpha\nbeta\n")

    %{root: dir}
  end

  defp buffer(root, name) do
    path = Path.join(root, name)
    start_supervised!({BufferProcess, file_path: path}, id: {:buffer, name})
  end

  # Only the fields the switcher reads; there is no project service, so it lists its sections alone.
  defp context(root, buffers, tasks, pins) do
    %Context{
      buffers: nil,
      editing: nil,
      search: nil,
      viewport: nil,
      picker_ui: %{context: nil},
      capabilities: %{},
      theme: nil,
      project_root: root,
      project_server: :no_project_service,
      pins: Pins.restore(root, pins),
      open_buffers: buffers,
      tasks: tasks
    }
  end

  defp rows(ctx),
    do:
      Enum.map(SwitcherSource.candidates(ctx), &{&1.group, &1.subgroup, &1.label, &1.annotation})

  test "Minga's unreviewed changes are listed under their task with their state", %{root: root} do
    minga = buffer(root, "minga.ex")
    mine = buffer(root, "mine.ex")

    {:ok, _} =
      BufferProcess.find_and_replace(minga, "beta", "BETA", EditSource.minga("t-1", "c-1"))

    :ok = BufferProcess.insert_text(mine, "mine ")

    tasks = [%{id: "t-1", title: "Show the plan limit", state: "working"}]
    ctx = context(root, [minga, mine], tasks, [Path.join(root, "pinned.ex")])

    assert rows(ctx) == [
             {"Pinned", nil, "pinned.ex", "SPC 1"},
             {"Changed", nil, "mine.ex", "unsaved"},
             {"Changed", "Minga · Show the plan limit · working", "minga.ex",
              "1 change · unsaved"}
           ]
  end

  test "a task whose changes were all reviewed, or that has none in an open file, is not listed",
       %{
         root: root
       } do
    minga = buffer(root, "minga.ex")
    tasks = [%{id: "other-task", title: "Other", state: "done"}]

    assert rows(context(root, [minga], tasks, [])) == [{"Recent", nil, "minga.ex", nil}]
  end

  test "a switcher without a project or any section rows explains how to open a project" do
    ctx = context(nil, [], [], [])
    assert {:error, message} = SwitcherSource.async_fetch(ctx)
    assert message =~ "Open a folder or switch project."
  end
end
