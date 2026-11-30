defmodule MingaEditor.FileTree.FreshnessTest do
  @moduledoc "Behavior tests for file-tree refresh workflow coordination."

  use ExUnit.Case, async: true

  alias Minga.Events
  alias Minga.Git.Repo
  alias Minga.Git.StatusEntry
  alias Minga.Git.Stub, as: GitStub
  alias Minga.Project.FileTree
  alias Minga.Project.FileTree.BufferSync
  alias Minga.Test.FileTreeRefreshScanner
  alias Minga.Test.FileTreeWatcherBackend
  alias MingaEditor.Effect.Outcome
  alias MingaEditor.EffectScheduler
  alias MingaEditor.FileTree.Freshness
  alias MingaEditor.FileTree.Refresh
  alias MingaEditor.FileTree.WatcherSync
  alias MingaEditor.State.FileTree, as: FileTreeState
  alias MingaEditor.State.Frontend

  import MingaEditor.RenderPipeline.TestHelpers

  @moduletag :tmp_dir
  @timeout 1_000

  test "cache refresh starts a Git.Repo owner when no cache exists yet", %{tmp_dir: dir} do
    events_registry = start_events_registry()
    entry = %StatusEntry{path: "lib/foo.ex", status: :modified, staged: false}
    GitStub.set_root(dir, dir)
    GitStub.set_status(dir, [entry])

    on_exit(fn ->
      GitStub.clear(dir)
      stop_repo(dir)
    end)

    tree = FileTree.new(dir)

    assert %FileTree{} = Refresh.with_cached_git_status(tree, events_registry)
    assert repo = Repo.lookup(dir)

    Repo.await_refresh(repo)
    assert Repo.status(repo) == [entry]
  end

  describe "apply_topology/3" do
    test "collapsing a folder installs the new rows at once and scans nothing", %{tmp_dir: root} do
      lib = Path.join(root, "lib")
      File.mkdir_p!(lib)
      File.write!(Path.join(lib, "a.ex"), "")
      scheduler = start_scheduler()
      loaded = root |> FileTree.new() |> FileTree.toggle_expand() |> FileTree.load_listings()
      state = state_with_resident_tree(loaded, scheduler)

      collapsed = Freshness.apply_topology(state, FileTree.toggle_expand(loaded))

      assert FileTreeState.status(file_tree(collapsed)) == :ready
      assert names(ft_tree(collapsed)) == ["lib"]
      assert file_tree(collapsed).refresh.phase == {:idle, 0}
      refute EffectScheduler.active?(scheduler, Refresh)
    end

    test "opening an unread folder keeps the known rows visible and reads only that folder", %{
      tmp_dir: root
    } do
      lib = Path.join(root, "lib")
      File.mkdir_p!(lib)
      File.write!(Path.join(lib, "a.ex"), "")
      scheduler = start_scheduler()
      base = root |> FileTree.new() |> FileTree.ensure_entries()
      # The root listing is resident, so the scan must not read it again.
      File.write!(Path.join(root, "late.ex"), "")
      state = state_with_resident_tree(base, scheduler)

      opened = Freshness.apply_topology(state, FileTree.toggle_expand(base))

      assert FileTreeState.status(file_tree(opened)) == :ready
      assert names(ft_tree(opened)) == ["lib"]
      assert MapSet.member?(ft_tree(opened).expanded, Path.expand(lib))

      loaded = apply_current_scan(opened, scheduler)

      assert FileTreeState.status(file_tree(loaded)) == :ready
      assert names(ft_tree(loaded)) == ["lib", "a.ex"]
    end

    test "revealing a file created in an open, cached folder rereads that folder and selects it",
         %{tmp_dir: root} do
      lib = Path.join(root, "lib")
      File.mkdir_p!(lib)
      File.write!(Path.join(lib, "a.ex"), "")
      scheduler = start_scheduler()
      loaded = root |> FileTree.new() |> FileTree.toggle_expand() |> FileTree.load_listings()
      created = Path.join(lib, "b.ex") |> Path.expand()
      File.write!(created, "")

      state = state_with_resident_tree(loaded, scheduler)
      pending = FileTree.prepare_reveal(loaded, created)
      revealing = Freshness.apply_topology(state, pending, selection_path: created)

      assert names(ft_tree(revealing)) == ["lib", "a.ex"]

      revealed = apply_current_scan(revealing, scheduler)

      assert names(ft_tree(revealed)) == ["lib", "a.ex", "b.ex"]
      assert FileTree.selected_entry(ft_tree(revealed)).path == created
    end

    test "a folder collapsed while its listing loads stays collapsed when the listing lands", %{
      tmp_dir: root
    } do
      lib = Path.join(root, "lib")
      File.mkdir_p!(lib)
      File.write!(Path.join(lib, "a.ex"), "")
      scheduler = start_scheduler()
      base = root |> FileTree.new() |> FileTree.ensure_entries()

      opened =
        base
        |> state_with_resident_tree(scheduler)
        |> Freshness.apply_topology(FileTree.toggle_expand(base))

      collapsed = Freshness.apply_topology(opened, FileTree.toggle_expand(ft_tree(opened)))
      landed = apply_current_scan(collapsed, scheduler)

      assert names(ft_tree(landed)) == ["lib"]

      # The listing that landed is cached, so opening the folder again shows it at once.
      reopened = Freshness.apply_topology(landed, FileTree.toggle_expand(ft_tree(landed)))
      assert names(ft_tree(reopened)) == ["lib", "a.ex"]
    end
  end

  test "only the current debounce timer admits a typed scheduler request", %{tmp_dir: root} do
    scheduler = start_scheduler()
    state = state_with_tree(root, scheduler)
    state = Freshness.request_refresh(state, 60_000)
    {:debounced, timer_token, 0} = file_tree(state).refresh.phase

    stale_state = Freshness.begin_refresh(state, make_ref())
    assert stale_state == state
    assert EffectScheduler.stats(scheduler).admitted == 0

    scheduled_state = Freshness.begin_refresh(state, timer_token)
    assert {:admitted, admitted_root, current} = file_tree(scheduled_state).refresh.phase
    assert is_reference(current.token)
    assert admitted_root == Path.expand(root)
    assert EffectScheduler.active?(scheduler, Refresh)
  end

  test "scheduler pressure preserves one pending intent and retries admission", %{tmp_dir: root} do
    blocker_root = Path.join(root, "blocker")
    File.mkdir_p!(blocker_root)
    scheduler = start_scheduler(max_admitted: 1)

    blocker =
      Refresh.request(tree(blocker_root, []), Minga.Events.default_registry(),
        scanner: FileTreeRefreshScanner,
        scanner_context: {self(), :blocker, :wait}
      )

    assert EffectScheduler.schedule(scheduler, blocker) == {:ok, blocker.id, :running}
    assert EffectScheduler.stats(scheduler).admitted == 1

    old_request = Refresh.request(tree(root, []), Minga.Events.default_registry())

    state =
      root
      |> state_with_tree(scheduler)
      |> track(old_request)
      |> Freshness.request_refresh(60_000)

    {:debounced, timer_token, 0} = file_tree(state).refresh.phase
    retrying = Freshness.begin_refresh(state, timer_token)
    {:debounced, retry_token, 1} = file_tree(retrying).refresh.phase

    assert retry_token != timer_token
    assert EffectScheduler.stats(scheduler).admitted == 1

    assert :ok = EffectScheduler.cancel(scheduler, blocker.id)

    assert_receive {:effect_result, ^scheduler,
                    %Outcome{request: %{id: blocker_id}, value: {:canceled, _reason}} =
                      blocker_outcome}

    assert blocker_id == blocker.id
    assert :ok = EffectScheduler.claim(scheduler, blocker_outcome)
    EffectScheduler.finalize(scheduler, blocker_outcome)

    assert_receive {:file_tree_refresh_timer, ^retry_token}
    admitted = Freshness.begin_refresh(retrying, retry_token)

    {:admitted, _root, %{token: admitted_token}} = file_tree(admitted).refresh.phase
    assert is_reference(admitted_token)

    assert EffectScheduler.active?(scheduler, Refresh)
  end

  test "clear filter invalidates pending refresh before scheduling the unfiltered scan", %{
    tmp_dir: root
  } do
    scheduler = start_scheduler()

    state =
      root
      |> state_with_tree(scheduler)
      |> Freshness.request_refresh(60_000)

    {:debounced, old_timer, 0} = file_tree(state).refresh.phase

    cleared =
      Freshness.clear_filter(state, :dismiss,
        scanner: FileTreeRefreshScanner,
        scanner_context: {self(), :clear_filter, :wait}
      )

    assert is_reference(refresh_request_token(file_tree(cleared)))
    assert Freshness.begin_refresh(cleared, old_timer) == cleared
  end

  test "accepted completion updates owner, syncs the buffer, then requests rendering", %{
    tmp_dir: root
  } do
    original = tree(root, [])
    buffer = BufferSync.start_buffer(original)

    state = state_with_tree(root, nil, buffer)
    %Frontend{} = frontend = state.frontend
    state = %{state | frontend: %Frontend{frontend | backend: :tui}}
    request = Refresh.request(original, state.extension_surfaces.events_registry)
    tracked = track(state, request)
    refreshed = tree(root, [entry(root, "fresh.ex")])

    assert {accepted, %Outcome{value: {:completed, _result}}} =
             Refresh.apply(tracked, Outcome.completed(request, refreshed))

    assert ft_tree(accepted) == refreshed
    assert Minga.Buffer.content(buffer) =~ "fresh.ex"
    assert is_reference(accepted.render.render_correlation.timer)
    Process.cancel_timer(accepted.render.render_correlation.timer)
  end

  test "current failures publish an error and render without rewriting the backing buffer", %{
    tmp_dir: root
  } do
    buffer = BufferSync.start_buffer(tree(root, [entry(root, "previously-rendered.ex")]))
    state = tui_state_with_tree(root, nil, buffer)
    request = Refresh.request(ft_tree(state), state.extension_surfaces.events_registry)
    tracked = track(state, request)

    assert {failed, %Outcome{value: {:failed, _reason}}} =
             Refresh.apply(tracked, Outcome.failed(request, :unreadable))

    assert {:error, reason} = FileTreeState.status(file_tree(failed))
    assert reason =~ "unreadable"
    assert Minga.Buffer.content(buffer) =~ "previously-rendered.ex"
    assert file_tree(failed).refresh.phase == {:idle, 0}
    assert is_reference(failed.render.render_correlation.timer)
    Process.cancel_timer(failed.render.render_correlation.timer)
  end

  test "canceled outcomes clear current correlation without requesting rendering", %{
    tmp_dir: root
  } do
    state = state_with_tree(root)
    request = Refresh.request(ft_tree(state), state.extension_surfaces.events_registry)
    tracked = track(state, request)

    assert {canceled, %Outcome{value: {:canceled, _reason}}} =
             Refresh.apply(tracked, Outcome.canceled(request, :requested))

    assert canceled.render.render_correlation.timer == nil
    assert file_tree(canceled).refresh.phase == {:idle, 0}
  end

  test "closed and rerooted completions are stale and never request rendering", %{tmp_dir: root} do
    old_root = Path.join(root, "old")
    new_root = Path.join(root, "new")
    request = Refresh.request(tree(old_root, []), Minga.Events.default_registry())
    refreshed = tree(old_root, [entry(old_root, "old.ex")])

    closed = state_with_tree(old_root) |> track(request) |> close_tree()

    assert {closed_state, %Outcome{value: {:stale, :stale}}} =
             Refresh.apply(closed, Outcome.completed(request, refreshed))

    assert ft_tree(closed_state) == nil
    assert closed_state.render.render_correlation.timer == nil

    rerooted =
      old_root
      |> state_with_tree()
      |> track(request)
      |> then(fn state ->
        file_tree = state |> file_tree() |> FileTreeState.replace_tree(tree(new_root, []))

        then(state, fn state ->
          %{
            state
            | workspace:
                then(state.workspace, fn workspace ->
                  MingaEditor.Session.State.set_file_tree(workspace, file_tree)
                end)
          }
        end)
      end)

    assert {rerooted_state, %Outcome{value: {:stale, :stale}}} =
             Refresh.apply(rerooted, Outcome.completed(request, refreshed))

    assert ft_tree(rerooted_state).root == Path.expand(new_root)
    assert rerooted_state.render.render_correlation.timer == nil
  end

  test "a rejected filter keeps its error when the superseded scan finishes", %{tmp_dir: root} do
    scheduler = start_scheduler(max_admitted: 1)
    state = tui_state_with_tree(root, scheduler)

    loading =
      Freshness.apply_topology(state, FileTree.new(root),
        scanner: FileTreeRefreshScanner,
        scanner_context: {self(), :superseded, :wait},
        synchronize_watchers?: false
      )

    request_id = refresh_request_token(file_tree(loading))
    assert_receive {:file_tree_scan_started, :superseded, worker}, @timeout

    rejected = Freshness.update_filter(loading, "needle")
    assert {:error, _reason} = FileTreeState.status(file_tree(rejected))
    assert ft_tree(rejected).filter == "needle"

    old_result = tree(root, [entry(root, "old")])
    send(worker, {:release_file_tree_scan, :superseded, {:return, old_result}})
    outcome = receive_outcome(scheduler, request_id, :completed)
    :ok = EffectScheduler.claim(scheduler, outcome)
    {after_scan, applied} = Refresh.apply(rejected, outcome)
    EffectScheduler.finalize(scheduler, applied)

    assert {:error, reason} = FileTreeState.status(file_tree(rejected))
    assert FileTreeState.status(file_tree(after_scan)) == {:error, reason}
    assert FileTree.visible_entries(ft_tree(after_scan)) == []
    assert ft_tree(after_scan).filter == "needle"
  end

  test "project-root replacement immediately publishes loading before its scan finishes", %{
    tmp_dir: root
  } do
    old_root = Path.join(root, "old")
    new_root = Path.join(root, "new")
    Enum.each([old_root, new_root], &File.mkdir_p!/1)
    scheduler = start_scheduler()
    state = tui_state_with_tree(old_root, scheduler)

    loading =
      Freshness.update_project_root(state, new_root,
        scanner: FileTreeRefreshScanner,
        scanner_context: {self(), :project_root, :wait},
        synchronize_watchers?: false
      )

    request_id = refresh_request_token(file_tree(loading))
    assert ft_tree(loading).root == Path.expand(new_root)
    assert ft_tree(loading).entries == []
    assert FileTreeState.status(file_tree(loading)) == :loading
    assert is_reference(request_id)
    assert_receive {:file_tree_scan_started, :project_root, worker}, @timeout

    result = tree(new_root, [entry(new_root, "new.ex")])
    send(worker, {:release_file_tree_scan, :project_root, {:return, result}})
    outcome = receive_outcome(scheduler, request_id, :completed)
    assert :ok = EffectScheduler.claim(scheduler, outcome)

    assert {loaded, %Outcome{value: {:completed, _result}} = applied} =
             Refresh.apply(loading, outcome)

    EffectScheduler.finalize(scheduler, applied)

    assert ft_tree(loaded) == result
    Process.cancel_timer(loaded.render.render_correlation.timer)
  end

  test "rerooted project results are stale and only the exact latest root installs", %{
    tmp_dir: root
  } do
    old_root = Path.join(root, "old")
    first_root = Path.join(root, "first")
    latest_root = Path.join(root, "latest")
    Enum.each([old_root, first_root, latest_root], &File.mkdir_p!/1)
    scheduler = start_scheduler()
    state = tui_state_with_tree(old_root, scheduler)

    first_state =
      Freshness.update_project_root(state, first_root,
        scanner: FileTreeRefreshScanner,
        scanner_context: {self(), :first_root, :wait},
        synchronize_watchers?: false
      )

    first_id = refresh_request_token(file_tree(first_state))
    assert_receive {:file_tree_scan_started, :first_root, first_worker}, @timeout

    latest_state =
      Freshness.update_project_root(first_state, latest_root,
        scanner: FileTreeRefreshScanner,
        scanner_context: {self(), :latest_root, :wait},
        synchronize_watchers?: false
      )

    latest_id = refresh_request_token(file_tree(latest_state))
    assert latest_id != first_id
    assert_receive {:file_tree_scan_started, :latest_root, latest_worker}, @timeout

    first_result = tree(first_root, [entry(first_root, "first.ex")])
    send(first_worker, {:release_file_tree_scan, :first_root, {:return, first_result}})
    first_outcome = receive_outcome(scheduler, first_id, :completed)
    assert :ok = EffectScheduler.claim(scheduler, first_outcome)

    assert {latest_state, %Outcome{value: {:stale, :stale}} = stale} =
             Refresh.apply(latest_state, first_outcome)

    EffectScheduler.finalize(scheduler, stale)

    latest_result = tree(latest_root, [entry(latest_root, "latest.ex")])
    send(latest_worker, {:release_file_tree_scan, :latest_root, {:return, latest_result}})
    latest_outcome = receive_outcome(scheduler, latest_id, :completed)
    assert :ok = EffectScheduler.claim(scheduler, latest_outcome)

    assert {loaded, %Outcome{value: {:completed, _result}} = applied} =
             Refresh.apply(latest_state, latest_outcome)

    EffectScheduler.finalize(scheduler, applied)
    assert ft_tree(loaded) == latest_result
    Process.cancel_timer(loaded.render.render_correlation.timer)
  end

  test "arbitrary project-root failure installs the requested root error and a later scan recovers",
       %{
         tmp_dir: root
       } do
    old_root = Path.join(root, "old")
    failed_root = Path.join(root, "failed")
    recovered_root = Path.join(root, "recovered")
    Enum.each([old_root, recovered_root], &File.mkdir_p!/1)
    scheduler = start_scheduler()
    buffer = BufferSync.start_buffer(tree(old_root, [entry(old_root, "old.ex")]))
    state = tui_state_with_tree(old_root, scheduler, buffer)

    failing =
      Freshness.update_project_root(state, failed_root,
        scanner: FileTreeRefreshScanner,
        scanner_context: {self(), :failed_root, {:error, {:invalid_refresh_result, :bad}}},
        watcher_backend: FileTreeWatcherBackend,
        watcher_context: {self(), :failed_cleanup, :immediate}
      )

    failed_id = refresh_request_token(file_tree(failing))
    assert_receive {:file_tree_scan_started, :failed_root, _worker}, @timeout
    failed_outcome = receive_outcome(scheduler, failed_id, :failed)
    assert :ok = EffectScheduler.claim(scheduler, failed_outcome)
    assert Minga.Buffer.content(buffer) =~ "old.ex"

    assert {failed, %Outcome{value: {:failed, _reason}} = finalized_failure} =
             Refresh.apply(failing, failed_outcome)

    EffectScheduler.finalize(scheduler, finalized_failure)
    assert ft_tree(failed).root == Path.expand(failed_root)
    assert {:error, reason} = FileTreeState.status(file_tree(failed))
    assert reason != ""
    assert Minga.Buffer.content(buffer) == ""
    Process.cancel_timer(failed.render.render_correlation.timer)

    watcher_id = watcher_request_token(file_tree(failed))

    assert_receive {:file_tree_watcher_call, :failed_cleanup, :unwatch, first_root, worker},
                   @timeout

    assert_receive {:file_tree_watcher_call, :failed_cleanup, :unwatch, second_root, ^worker},
                   @timeout

    assert MapSet.new([first_root, second_root]) ==
             MapSet.new([Path.expand(old_root), Path.expand(failed_root)])

    cleanup_outcome = receive_outcome(scheduler, watcher_id, :completed)
    assert :ok = EffectScheduler.claim(scheduler, cleanup_outcome)

    assert {failed, %Outcome{value: {:completed, _result}} = finalized_cleanup} =
             WatcherSync.apply(failed, cleanup_outcome)

    EffectScheduler.finalize(scheduler, finalized_cleanup)
    assert file_tree(failed).watchers.candidates == MapSet.new()

    recovered_result = tree(recovered_root, [entry(recovered_root, "ok.ex")])

    recovering =
      Freshness.update_project_root(failed, recovered_root,
        scanner: FileTreeRefreshScanner,
        scanner_context: {self(), :recovered_root, {:return, recovered_result}},
        synchronize_watchers?: false
      )

    recovered_id = refresh_request_token(file_tree(recovering))
    assert_receive {:file_tree_scan_started, :recovered_root, _worker}, @timeout
    recovered_outcome = receive_outcome(scheduler, recovered_id, :completed)
    assert :ok = EffectScheduler.claim(scheduler, recovered_outcome)

    assert {recovered, %Outcome{value: {:completed, _result}} = finalized_recovery} =
             Refresh.apply(recovering, recovered_outcome)

    EffectScheduler.finalize(scheduler, finalized_recovery)
    assert ft_tree(recovered) == recovered_result
    assert FileTreeState.status(file_tree(recovered)) == :ready
    Process.cancel_timer(recovered.render.render_correlation.timer)
  end

  test "git metadata updates preserve an unavailable-root error", %{tmp_dir: root} do
    state = state_with_tree(root)
    file_tree = state |> file_tree() |> FileTreeState.refresh_failed(:enoent)

    state =
      then(state, fn state ->
        %{
          state
          | workspace:
              then(state.workspace, fn workspace ->
                MingaEditor.Session.State.set_file_tree(workspace, file_tree)
              end)
        }
      end)

    event = %Events.GitStatusEvent{
      git_root: root,
      entries: [],
      branch: nil,
      ahead: 0,
      behind: 0
    }

    from_event = Freshness.refresh_git_status(state, event)
    assert {:error, _reason} = FileTreeState.status(file_tree(from_event))

    from_cache = Freshness.refresh_git_status_from_cache(from_event)
    assert {:error, _reason} = FileTreeState.status(file_tree(from_cache))
  end

  test "current root failures preserve the tree and expose an error state", %{tmp_dir: root} do
    state = state_with_tree(root)
    %Frontend{} = frontend = state.frontend
    state = %{state | frontend: %Frontend{frontend | backend: :tui}}
    request = Refresh.request(ft_tree(state), state.extension_surfaces.events_registry)
    tracked = track(state, request)

    assert {failed, %Outcome{value: {:failed, _reason}}} =
             Refresh.apply(tracked, Outcome.failed(request, {:root_unavailable, :enoent}))

    assert ft_tree(failed).root == Path.expand(root)
    assert {:error, reason} = FileTreeState.status(file_tree(failed))
    assert reason != ""
    assert file_tree(failed).refresh.phase == {:idle, 0}
    assert is_reference(failed.render.render_correlation.timer)
    Process.cancel_timer(failed.render.render_correlation.timer)
  end

  test "opening a missing directory delivers a listing error rather than an empty tree", %{
    tmp_dir: root
  } do
    missing = Path.join(root, "missing")
    scheduler = start_scheduler()
    state = tui_state_with_tree(missing, scheduler)
    loading = Freshness.open(state, FileTree.new(missing))

    outcome = receive_outcome(scheduler, refresh_request_token(file_tree(loading)), :failed)
    assert outcome.value == {:failed, {:root_unavailable, :enoent}}
    :ok = EffectScheduler.claim(scheduler, outcome)
    {failed, applied} = Refresh.apply(loading, outcome)
    EffectScheduler.finalize(scheduler, applied)

    assert ft_tree(failed).root == missing
    reason = to_string(:file.format_error(:enoent))
    assert FileTreeState.status(file_tree(failed)) == {:error, reason}
  end

  defp tui_state_with_tree(root, scheduler, buffer \\ nil) do
    state = state_with_tree(root, scheduler, buffer)
    %Frontend{} = frontend = state.frontend
    %{state | frontend: %Frontend{frontend | backend: :tui}}
  end

  defp state_with_tree(root, scheduler \\ nil, buffer \\ nil) do
    file_tree = FileTreeState.open(%FileTreeState{}, tree(root, []), buffer)

    state =
      then(base_state(), fn state ->
        %{
          state
          | workspace:
              then(state.workspace, fn workspace ->
                MingaEditor.Session.State.set_file_tree(workspace, file_tree)
              end)
        }
      end)

    %{state | effect_scheduler: scheduler}
  end

  defp tree(root, entries), do: root |> FileTree.new() |> FileTree.put_entries(entries)

  defp names(tree), do: tree |> FileTree.visible_entries() |> Enum.map(& &1.name)

  defp state_with_resident_tree(%FileTree{} = tree, scheduler) do
    file_tree = FileTreeState.open(%FileTreeState{}, tree, nil)

    state =
      then(base_state(), fn state ->
        %{
          state
          | workspace: MingaEditor.Session.State.set_file_tree(state.workspace, file_tree)
        }
      end)

    # A TUI backend schedules renders instead of rendering inside the test process.
    %Frontend{} = frontend = state.frontend
    %{state | effect_scheduler: scheduler, frontend: %Frontend{frontend | backend: :tui}}
  end

  defp apply_current_scan(state, scheduler) do
    request_id = refresh_request_token(file_tree(state))
    outcome = receive_outcome(scheduler, request_id, :completed)
    :ok = EffectScheduler.claim(scheduler, outcome)
    {applied_state, applied} = Refresh.apply(state, outcome)
    EffectScheduler.finalize(scheduler, applied)
    applied_state
  end

  defp entry(root, name) do
    %{
      name: name,
      path: Path.join(root, name),
      dir?: false,
      depth: 0,
      last_child?: true,
      guides: []
    }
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

  defp close_tree(state),
    do:
      then(state, fn state ->
        %{
          state
          | workspace:
              then(state.workspace, fn workspace ->
                MingaEditor.Session.State.set_file_tree(
                  workspace,
                  FileTreeState.close(state.workspace.file_tree)
                )
              end)
        }
      end)

  defp receive_outcome(scheduler, request_id, status) do
    assert_receive {:effect_result, ^scheduler,
                    %Outcome{request: %{id: ^request_id}, value: {^status, _payload}} = outcome},
                   2_000

    outcome
  end

  defp refresh_request_token(%FileTreeState{
         refresh: %{phase: {:admitted, _root, %{token: token}}}
       }),
       do: token

  defp watcher_request_token(%FileTreeState{watchers: %{phase: {:admitted, %{token: token}}}}),
    do: token

  defp file_tree(state), do: state.workspace.file_tree

  defp ft_tree(state), do: state |> file_tree() |> FileTreeState.tree()

  defp start_scheduler(opts \\ []) do
    task_supervisor =
      start_supervised!(Supervisor.child_spec({Task.Supervisor, []}, id: make_ref()))

    scheduler =
      start_supervised!(
        Supervisor.child_spec(
          {EffectScheduler,
           task_supervisor: task_supervisor, max_admitted: Keyword.get(opts, :max_admitted, 64)},
          id: make_ref()
        )
      )

    :ok = EffectScheduler.attach(scheduler, self())
    scheduler
  end

  @spec start_events_registry() :: atom()
  defp start_events_registry do
    name = :"file_tree_events_#{System.unique_integer([:positive, :monotonic])}"
    start_supervised!({Events, name: name}, id: {Events, name})
    name
  end

  @spec stop_repo(String.t()) :: :ok
  defp stop_repo(git_root) do
    case Repo.lookup(git_root) do
      nil -> :ok
      pid -> DynamicSupervisor.terminate_child(Minga.Git.Repo.Supervisor, pid)
    end
  catch
    :exit, _ -> :ok
  end
end
