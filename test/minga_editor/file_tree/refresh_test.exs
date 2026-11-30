defmodule MingaEditor.FileTree.RefreshTest do
  @moduledoc "Behavior tests for the typed, coalescing file-tree refresh effect."

  use ExUnit.Case, async: true

  alias Minga.Project.FileTree
  alias Minga.Test.FileTreeRefreshScanner
  alias MingaEditor.Effect.Outcome
  alias MingaEditor.EffectScheduler
  alias MingaEditor.FileTree.Freshness
  alias MingaEditor.FileTree.Refresh
  alias MingaEditor.FileTree.Refresh.FilesystemScanner
  alias MingaEditor.State.FileTree, as: FileTreeState
  alias MingaEditor.State.OperationQueue

  import MingaEditor.RenderPipeline.TestHelpers

  @moduletag :tmp_dir
  @timeout 2_000

  test "request uses stable root identity and one bounded coalesced follow-up", %{tmp_dir: root} do
    tree = tree(root)
    request = Refresh.request(tree, Minga.Events.default_registry())

    assert request.resource == {:file_tree_root, Path.expand(root)}
    assert request.operation_id == nil
    assert request.policy.mode == :coalescing
    assert request.policy.max_queued == 1
    assert request.effect.root == Path.expand(root)
  end

  test "request and run reread the root, preserve the fallback cursor and cache, and drop old rows",
       %{
         tmp_dir: root
       } do
    cached_files = ["alpha.ex", "beta.ex", "stale.ex"]
    Enum.each(cached_files, &File.write!(Path.join(root, &1), ""))
    selection_path = Path.join(root, "stale.ex")

    tree =
      root
      |> FileTree.new()
      |> FileTree.put_cached_files(cached_files)
      |> FileTree.select(2)

    File.rm!(selection_path)

    request =
      Refresh.request(tree, Minga.Events.default_registry(), selection_path: selection_path)

    assert %FileTree{entries: nil, cursor: 2, cached_files: ^cached_files} = request.effect.tree
    assert FileTree.load_requests(request.effect.tree) == [request.effect.root]
    assert %{path: ^selection_path} = FileTree.selected_entry(tree)

    assert {:ok,
            %FileTree{
              entries: [%{name: "alpha.ex"}, %{name: "beta.ex"}],
              cursor: 1,
              cached_files: ^cached_files
            }} = Refresh.run(request.effect)
  end

  test "a requested scan reads the missing child without rereading its cached root",
       %{tmp_dir: root} do
    folder = Path.join(root, "folder")
    File.mkdir!(folder)
    File.write!(Path.join(folder, "child.ex"), "")
    tree = root |> FileTree.new() |> FileTree.toggle_expand()
    File.write!(Path.join(root, "unrequested.ex"), "")

    request = Refresh.request(tree, Minga.Events.default_registry(), reload: :requested)
    assert %FileTree{entries: nil} = request.effect.tree
    assert {:ok, scanned} = Refresh.run(request.effect)
    assert Enum.map(FileTree.visible_entries(scanned), & &1.name) == ["folder", "child.ex"]
  end

  test "request and run pass the original tree to an injected scanner", %{tmp_dir: root} do
    tree = root |> tree(["alpha.ex", "beta.ex"]) |> FileTree.select(1)
    request = request(tree, :completed, {:return, tree})

    assert request.effect.tree === tree

    assert {:ok, %FileTree{root: refreshed_root}} = Refresh.run(request.effect)
    assert refreshed_root == Path.expand(root)
    assert_receive {:file_tree_scan_started, :completed, _worker}, @timeout
  end

  test "run preserves scanner failures as domain failures", %{tmp_dir: root} do
    request = request(tree(root), :failed, {:error, :unreadable})

    assert Refresh.run(request.effect) == {:error, :unreadable}
    assert_receive {:file_tree_scan_started, :failed, _worker}, @timeout
  end

  test "filesystem scanner reports an unavailable root instead of an empty tree", %{tmp_dir: root} do
    missing_root = Path.join(root, "missing")
    request = Refresh.request(tree(missing_root), Minga.Events.default_registry())

    assert Refresh.run(request.effect) == {:error, {:root_unavailable, :enoent}}
  end

  test "filesystem scanner reuses the checked listing and clamps selection", %{tmp_dir: root} do
    File.write!(Path.join(root, "alpha.ex"), "")
    tree = root |> tree(["alpha.ex", "stale.ex"]) |> FileTree.select(1)
    expanded_root = tree.root
    late_file = Path.join(root, "late.ex")
    handler_id = {__MODULE__, make_ref()}

    # A second root listing during the walk would incorrectly see this file.
    :ok =
      :telemetry.attach(
        handler_id,
        [:minga, :file_tree, :walk, :start],
        fn
          _event, _measurements, %{root: ^expanded_root}, _ -> File.write!(late_file, "")
          _event, _measurements, _metadata, _ -> :ok
        end,
        nil
      )

    on_exit(fn -> :telemetry.detach(handler_id) end)

    assert %FileTree{cursor: 0, entries: [%{name: "alpha.ex"}]} =
             FilesystemScanner.scan(tree, nil)

    assert File.exists?(late_file)
  end

  test "filesystem scanner checks the root even when an active filter has cached matches", %{
    tmp_dir: root
  } do
    project = Path.join(root, "project")
    cached_file = Path.join(project, "lib/cached.ex")
    File.mkdir!(project)

    filtered =
      project
      |> FileTree.new()
      |> FileTree.put_cached_files(["lib/cached.ex"])
      |> FileTree.set_filter("cached")

    assert %FileTree{entries: [%{path: ^cached_file}]} = FilesystemScanner.scan(filtered, nil)

    File.rmdir!(project)
    assert [%{path: ^cached_file}] = FileTree.visible_entries(filtered)
    assert FilesystemScanner.scan(filtered, nil) == {:error, {:root_unavailable, :enoent}}
  end

  test "scheduler exposes running, queued, and exactly one coalesced follow-up", %{tmp_dir: root} do
    scheduler = start_scheduler()
    tree = tree(root)
    first = request(tree, :first, :wait)
    second = request(tree, :second, :wait)
    third = request(tree, :third, :wait)

    assert EffectScheduler.schedule(scheduler, first) == {:ok, first.id, :running}
    assert_lifecycle(first.id, :running)
    assert_receive {:file_tree_scan_started, :first, first_worker}, @timeout

    assert EffectScheduler.schedule(scheduler, second) == {:ok, second.id, :queued}
    assert_lifecycle(second.id, :queued)

    assert EffectScheduler.schedule(scheduler, third) == {:ok, third.id, :queued}
    assert_lifecycle(second.id, :stale)
    assert_lifecycle(third.id, :queued)
    assert_terminal(second.id, :stale)
    assert EffectScheduler.stats(scheduler).queued == 1

    send(first_worker, {:release_file_tree_scan, :first, {:return, tree}})
    first_outcome = receive_outcome(scheduler, first.id, :completed)
    :ok = EffectScheduler.claim(scheduler, first_outcome)
    EffectScheduler.finalize(scheduler, first_outcome)

    assert_receive {:file_tree_scan_started, :third, third_worker}, @timeout
    send(third_worker, {:release_file_tree_scan, :third, {:return, tree}})
    third_outcome = receive_outcome(scheduler, third.id, :completed)
    :ok = EffectScheduler.claim(scheduler, third_outcome)
    EffectScheduler.finalize(scheduler, third_outcome)
    assert_terminal(third.id, :completed)
  end

  test "composed workflow rejects the first completion and applies only the coalesced latest tree",
       %{
         tmp_dir: root
       } do
    scheduler = start_scheduler()
    original = tree(root)
    first_tree = tree(root, ["first.ex"])
    second_tree = tree(root, ["second.ex"])
    latest_tree = tree(root, ["latest.ex"])
    first = request(original, :first_composed, :wait)
    second = request(original, :second_composed, :wait)
    latest = request(original, :latest_composed, :wait)
    state = state_with_tree(original, scheduler)

    assert EffectScheduler.schedule(scheduler, first) == {:ok, first.id, :running}

    {state, %Outcome{value: :running}} =
      Refresh.apply(state, receive_lifecycle(first.id, :running))

    assert_receive {:file_tree_scan_started, :first_composed, first_worker}, @timeout
    state = track(state, first)
    send(first_worker, {:release_file_tree_scan, :first_composed, {:return, first_tree}})
    first_outcome = receive_outcome(scheduler, first.id, :completed)

    state = invalidate_current(state)
    assert EffectScheduler.schedule(scheduler, second) == {:ok, second.id, :queued}

    {state, %Outcome{value: {:queued, %OperationQueue{}}}} =
      Refresh.apply(state, receive_lifecycle(second.id, :queued))

    state = track(state, second)

    state = invalidate_current(state)
    assert EffectScheduler.schedule(scheduler, latest) == {:ok, latest.id, :queued}
    state = track(state, latest)

    {state, %Outcome{value: {:stale, _reason}}} =
      Refresh.apply(state, receive_lifecycle(second.id, :stale))

    {state, %Outcome{value: {:queued, %OperationQueue{}}}} =
      Refresh.apply(state, receive_lifecycle(latest.id, :queued))

    assert :ok = EffectScheduler.claim(scheduler, first_outcome)

    assert {state, %Outcome{value: {:stale, _reason}} = stale_first} =
             Refresh.apply(state, first_outcome)

    assert state |> file_tree() |> FileTreeState.tree() == original
    EffectScheduler.finalize(scheduler, stale_first)

    assert_receive {:file_tree_scan_started, :latest_composed, latest_worker}, @timeout
    send(latest_worker, {:release_file_tree_scan, :latest_composed, {:return, latest_tree}})
    latest_outcome = receive_outcome(scheduler, latest.id, :completed)
    assert :ok = EffectScheduler.claim(scheduler, latest_outcome)

    assert {state, %Outcome{value: {:completed, _result}} = accepted_latest} =
             Refresh.apply(state, latest_outcome)

    EffectScheduler.finalize(scheduler, accepted_latest)
    Process.cancel_timer(state.render.render_correlation.timer)
    assert state |> file_tree() |> FileTreeState.tree() == latest_tree
    refute state |> file_tree() |> FileTreeState.tree() == second_tree
    assert EffectScheduler.stats(scheduler).admitted == 0
    refute EffectScheduler.active?(scheduler, Refresh)
  end

  test "failed work terminalizes and leaves the root schedulable", %{tmp_dir: root} do
    scheduler = start_scheduler()
    failed = request(tree(root), :failed_work, {:error, :gone})

    assert EffectScheduler.schedule(scheduler, failed) == {:ok, failed.id, :running}
    assert_lifecycle(failed.id, :running)
    assert_receive {:file_tree_scan_started, :failed_work, _worker}, @timeout
    outcome = receive_outcome(scheduler, failed.id, :failed)
    assert outcome.value == {:failed, :gone}
    :ok = EffectScheduler.claim(scheduler, outcome)
    EffectScheduler.finalize(scheduler, outcome)
    assert_terminal(failed.id, :failed)

    retry = request(tree(root), :retry, {:return, tree(root)})
    assert EffectScheduler.schedule(scheduler, retry) == {:ok, retry.id, :running}
    assert_lifecycle(retry.id, :running)
    assert_receive {:file_tree_scan_started, :retry, _worker}, @timeout
    retry_outcome = receive_outcome(scheduler, retry.id, :completed)
    :ok = EffectScheduler.claim(scheduler, retry_outcome)
    EffectScheduler.finalize(scheduler, retry_outcome)
  end

  test "canceled work terminalizes and leaves the root schedulable", %{tmp_dir: root} do
    scheduler = start_scheduler()
    canceled = request(tree(root), :canceled, :wait)

    assert EffectScheduler.schedule(scheduler, canceled) == {:ok, canceled.id, :running}
    assert_lifecycle(canceled.id, :running)
    assert_receive {:file_tree_scan_started, :canceled, worker}, @timeout
    monitor = Process.monitor(worker)

    assert :ok = EffectScheduler.cancel(scheduler, canceled.id)
    outcome = receive_outcome(scheduler, canceled.id, :canceled)
    assert outcome.value == {:canceled, :requested}
    assert_receive {:DOWN, ^monitor, :process, ^worker, _reason}
    :ok = EffectScheduler.claim(scheduler, outcome)
    EffectScheduler.finalize(scheduler, outcome)
    assert_terminal(canceled.id, :canceled)

    retry = request(tree(root), :after_cancel, {:return, tree(root)})
    assert EffectScheduler.schedule(scheduler, retry) == {:ok, retry.id, :running}
    assert_lifecycle(retry.id, :running)
    assert_receive {:file_tree_scan_started, :after_cancel, _worker}, @timeout
  end

  defp tree(root), do: tree(root, [])

  defp tree(root, names) do
    entries =
      Enum.map(names, fn name ->
        %{
          name: name,
          path: Path.join(root, name),
          dir?: false,
          depth: 0,
          last_child?: true,
          guides: []
        }
      end)

    root |> FileTree.new() |> FileTree.put_entries(entries)
  end

  defp request(tree, label, action) do
    Refresh.request(tree, Minga.Events.default_registry(),
      scanner: FileTreeRefreshScanner,
      scanner_context: {self(), label, action},
      synchronize_watchers?: false
    )
  end

  defp start_scheduler do
    task_supervisor =
      start_supervised!(Supervisor.child_spec({Task.Supervisor, []}, id: make_ref()))

    scheduler =
      start_supervised!(
        Supervisor.child_spec(
          {EffectScheduler, task_supervisor: task_supervisor, observer: self()},
          id: make_ref()
        )
      )

    :ok = EffectScheduler.attach(scheduler, self())
    scheduler
  end

  defp state_with_tree(tree, scheduler) do
    file_tree = FileTreeState.open(%FileTreeState{}, tree, nil)

    state = base_state(backend: :tui)
    state = %{state | effect_scheduler: scheduler}

    then(state, fn state ->
      %{
        state
        | workspace:
            then(state.workspace, fn workspace ->
              MingaEditor.Session.State.set_file_tree(workspace, file_tree)
            end)
      }
    end)
  end

  defp track(state, request) do
    then(state, fn state ->
      %{
        state
        | workspace:
            then(state.workspace, fn workspace ->
              MingaEditor.Session.State.set_file_tree(
                workspace,
                FileTreeState.track_refresh_request(
                  state.workspace.file_tree,
                  request.effect.root,
                  request.id
                )
              )
            end)
      }
    end)
  end

  defp invalidate_current(state) do
    state = Freshness.request_refresh(state, 60_000)
    {:debounced, token, _attempt} = file_tree(state).refresh.phase

    then(state, fn state ->
      %{
        state
        | workspace:
            then(state.workspace, fn workspace ->
              MingaEditor.Session.State.set_file_tree(
                workspace,
                (fn file_tree ->
                   {:ready, _tree, _attempt, elapsed} =
                     FileTreeState.refresh_debounce_elapsed(file_tree, token)

                   elapsed
                 end).(state.workspace.file_tree)
              )
            end)
      }
    end)
  end

  defp file_tree(state), do: state.workspace.file_tree

  defp assert_lifecycle(request_id, status) do
    assert %Outcome{} = receive_lifecycle(request_id, status)
  end

  defp receive_lifecycle(request_id, status) do
    assert_receive {:effect_lifecycle, %Outcome{request: %{id: ^request_id}} = outcome}, @timeout
    assert outcome_status?(outcome, status)
    outcome
  end

  defp receive_outcome(scheduler, request_id, status) do
    assert_receive {:effect_result, ^scheduler, %Outcome{request: %{id: ^request_id}} = outcome},
                   @timeout

    assert outcome_status?(outcome, status)
    outcome
  end

  defp assert_terminal(request_id, status) do
    assert_receive {:effect_terminal, %Outcome{request: %{id: ^request_id}} = outcome}, @timeout
    assert outcome_status?(outcome, status)
  end

  defp outcome_status?(%Outcome{value: :running}, :running), do: true
  defp outcome_status?(%Outcome{value: {:queued, %OperationQueue{}}}, :queued), do: true

  defp outcome_status?(%Outcome{value: {status, _payload}}, status)
       when status in [:completed, :failed, :canceled, :stale],
       do: true

  defp outcome_status?(%Outcome{}, _status), do: false
end
