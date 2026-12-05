defmodule MingaEditor.ResultListWorkflowTest do
  use ExUnit.Case, async: true

  alias Minga.Buffer
  alias Minga.Project.Root
  alias MingaEditor.Commands.Movement
  alias MingaEditor.Input.Router
  alias MingaEditor.Mouse
  alias MingaEditor.Mouse.Target.Text, as: TextTarget
  alias MingaEditor.Mouse.TextEvent
  alias MingaEditor.{QuickfixWorkflow, ResultList, ResultListWorkflow}
  alias MingaEditor.RenderPipeline.TestHelpers
  alias MingaEditor.Shell.Traditional.{ActMenu, ActMenuWorkflow, NoticeWorkflow}
  alias MingaEditor.UI.Picker.ProjectFileCandidate

  @moduletag :tmp_dir

  test "a drag selects result rows without visiting, but a click opens the exact row", %{
    tmp_dir: dir
  } do
    {list, paths} = files(dir, ["one.txt", "two.txt", "three.txt"])
    target = open_file(List.last(paths))
    {state, buffer} = export(list)
    dragged = result_pointer(state, buffer, [{:press, 0}, {:drag, 1}, {:release, 1}])
    assert {_, ^buffer, _, ^list} = ResultListWorkflow.focused(dragged)

    menu = dragged |> Router.dispatch(?g, 0) |> Router.dispatch(?., 0)

    assert %{title: "Selection · 2 of 3 in *file-list*"} =
             menu |> ActMenuWorkflow.current() |> ActMenu.model()

    clicked =
      dragged |> Router.dispatch(27, 0) |> result_pointer(buffer, [{:press, 2}, {:release, 2}])

    assert clicked.workspace.buffers.active == target
  end

  test "q closes only the current result pane and the shared list still accepts Enter", %{
    tmp_dir: dir
  } do
    {list, [path]} = files(dir, ["one.txt"])
    target = open_file(path)
    {state, buffer} = export(list)
    split = Movement.execute(state, :split_vertical)
    assert map_size(split.workspace.windows.map) == 2

    closed = Router.dispatch(split, ?q, 0)
    assert map_size(closed.workspace.windows.map) == 1
    assert {_, ^buffer, _, ^list} = ResultListWorkflow.focused(closed)
    assert Router.dispatch(closed, 13, 0).workspace.buffers.active == target
  end

  test "opening a result in a split leaves the list in the original pane", %{tmp_dir: dir} do
    {list, [path]} = files(dir, ["one.txt"])
    target = open_file(path)
    {state, list_buffer} = export(list)
    pane = state.workspace.windows.active
    opened = open_in_split(state)

    assert %{active: active, map: windows} = opened.workspace.windows
    assert active != pane
    assert map_size(windows) == 2
    assert windows[pane].content == {:buffer, list_buffer}
    assert windows[active].content == {:buffer, target}
  end

  test "cdo normal edits at the quickfix entry's column", %{tmp_dir: dir} do
    path = Path.join(dir, "target.txt")
    original = "zero\nneedle\nlast\n"
    File.write!(path, original)
    buffer = open_file(path)
    {state, _list} = export(location(path, original, {1, 3}, {buffer, Buffer.version(buffer)}))

    QuickfixWorkflow.each(state, "normal rX")
    assert Buffer.content(buffer) == "zero\nneeXle\nlast\n"
  end

  test "cdo does not run at an in-range location made stale by edits to the open buffer", %{
    tmp_dir: dir
  } do
    path = Path.join(dir, "target.txt")
    original = "zero\nneedle\nlast\n"
    File.write!(path, original)
    buffer = open_file(path)

    {state, list_buffer} =
      export(location(path, original, {1, 0}, {buffer, Buffer.version(buffer)}))

    :ok = Buffer.move_to(buffer, {0, 0})
    :ok = Buffer.insert_text(buffer, "inserted\n")
    refused = QuickfixWorkflow.each(state, "normal dd")

    assert refused.workspace.buffers.active == list_buffer
    assert NoticeWorkflow.message(refused) == "The quickfix location is unavailable"
    assert Buffer.pid_for_path(path) == {:ok, buffer}
    assert Buffer.content(buffer) == "inserted\nzero\nneedle\nlast\n"
  end

  test "a location removed after export neither opens a split nor leaves a hidden buffer", %{
    tmp_dir: dir
  } do
    path = Path.join(dir, "target.txt")
    original = "zero\none\nneedle\n"
    File.write!(path, original)
    {state, list_buffer} = export(location(path, original, {2, 0}, nil))
    File.write!(path, "replacement")
    assert Buffer.pid_for_path(path) == :not_found

    refused = Router.dispatch(state, 13, 0)
    assert refused.workspace.buffers.active == list_buffer
    assert Buffer.pid_for_path(path) == :not_found

    refused = open_in_split(refused)
    assert map_size(refused.workspace.windows.map) == 1
    assert refused.workspace.buffers.active == list_buffer
    assert Buffer.pid_for_path(path) == :not_found

    refused = QuickfixWorkflow.each(refused, "normal dd")
    assert NoticeWorkflow.message(refused) == "The quickfix location is unavailable"
    assert refused.workspace.buffers.active == list_buffer
    assert Buffer.pid_for_path(path) == :not_found
    assert File.read!(path) == "replacement"
  end

  test "retained Quickfix cannot reopen a deleted result or follow its replacement", %{
    tmp_dir: dir
  } do
    project = Path.join(dir, "project")
    File.mkdir!(project)
    {list, [keep, target]} = files(project, ["retry_keep.txt", "retry_only.txt"])
    retained = open_file(keep)
    outside = Path.join(dir, "outside.txt")
    File.write!(outside, "Outside the project\n")

    state =
      TestHelpers.base_state(rendering: :disabled)
      |> ResultListWorkflow.send_to_quickfix(list)
      |> MingaEditor.Shell.Traditional.QuickfixDrawerWorkflow.close()

    assert {:ok, here} = QuickfixWorkflow.step_result(state, :next)
    assert here.workspace.buffers.active == retained
    assert Buffer.pid_for_path(target) == :not_found

    File.rm!(target)
    assert {:error, missing} = QuickfixWorkflow.step_result(here, :next)
    assert missing.workspace.buffers.active == retained
    assert NoticeWorkflow.message(missing) == "The quickfix location is unavailable"
    assert Buffer.pid_for_path(target) == :not_found

    File.ln_s!(outside, target)
    assert {:ok, here} = QuickfixWorkflow.step_result(missing, :previous)
    assert {:error, replaced} = QuickfixWorkflow.step_result(here, :previous)
    assert replaced.workspace.buffers.active == retained
    assert NoticeWorkflow.message(replaced) == "The quickfix location is unavailable"

    refused = QuickfixWorkflow.each(replaced, "normal dd")
    assert refused.workspace.buffers.active == retained
    assert NoticeWorkflow.message(refused) == "The quickfix location is unavailable"
    assert Buffer.pid_for_file(outside) == :not_found
    assert File.read!(outside) == "Outside the project\n"
  end

  defp files(dir, names) do
    {:ok, root} = Root.directory(dir)

    rows =
      for name <- names do
        path = Path.join(dir, name)
        File.write!(path, name)
        {:ok, candidate} = ProjectFileCandidate.new(root, name)
        {{path, {0, 0}, {:picker_file, candidate}}, name}
      end

    list = ResultList.new(:files, "Find file", rows)
    {list, Enum.map(rows, fn {{path, _, _}, _} -> path end)}
  end

  defp location(path, bytes, position, observation) do
    observed = {:crypto.hash(:sha256, bytes), observation}
    entry = {path, position, {:captured_file, observed}}
    ResultList.new(:locations, "Search project", [{entry, path}])
  end

  defp export(list) do
    state = TestHelpers.base_state(rendering: :disabled)
    assert {state, :ok} = ResultListWorkflow.export(state, list, ResultList.content(list))
    assert {_, buffer, _, ^list} = ResultListWorkflow.focused(state)
    on_exit(fn -> DynamicSupervisor.terminate_child(Minga.Buffer.Supervisor, buffer) end)
    {state, buffer}
  end

  defp open_file(path), do: start_supervised!({Buffer, file_path: path})

  defp open_in_split(state) do
    queued = state |> Router.dispatch(?g, 0) |> Router.dispatch(?., 0) |> Router.dispatch(?v, 0)
    assert_receive {:result_list_open_next, id}
    assert {:finished, state} = ResultListWorkflow.continue_open(queued, id)
    state
  end

  defp result_pointer(state, buffer, events) do
    window = state.workspace.windows.active
    version = Buffer.version(buffer)

    Enum.reduce(events, state, fn {type, row}, current ->
      target =
        TextTarget.new(%{
          window_id: window,
          buffer: buffer,
          source_version: version,
          line: row,
          byte: 0
        })

      event =
        TextEvent.new(%{
          window_id: window,
          presentation_id: 11,
          row_index: row,
          row_id: 22 + row,
          utf16_offset: 0,
          button: :left,
          mods: 0,
          event_type: type,
          click_count: 1,
          scroll_x: 0,
          scroll_y: 0
        })

      Mouse.handle_text_event(current, event, target)
    end)
  end
end
