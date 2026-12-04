defmodule MingaEditor.Shell.Traditional.TaskReviewListedFilesTest do
  # The review effect opens listed files through the global buffer registry and finds the index in the global index
  # registry. Each test uses its own project root, swap directory and event bus, so tests never share an index.
  use ExUnit.Case, async: true

  alias Minga.Buffer
  alias Minga.Buffer.EditSource
  alias Minga.Buffer.Process, as: BufferProcess
  alias Minga.Events
  alias Minga.Session.ReviewIndex
  alias MingaEditor.Agent.TaskReview
  alias MingaEditor.Shell.Traditional.TaskReviewWorkflow

  @moduletag :tmp_dir
  @moduletag capture_log: true

  setup %{tmp_dir: dir} do
    root = Path.join(dir, "project")
    swap_dir = Path.join(dir, "swap")
    File.mkdir_p!(root)
    events = :"listed_files_events_#{System.unique_integer([:positive])}"
    start_supervised!({Events, name: events})
    %{root: root, swap_dir: swap_dir, events: events}
  end

  test "after a restart, a file nobody opened is in the task's review, and opening it shows its marks",
       ctx do
    unopened = Path.join(ctx.root, "unopened.ex")
    other_task = Path.join(ctx.root, "other_task.ex")
    changed_before_restart(ctx, unopened, "task")
    changed_before_restart(ctx, other_task, "another task")
    start_index(ctx)

    assert ReviewIndex.files(ctx.root) == [other_task, unopened]
    assert ReviewIndex.count(ctx.root) == 2

    assert {:ok, {:opened, review}} = TaskReviewWorkflow.run(effect(ctx, "task"))

    assert [{{buffer, _location}, ^unopened, _position, _target, _detail}] = review.pending
    assert_received {:task_review_source_opened, :tab, ^buffer}
    on_exit(fn -> stop_buffer(buffer) end)

    # The marks came back from the session store when the review opened the file.
    assert Buffer.file_path(buffer) == unopened
    assert Buffer.author_at(buffer, {0, 0}) == {:minga, "task"}
    assert {[_change], _kept, _counts} = Buffer.task_review_entries(buffer, "task")

    # The other task's file is listed for its own review, so this review closed it again.
    assert Buffer.pid_for_file(other_task) == :not_found
    refute_received {:task_review_source_opened, _tab, _other}
  end

  defp changed_before_restart(ctx, path, task) do
    File.write!(path, "before\nother\n")

    buffer =
      start_supervised!(
        {BufferProcess, file_path: path, swap_dir: ctx.swap_dir, events_registry: ctx.events},
        id: make_ref(),
        restart: :temporary
      )

    assert {:ok, _version} =
             BufferProcess.replace_byte_range_if_version(
               buffer,
               Buffer.version(buffer),
               {0, 0},
               6,
               "AFTER",
               EditSource.minga(task, "step")
             )

    assert :ok = Buffer.save(buffer)
    assert :ok = GenServer.stop(buffer)
  end

  defp start_index(ctx) do
    assert {:ok, index} =
             ReviewIndex.ensure_started(ctx.root,
               events_registry: ctx.events,
               swap_opts: [swap_dir: ctx.swap_dir]
             )

    # The index reads its records after it starts; this waits for that read.
    _ = :sys.get_state(index)

    on_exit(fn ->
      DynamicSupervisor.terminate_child(Minga.Session.ReviewIndex.Supervisor, index)
    end)
  end

  defp stop_buffer(buffer),
    do: DynamicSupervisor.terminate_child(Minga.Buffer.Supervisor, buffer)

  defp effect(ctx, task) do
    %TaskReviewWorkflow{
      tab: :tab,
      editor: self(),
      focus_origin: 1,
      target: nil,
      generation: 0,
      mount_epoch: nil,
      anchor: 1,
      anchor_buffer: self(),
      review: TaskReview.new(task, "Minga task"),
      buffers: [],
      paths: [],
      project_root: ctx.root,
      file_options: [
        history_attribution: :caller_managed,
        options_server: nil,
        events_registry: ctx.events,
        swap_dir: ctx.swap_dir
      ]
    }
  end
end
