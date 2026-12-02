defmodule Minga.Session.EventRecorderTest do
  use ExUnit.Case, async: true

  alias Minga.Events
  alias Minga.Session.EventRecorder
  alias Minga.Session.EventRecorder.Store

  setup do
    tmp_dir = Path.join(db_base_dir(), "minga_test_#{:erlang.unique_integer([:positive])}")
    File.mkdir_p!(tmp_dir)

    recorder =
      start_supervised!(
        {EventRecorder,
         name: :"recorder_#{:erlang.unique_integer([:positive])}",
         db_dir: tmp_dir,
         subscribe: false}
      )

    :sys.get_state(recorder)

    on_exit(fn -> File.rm_rf!(tmp_dir) end)

    %{recorder: recorder, db_dir: tmp_dir}
  end

  # The recorder opens, closes and recreates its SQLite database inside its own process, and
  # each of those steps fsyncs several times. On a disk under write load (a busy CI runner)
  # ext4 fsyncs stall for seconds, which pushed the `:sys.get_state/1` barriers below past
  # their 5 second limit. A RAM-backed directory makes fsync a no-op, so the barriers only
  # wait for the recorder's own work. macOS has no /dev/shm; its fsync does not wait for a
  # cache flush, so the regular temp directory is used there.
  defp db_base_dir do
    case File.stat("/dev/shm") do
      {:ok, %File.Stat{type: :directory, access: :read_write}} -> "/dev/shm"
      _ -> System.tmp_dir!()
    end
  end

  defp wait_for_processing(recorder) do
    :sys.get_state(recorder)
    :ok
  end

  defp open_db(db_dir) do
    {:ok, db} = Store.open(EventRecorder.db_path(db_dir: db_dir))
    db
  end

  describe "event recording" do
    test "records buffer_saved events with path in payload", %{
      recorder: recorder,
      db_dir: db_dir
    } do
      send(
        recorder,
        {:minga_event, :buffer_saved, %Events.BufferEvent{buffer: self(), path: "/tmp/test.ex"}}
      )

      wait_for_processing(recorder)

      db = open_db(db_dir)
      {:ok, [event]} = Store.events_by_type(db, :buffer_saved)
      Store.close(db)

      assert event.event_type == :buffer_saved
      assert event.source == "user"
      assert event.payload["path"] == "/tmp/test.ex"
    end

    test "records that Minga wrote a saved file, with its task and step", %{
      recorder: recorder,
      db_dir: db_dir
    } do
      send(
        recorder,
        {:minga_event, :buffer_saved,
         %Events.BufferEvent{
           buffer: self(),
           path: "/tmp/minga.ex",
           author: {:minga, "task", "step"}
         }}
      )

      wait_for_processing(recorder)

      db = open_db(db_dir)
      {:ok, [event]} = Store.events_by_type(db, :buffer_saved)
      Store.close(db)

      assert event.source == "minga:task:step"
      assert event.payload["path"] == "/tmp/minga.ex"
    end

    test "records buffer_opened events", %{recorder: recorder, db_dir: db_dir} do
      send(
        recorder,
        {:minga_event, :buffer_opened,
         %Events.BufferEvent{buffer: self(), path: "/tmp/opened.ex"}}
      )

      wait_for_processing(recorder)

      db = open_db(db_dir)
      {:ok, [event]} = Store.events_by_type(db, :buffer_opened)
      Store.close(db)

      assert event.payload["path"] == "/tmp/opened.ex"
    end

    test "does not persist mode_changed events by default", %{
      recorder: recorder,
      db_dir: db_dir
    } do
      send(
        recorder,
        {:minga_event, :mode_changed, %Events.ModeEvent{old: :normal, new: :insert}}
      )

      wait_for_processing(recorder)

      db = open_db(db_dir)
      {:ok, events} = Store.events_by_type(db, :mode_changed)
      Store.close(db)

      assert events == []
    end

    test "does not persist buffer_changed events by default", %{
      recorder: recorder,
      db_dir: db_dir
    } do
      send(
        recorder,
        {:minga_event, :buffer_changed,
         %Events.BufferChangedEvent{
           sequence: 1,
           buffer: self(),
           source: Minga.Buffer.EditSource.user()
         }}
      )

      wait_for_processing(recorder)

      db = open_db(db_dir)
      {:ok, events} = Store.events_by_type(db, :buffer_changed)
      Store.close(db)

      assert events == []
    end

    test "records command_done events with command and exit code", %{
      recorder: recorder,
      db_dir: db_dir
    } do
      send(
        recorder,
        {:minga_event, :command_done, %Events.CommandDoneEvent{name: "mix test", exit_code: 1}}
      )

      wait_for_processing(recorder)

      db = open_db(db_dir)
      {:ok, [event]} = Store.events_by_type(db, :command_done)
      Store.close(db)

      assert event.payload["command"] == "mix test"
      assert event.payload["exit_code"] == 1
    end

    test "records git_status_changed events with branch and root", %{
      recorder: recorder,
      db_dir: db_dir
    } do
      send(
        recorder,
        {:minga_event, :git_status_changed,
         %Events.GitStatusEvent{
           git_root: "/home/user/project",
           entries: [],
           branch: "main",
           ahead: 0,
           behind: 0
         }}
      )

      wait_for_processing(recorder)

      db = open_db(db_dir)
      {:ok, [event]} = Store.events_by_type(db, :git_status_changed)
      Store.close(db)

      assert event.payload["git_root"] == "/home/user/project"
      assert event.payload["branch"] == "main"
    end

    test "records multiple whitelisted events in chronological order", %{
      recorder: recorder,
      db_dir: db_dir
    } do
      send(
        recorder,
        {:minga_event, :buffer_saved, %Events.BufferEvent{buffer: self(), path: "/tmp/a.ex"}}
      )

      send(
        recorder,
        {:minga_event, :buffer_opened, %Events.BufferEvent{buffer: self(), path: "/tmp/b.ex"}}
      )

      send(
        recorder,
        {:minga_event, :command_done, %Events.CommandDoneEvent{name: "test", exit_code: 0}}
      )

      wait_for_processing(recorder)

      db = open_db(db_dir)
      {:ok, count} = Store.count(db)
      Store.close(db)

      assert count == 3
    end

    test "records buffer_closed events with scratch path", %{
      recorder: recorder,
      db_dir: db_dir
    } do
      send(
        recorder,
        {:minga_event, :buffer_closed, %Events.BufferClosedEvent{buffer: self(), path: :scratch}}
      )

      wait_for_processing(recorder)

      db = open_db(db_dir)
      {:ok, [event]} = Store.events_by_type(db, :buffer_closed)
      Store.close(db)

      assert event.payload["path"] == ":scratch"
    end

    test "handles rapid event burst without dropping events", %{
      recorder: recorder,
      db_dir: db_dir
    } do
      for i <- 1..100 do
        send(
          recorder,
          {:minga_event, :buffer_saved,
           %Events.BufferEvent{buffer: self(), path: "/tmp/file_#{i}.ex"}}
        )
      end

      wait_for_processing(recorder)

      db = open_db(db_dir)
      {:ok, count} = Store.count(db)
      Store.close(db)

      assert count == 100
    end
  end

  describe "retention sweep" do
    test "deletes old events and keeps recent ones", %{recorder: recorder, db_dir: db_dir} do
      db = open_db(db_dir)

      old_record = %Minga.Session.EventRecorder.EventRecord{
        timestamp: 0,
        wall_clock: ~U[2020-01-01 00:00:00Z],
        source: "user",
        scope: :global,
        event_type: :mode_changed,
        payload: %{"marker" => "old"}
      }

      :ok = Store.insert(db, old_record)
      Store.close(db)

      # Send a recent event through the recorder
      send(
        recorder,
        {:minga_event, :buffer_saved, %Events.BufferEvent{buffer: self(), path: "/tmp/recent.ex"}}
      )

      wait_for_processing(recorder)

      # Trigger sweep
      send(recorder, :retention_sweep)
      wait_for_processing(recorder)

      # Old event should be gone, recent should remain
      db2 = open_db(db_dir)
      {:ok, old_events} = Store.events_by_type(db2, :mode_changed)
      {:ok, recent_events} = Store.events_by_type(db2, :buffer_saved)
      Store.close(db2)

      assert old_events == []
      assert [_ | _] = recent_events
    end

    test "schedules an initial sweep far sooner than the hourly interval", %{recorder: recorder} do
      # The first sweep must run shortly after boot (not an hour later), so
      # short-lived sessions still prune. Assert a pending timer exists with a
      # delay well under the recurring hour, deterministically and without sleeping.
      state = :sys.get_state(recorder)
      assert is_reference(state.sweep_ref)

      remaining = Process.read_timer(state.sweep_ref)
      assert is_integer(remaining)
      assert remaining <= :timer.minutes(1)
    end
  end

  describe "health check" do
    test "records events normally while an async health check is enabled" do
      tmp_dir =
        Path.join(db_base_dir(), "minga_health_#{:erlang.unique_integer([:positive])}")

      File.mkdir_p!(tmp_dir)
      on_exit(fn -> File.rm_rf!(tmp_dir) end)

      unique = :erlang.unique_integer([:positive])

      recorder =
        start_supervised!(
          Supervisor.child_spec(
            {EventRecorder,
             name: :"recorder_health_#{unique}",
             db_dir: tmp_dir,
             subscribe: false,
             health_check: :quick,
             health_check_delay_ms: :timer.minutes(1)},
            id: :"recorder_health_#{unique}"
          )
        )

      # The check itself runs in a background task, so the test does not wait on
      # it. It proves the two halves without a deadline: the quick check reports
      # the recorder's fresh database healthy, and the recorder keeps recording
      # after it receives that result.
      wait_for_processing(recorder)
      check_db = open_db(tmp_dir)
      assert {:ok, :healthy} = Store.integrity_check(check_db, :quick)
      Store.close(check_db)

      send(recorder, {:health_check_result, :healthy})

      send(
        recorder,
        {:minga_event, :buffer_saved, %Events.BufferEvent{buffer: self(), path: "/tmp/ok.ex"}}
      )

      wait_for_processing(recorder)

      db = open_db(tmp_dir)
      {:ok, [event]} = Store.events_by_type(db, :buffer_saved)
      Store.close(db)
      assert event.payload["path"] == "/tmp/ok.ex"
    end

    test "recreates the database when the async check reports corruption", %{
      recorder: recorder,
      db_dir: db_dir
    } do
      send(
        recorder,
        {:minga_event, :buffer_saved, %Events.BufferEvent{buffer: self(), path: "/tmp/before.ex"}}
      )

      wait_for_processing(recorder)

      # Simulate the async check finding corruption.
      send(recorder, {:health_check_result, {:corrupt, ["forced"]}})
      wait_for_processing(recorder)

      send(
        recorder,
        {:minga_event, :buffer_saved, %Events.BufferEvent{buffer: self(), path: "/tmp/after.ex"}}
      )

      wait_for_processing(recorder)

      db = open_db(db_dir)
      {:ok, events} = Store.events_by_type(db, :buffer_saved)
      Store.close(db)

      paths = Enum.map(events, & &1.payload["path"])
      assert paths == ["/tmp/after.ex"]
    end

    test "leaves the database intact when the async check cannot open a connection", %{
      recorder: recorder,
      db_dir: db_dir
    } do
      send(
        recorder,
        {:minga_event, :buffer_saved, %Events.BufferEvent{buffer: self(), path: "/tmp/before.ex"}}
      )

      wait_for_processing(recorder)

      # A failure to open the health-check connection is transient, not
      # corruption: the database must NOT be recreated (that would wipe history).
      send(recorder, {:health_check_result, {:check_failed, :enoent}})
      wait_for_processing(recorder)

      send(
        recorder,
        {:minga_event, :buffer_saved, %Events.BufferEvent{buffer: self(), path: "/tmp/after.ex"}}
      )

      wait_for_processing(recorder)

      db = open_db(db_dir)
      {:ok, events} = Store.events_by_type(db, :buffer_saved)
      Store.close(db)

      paths = Enum.map(events, & &1.payload["path"])
      assert "/tmp/before.ex" in paths
      assert "/tmp/after.ex" in paths
    end
  end

  describe "persist_all opt-in" do
    test "persists buffer_changed when persist_all is true" do
      tmp_dir =
        Path.join(db_base_dir(), "minga_persist_all_#{:erlang.unique_integer([:positive])}")

      File.mkdir_p!(tmp_dir)
      on_exit(fn -> File.rm_rf!(tmp_dir) end)

      unique = :erlang.unique_integer([:positive])

      recorder =
        start_supervised!(
          Supervisor.child_spec(
            {EventRecorder,
             name: :"recorder_persist_#{unique}",
             db_dir: tmp_dir,
             subscribe: false,
             persist_all: true},
            id: :"recorder_persist_#{unique}"
          )
        )

      send(
        recorder,
        {:minga_event, :buffer_changed,
         %Events.BufferChangedEvent{
           sequence: 1,
           buffer: self(),
           source: Minga.Buffer.EditSource.user()
         }}
      )

      wait_for_processing(recorder)

      db = open_db(tmp_dir)
      {:ok, [event]} = Store.events_by_type(db, :buffer_changed)
      Store.close(db)

      assert event.source == "user"
    end

    test "persists mode_changed when persist_all is true" do
      tmp_dir =
        Path.join(db_base_dir(), "minga_persist_mode_#{:erlang.unique_integer([:positive])}")

      File.mkdir_p!(tmp_dir)
      on_exit(fn -> File.rm_rf!(tmp_dir) end)

      unique = :erlang.unique_integer([:positive])

      recorder =
        start_supervised!(
          Supervisor.child_spec(
            {EventRecorder,
             name: :"recorder_mode_#{unique}",
             db_dir: tmp_dir,
             subscribe: false,
             persist_all: true},
            id: :"recorder_mode_#{unique}"
          )
        )

      send(
        recorder,
        {:minga_event, :mode_changed, %Events.ModeEvent{old: :normal, new: :insert}}
      )

      wait_for_processing(recorder)

      db = open_db(tmp_dir)
      {:ok, [event]} = Store.events_by_type(db, :mode_changed)
      Store.close(db)

      assert event.payload["old"] == "normal"
      assert event.payload["new"] == "insert"
    end
  end

  describe "size cap enforcement" do
    test "does not prune when database is under the configured cap" do
      tmp_dir =
        Path.join(db_base_dir(), "minga_cap_#{:erlang.unique_integer([:positive])}")

      File.mkdir_p!(tmp_dir)
      on_exit(fn -> File.rm_rf!(tmp_dir) end)

      unique = :erlang.unique_integer([:positive])

      recorder =
        start_supervised!(
          Supervisor.child_spec(
            {EventRecorder,
             name: :"recorder_cap_#{unique}",
             db_dir: tmp_dir,
             subscribe: false,
             retention_days: 90,
             size_cap_mb: 128,
             initial_sweep_delay_ms: :timer.hours(1)},
            id: :"recorder_cap_#{unique}"
          )
        )

      for i <- 1..200 do
        send(
          recorder,
          {:minga_event, :buffer_saved,
           %Events.BufferEvent{buffer: self(), path: "/tmp/file_#{i}.ex"}}
        )
      end

      wait_for_processing(recorder)

      db = open_db(tmp_dir)
      {:ok, count_before} = Store.count(db)
      Store.close(db)

      assert count_before == 200

      send(recorder, :retention_sweep)
      wait_for_processing(recorder)

      db2 = open_db(tmp_dir)
      {:ok, count_after} = Store.count(db2)
      Store.close(db2)

      assert count_after == 200
    end

    test "prunes oldest events and vacuums when over cap" do
      tmp_dir =
        Path.join(db_base_dir(), "minga_capforce_#{:erlang.unique_integer([:positive])}")

      File.mkdir_p!(tmp_dir)
      on_exit(fn -> File.rm_rf!(tmp_dir) end)

      db_path = EventRecorder.db_path(db_dir: tmp_dir)
      {:ok, db} = Store.open(db_path)

      for i <- 1..500 do
        record = %Minga.Session.EventRecorder.EventRecord{
          timestamp: i,
          wall_clock: DateTime.add(~U[2025-01-01 00:00:00Z], i, :second),
          source: "user",
          scope: :global,
          event_type: :buffer_saved,
          payload: %{"path" => "/tmp/file_#{i}.ex", "data" => String.duplicate("x", 200)}
        }

        :ok = Store.insert(db, record)
      end

      Store.close(db)

      total_before = Store.total_file_size(db_path)

      {:ok, db2} = Store.open(db_path)
      {:ok, 500} = Store.count(db2)

      {:ok, deleted} = Store.delete_oldest(db2, 100)
      assert deleted == 400

      {:ok, remaining} = Store.count(db2)
      assert remaining == 100

      :ok = Store.vacuum(db2)
      Store.close(db2)

      total_after = Store.total_file_size(db_path)
      assert total_after < total_before
    end
  end

  describe "resilience" do
    test "ignores unknown messages without crashing", %{recorder: recorder} do
      send(recorder, :garbage)
      send(recorder, {:unexpected, "data"})

      # If the recorder crashed, this would raise
      :sys.get_state(recorder)
    end

    test "handles corrupt database by recreating", %{db_dir: db_dir} do
      db_path = EventRecorder.db_path(db_dir: db_dir)

      # Stop the current recorder
      stop_supervised!(EventRecorder)

      # Corrupt the database file
      File.write!(db_path, "this is not a valid sqlite database")

      # Start a new recorder with the same db_dir
      recorder2 =
        start_supervised!(
          {EventRecorder,
           name: :"recorder_corrupt_#{:erlang.unique_integer([:positive])}",
           db_dir: db_dir,
           subscribe: false}
        )

      # It should work after recreation
      send(
        recorder2,
        {:minga_event, :buffer_saved, %Events.BufferEvent{buffer: self(), path: "/tmp/ok.ex"}}
      )

      wait_for_processing(recorder2)

      db = open_db(db_dir)
      {:ok, [event]} = Store.events_by_type(db, :buffer_saved)
      Store.close(db)

      assert event.payload["path"] == "/tmp/ok.ex"
    end
  end
end
