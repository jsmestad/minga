defmodule Minga.Git.TrackerTest do
  # Uses the global Minga.Git.Repo.Supervisor and Git.Stub registry, so keep this file serialized.
  use ExUnit.Case, async: false

  alias Minga.Buffer.Process, as: BufferProcess
  alias Minga.Events
  alias Minga.Git.Buffer, as: GitBuffer
  alias Minga.Git.Repo
  alias Minga.Git.Stub, as: GitStub
  alias Minga.Git.Tracker
  alias Minga.Git.TrackedFile
  alias Minga.Project.Root

  @moduletag :tmp_dir
  @sync_timeout 15_000

  setup %{tmp_dir: dir} do
    id = System.unique_integer([:positive])
    events_registry = :"tracker_test_events_#{id}"
    tracker_name = :"tracker_test_#{id}"
    registry_table = :"tracker_test_registry_#{id}"

    start_supervised!({Events, name: events_registry})

    start_supervised!(
      {Tracker,
       name: tracker_name, events_registry: events_registry, registry_table: registry_table},
      id: tracker_name
    )

    GitStub.set_root(dir, dir)

    on_exit(fn ->
      GitStub.clear(dir)

      case Repo.lookup(dir) do
        nil -> :ok
        pid -> DynamicSupervisor.terminate_child(Minga.Git.Repo.Supervisor, pid)
      end
    end)

    %{
      events_registry: events_registry,
      root: dir,
      tracker: tracker_name,
      registry_table: registry_table
    }
  end

  # Flushes the Tracker's mailbox so any pending events (:buffer_opened,
  # :DOWN, etc.) are processed before we check state.
  defp flush_tracker(tracker), do: :sys.get_state(tracker, @sync_timeout)

  describe "lookup/1" do
    test "returns nil for untracked buffer", %{
      events_registry: events_registry,
      registry_table: table
    } do
      buf = start_supervised!({BufferProcess, content: "hello", events_registry: events_registry})
      assert Tracker.lookup(buf, table) == nil
    end
  end

  describe "tracked?/1" do
    test "returns false for untracked buffer", %{
      events_registry: events_registry,
      registry_table: table
    } do
      buf = start_supervised!({BufferProcess, content: "hello", events_registry: events_registry})
      refute Tracker.tracked?(buf, table)
    end
  end

  describe "event bus integration" do
    test "starts git buffer when buffer_opened is broadcast for a tracked file", %{
      events_registry: events_registry,
      registry_table: table,
      root: dir,
      tracker: tracker
    } do
      path = Path.join(dir, "tracker_test_#{:rand.uniform(100_000)}.ex")
      File.write!(path, "defmodule Foo do\nend\n")
      GitStub.set_head(dir, Path.relative_to(path, dir), "defmodule Foo do\nend\n")

      buf =
        start_supervised!(
          {BufferProcess,
           content: "defmodule Foo do\nend\n", file_path: path, events_registry: events_registry}
        )

      Events.broadcast(
        :buffer_opened,
        %Events.BufferEvent{buffer: buf, path: path},
        events_registry
      )

      # Flush the Tracker so it processes the :buffer_opened event
      flush_tracker(tracker)

      assert Tracker.tracked?(buf, table),
             "Expected git buffer to be started for #{path}"

      assert is_pid(Tracker.lookup(buf, table))
    end

    test "a buffer opened only for Minga is tracked only once you open it", %{
      events_registry: events_registry,
      registry_table: table,
      root: dir,
      tracker: tracker
    } do
      path = Path.join(dir, "minga_only_#{System.unique_integer([:positive])}.ex")
      File.write!(path, "x = 1\n")
      GitStub.set_head(dir, Path.relative_to(path, dir), "x = 1\n")

      buf =
        start_supervised!(
          {BufferProcess, file_path: path, events_registry: events_registry, minga_lease: self()}
        )

      for {topic, author} <- [buffer_opened: {:minga, "task", "step"}, content_replaced: :you] do
        Events.broadcast(
          topic,
          %Events.BufferEvent{buffer: buf, path: path, author: author},
          events_registry
        )
      end

      flush_tracker(tracker)
      refute Tracker.tracked?(buf, table)

      # The buffer announces the open again, as yours; the call after the cast waits for that announcement.
      :ok = BufferProcess.opened_by_you(buf)
      refute BufferProcess.minga_only?(buf)
      flush_tracker(tracker)

      assert Tracker.tracked?(buf, table)
    end

    test "cleans up when buffer process dies", %{
      events_registry: events_registry,
      registry_table: table,
      root: dir,
      tracker: tracker
    } do
      path = Path.join(dir, "tracker_cleanup_#{:rand.uniform(100_000)}.ex")
      File.write!(path, "x = 1\n")
      GitStub.set_head(dir, Path.relative_to(path, dir), "x = 1\n")

      buf =
        start_supervised!(
          {BufferProcess, content: "x = 1\n", file_path: path, events_registry: events_registry}
        )

      Events.broadcast(
        :buffer_opened,
        %Events.BufferEvent{buffer: buf, path: path},
        events_registry
      )

      flush_tracker(tracker)
      assert Tracker.tracked?(buf, table)

      GenServer.stop(buf)

      # Flush the :DOWN message that the Tracker receives when buf dies
      flush_tracker(tracker)

      refute Tracker.tracked?(buf, table),
             "Expected git buffer to be cleaned up after buffer death"
    end

    test "stops Git.Repo when last buffer for a git root closes", %{
      events_registry: events_registry,
      registry_table: table,
      root: dir,
      tracker: tracker
    } do
      path = Path.join(dir, "repo_lifecycle_#{:rand.uniform(100_000)}.ex")
      File.write!(path, "x = 1\n")
      GitStub.set_head(dir, Path.relative_to(path, dir), "x = 1\n")

      buf =
        start_supervised!(
          {BufferProcess, content: "x = 1\n", file_path: path, events_registry: events_registry}
        )

      Events.broadcast(
        :buffer_opened,
        %Events.BufferEvent{buffer: buf, path: path},
        events_registry
      )

      flush_tracker(tracker)
      assert Tracker.tracked?(buf, table)

      # Verify Git.Repo was started
      repo_pid = Repo.lookup(dir)
      assert is_pid(repo_pid)
      ref = Process.monitor(repo_pid)

      # Close the buffer (last one for this git root)
      GenServer.stop(buf)
      flush_tracker(tracker)

      # Git.Repo should be terminated when the last buffer closes
      assert_receive {:DOWN, ^ref, :process, ^repo_pid, _}, 1000
    end

    test "no-op for file not in a git repo", %{
      events_registry: events_registry,
      registry_table: table,
      tracker: tracker
    } do
      path = "/tmp/not_a_git_repo_#{:rand.uniform(100_000)}.ex"

      buf =
        start_supervised!(
          {BufferProcess, content: "hello", file_path: path, events_registry: events_registry}
        )

      Events.broadcast(
        :buffer_opened,
        %Events.BufferEvent{buffer: buf, path: path},
        events_registry
      )

      # Flush the event; if the Tracker tried to track it, it would be
      # visible after this barrier.
      flush_tracker(tracker)

      refute Tracker.tracked?(buf, table)
    end

    test "renaming an open file binds the new HEAD path without restarting its repo", %{
      events_registry: events_registry,
      registry_table: table,
      root: root,
      tracker: tracker
    } do
      old_path = Path.join(root, "before.txt")
      new_path = Path.join(root, "after.txt")
      File.write!(old_path, "working\n")
      GitStub.set_head(root, "before.txt", "old HEAD\n")
      GitStub.set_head(root, "after.txt", "new HEAD\n")
      buf = open_file(old_path, events_registry, tracker)

      git_pid = Tracker.lookup(buf, table)
      assert is_pid(git_pid)

      assert {:ok, %TrackedFile{path: "before.txt", base: "old HEAD\n"}} =
               GitBuffer.tracked_file(git_pid, BufferProcess.file_observation(buf))

      repo = Repo.lookup(root)
      assert is_pid(repo)
      previous = Process.monitor(git_pid)
      File.rename!(old_path, new_path)
      assert :ok = BufferProcess.retarget_path(buf, new_path)
      assert_receive {:DOWN, ^previous, :process, ^git_pid, _}, @sync_timeout

      assert {:ok, %TrackedFile{path: "after.txt", base: "new HEAD\n", content: "working\n"}} =
               tracked_file(buf, table)

      assert Repo.lookup(root) == repo

      repo_monitor = Process.monitor(repo)
      assert :ok = BufferProcess.retarget_path(buf, root <> "-outside.txt")
      assert_receive {:DOWN, ^repo_monitor, :process, ^repo, _}, @sync_timeout
      refute Tracker.tracked?(buf, table)
    end

    test "saving an unnamed buffer under a repo starts tracking its adopted path", %{
      events_registry: events_registry,
      registry_table: table,
      root: root
    } do
      :ok = Events.subscribe(:log_message, events_registry)

      buf =
        start_supervised!(
          {BufferProcess, content: "new content\n", events_registry: events_registry}
        )

      refute Tracker.tracked?(buf, table)
      assert :ok = BufferProcess.save_as(buf, Path.join(root, "saved.txt"))

      assert_receive {:minga_event, :log_message,
                      %Events.LogMessageEvent{text: "Git: tracking saved.txt"}},
                     @sync_timeout

      assert {:ok, %TrackedFile{path: "saved.txt", base: nil, content: "new content\n"}} =
               tracked_file(buf, table)
    end

    test "opening a file symlink binds the target repo and retires the old repo", %{
      events_registry: events_registry,
      registry_table: table,
      root: root,
      tracker: tracker
    } do
      original = Path.join(root, "original.txt")
      File.write!(original, "working\n")
      buf = open_file(original, events_registry, tracker)
      repo = Repo.lookup(root)
      assert is_pid(repo)
      previous = Process.monitor(repo)

      assert {:ok, canonical} = Root.canonical_path(root)
      other_repo = Path.join(canonical, "other")
      File.mkdir!(other_repo)
      target = Path.join(other_repo, "target.txt")
      File.write!(target, "on disk\n")
      GitStub.set_root(other_repo, other_repo)
      GitStub.set_head(other_repo, "target.txt", "target HEAD\n")

      on_exit(fn ->
        GitStub.clear(other_repo)

        case Repo.lookup(other_repo) do
          nil -> :ok
          pid -> DynamicSupervisor.terminate_child(Minga.Git.Repo.Supervisor, pid)
        end
      end)

      link = Path.join(root, "link.txt")
      File.ln_s!(target, link)
      assert :ok = BufferProcess.open(buf, link)
      assert_receive {:DOWN, ^previous, :process, ^repo, _}, @sync_timeout

      assert {:ok, %TrackedFile{root: ^other_repo, path: "target.txt", base: "target HEAD\n"}} =
               tracked_file(buf, table)
    end
  end

  describe "buffer_changed event" do
    test "updates git buffer diff when content changes", %{
      events_registry: events_registry,
      registry_table: table,
      root: dir,
      tracker: tracker
    } do
      path = Path.join(dir, "tracker_change_#{:rand.uniform(100_000)}.ex")
      File.write!(path, "line1\nline2\n")
      GitStub.set_head(dir, Path.relative_to(path, dir), "line1\nline2\n")

      buf =
        start_supervised!(
          {BufferProcess,
           content: "line1\nline2\n", file_path: path, events_registry: events_registry}
        )

      Events.broadcast(
        :buffer_opened,
        %Events.BufferEvent{buffer: buf, path: path},
        events_registry
      )

      flush_tracker(tracker)
      assert Tracker.tracked?(buf, table)

      BufferProcess.insert_text(buf, "new line\n")

      Events.broadcast(
        :buffer_changed,
        %Events.BufferChangedEvent{
          sequence: 1,
          buffer: buf,
          source: Minga.Buffer.EditSource.user()
        },
        events_registry
      )

      flush_tracker(tracker)

      assert is_pid(Tracker.lookup(buf, table))
    end

    test "no-op for untracked buffer", %{events_registry: events_registry, tracker: tracker} do
      buf = start_supervised!({BufferProcess, content: "hello", events_registry: events_registry})

      Events.broadcast(
        :buffer_changed,
        %Events.BufferChangedEvent{
          sequence: 1,
          buffer: buf,
          source: Minga.Buffer.EditSource.user()
        },
        events_registry
      )

      flush_tracker(tracker)
    end
  end

  defp open_file(path, events_registry, tracker) do
    buf = start_supervised!({BufferProcess, file_path: path, events_registry: events_registry})

    Events.broadcast(
      :buffer_opened,
      %Events.BufferEvent{buffer: buf, path: path},
      events_registry
    )

    flush_tracker(tracker)
    buf
  end

  defp tracked_file(buf, table) do
    git_pid = Tracker.lookup(buf, table)
    assert is_pid(git_pid)
    GitBuffer.tracked_file(git_pid, BufferProcess.file_observation(buf))
  end
end
