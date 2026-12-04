defmodule MingaAgent.EventLog.StoreTest do
  use ExUnit.Case, async: true

  alias MingaAgent.EventLog.EventRecord
  alias MingaAgent.EventLog.Store
  alias MingaAgent.EventLog.TouchedFiles

  import Bitwise, only: [band: 2]

  @moduletag :tmp_dir

  setup do
    {:ok, db} = Store.open_memory()

    on_exit(fn -> Store.close(db) end)

    {:ok, db: db}
  end

  test "events_after returns a session cursor in id order", %{db: db} do
    {:ok, first_id} =
      Store.insert(db, EventRecord.new("session-a", :session_started, %{"n" => 1}))

    {:ok, second_id} =
      Store.insert(db, EventRecord.new("session-a", :assistant_delta, %{"delta" => "hi"}))

    {:ok, _other_id} =
      Store.insert(db, EventRecord.new("session-b", :session_started, %{"n" => 3}))

    assert {:ok, [first, second]} = Store.events_after(db, "session-a", 0, 10)
    assert first.id == first_id
    assert second.id == second_id
    assert Enum.map([first, second], & &1.event_type) == [:session_started, :assistant_delta]
    assert {:ok, [^second]} = Store.events_after(db, "session-a", first_id, 10)
    assert {:ok, []} = Store.events_after(db, "session-a", second_id, 10)
  end

  test "catch-up skips superseded checklists without skipping intervening events or mixing sessions",
       %{db: db} do
    assert {:ok, _old} = Store.insert(db, EventRecord.new("a", :todo_plan_updated, %{}))
    assert {:ok, text} = Store.insert(db, EventRecord.new("a", :assistant_delta, %{}))
    assert {:ok, current} = Store.insert(db, EventRecord.new("a", :todo_plan_updated, %{}))
    assert {:ok, _other} = Store.insert(db, EventRecord.new("b", :todo_plan_updated, %{}))
    assert {:ok, tail} = Store.insert(db, EventRecord.new("a", :status_changed, %{}))

    assert {:ok, [%{id: ^text}]} = Store.catchup_events_after(db, "a", 0, 1)
    assert {:ok, [%{id: ^current}, %{id: ^tail}]} = Store.catchup_events_after(db, "a", text, 2)
    assert {:ok, [%{id: ^tail}]} = Store.catchup_events_after(db, "a", current, 2)
  end

  test "interruption recovery and turn history each read only their own event families", %{db: db} do
    assert {:ok, prompt} = Store.insert(db, EventRecord.new("a", :user_message, %{}))
    assert {:ok, start} = Store.insert(db, EventRecord.new("a", :tool_call_started, %{}))
    assert {:ok, _checklist} = Store.insert(db, EventRecord.new("a", :todo_plan_updated, %{}))
    assert {:ok, approval} = Store.insert(db, EventRecord.new("a", :approval_requested, %{}))
    assert {:ok, reply} = Store.insert(db, EventRecord.new("a", :assistant_delta, %{}))
    assert {:ok, _next_prompt} = Store.insert(db, EventRecord.new("a", :user_message, %{}))

    assert {:ok, [%{id: ^start}]} = Store.interruption_events_after(db, "a", 0, 1)
    assert {:ok, [%{id: ^approval}]} = Store.interruption_events_after(db, "a", start, 10)
    assert {:ok, [%{id: ^prompt}, %{id: ^reply}]} = Store.turn_text_events(db, "a", 0, reply)
    assert {:ok, [%{id: ^reply}]} = Store.turn_text_events(db, "a", prompt, reply)
  end

  test "loading touched files matches recording the same durable edits live", %{db: db} do
    first = file_edit("", "created", 20)
    second = file_edit("created", "", 10)
    assert {:ok, first_id} = Store.insert(db, first)
    assert {:ok, second_id} = Store.insert(db, second)
    assert first_id < second_id

    assert {:ok, live} = TouchedFiles.record(TouchedFiles.new(), first, first_id)
    assert {:ok, live} = TouchedFiles.record(live, second, second_id)
    assert {:ok, ^live} = Store.load_touched_files(db)
  end

  test "loading touched files does not retain the backing edit payload", %{db: db} do
    path = "lib/" <> :binary.copy("nested/", 64) <> "example.ex"

    event =
      EventRecord.new("session", :file_edit_proposed, %{
        "path" => path,
        "before_content" => "",
        "after_content" => :binary.copy("x", 128 * 1_024)
      })

    assert {:ok, _id} = Store.insert(db, event)
    assert {:ok, projection} = Store.load_touched_files(db)

    assert [%{path: retained, action: :created}] = TouchedFiles.list(projection, "session")
    assert retained == path
    assert :binary.referenced_byte_size(retained) == byte_size(retained)
  end

  test "loading touched files rejects an invalid edit superseded at the same path", %{db: db} do
    assert {:ok, invalid_id} = Store.insert(db, file_edit("", 42, 10))
    assert {:ok, valid_id} = Store.insert(db, file_edit("", "created", 20))
    assert invalid_id < valid_id

    assert {:error, {:validation_failed, {:invalid_file_edit, :after_content}}} =
             Store.load_touched_files(db)
  end

  test "query preparation failure is a touched-file read failure", %{db: db} do
    assert :ok = Exqlite.Sqlite3.execute(db, "DROP TABLE events")
    assert {:error, {:read_failed, _reason}} = Store.load_touched_files(db)
  end

  test "malformed rows still raise even after an earlier validation rejection", %{db: db} do
    assert {:ok, 1} = Store.insert(db, file_edit("", 42, 10))
    assert {:ok, 2} = Store.insert(db, file_edit("", "created", 20))

    assert :ok = Exqlite.Sqlite3.execute(db, "UPDATE events SET payload = '{' WHERE id = 2")

    assert_raise JSON.DecodeError, fn -> Store.load_touched_files(db) end

    assert :ok =
             Exqlite.Sqlite3.execute(db, "UPDATE events SET wall_clock = 'invalid' WHERE id = 2")

    assert_raise MatchError, fn -> Store.load_touched_files(db) end
  end

  test "repeated insertion of one event key returns the committed id without duplication", %{
    db: db
  } do
    record = EventRecord.new("session-a", :tool_call_started, %{"tool_call_id" => "tool-1"})
    %EventRecord{event_key: expected_event_key} = record

    assert {:ok, first_id} = Store.insert(db, record)
    assert {:ok, ^first_id} = Store.insert(db, record)
    assert {:ok, 1} = Store.count(db)

    assert {:ok, [%{id: ^first_id, event_key: event_key}]} =
             Store.events_after(db, "session-a", 0, 10)

    assert event_key == expected_event_key
  end

  test "open migrates version one events to stable idempotency keys", %{tmp_dir: tmp_dir} do
    path = Path.join(tmp_dir, "legacy-agent-events.db")
    {:ok, legacy} = Exqlite.Sqlite3.open(path)

    :ok =
      Exqlite.Sqlite3.execute(
        legacy,
        "CREATE TABLE events (id INTEGER PRIMARY KEY AUTOINCREMENT, session_id TEXT NOT NULL, event_type TEXT NOT NULL, payload TEXT NOT NULL DEFAULT '{}', wall_clock TEXT NOT NULL, monotonic_ts INTEGER NOT NULL)"
      )

    :ok =
      Exqlite.Sqlite3.execute(legacy, "CREATE TABLE schema_version (version INTEGER NOT NULL)")

    :ok = Exqlite.Sqlite3.execute(legacy, "INSERT INTO schema_version (version) VALUES (1)")

    :ok =
      Exqlite.Sqlite3.execute(
        legacy,
        "INSERT INTO events (session_id, event_type, payload, wall_clock, monotonic_ts) VALUES ('legacy-session', 'session_started', '{}', '2026-01-01T00:00:00Z', 1)"
      )

    :ok = Exqlite.Sqlite3.close(legacy)
    {:ok, migrated} = Store.open(path)

    assert {:ok, [%{id: 1, event_key: "legacy-1"}]} =
             Store.events_after(migrated, "legacy-session", 0, 10)

    :ok = Store.close(migrated)
  end

  test "open creates a missing database directory as private", %{tmp_dir: tmp_dir} do
    dir = Path.join(tmp_dir, "agent-log")
    path = Path.join(dir, "agent_events.db")

    {:ok, db} = Store.open(path)
    :ok = Store.close(db)

    assert file_mode(dir) == 0o700
    assert file_mode(path) == 0o600
  end

  test "open protects an existing application-owned directory and database before SQLite setup",
       %{
         tmp_dir: tmp_dir
       } do
    dir = Path.join(tmp_dir, "agent-log")
    path = Path.join(dir, "agent_events.db")

    File.mkdir_p!(dir)
    File.write!(path, "not a sqlite database")
    File.chmod!(dir, 0o755)
    File.chmod!(path, 0o666)

    assert {:error, _reason} = Store.open(path)
    assert file_mode(dir) == 0o700
    assert file_mode(path) == 0o600
  end

  test "open rejects symlink and non-regular database paths", %{tmp_dir: tmp_dir} do
    dir = Path.join(tmp_dir, "agent-log")
    File.mkdir_p!(dir)

    target = Path.join(tmp_dir, "outside.db")
    File.write!(target, "outside")
    symlink_path = Path.join(dir, "agent_events.db")
    File.ln_s!(target, symlink_path)

    assert {:error, {:unsafe_database_path, ^symlink_path, :symlink}} = Store.open(symlink_path)
    assert File.read!(target) == "outside"

    File.rm!(symlink_path)
    File.mkdir!(symlink_path)

    assert {:error, {:unsafe_database_path, ^symlink_path, :directory}} = Store.open(symlink_path)
  end

  test "open rejects a symlink database directory", %{tmp_dir: tmp_dir} do
    real_dir = Path.join(tmp_dir, "real")
    linked_dir = Path.join(tmp_dir, "linked")
    File.mkdir_p!(real_dir)
    File.ln_s!(real_dir, linked_dir)

    assert {:error, {:unsafe_database_directory, :symlink}} =
             Store.open(Path.join(linked_dir, "agent_events.db"))
  end

  test "writes keep SQLite WAL and SHM files private", %{tmp_dir: tmp_dir} do
    path = Path.join(tmp_dir, "agent_events.db")
    {:ok, db} = Store.open(path)

    {:ok, _id} =
      Store.insert(
        db,
        EventRecord.new("stable-session", :system_message, %{"message" => "hello"})
      )

    for file_path <- [path, path <> "-wal", path <> "-shm"] do
      assert File.exists?(file_path)
      assert file_mode(file_path) == 0o600
    end

    :ok = Store.close(db)
  end

  test "writer open quarantines a corrupt database instead of deleting the evidence", %{
    tmp_dir: tmp_dir
  } do
    path = Path.join(tmp_dir, "agent_events.db")
    {:ok, db} = Store.open(path)
    :ok = Store.close(db)

    {:ok, file} = :file.open(path, [:read, :write, :binary, :raw])
    :ok = :file.pwrite(file, 100, :binary.copy(<<255>>, 512))
    :ok = :file.close(file)

    {:ok, replacement} = Store.open_writer(path, [])
    :ok = Store.close(replacement)

    assert [quarantined] = Path.wildcard(path <> ".corrupt-*")
    assert File.stat!(quarantined).size > 0
    assert File.exists?(path)
  end

  test "records survive reopening the database", %{tmp_dir: tmp_dir} do
    path = Path.join(tmp_dir, "agent_events.db")
    {:ok, db} = Store.open(path)

    {:ok, id} =
      Store.insert(
        db,
        EventRecord.new("stable-session", :system_message, %{"message" => "hello"})
      )

    :ok = Store.close(db)

    {:ok, reopened} = Store.open(path)

    assert {:ok, [%{id: ^id, payload: %{"message" => "hello"}}]} =
             Store.events_after(reopened, "stable-session", 0, 10)

    :ok = Store.close(reopened)
  end

  @spec file_edit(String.t(), String.t() | integer(), integer()) :: EventRecord.t()
  defp file_edit(before_content, after_content, timestamp) do
    EventRecord.new(
      "session",
      :file_edit_proposed,
      %{
        "path" => "lib/a.ex",
        "before_content" => before_content,
        "after_content" => after_content
      },
      monotonic_ts: timestamp
    )
  end

  @spec file_mode(String.t()) :: non_neg_integer()
  defp file_mode(path) do
    {:ok, stat} = File.stat(path)
    band(stat.mode, 0o777)
  end
end
