defmodule Minga.Buffer.ProcessTest do
  use ExUnit.Case, async: true
  use ExUnitProperties

  alias Minga.Buffer
  alias Minga.Buffer.Document
  alias Minga.Buffer.EditSource
  alias Minga.Buffer.Process, as: BufferProcess
  alias Minga.Config.Options

  @moduletag :tmp_dir

  @minga EditSource.minga("task-1", "call-1")

  defp consume_edit_deltas(buffer, consumer_id) do
    case BufferProcess.consume_edit_deltas(buffer, consumer_id) do
      {:ok, deltas} -> deltas
      :reset_required -> flunk("expected edit deltas, got reset_required")
    end
  end

  describe "mark_saved_if_disk_matches/1" do
    test "clears the modified flag only when disk already holds the buffer content", %{
      tmp_dir: dir
    } do
      path = Path.join(dir, "notes.md")
      File.write!(path, "one\n")
      buffer = start_supervised!({BufferProcess, file_path: path})
      :ok = Buffer.replace_content(buffer, "ONE\n", :user)
      assert Buffer.dirty?(buffer)

      assert {:error, :content_differs} = Buffer.mark_saved_if_disk_matches(buffer)
      assert Buffer.dirty?(buffer)

      File.write!(path, "ONE\n")
      assert :ok = Buffer.mark_saved_if_disk_matches(buffer)
      refute Buffer.dirty?(buffer)
      assert Buffer.content(buffer) == "ONE\n"
    end

    test "rejects a buffer without a file" do
      buffer = start_supervised!({BufferProcess, content: "scratch"})
      assert {:error, :no_file_path} = Buffer.mark_saved_if_disk_matches(buffer)
    end
  end

  test "whole content read never returns a truncated buffer", %{tmp_dir: dir} do
    path = Path.join(dir, "source.txt")
    File.write!(path, "")
    buffer = start_supervised!({BufferProcess, file_path: path})
    limit = 32 * 1024
    text = String.duplicate("é\n", div(limit - 2, 3)) <> "é"

    assert {:ok, "", ^path} = Buffer.bounded_content_with_path(buffer, limit)
    :ok = Buffer.insert_text(buffer, text)
    assert {:ok, ^text, ^path} = Buffer.bounded_content_with_path(buffer, limit)
    :ok = Buffer.insert_text(buffer, "!")
    assert {:error, :too_large} = Buffer.bounded_content_with_path(buffer, limit)
  end

  test "scratch save confirmation clears only the confirmed revision and preserves undo" do
    buffer = start_supervised!({BufferProcess, buffer_type: :nofile, read_only: false})
    :ok = Buffer.insert_text(buffer, "first")
    first = Buffer.version(buffer)
    Buffer.break_undo_coalescing(buffer)
    :ok = Buffer.insert_text(buffer, "\nsecond")

    assert :stale = Buffer.confirm_scratch_save(buffer, first)
    assert Buffer.dirty?(buffer)
    assert :ok = Buffer.confirm_scratch_save(buffer, Buffer.version(buffer))
    refute Buffer.dirty?(buffer)

    Buffer.undo(buffer)
    assert Buffer.dirty?(buffer)
    assert Buffer.content(buffer) == "first"
  end

  describe "request_sync_snapshot/4" do
    test "a parser that is synced through an edit gets the undo and the redo as edits, not a full sync" do
      {:ok, buffer} = BufferProcess.start_link(content: "one\ntwo")
      BufferProcess.move_to(buffer, {0, 3})
      :ok = Buffer.insert_text(buffer, "\nnew")
      BufferProcess.break_undo_coalescing(buffer)

      :ok = BufferProcess.undo(buffer)
      undo_token = make_ref()
      assert :ok = Buffer.request_sync_snapshot(buffer, 1, self(), undo_token)

      assert_receive {:buffer_sync_snapshot,
                      %Buffer.SyncSnapshot{
                        token: ^undo_token,
                        sequence: 2,
                        changes: {:edits, [%{inserted_text: "", start_byte: 4, old_end_byte: 8}]}
                      }}

      :ok = BufferProcess.redo(buffer)
      redo_token = make_ref()
      assert :ok = Buffer.request_sync_snapshot(buffer, 2, self(), redo_token)

      assert_receive {:buffer_sync_snapshot,
                      %Buffer.SyncSnapshot{
                        token: ^redo_token,
                        sequence: 3,
                        changes:
                          {:edits, [%{inserted_text: "new\n", start_byte: 4, old_end_byte: 4}]}
                      }}
    end

    test "atomically returns full, edits, unchanged, and reset-required full snapshots" do
      {:ok, buffer} = BufferProcess.start_link(content: "one")

      full_token = make_ref()
      assert :ok = Buffer.request_sync_snapshot(buffer, :full, self(), full_token)

      assert_receive {:buffer_sync_snapshot,
                      %Buffer.SyncSnapshot{
                        buffer: ^buffer,
                        token: ^full_token,
                        version: 0,
                        sequence: 0,
                        changes: {:full, "one"}
                      }}

      :ok = Buffer.insert_text(buffer, "!")
      edits_token = make_ref()
      assert :ok = Buffer.request_sync_snapshot(buffer, 0, self(), edits_token)

      assert_receive {:buffer_sync_snapshot,
                      %Buffer.SyncSnapshot{
                        token: ^edits_token,
                        version: 1,
                        sequence: 1,
                        changes: {:edits, [_delta]}
                      }}

      unchanged_token = make_ref()
      assert :ok = Buffer.request_sync_snapshot(buffer, 1, self(), unchanged_token)

      assert_receive {:buffer_sync_snapshot,
                      %Buffer.SyncSnapshot{
                        token: ^unchanged_token,
                        version: 1,
                        sequence: 1,
                        changes: :unchanged
                      }}

      # A replacement too large to describe clears the log, so a consumer behind it must take the whole text.
      replacement = String.duplicate("r", 300_000)
      :ok = Buffer.replace_content(buffer, replacement)
      reset_token = make_ref()
      assert :ok = Buffer.request_sync_snapshot(buffer, 1, self(), reset_token)

      assert_receive {:buffer_sync_snapshot,
                      %Buffer.SyncSnapshot{
                        token: ^reset_token,
                        version: 2,
                        sequence: 2,
                        changes: {:full, ^replacement}
                      }}

      assert Buffer.sync_revision(buffer) == {2, 2}
    end
  end

  describe "text_snapshot/1" do
    test "an undo takes back the earlier version while the change sequence keeps growing" do
      events = :"text_snapshot_events_#{System.unique_integer([:positive])}"
      start_supervised!(Minga.Events.child_spec(name: events))
      buffer = start_supervised!({BufferProcess, content: "base", events_registry: events})

      assert %Buffer.TextSnapshot{content: "base", version: base_version, sequence: base_sequence} =
               Buffer.text_snapshot(buffer)

      :ok = Buffer.insert_text(buffer, "x")

      assert %Buffer.TextSnapshot{content: "xbase", version: edited, sequence: after_edit} =
               Buffer.text_snapshot(buffer)

      assert edited > base_version
      assert after_edit > base_sequence

      :ok = Buffer.undo(buffer)

      assert %Buffer.TextSnapshot{content: "base", version: ^base_version, sequence: after_undo} =
               Buffer.text_snapshot(buffer)

      assert after_undo > after_edit
      assert Buffer.sync_revision(buffer) == {base_version, after_undo}
    end
  end

  describe "child_spec/1" do
    test "uses restart: :temporary so crashed buffers stay dead" do
      spec = BufferProcess.child_spec(file_path: "test.ex")
      assert spec.restart == :temporary
    end
  end

  describe "start_link/1" do
    test "starts with empty content by default" do
      {:ok, pid} = BufferProcess.start_link()
      assert BufferProcess.content(pid) == ""
      assert BufferProcess.cursor(pid) == {0, 0}
      refute BufferProcess.dirty?(pid)
      assert BufferProcess.file_path(pid) == nil
    end

    test "starts with initial content" do
      {:ok, pid} = BufferProcess.start_link(content: "hello\nworld")
      assert BufferProcess.content(pid) == "hello\nworld"
      assert BufferProcess.line_count(pid) == 2
    end

    test "starts by reading a file", %{tmp_dir: tmp_dir} do
      path = Path.join(tmp_dir, "test.txt")
      File.write!(path, "file content")

      {:ok, pid} = BufferProcess.start_link(file_path: path)
      assert BufferProcess.content(pid) == "file content"
      assert BufferProcess.file_path(pid) == path
      refute BufferProcess.dirty?(pid)
    end

    test "starts with empty content for non-existent file", %{tmp_dir: tmp_dir} do
      path = Path.join(tmp_dir, "new_file.txt")

      {:ok, pid} = BufferProcess.start_link(file_path: path)
      assert BufferProcess.content(pid) == ""
      assert BufferProcess.file_path(pid) == path
    end

    test "starts with a registered name" do
      {:ok, _pid} = BufferProcess.start_link(name: :test_buffer, content: "named")
      assert BufferProcess.content(:test_buffer) == "named"
    end

    test "falls back to builtin defaults when a private options server dies" do
      options_server = start_supervised!({Options, name: nil})

      assert {:ok, false} =
               Options.set_for_filetype(options_server, :text, :cursor_animate, false)

      :ok = GenServer.stop(options_server)

      {:ok, pid} =
        BufferProcess.start_link(
          content: "hello",
          filetype: :text,
          options_server: options_server
        )

      assert BufferProcess.content(pid) == "hello"
      assert BufferProcess.get_option(pid, :cursor_animate) == Options.default(:cursor_animate)
    end

    test "accepts a missing named options_server and falls back to builtin defaults" do
      {:ok, pid} =
        BufferProcess.start_link(content: "hello", options_server: :missing_options_server)

      assert BufferProcess.content(pid) == "hello"
      assert BufferProcess.get_option(pid, :cursor_animate) == Options.default(:cursor_animate)
    end
  end

  describe "open/2" do
    test "opens a file and replaces buffer content", %{tmp_dir: tmp_dir} do
      path = Path.join(tmp_dir, "open_test.txt")
      File.write!(path, "new content")

      {:ok, pid} = BufferProcess.start_link(content: "old content")
      assert BufferProcess.content(pid) == "old content"

      :ok = BufferProcess.open(pid, path)
      assert BufferProcess.content(pid) == "new content"
      assert BufferProcess.file_path(pid) == path
      refute BufferProcess.dirty?(pid)
    end

    test "re-seeds cached options from the opened filetype and preserves explicit options", %{
      tmp_dir: tmp_dir
    } do
      options_server = start_supervised!({Options, name: nil})

      assert {:ok, false} =
               Options.set_for_filetype(options_server, :text, :autopair_block, false)

      assert {:ok, true} = Options.set_for_filetype(options_server, :bash, :autopair_block, true)

      path = Path.join(tmp_dir, "open_script")
      File.write!(path, "#!/usr/bin/env bash\n")

      {:ok, pid} =
        BufferProcess.start_link(
          content: "hello",
          filetype: :text,
          options_server: options_server
        )

      BufferProcess.set_option(pid, :clipboard, :none)
      assert BufferProcess.get_option(pid, :autopair_block) == false

      :ok = BufferProcess.open(pid, path)

      assert BufferProcess.filetype(pid) == :bash
      assert BufferProcess.get_option(pid, :autopair_block) == true
      assert BufferProcess.get_option(pid, :clipboard) == :none
    end

    test "returns error for unreadable file" do
      {:ok, pid} = BufferProcess.start_link()
      assert {:error, :enoent} = BufferProcess.open(pid, "/nonexistent/path/file.txt")
    end

    test "resets dirty flag after opening", %{tmp_dir: tmp_dir} do
      path = Path.join(tmp_dir, "dirty_test.txt")
      File.write!(path, "content")

      {:ok, pid} = BufferProcess.start_link(content: "initial")
      BufferProcess.insert_char(pid, "x")
      assert BufferProcess.dirty?(pid)

      BufferProcess.open(pid, path)
      refute BufferProcess.dirty?(pid)
    end
  end

  describe "reload/1" do
    test "re-seeds cached options from the reloaded filetype and preserves explicit options", %{
      tmp_dir: tmp_dir
    } do
      options_server = start_supervised!({Options, name: nil})

      assert {:ok, false} =
               Options.set_for_filetype(options_server, :text, :autopair_block, false)

      assert {:ok, true} = Options.set_for_filetype(options_server, :bash, :autopair_block, true)

      path = Path.join(tmp_dir, "reload_script")
      File.write!(path, "hello")

      {:ok, pid} =
        BufferProcess.start_link(
          file_path: path,
          filetype: :text,
          options_server: options_server
        )

      BufferProcess.set_option(pid, :clipboard, :none)
      assert BufferProcess.get_option(pid, :autopair_block) == false

      File.write!(path, "#!/usr/bin/env bash\n")
      :ok = BufferProcess.reload(pid)

      assert BufferProcess.filetype(pid) == :bash
      assert BufferProcess.get_option(pid, :autopair_block) == true
      assert BufferProcess.get_option(pid, :clipboard) == :none
      assert BufferProcess.content(pid) == "#!/usr/bin/env bash\n"
    end
  end

  describe "document editing wrappers" do
    test "mutating wrappers update content and dirty state" do
      {:ok, pid} = BufferProcess.start_link(content: "hello")
      refute BufferProcess.dirty?(pid)

      assert :ok = BufferProcess.insert_char(pid, "X")

      assert BufferProcess.content(pid) == "Xhello"
      assert BufferProcess.cursor(pid) == {0, 1}
      assert BufferProcess.dirty?(pid)
    end

    test "boundary edit no-ops leave a clean buffer clean" do
      {:ok, pid} = BufferProcess.start_link(content: "hello")

      assert :ok = BufferProcess.delete_before(pid)
      BufferProcess.move_to(pid, {0, 5})
      assert :ok = BufferProcess.delete_at(pid)

      refute BufferProcess.dirty?(pid)
      assert BufferProcess.content(pid) == "hello"
    end

    test "movement wrappers update cursor without marking dirty" do
      {:ok, pid} = BufferProcess.start_link(content: "hello\nworld")

      BufferProcess.move(pid, :right)
      BufferProcess.move(pid, :down)
      BufferProcess.move_to(pid, {1, 3})

      assert BufferProcess.cursor(pid) == {1, 3}
      refute BufferProcess.dirty?(pid)
    end

    test "placement keeps vertical moves, edits, and deltas aligned across Unicode and CRLF" do
      {:ok, pid} = BufferProcess.start_link(content: "e\u0301x\r\n🇨🇦🇺🇸\n👩\u200D💻 ok\nend")

      BufferProcess.move_to(pid, {0, 2})
      assert BufferProcess.cursor(pid) == {0, 0}
      BufferProcess.move_to(pid, {0, 4})
      assert :ok = BufferProcess.insert_char(pid, "!")

      BufferProcess.move(pid, :down)
      assert BufferProcess.cursor(pid) == {1, 0}
      BufferProcess.move_to(pid, {1, 12})
      assert BufferProcess.cursor(pid) == {1, 8}
      assert :ok = BufferProcess.insert_char(pid, "-")

      # The line end on a CRLF line is before the CR.
      BufferProcess.move(pid, :up)
      assert BufferProcess.cursor(pid) == {0, 5}
      BufferProcess.move_to(pid, {99, 99})
      assert BufferProcess.cursor(pid) == {3, 3}
      BufferProcess.move(pid, :up)
      assert BufferProcess.cursor(pid) == {2, 0}
      BufferProcess.move_to(pid, {2, 12})
      assert :ok = BufferProcess.delete_before(pid)

      assert BufferProcess.content(pid) == "e\u0301x!\r\n🇨🇦-🇺🇸\n👩\u200D💻ok\nend"
      assert BufferProcess.cursor(pid) == {2, 11}

      assert [
               %{start_byte: 4, old_end_byte: 4, new_end_byte: 5, inserted_text: "!"},
               %{start_byte: 15, old_end_byte: 15, new_end_byte: 16, inserted_text: "-"},
               %{start_byte: 36, old_end_byte: 37, new_end_byte: 36, inserted_text: ""}
             ] = consume_edit_deltas(pid, :test)
    end

    test "move_to_utf16_if_version uses one-based lines and exact UTF-16 boundaries" do
      {:ok, pid} = BufferProcess.start_link(content: "one\na😀b")
      version = Buffer.version(pid)

      assert {:ok, {1, 5}} = Buffer.move_to_utf16_if_version(pid, version, 2, 3)
      assert Buffer.cursor(pid) == {1, 5}
      refute Buffer.dirty?(pid)

      assert {:error, :column_not_boundary} =
               Buffer.move_to_utf16_if_version(pid, version, 2, 2)

      assert {:error, :column_out_of_range} =
               Buffer.move_to_utf16_if_version(pid, version, 2, 5)

      assert {:error, :line_out_of_range} =
               Buffer.move_to_utf16_if_version(pid, version, 3, 0)

      assert Buffer.cursor(pid) == {1, 5}
    end

    test "move_to_utf16_if_version rejects a stale version without moving" do
      {:ok, pid} = BufferProcess.start_link(content: "hello")
      stale_version = Buffer.version(pid)
      :ok = Buffer.insert_text(pid, "!")

      assert {:error, :stale} = Buffer.move_to_utf16_if_version(pid, stale_version, 1, 3)
      assert Buffer.cursor(pid) == {0, 1}
    end

    test "move_to_utf16_if_version rejects codepoint boundaries inside grapheme clusters" do
      {:ok, combining} = BufferProcess.start_link(content: "ae\u0301b")
      combining_version = Buffer.version(combining)

      assert {:error, :column_not_boundary} =
               Buffer.move_to_utf16_if_version(combining, combining_version, 1, 2)

      assert {:ok, {0, 4}} =
               Buffer.move_to_utf16_if_version(combining, combining_version, 1, 3)

      assert Buffer.cursor(combining) == {0, 4}

      {:ok, zwj} = BufferProcess.start_link(content: "x👩‍💻y")
      zwj_version = Buffer.version(zwj)

      for inside_grapheme <- [3, 4] do
        assert {:error, :column_not_boundary} =
                 Buffer.move_to_utf16_if_version(zwj, zwj_version, 1, inside_grapheme)
      end

      assert {:ok, {0, 12}} = Buffer.move_to_utf16_if_version(zwj, zwj_version, 1, 6)
      assert Buffer.cursor(zwj) == {0, 12}
    end

    test "resolve_utf16_position_if_version validates without moving" do
      {:ok, pid} = BufferProcess.start_link(content: "ae\u0301b")
      version = Buffer.version(pid)

      assert {:ok, {0, 4}} = Buffer.resolve_utf16_position_if_version(pid, version, 1, 3)
      assert Buffer.cursor(pid) == {0, 0}

      assert {:error, :column_not_boundary} =
               Buffer.resolve_utf16_position_if_version(pid, version, 1, 2)

      assert Buffer.cursor(pid) == {0, 0}
    end

    test "apply_motion runs the motion function inside the buffer process" do
      parent = self()
      pid = start_supervised!({BufferProcess, content: "alpha\nbeta"})

      assert :ok =
               BufferProcess.apply_motion(pid, fn doc, cursor ->
                 send(parent, {:motion_context, self(), cursor, Document.line_count(doc)})
                 {1, 2}
               end)

      assert_receive {:motion_context, ^pid, {0, 0}, 2}
      assert BufferProcess.cursor(pid) == {1, 2}
      refute BufferProcess.dirty?(pid)
    end

    test "move_if_possible reports successful moves and boundaries" do
      pid = start_supervised!({BufferProcess, content: "ab"})

      assert {:ok, {0, 1}} = BufferProcess.move_if_possible(pid, :right)
      assert :at_boundary = BufferProcess.move_if_possible(pid, :right)
      assert {:ok, {0, 0}} = BufferProcess.move_if_possible(pid, :left)
      assert :at_boundary = BufferProcess.move_if_possible(pid, :left)
      refute BufferProcess.dirty?(pid)
    end

    test "query wrappers expose document lines" do
      {:ok, pid} = BufferProcess.start_link(content: "a\nb\nc\nd\ne")

      assert BufferProcess.lines(pid, 1, 3) == ["b", "c", "d"]
      assert BufferProcess.line_count(pid) == 5
    end

    test "sparse line reads omit missing lines and follow edits that shift later offsets" do
      pid = start_supervised!({BufferProcess, content: "a\nb\nc\nd\ne\n"})
      requested = [5, 9, 0, 4, 4]

      assert Buffer.lines_at(pid, requested) == %{0 => "a", 4 => "e", 5 => ""}
      assert :ok = BufferProcess.insert_text(pid, "é")
      assert Buffer.lines_at(pid, requested) == %{0 => "éa", 4 => "e", 5 => ""}
    end

    test "invalid sparse line indices raise in the caller without stopping the buffer" do
      pid = start_supervised!({BufferProcess, content: "first\nsecond"})

      for invalid <- [-1, 0.5] do
        assert_raise ArgumentError, fn -> Buffer.lines_at(pid, [0, invalid]) end
      end

      assert Buffer.lines_at(pid, [1]) == %{1 => "second"}
    end
  end

  describe "save/1" do
    test "saves content to file and clears dirty flag", %{tmp_dir: tmp_dir} do
      path = Path.join(tmp_dir, "save_test.txt")
      File.write!(path, "original")

      {:ok, pid} = BufferProcess.start_link(file_path: path)
      BufferProcess.insert_char(pid, "X")
      assert BufferProcess.dirty?(pid)

      :ok = BufferProcess.save(pid)
      refute BufferProcess.dirty?(pid)
      assert File.read!(path) == "Xoriginal"
    end

    test "returns error when no file path is set" do
      {:ok, pid} = BufferProcess.start_link(content: "scratch")
      BufferProcess.insert_char(pid, "x")
      assert {:error, :no_file_path} = BufferProcess.save(pid)
    end

    test "creates parent directories if needed", %{tmp_dir: tmp_dir} do
      path = Path.join([tmp_dir, "nested", "dir", "file.txt"])

      {:ok, pid} = BufferProcess.start_link(file_path: path)
      BufferProcess.insert_char(pid, "hello")
      :ok = BufferProcess.save(pid)

      assert File.read!(path) == "hello"
    end
  end

  describe "save_as/2" do
    test "saves to a new path and updates file_path", %{tmp_dir: tmp_dir} do
      path = Path.join(tmp_dir, "save_as_test.txt")

      {:ok, pid} = BufferProcess.start_link(content: "content")
      BufferProcess.insert_char(pid, "X")

      :ok = BufferProcess.save_as(pid, path)
      assert BufferProcess.file_path(pid) == path
      refute BufferProcess.dirty?(pid)
      assert File.read!(path) == "Xcontent"
    end
  end

  describe "retarget_path/2" do
    test "retargets a clean buffer without writing content", %{tmp_dir: tmp_dir} do
      source = Path.join(tmp_dir, "source.txt")
      target = Path.join(tmp_dir, "target.txt")
      File.write!(source, "alpha")

      {:ok, pid} = BufferProcess.start_link(file_path: source)

      assert :ok = BufferProcess.retarget_path(pid, target)
      assert BufferProcess.file_path(pid) == target
      refute BufferProcess.dirty?(pid)
      assert File.exists?(source)
      refute File.exists?(target)
      assert :not_found = BufferProcess.pid_for_path(source)
      assert {:ok, ^pid} = BufferProcess.pid_for_path(target)
    end

    test "retargets a dirty buffer and preserves dirty state until explicit save", %{
      tmp_dir: tmp_dir
    } do
      source = Path.join(tmp_dir, "source.txt")
      target = Path.join(tmp_dir, "target.txt")
      File.write!(source, "alpha")

      {:ok, pid} = BufferProcess.start_link(file_path: source)
      BufferProcess.replace_content(pid, "dirty", :user)
      assert BufferProcess.dirty?(pid)

      assert :ok = BufferProcess.retarget_path(pid, target)
      assert BufferProcess.file_path(pid) == target
      assert BufferProcess.dirty?(pid)
      assert File.read!(source) == "alpha"
      refute File.exists?(target)

      assert :ok = BufferProcess.save(pid)
      assert File.read!(target) == "dirty"
      assert File.exists?(source)
    end

    test "retarget_path/2 updates registry for nowrite buffers and still blocks save", %{
      tmp_dir: tmp_dir
    } do
      source = Path.join(tmp_dir, "source.txt")
      target = Path.join(tmp_dir, "target.txt")
      File.write!(source, "display only")

      {:ok, pid} = BufferProcess.start_link(file_path: source, buffer_type: :nowrite)
      assert BufferProcess.buffer_type(pid) == :nowrite
      assert {:ok, ^pid} = Buffer.pid_for_path(source)

      assert :ok = Buffer.retarget_path(pid, target)
      assert BufferProcess.file_path(pid) == target
      assert BufferProcess.buffer_type(pid) == :nowrite
      assert :not_found = Buffer.pid_for_path(source)
      assert {:ok, ^pid} = Buffer.pid_for_path(target)
      assert Buffer.save(pid) == {:error, :buffer_not_saveable}
    end

    @tag :tmp_dir
    test "a buffer that has just died is not found, although the registry still lists it for a moment",
         %{tmp_dir: dir} do
      path = Path.join(dir, "died.txt")
      File.write!(path, "content")

      for _round <- 1..50 do
        pid = start_supervised!({BufferProcess, file_path: path}, id: make_ref())
        assert {:ok, ^pid} = BufferProcess.pid_for_path(path)
        assert {:ok, ^pid} = BufferProcess.pid_for_file(path)

        monitor = Process.monitor(pid)
        Process.exit(pid, :kill)
        assert_receive {:DOWN, ^monitor, :process, ^pid, :killed}

        # The registry removes the entry on its own schedule; the lookups do not wait for it.
        assert BufferProcess.pid_for_path(path) == :not_found
        assert BufferProcess.pid_for_file(path) == :not_found
      end
    end
  end

  describe "special buffer properties" do
    test "metadata accessors expose configured flags" do
      {:ok, default} = BufferProcess.start_link(content: "hello")

      {:ok, configured} =
        BufferProcess.start_link(
          content: "",
          buffer_name: "*Messages*",
          unlisted: true,
          persistent: true
        )

      assert BufferProcess.buffer_name(default) == nil
      refute BufferProcess.read_only?(default)
      assert BufferProcess.buffer_name(configured) == "*Messages*"
      assert BufferProcess.unlisted?(configured)
      assert BufferProcess.persistent?(configured)
    end

    test "read-only buffers reject mutating APIs except append" do
      cases = [
        {"insert_char", "hello", fn pid -> BufferProcess.insert_char(pid, "x") end},
        {"apply_edit", "hello", fn pid -> BufferProcess.apply_edit(pid, 0, 0, 0, 0, "x") end},
        {"replace_lines", "hello", fn pid -> BufferProcess.replace_lines(pid, 0, 0, "x") end},
        {"delete_before", "hello",
         fn pid ->
           BufferProcess.move(pid, :right)
           BufferProcess.delete_before(pid)
         end},
        {"delete_at", "hello", fn pid -> BufferProcess.delete_at(pid) end},
        {"replace_content", "hello", fn pid -> BufferProcess.replace_content(pid, "new") end},
        {"delete_range", "hello", fn pid -> BufferProcess.delete_range(pid, {0, 0}, {0, 3}) end},
        {"delete character operator", "hello",
         fn pid -> BufferProcess.apply_char_operator(pid, :f, "o", 1, :initial, :delete) end},
        {"change character operator", "hello",
         fn pid -> BufferProcess.apply_char_operator(pid, :f, "o", 1, :initial, :change) end},
        {"delete_lines", "a\nb\nc", fn pid -> BufferProcess.delete_lines(pid, 0, 0) end},
        {"clear_line", "hello", fn pid -> BufferProcess.clear_line(pid, 0) end}
      ]

      for {name, content, operation} <- cases do
        {:ok, pid} = BufferProcess.start_link(content: content, read_only: true)
        assert operation.(pid) == {:error, :read_only}, name
        assert BufferProcess.content(pid) == content, name
      end

      {:ok, pid} = BufferProcess.start_link(content: "hello", read_only: true)
      assert BufferProcess.append(pid, "\nworld") == :ok
      assert BufferProcess.content(pid) == "hello\nworld"
    end

    test "a read-only character yank returns the complete current grapheme range" do
      pid = start_supervised!({BufferProcess, content: "abe\u0301c", read_only: true})
      :ok = BufferProcess.move_to(pid, {0, 5})

      assert {:ok, "e\u0301", {0, 2}, {0, 2}} =
               BufferProcess.apply_char_operator(pid, :F, "e", 1, :initial, :yank)

      assert BufferProcess.content(pid) == "abe\u0301c"
      assert BufferProcess.cursor(pid) == {0, 2}
    end

    test "character line edit rejects later document, cursor, or protection changes" do
      edit = %{start_col: 0, remove_bytes: 2, replacement: "", undo_col: 0, cursor_col: 0}

      cases = [
        {fn pid -> BufferProcess.replace_content(pid, "  unrelated\n  c,d") end, :stale,
         "  unrelated\n  c,d", {0, 0}},
        {fn pid -> BufferProcess.move_to(pid, {1, 2}) end, :stale, "  a,b\n  c,d", {1, 2}},
        {fn pid -> BufferProcess.set_read_only(pid, true) end, :read_only, "  a,b\n  c,d", {0, 0}}
      ]

      for {mutate, reason, expected_text, expected_cursor} <- cases do
        pid =
          start_supervised!(
            Supervisor.child_spec({BufferProcess, content: "  a,b\n  c,d"}, id: make_ref())
          )

        assert {:ok, target, {0, 0}, "  a,b"} =
                 BufferProcess.capture_char_line_target(pid, :f, ",", 1, :initial)

        :ok = mutate.(pid)
        assert {:error, ^reason} = BufferProcess.commit_char_line_edit(pid, target, edit)
        assert BufferProcess.content(pid) == expected_text
        assert BufferProcess.cursor(pid) == expected_cursor
      end
    end

    @tag :tmp_dir
    test "character line edit identity is bound to its buffer and path", %{tmp_dir: root} do
      edit = %{start_col: 0, remove_bytes: 2, replacement: "", undo_col: 0, cursor_col: 0}
      source = Path.join(root, "original.txt")
      File.write!(source, "  a,b")

      pid =
        start_supervised!(
          Supervisor.child_spec({BufferProcess, content: "  a,b", file_path: source},
            id: :original
          )
        )

      other =
        start_supervised!(Supervisor.child_spec({BufferProcess, content: "  a,b"}, id: :other))

      peer =
        start_supervised!(Supervisor.child_spec({BufferProcess, content: "  a,b"}, id: :peer))

      assert {:ok, unnamed, {0, 0}, "  a,b"} =
               BufferProcess.capture_char_line_target(other, :f, ",", 1, :initial)

      assert {:error, :stale} = BufferProcess.commit_char_line_edit(peer, unnamed, edit)
      assert BufferProcess.content(peer) == "  a,b"

      assert {:ok, target, {0, 0}, "  a,b"} =
               BufferProcess.capture_char_line_target(pid, :f, ",", 1, :initial)

      :ok = BufferProcess.retarget_path(pid, Path.join(root, "renamed.txt"))
      assert {:error, :stale} = BufferProcess.commit_char_line_edit(pid, target, edit)
      assert BufferProcess.content(pid) == "  a,b"

      assert {:ok, current, {0, 0}, "  a,b"} =
               BufferProcess.capture_char_line_target(pid, :f, ",", 1, :initial)

      assert :ok = BufferProcess.commit_char_line_edit(pid, current, edit)
      assert BufferProcess.content(pid) == "a,b"
    end

    test "render_snapshot includes name and read_only" do
      {:ok, pid} = BufferProcess.start_link(content: "hi", buffer_name: "*test*", read_only: true)
      snap = BufferProcess.render_snapshot(pid, 0, 10)
      assert snap.name == "*test*"
      assert snap.read_only == true
    end
  end

  describe "snapshot/1" do
    test "returns the underlying Document struct" do
      {:ok, pid} = BufferProcess.start_link(content: "hello\nworld")
      gb = BufferProcess.snapshot(pid)

      assert %Document{} = gb
      assert Document.content(gb) == "hello\nworld"
      assert Document.cursor(gb) == {0, 0}
      assert Document.line_count(gb) == 2
    end

    test "snapshot reflects cursor position" do
      {:ok, pid} = BufferProcess.start_link(content: "hello\nworld")
      BufferProcess.move_to(pid, {1, 3})
      gb = BufferProcess.snapshot(pid)

      assert Document.cursor(gb) == {1, 3}
    end
  end

  describe "commit_snapshot/2" do
    test "replaces buffer content and marks dirty" do
      {:ok, pid} = BufferProcess.start_link(content: "hello")
      gb = BufferProcess.snapshot(pid)
      new_gb = Document.insert_text(gb, "X")

      assert :ok = BufferProcess.commit_snapshot(pid, new_gb)
      assert BufferProcess.content(pid) == "Xhello"
      assert BufferProcess.dirty?(pid)
    end

    test "pushes undo state so changes can be undone" do
      {:ok, pid} = BufferProcess.start_link(content: "hello")
      gb = BufferProcess.snapshot(pid)
      new_gb = Document.insert_text(gb, "X")

      BufferProcess.commit_snapshot(pid, new_gb)
      assert BufferProcess.content(pid) == "Xhello"

      BufferProcess.undo(pid)
      assert BufferProcess.content(pid) == "hello"
    end

    test "returns error on read-only buffer" do
      {:ok, pid} = BufferProcess.start_link(content: "hello", read_only: true)
      gb = BufferProcess.snapshot(pid)
      new_gb = Document.insert_text(gb, "X")

      assert {:error, :read_only} = BufferProcess.commit_snapshot(pid, new_gb)
      assert BufferProcess.content(pid) == "hello"
    end

    test "round-trip preserves buffer identity" do
      {:ok, pid} = BufferProcess.start_link(content: "hello\nworld")
      BufferProcess.move_to(pid, {1, 2})
      gb = BufferProcess.snapshot(pid)

      BufferProcess.commit_snapshot(pid, gb)
      assert BufferProcess.content(pid) == "hello\nworld"
      assert BufferProcess.cursor(pid) == {1, 2}
    end
  end

  describe "apply_edits/2" do
    test "applies multiple edits in a single call" do
      {:ok, pid} = BufferProcess.start_link(content: "aaa\nbbb\nccc")

      # Replace "aaa" with "AAA" and "ccc" with "CCC"
      edits = [
        {{0, 0}, {0, 2}, "AAA"},
        {{2, 0}, {2, 2}, "CCC"}
      ]

      assert :ok = BufferProcess.apply_edits(pid, edits)
      assert BufferProcess.content(pid) == "AAA\nbbb\nCCC"
    end

    test "produces a single undo entry for all edits" do
      {:ok, pid} = BufferProcess.start_link(content: "aaa\nbbb\nccc")

      edits = [
        {{0, 0}, {0, 2}, "AAA"},
        {{2, 0}, {2, 2}, "CCC"}
      ]

      BufferProcess.apply_edits(pid, edits)
      assert BufferProcess.content(pid) == "AAA\nbbb\nCCC"

      # One undo reverts all edits
      BufferProcess.undo(pid)
      assert BufferProcess.content(pid) == "aaa\nbbb\nccc"
    end

    test "empty edit list is a no-op" do
      {:ok, pid} = BufferProcess.start_link(content: "hello")
      BufferProcess.apply_edits(pid, [])
      assert BufferProcess.content(pid) == "hello"
      refute BufferProcess.dirty?(pid)
    end

    test "returns error on read-only buffer" do
      {:ok, pid} = BufferProcess.start_link(content: "hello", read_only: true)
      assert {:error, :read_only} = BufferProcess.apply_edits(pid, [{{0, 0}, {0, 0}, "X"}])
    end

    test "replays unsorted variable-length edits on the same line through undo and redo" do
      {:ok, pid} = BufferProcess.start_link(content: "abcdefghij")

      edits = [
        {{0, 1}, {0, 2}, "LMNOP"},
        {{0, 6}, {0, 8}, "W"}
      ]

      assert :ok = BufferProcess.apply_edits(pid, edits)
      assert BufferProcess.content(pid) == "aLMNOPdefWj"

      BufferProcess.undo(pid)
      assert BufferProcess.content(pid) == "abcdefghij"

      BufferProcess.redo(pid)
      assert BufferProcess.content(pid) == "aLMNOPdefWj"
    end
  end

  describe "apply_edits/3 batch contract" do
    # The sequential control is the pre-change algorithm. The batch mixes separated edits, which
    # apply in one pass, with an overlapping pair and a line past the end, which apply one at a
    # time, over Unicode and CRLF text.
    setup do
      lines = for n <- 0..399, do: "l#{n} é字 😀 e\u0301 word#{n}"
      text = Enum.join(lines, "\r\n") <> "\n"

      # Ascending order, so the batch arrives unsorted.
      separated = for n <- 0..399//2, do: {{n, 0}, {n, 1}, "L#{n}\n"}

      edits =
        [
          {{10, 19}, {10, 22}, "ü"},
          {{10, 21}, {10, 24}, "XY"},
          {{900, 0}, {900, 0}, "tail"}
        ] ++ separated

      doc = text |> Document.new() |> Document.move_to({5, 3})

      {:ok, expected, _patches} =
        Minga.Test.SequentialRangeReplace.replace_ranges_with_patches(doc, edits)

      %{text: text, edits: edits, expected: expected}
    end

    test "matches the sequential result, bumps the version once, and undoes and redoes as one entry",
         %{text: text, edits: edits, expected: expected} do
      pid = start_supervised!({BufferProcess, content: text})
      BufferProcess.move_to(pid, {5, 3})
      version = BufferProcess.version(pid)

      assert :ok = BufferProcess.apply_edits(pid, edits)
      assert BufferProcess.content(pid) == Document.content(expected)
      assert BufferProcess.cursor(pid) == Document.cursor(expected)
      assert BufferProcess.version(pid) == version + 1
      assert BufferProcess.dirty?(pid)

      BufferProcess.undo(pid)
      assert BufferProcess.content(pid) == text
      assert BufferProcess.cursor(pid) == {5, 3}

      BufferProcess.redo(pid)
      assert BufferProcess.content(pid) == Document.content(expected)
      assert BufferProcess.cursor(pid) == Document.cursor(expected)
    end

    test "sends no incremental delta, so delta consumers resynchronize", %{edits: edits} = ctx do
      pid = start_supervised!({BufferProcess, content: ctx.text})
      assert {:ok, []} = BufferProcess.consume_edit_deltas(pid, :lsp)

      assert :ok = BufferProcess.apply_edits(pid, edits)
      assert :reset_required = BufferProcess.consume_edit_deltas(pid, :lsp)
    end
  end

  describe "apply_edits/3 rejection and exact undo" do
    test "rejects overlapping edits that split a code point and changes nothing" do
      pid = start_supervised!({BufferProcess, content: "ab\ncd"})
      BufferProcess.move_to(pid, {1, 1})
      version = BufferProcess.version(pid)

      # The second edit inserts "字"; the first then ends its span inside it.
      edits = [{{0, 0}, {0, 2}, ""}, {{0, 1}, {0, 1}, "字"}]

      assert BufferProcess.apply_edits(pid, edits) == {:error, {:edit_failed, 0, :invalid_utf8}}
      assert BufferProcess.content(pid) == "ab\ncd"
      assert BufferProcess.cursor(pid) == {1, 1}
      assert BufferProcess.version(pid) == version
      refute BufferProcess.dirty?(pid)

      # No history entry was recorded, so undo has nothing to do.
      assert BufferProcess.undo(pid) == :ok
      assert BufferProcess.content(pid) == "ab\ncd"
    end

    test "a column past the line end deletes and inserts at the line end, and undo is exact" do
      pid = start_supervised!({BufferProcess, content: "ab\ncd"})
      BufferProcess.move_to(pid, {1, 1})

      assert :ok = BufferProcess.apply_edits(pid, [{{0, 5}, {0, 5}, "Z"}])
      assert BufferProcess.content(pid) == "abZcd"

      assert BufferProcess.undo(pid) == :ok
      assert BufferProcess.content(pid) == "ab\ncd"
      assert BufferProcess.cursor(pid) == {1, 1}

      assert BufferProcess.redo(pid) == :ok
      assert BufferProcess.content(pid) == "abZcd"
    end

    property "apply, undo, and redo round-trip through the buffer, or the batch changes nothing" do
      fragments = ["a", "é", "e\u0301", "字", "😀", "\n", "\r\n", "ᄀ", "ᅡ"]

      check all(
              text <- map(list_of(member_of(fragments), max_length: 12), &Enum.join/1),
              edits <-
                list_of(
                  tuple(
                    {tuple({integer(0..3), integer(0..14)}),
                     tuple({integer(0..3), integer(0..14)}),
                     one_of([constant(""), member_of(fragments)])}
                  ),
                  min_length: 1,
                  max_length: 5
                ),
              max_runs: 200
            ) do
        {:ok, pid} = BufferProcess.start_link(content: text)
        version = BufferProcess.version(pid)

        case BufferProcess.apply_edits(pid, edits) do
          :ok ->
            edited = BufferProcess.content(pid)
            assert BufferProcess.undo(pid) == :ok
            assert BufferProcess.content(pid) == text
            assert BufferProcess.cursor(pid) == {0, 0}
            assert BufferProcess.redo(pid) == :ok
            assert BufferProcess.content(pid) == edited

          {:error, {:edit_failed, _index, :invalid_utf8}} ->
            assert BufferProcess.content(pid) == text
            assert BufferProcess.version(pid) == version
        end

        GenServer.stop(pid)
      end
    end
  end

  describe "apply_edit/7 rejection and exact undo" do
    test "rejects an edit that would leave invalid UTF-8 and changes nothing" do
      for {text, from, to, replacement} <- [
            # A start column inside "é" (bytes 1..2).
            {"aéb", {0, 2}, {0, 2}, "X"},
            # An end column inside "😀" keeps its trailing bytes.
            {"a😀b", {0, 0}, {0, 2}, ""},
            # A replacement that is not valid UTF-8.
            {"abc", {0, 1}, {0, 1}, <<0xFF>>}
          ] do
        pid = start_supervised!({BufferProcess, content: text}, id: make_ref())
        version = BufferProcess.version(pid)

        assert BufferProcess.apply_edit(
                 pid,
                 elem(from, 0),
                 elem(from, 1),
                 elem(to, 0),
                 elem(to, 1),
                 replacement
               ) ==
                 {:error, :invalid_utf8}

        assert BufferProcess.content(pid) == text
        assert BufferProcess.version(pid) == version
        refute BufferProcess.dirty?(pid)
      end
    end

    test "a malformed edit returns an error and the buffer keeps serving" do
      pid = start_supervised!({BufferProcess, content: "abc"})

      assert BufferProcess.apply_edit(pid, 0, 0, 0, 1, :not_text) == {:error, :malformed_edit}
      assert BufferProcess.apply_edit(pid, 0, -1, 0, 1, "x") == {:error, :malformed_edit}
      assert BufferProcess.apply_edit(pid, 0, 0, nil, 1, "x") == {:error, :malformed_edit}

      assert BufferProcess.apply_edits(pid, [{{0, 0}, {0, 0}, "x"}, {{0, 0}, "x"}]) ==
               {:error, {:edit_failed, 1, :malformed_edit}}

      assert BufferProcess.apply_edits(pid, [{{0, 0}, {0, 0}, 42}]) ==
               {:error, {:edit_failed, 0, :malformed_edit}}

      assert BufferProcess.content(pid) == "abc"
      assert :ok = BufferProcess.apply_edit(pid, 0, 0, 0, 0, "X")
      assert BufferProcess.content(pid) == "Xbc"
    end

    test "a column past a CRLF line end replaces the whole CRLF, like an LF, and undo is exact" do
      pid = start_supervised!({BufferProcess, content: "ab\r\ncd"})

      assert :ok = BufferProcess.apply_edit(pid, 0, 9, 0, 9, "Z")
      assert BufferProcess.content(pid) == "abZcd"

      assert BufferProcess.undo(pid) == :ok
      assert BufferProcess.content(pid) == "ab\r\ncd"
    end

    property "apply, undo, and redo round-trip through the buffer, or the edit changes nothing" do
      fragments = ["a", "é", "e\u0301", "字", "😀", "🇺🇸", "\n", "\r\n", "ᄀ", "ᅡ"]

      check all(
              text <- map(list_of(member_of(fragments), max_length: 12), &Enum.join/1),
              {from_line, from_col} <- tuple({integer(0..3), integer(0..16)}),
              {to_line, to_col} <- tuple({integer(0..3), integer(0..16)}),
              replacement <- one_of([constant(""), member_of(fragments)]),
              max_runs: 300
            ) do
        {:ok, pid} = BufferProcess.start_link(content: text)
        version = BufferProcess.version(pid)

        case BufferProcess.apply_edit(pid, from_line, from_col, to_line, to_col, replacement) do
          :ok ->
            edited = BufferProcess.content(pid)
            assert String.valid?(edited)
            # Line ends exclude the CR of a CRLF, so an edit never leaves a lone CR.
            refute edited =~ ~r/\r(?!\n)/u
            assert BufferProcess.undo(pid) == :ok
            assert BufferProcess.content(pid) == text
            assert BufferProcess.cursor(pid) == {0, 0}
            assert BufferProcess.redo(pid) == :ok
            assert BufferProcess.content(pid) == edited

          {:error, :invalid_utf8} ->
            assert BufferProcess.content(pid) == text
            assert BufferProcess.version(pid) == version
        end

        GenServer.stop(pid)
      end
    end
  end

  describe "buffer_type" do
    test "buffer type controls read-only defaults" do
      {:ok, file} = BufferProcess.start_link()
      {:ok, nofile} = BufferProcess.start_link(buffer_type: :nofile, content: "read only content")

      {:ok, editable_nofile} =
        BufferProcess.start_link(buffer_type: :nofile, read_only: false, content: "editable")

      {:ok, nowrite} = BufferProcess.start_link(buffer_type: :nowrite, content: "display only")

      assert BufferProcess.buffer_type(file) == :file
      assert BufferProcess.buffer_type(nofile) == :nofile
      assert BufferProcess.read_only?(nofile)
      refute BufferProcess.read_only?(editable_nofile)
      assert BufferProcess.buffer_type(nowrite) == :nowrite
      refute BufferProcess.read_only?(nowrite)
    end

    test "unsaveable buffer types block save APIs" do
      for type <- [:nofile, :nowrite] do
        {:ok, pid} = BufferProcess.start_link(buffer_type: type, content: "no save")
        assert BufferProcess.save(pid) == {:error, :buffer_not_saveable}
        assert BufferProcess.force_save(pid) == {:error, :buffer_not_saveable}
      end
    end

    test "file buffers save normally", %{tmp_dir: tmp_dir} do
      path = Path.join(tmp_dir, "saveable.txt")
      File.write!(path, "original")
      {:ok, pid} = BufferProcess.start_link(file_path: path, buffer_type: :file)
      BufferProcess.insert_char(pid, "x")
      assert BufferProcess.save(pid) == :ok
    end

    test "render_snapshot exposes type, options, decorations, and version metadata" do
      {:ok, nofile} = BufferProcess.start_link(buffer_type: :nofile, content: "hello\nworld")

      assert %Minga.Buffer.RenderSnapshot{buffer_type: :nofile} =
               BufferProcess.render_snapshot(nofile, 0, 10)

      {:ok, editable} = BufferProcess.start_link(content: "hello")
      assert {:ok, true} = BufferProcess.set_option(editable, :wrap, true)

      _decoration_id =
        BufferProcess.add_block_decoration(editable, 0,
          placement: :below,
          render: fn _width -> [{"note", []}] end
        )

      snap1 = BufferProcess.render_snapshot(editable, 0, 10)
      BufferProcess.insert_char(editable, "x")
      snap2 = BufferProcess.render_snapshot(editable, 0, 10)

      assert snap1.options.wrap
      assert snap1.decorations.block_decorations != []
      assert snap2.version > snap1.version
    end
  end

  describe "undo coalescing" do
    test "rapid edits within coalescing window produce one undo entry" do
      {:ok, pid} = BufferProcess.start_link(content: "hello")

      # Multiple rapid inserts without breaking coalescing
      BufferProcess.insert_char(pid, "a")
      BufferProcess.insert_char(pid, "b")
      BufferProcess.insert_char(pid, "c")
      assert BufferProcess.content(pid) == "abchello"

      # One undo reverts all three
      BufferProcess.undo(pid)
      assert BufferProcess.content(pid) == "hello"
    end

    test "break_undo_coalescing creates separate undo entries" do
      {:ok, pid} = BufferProcess.start_link(content: "hello")

      BufferProcess.insert_char(pid, "a")
      BufferProcess.break_undo_coalescing(pid)
      BufferProcess.insert_char(pid, "b")

      assert BufferProcess.content(pid) == "abhello"

      # First undo reverts "b" only
      BufferProcess.undo(pid)
      assert BufferProcess.content(pid) == "ahello"

      # Second undo reverts "a"
      BufferProcess.undo(pid)
      assert BufferProcess.content(pid) == "hello"
    end
  end

  describe "dirty flag after undo/redo (#475)" do
    @tag :tmp_dir
    test "undo back to saved state clears dirty flag", %{tmp_dir: tmp_dir} do
      path = Path.join(tmp_dir, "undo_dirty.txt")
      File.write!(path, "original")
      {:ok, pid} = BufferProcess.start_link(file_path: path)

      refute BufferProcess.dirty?(pid)

      # Edit and verify dirty
      BufferProcess.insert_char(pid, "X")
      assert BufferProcess.dirty?(pid)

      # Undo back to saved state
      BufferProcess.undo(pid)
      assert BufferProcess.content(pid) == "original"
      refute BufferProcess.dirty?(pid)
    end

    @tag :tmp_dir
    test "redo after undo restores dirty flag", %{tmp_dir: tmp_dir} do
      path = Path.join(tmp_dir, "redo_dirty.txt")
      File.write!(path, "original")
      {:ok, pid} = BufferProcess.start_link(file_path: path)

      BufferProcess.insert_char(pid, "X")
      assert BufferProcess.dirty?(pid)

      BufferProcess.undo(pid)
      refute BufferProcess.dirty?(pid)

      BufferProcess.redo(pid)
      assert BufferProcess.dirty?(pid)
    end

    @tag :tmp_dir
    test "save then edit then undo clears dirty", %{tmp_dir: tmp_dir} do
      path = Path.join(tmp_dir, "save_undo.txt")
      File.write!(path, "start")
      {:ok, pid} = BufferProcess.start_link(file_path: path)

      # Edit and save
      BufferProcess.insert_char(pid, "A")
      assert BufferProcess.dirty?(pid)
      :ok = BufferProcess.save(pid)
      refute BufferProcess.dirty?(pid)

      # Edit again
      BufferProcess.break_undo_coalescing(pid)
      BufferProcess.insert_char(pid, "B")
      assert BufferProcess.dirty?(pid)

      # Undo the second edit, back to saved state
      BufferProcess.undo(pid)
      refute BufferProcess.dirty?(pid)
    end

    test "pathless file buffer edit then undo returns to clean" do
      {:ok, pid} = BufferProcess.start_link(content: "text")

      refute BufferProcess.dirty?(pid)
      BufferProcess.insert_char(pid, "X")
      assert BufferProcess.dirty?(pid)

      BufferProcess.undo(pid)

      refute BufferProcess.dirty?(pid),
             "pathless buffer should be clean after undoing to initial state"
    end
  end

  describe "undo source metadata" do
    test "edits tag undo source by caller, and Minga's edits stay off your undo stack" do
      cases = [
        {:user, "hello", fn pid -> BufferProcess.insert_char(pid, "X") end},
        {nil, "hello world",
         fn pid -> BufferProcess.find_and_replace(pid, "hello", "goodbye", @minga) end},
        {nil, "hello world", fn pid -> conditional_batch(pid, [{"hello", "goodbye"}]) end},
        {:lsp, "hello",
         fn pid -> BufferProcess.apply_edits(pid, [{{0, 0}, {0, 5}, "goodbye"}]) end}
      ]

      for {source, content, operation} <- cases do
        pid =
          start_supervised!({BufferProcess, content: content},
            id: {:source_case, source, :erlang.unique_integer([:positive])}
          )

        assert BufferProcess.last_undo_source(pid) == nil
        assert BufferProcess.last_redo_source(pid) == nil

        operation.(pid)

        assert BufferProcess.last_undo_source(pid) == source
      end
    end

    test "source metadata survives undo/redo round-trip" do
      pid = start_supervised!({BufferProcess, content: "hello world"})
      BufferProcess.apply_edits(pid, [{{0, 0}, {0, 5}, "goodbye"}])

      # Undo pops the language server's group and creates a redo entry carrying the source
      BufferProcess.undo(pid)
      assert BufferProcess.last_redo_source(pid) == :lsp

      # Redo pushes it back to undo history
      BufferProcess.redo(pid)
      assert BufferProcess.last_undo_source(pid) == :lsp
    end

    test "find_and_replace redo reapplies multiline replacements" do
      pid = start_supervised!({BufferProcess, content: "alpha\nbeta\ngamma"})

      assert {:ok, _} = BufferProcess.find_and_replace(pid, "beta", "one\ntwo", :user)
      assert BufferProcess.content(pid) == "alpha\none\ntwo\ngamma"

      BufferProcess.undo(pid)
      assert BufferProcess.content(pid) == "alpha\nbeta\ngamma"

      BufferProcess.redo(pid)
      assert BufferProcess.content(pid) == "alpha\none\ntwo\ngamma"
    end

    test "conditional batch redo reapplies unicode replacements" do
      pid = start_supervised!({BufferProcess, content: "hello café world"})

      assert {:ok, %{before: "hello café world", after: "hello 茶 world"}} =
               conditional_batch(pid, [{"café", "茶"}], :user)

      assert BufferProcess.content(pid) == "hello 茶 world"

      BufferProcess.undo(pid)
      assert BufferProcess.content(pid) == "hello café world"

      BufferProcess.redo(pid)
      assert BufferProcess.content(pid) == "hello 茶 world"
    end

    test "replace_content records explicit and default sources" do
      pid = start_supervised!({BufferProcess, content: "hello"})
      BufferProcess.replace_content(pid, "goodbye", :lsp)
      assert BufferProcess.last_undo_source(pid) == :lsp

      pid = start_supervised!({BufferProcess, content: "hello"}, id: :default_source_buffer)
      BufferProcess.replace_content(pid, "goodbye")
      assert BufferProcess.last_undo_source(pid) == :user
    end

    test "content_with_version captures a matching content and version pair" do
      pid = start_supervised!({BufferProcess, content: "hello"})

      assert {"hello", version} = Buffer.content_with_version(pid)
      assert version == Buffer.version(pid)

      Buffer.insert_text(pid, "!")
      assert {"!hello", next_version} = Buffer.content_with_version(pid)
      assert next_version == version + 1
    end

    test "content_on_lines_with_version atomically bounds a selected range" do
      pid = start_supervised!({BufferProcess, content: "zero\none\ntwo\nthree"})

      assert {"one\ntwo", 2, 4, version, true} =
               Buffer.content_on_lines_with_version(pid, 1, 2, 100)

      assert version == Buffer.version(pid)

      assert {"one", 2, 4, ^version, false} =
               Buffer.content_on_lines_with_version(pid, 1, 2, 3)
    end

    test "replace_content_if_version atomically replaces the expected version" do
      pid = start_supervised!({BufferProcess, content: "hello\nworld"})
      Buffer.move_to(pid, {1, 4})
      version = Buffer.version(pid)

      assert {:ok, committed_version} =
               Buffer.replace_content_if_version(pid, version, "goodbye", :lsp)

      assert Buffer.content(pid) == "goodbye"
      assert Buffer.cursor(pid) == {0, 4}
      assert Buffer.version(pid) == version + 1
      assert committed_version == version + 1
      assert BufferProcess.last_undo_source(pid) == :lsp
    end

    test "replace_content_if_version leaves all buffer state unchanged when stale" do
      pid = start_supervised!({BufferProcess, content: "hello"})
      stale_version = Buffer.version(pid)
      Buffer.move_to(pid, {0, 3})
      Buffer.insert_text(pid, "!")

      content = Buffer.content(pid)
      cursor = Buffer.cursor(pid)
      version = Buffer.version(pid)
      dirty? = Buffer.dirty?(pid)
      undo_source = BufferProcess.last_undo_source(pid)

      assert {:error, :stale} =
               Buffer.replace_content_if_version(pid, stale_version, "stale", :lsp)

      assert Buffer.content(pid) == content
      assert Buffer.cursor(pid) == cursor
      assert Buffer.version(pid) == version
      assert Buffer.dirty?(pid) == dirty?
      assert BufferProcess.last_undo_source(pid) == undo_source

      assert :ok = Buffer.undo(pid)
      assert Buffer.content(pid) == "hello"
    end

    test "replace_content_if_version rejects read-only buffers without mutation" do
      pid = start_supervised!({BufferProcess, content: "hello", read_only: true})
      version = Buffer.version(pid)

      assert {:error, :read_only} =
               Buffer.replace_content_if_version(pid, version, "goodbye", :lsp)

      assert Buffer.content(pid) == "hello"
      assert Buffer.version(pid) == version
      refute Buffer.dirty?(pid)
    end

    test "a queued prior mutation makes version-checked replacement stale" do
      pid = start_supervised!({BufferProcess, content: "hello"})
      expected_version = Buffer.version(pid)
      insert_tag = make_ref()
      replace_tag = make_ref()

      send(
        pid,
        {:"$gen_call", {self(), insert_tag}, {:insert_text, "!", Minga.Buffer.EditSource.user()}}
      )

      send(
        pid,
        {:"$gen_call", {self(), replace_tag},
         {:replace_content_if_version, expected_version, "stale", :lsp}}
      )

      assert_receive {^insert_tag, :ok}
      assert_receive {^replace_tag, {:error, :stale}}
      assert Buffer.content(pid) == "!hello"
    end

    test "generated replacement APIs clear stale undo history" do
      cases = [
        {"generated", fn pid -> BufferProcess.replace_generated_content(pid, "generated") end},
        {"decorated",
         fn pid ->
           BufferProcess.replace_content_with_decorations(pid, "decorated", fn decs -> decs end)
         end}
      ]

      for {expected_content, operation} <- cases do
        pid =
          start_supervised!({BufferProcess, content: "hello"},
            id: {:generated_replace, expected_content}
          )

        BufferProcess.insert_char(pid, "X")
        assert BufferProcess.content(pid) == "Xhello"

        operation.(pid)

        assert BufferProcess.content(pid) == expected_content
        assert BufferProcess.last_undo_source(pid) == nil
        assert BufferProcess.last_redo_source(pid) == nil

        BufferProcess.undo(pid)
        assert BufferProcess.content(pid) == expected_content
      end
    end

    test "your undo is blocked where a later Minga step rewrote your text" do
      pid = start_supervised!({BufferProcess, content: "hello world"})

      BufferProcess.insert_char(pid, "X")
      BufferProcess.break_undo_coalescing(pid)
      BufferProcess.find_and_replace(pid, "Xhello", "goodbye", @minga)
      assert BufferProcess.last_undo_source(pid) == :user

      assert BufferProcess.undo(pid) == {:blocked, {:overlaps, @minga}}
      assert BufferProcess.content(pid) == "goodbye world"

      assert {:ok, 1} = BufferProcess.undo_agent_session(pid)
      assert :ok = BufferProcess.undo(pid)
      assert BufferProcess.content(pid) == "hello world"
    end
  end

  describe "merge conflict index" do
    test "conflict snapshot captures content, cursor, and entries from one state" do
      content = "<<<<<<< HEAD\nours\n=======\ntheirs\n>>>>>>> branch"
      pid = start_supervised!({BufferProcess, content: content})
      Buffer.move_to(pid, {1, 2})

      assert {^content, {1, 2}, [entry]} = Buffer.conflict_snapshot(pid)
      assert entry.start_line == 0
      assert entry.end_line == 4
    end

    test "tracks marker edits through undo and redo" do
      content = "<<<<<<< HEAD\nours\n=======\ntheirs\n>>>>>>> branch"
      pid = start_supervised!({BufferProcess, content: content})

      assert Buffer.conflict_count(pid) == 1
      Buffer.move_to(pid, {2, 0})
      Buffer.insert_text(pid, "x")
      assert Buffer.conflict_count(pid) == 0

      Buffer.undo(pid)
      assert Buffer.conflict_count(pid) == 1

      Buffer.redo(pid)
      assert Buffer.conflict_count(pid) == 0
    end

    test "full content replacement rebuilds the index" do
      pid = start_supervised!({BufferProcess, content: "plain"})
      conflict = "<<<<<<< HEAD\nours\n=======\ntheirs\n>>>>>>> branch"

      assert Buffer.conflict_count(pid) == 0
      Buffer.replace_content(pid, conflict)
      assert Buffer.conflict_count(pid) == 1
      Buffer.undo(pid)
      assert Buffer.conflict_count(pid) == 0
    end

    test "known-delta find and replace updates marker state while forcing full sync" do
      content = "<<<<<<< HEAD\nours\n=======\ntheirs\n>>>>>>> branch"
      pid = start_supervised!({BufferProcess, content: content})

      assert {:ok, _message} = BufferProcess.find_and_replace(pid, "=======", "changed", @minga)
      assert Buffer.conflict_count(pid) == 0
    end

    test "append indexes completed markers and additional conflict blocks" do
      content = "<<<<<<< HEAD\nours\n=======\ntheirs\n>>>>>>"
      pid = start_supervised!({BufferProcess, content: content, read_only: true})

      assert Buffer.conflict_count(pid) == 0
      assert :ok = Buffer.append(pid, "> branch")
      assert [first] = Buffer.conflicts(pid)
      assert first.incoming_label == "branch"

      assert :ok = Buffer.append(pid, "\n<<<<<<< second\nours\n=======\ntheirs\n>>>>>>> third")
      assert Buffer.conflict_count(pid) == 2
      assert [^first, second] = Buffer.conflicts(pid)
      assert second.start_line == 5
      assert second.incoming_label == "third"
    end

    test "reload rebuilds the index from file content", %{tmp_dir: tmp_dir} do
      path = Path.join(tmp_dir, "conflict.txt")
      File.write!(path, "plain")
      pid = start_supervised!({BufferProcess, file_path: path})
      File.write!(path, "<<<<<<< HEAD\nours\n=======\ntheirs\n>>>>>>> branch")

      assert :ok = BufferProcess.reload(pid)
      assert Buffer.conflict_count(pid) == 1
    end
  end

  describe "clear_line/2" do
    test "returns yanked text, changes content, and supports undo/redo" do
      pid = start_supervised!({BufferProcess, content: "one\ntwo\nthree"})

      assert {:ok, "two"} = BufferProcess.clear_line(pid, 1)
      assert BufferProcess.content(pid) == "one\n\nthree"

      BufferProcess.undo(pid)
      assert BufferProcess.content(pid) == "one\ntwo\nthree"

      BufferProcess.redo(pid)
      assert BufferProcess.content(pid) == "one\n\nthree"
    end

    test "clearing an empty line after an edit round-trip does not record another edit" do
      pid = start_supervised!({BufferProcess, content: "a\n\nb"})
      BufferProcess.move_to(pid, {1, 0})
      BufferProcess.insert_char(pid, "x")
      BufferProcess.break_undo_coalescing(pid)
      BufferProcess.delete_before(pid)
      version = BufferProcess.version(pid)
      dirty? = BufferProcess.dirty?(pid)
      assert [_, _] = consume_edit_deltas(pid, :test)

      assert {:ok, ""} = BufferProcess.clear_line(pid, 1)
      assert BufferProcess.version(pid) == version
      assert BufferProcess.dirty?(pid) == dirty?
      assert [] = consume_edit_deltas(pid, :test)

      BufferProcess.undo(pid)
      assert BufferProcess.content(pid) == "a\nx\nb"
    end
  end

  describe "undo patch memory" do
    test "1000 small undo entries on a 1 MB file stay under 10 MB" do
      content = String.duplicate("a", 1_000_000)
      {:ok, pid} = BufferProcess.start_link(content: content)
      BufferProcess.move_to(pid, {0, byte_size(content)})

      for _ <- 1..1000 do
        BufferProcess.break_undo_coalescing(pid)
        BufferProcess.insert_char(pid, "x")
      end

      undo_bytes = :erlang.external_size(:sys.get_state(pid).undo_history)
      assert undo_bytes < 10 * 1024 * 1024
    end
  end

  describe "edit delta tracking" do
    test "overwrite restoration refuses an intervening move or edit at the same cursor" do
      pid = start_supervised!({BufferProcess, content: "ab\nNEXT"})
      assert {:ok, _, marker, receipt} = BufferProcess.overwrite_at_cursor(pid, "X")

      BufferProcess.move_to(pid, {1, 1})
      assert {:error, :stale} = BufferProcess.restore_overwrite(pid, marker, receipt)
      assert BufferProcess.content(pid) == "Xb\nNEXT"

      BufferProcess.break_undo_coalescing(pid)
      BufferProcess.apply_edit(pid, 0, 0, 0, 0, "Q")
      BufferProcess.move_to(pid, {0, 1})
      assert {:error, :stale} = BufferProcess.restore_overwrite(pid, marker, receipt)
      assert BufferProcess.content(pid) == "Qb\nNEXT"

      assert :ok = BufferProcess.undo(pid)
      BufferProcess.move_to(pid, {0, 1})
      assert {:error, :stale} = BufferProcess.restore_overwrite(pid, marker, receipt)
      assert BufferProcess.content(pid) == "Xb\nNEXT"
    end

    test "file insertion rejects a checkpoint after a move or edit/undo round trip" do
      pid = start_supervised!({BufferProcess, content: "alpha\nbeta\n"})
      checkpoint = BufferProcess.cursor_checkpoint(pid)
      BufferProcess.move_to(pid, {1, 1})

      assert {:error, :stale} =
               BufferProcess.insert_file_lines_if_current(pid, checkpoint, "new\n")

      assert BufferProcess.cursor(pid) == {1, 1}
      assert BufferProcess.content(pid) == "alpha\nbeta\n"

      BufferProcess.move_to(pid, {0, 0})
      BufferProcess.insert_text(pid, "x")
      assert :ok = BufferProcess.undo(pid)
      assert BufferProcess.cursor(pid) == {0, 0}

      assert {:error, :stale} =
               BufferProcess.insert_file_lines_if_current(pid, checkpoint, "new\n")

      assert BufferProcess.content(pid) == "alpha\nbeta\n"
    end

    test "file insertion rejects invalid text without recording an edit" do
      pid = start_supervised!({BufferProcess, content: "alpha\nbeta\n"})
      BufferProcess.move_to(pid, {0, 2})
      checkpoint = BufferProcess.cursor_checkpoint(pid)

      assert {:error, :invalid_range} =
               BufferProcess.insert_file_lines_if_current(pid, checkpoint, <<255>>)

      assert BufferProcess.cursor_checkpoint(pid) == checkpoint
      assert BufferProcess.content(pid) == "alpha\nbeta\n"
      refute BufferProcess.dirty?(pid)
    end

    test "version-checked byte range replacement is Unicode-safe and undoable" do
      {:ok, pid} = BufferProcess.start_link(content: "one café two")
      version = BufferProcess.version(pid)

      assert {:ok, new_version} =
               BufferProcess.replace_byte_range_if_version(pid, version, {0, 4}, 5, "tea")

      assert new_version > version
      assert BufferProcess.content(pid) == "one tea two"
      assert BufferProcess.cursor(pid) == {0, 7}

      assert :ok = BufferProcess.undo(pid)
      assert BufferProcess.content(pid) == "one café two"
      assert BufferProcess.cursor(pid) == {0, 0}
    end

    test "version-checked byte range replacement supports zero-width insertion" do
      {:ok, pid} = BufferProcess.start_link(content: "foo")
      version = BufferProcess.version(pid)

      assert {:ok, _new_version} =
               BufferProcess.replace_byte_range_if_version(pid, version, {0, 0}, 0, "x")

      assert BufferProcess.content(pid) == "xfoo"
      assert BufferProcess.cursor(pid) == {0, 1}
    end

    test "version-checked byte range replacement refuses stale and read-only edits" do
      {:ok, pid} = BufferProcess.start_link(content: "foo")
      stale_version = BufferProcess.version(pid)
      :ok = BufferProcess.insert_text(pid, "x")

      assert {:error, :stale} =
               BufferProcess.replace_byte_range_if_version(pid, stale_version, {0, 0}, 3, "bar")

      assert BufferProcess.content(pid) == "xfoo"
      :ok = BufferProcess.set_read_only(pid, true)

      assert {:error, :read_only} =
               BufferProcess.replace_byte_range_if_version(
                 pid,
                 BufferProcess.version(pid),
                 {0, 1},
                 3,
                 "bar"
               )

      assert BufferProcess.content(pid) == "xfoo"
    end

    test "version-checked byte range replacement rejects invalid spans without crashing" do
      {:ok, pid} = BufferProcess.start_link(content: "café")
      version = BufferProcess.version(pid)

      assert {:error, :invalid_range} =
               BufferProcess.replace_byte_range_if_version(pid, version, {0, 9}, 1, "x")

      assert {:error, :invalid_range} =
               BufferProcess.replace_byte_range_if_version(pid, version, {0, 3}, 1, "x")

      assert {:error, :invalid_range} =
               BufferProcess.replace_byte_range_if_version(pid, version, {-1, 0}, 1, "x")

      assert BufferProcess.content(pid) == "café"
      assert BufferProcess.version(pid) == version
      assert Process.alive?(pid)
    end

    test "insert_char records an insertion delta" do
      {:ok, pid} = BufferProcess.start_link(content: "hello")
      BufferProcess.move_to(pid, {0, 5})
      BufferProcess.insert_char(pid, "!")
      edits = consume_edit_deltas(pid, :test)
      assert [delta] = edits
      assert delta.start_byte == 5
      assert delta.old_end_byte == 5
      assert delta.new_end_byte == 6
      assert delta.inserted_text == "!"
    end

    test "delete_before records a deletion delta" do
      {:ok, pid} = BufferProcess.start_link(content: "hello")
      BufferProcess.move_to(pid, {0, 5})
      BufferProcess.delete_before(pid)
      edits = consume_edit_deltas(pid, :test)
      assert [delta] = edits
      assert delta.start_byte == 4
      assert delta.old_end_byte == 5
      assert delta.new_end_byte == 4
      assert delta.inserted_text == ""
    end

    test "apply_edit records byte-accurate unicode replacement delta" do
      {:ok, pid} = BufferProcess.start_link(content: "aébc")
      BufferProcess.apply_edit(pid, 0, 1, 0, 1, "X")
      edits = consume_edit_deltas(pid, :test)
      assert [delta] = edits
      assert BufferProcess.content(pid) == "aXbc"
      assert delta.start_byte == 1
      assert delta.old_end_byte == 3
      assert delta.new_end_byte == 2
      assert delta.start_position == {0, 1}
      assert delta.old_end_position == {0, 3}
      assert delta.new_end_position == {0, 2}
      assert delta.inserted_text == "X"
    end

    test "multiple edits accumulate in order" do
      {:ok, pid} = BufferProcess.start_link(content: "ab")
      BufferProcess.move_to(pid, {0, 2})
      BufferProcess.insert_char(pid, "c")
      BufferProcess.insert_char(pid, "d")
      edits = consume_edit_deltas(pid, :test)
      assert Enum.count(edits) == 2
      assert [first, second] = edits
      assert first.inserted_text == "c"
      assert second.inserted_text == "d"
    end

    test "delete_range records a deletion delta" do
      {:ok, pid} = BufferProcess.start_link(content: "hello world")
      BufferProcess.delete_range(pid, {0, 5}, {0, 11})
      edits = consume_edit_deltas(pid, :test)
      assert [delta] = edits
      assert delta.start_byte == 5
      assert delta.old_end_byte == 11
      assert delta.new_end_byte == 5
      assert delta.inserted_text == ""
    end

    test "clear_line records a deletion delta" do
      {:ok, pid} = BufferProcess.start_link(content: "hello\nworld")
      assert {:ok, "hello"} = BufferProcess.clear_line(pid, 0)
      edits = consume_edit_deltas(pid, :test)
      assert [delta] = edits
      assert delta.start_byte == 0
      assert delta.old_end_byte == 5
      assert delta.new_end_byte == 0
      assert delta.start_position == {0, 0}
      assert delta.old_end_position == {0, 5}
      assert delta.new_end_position == {0, 0}
      assert delta.inserted_text == ""
    end

    test "undo adds the edit it makes to the pending edits" do
      {:ok, pid} = BufferProcess.start_link(content: "hello")
      BufferProcess.move_to(pid, {0, 5})
      BufferProcess.insert_char(pid, "!")
      assert [_] = consume_edit_deltas(pid, :test)
      # Make another edit then undo
      BufferProcess.insert_char(pid, "?")
      BufferProcess.undo(pid)

      assert [%{inserted_text: "?"}, %{inserted_text: "", start_byte: 5}] =
               consume_edit_deltas(pid, :test)
    end

    test "replace_content adds the edit it makes to the pending edits" do
      {:ok, pid} = BufferProcess.start_link(content: "hello")
      BufferProcess.move_to(pid, {0, 5})
      BufferProcess.insert_char(pid, "!")
      BufferProcess.replace_content(pid, "goodbye")

      assert [%{inserted_text: "!"}, %{inserted_text: "goodbye", start_byte: 0, old_end_byte: 6}] =
               consume_edit_deltas(pid, :test)
    end

    test "replace_content clears stale decorations" do
      {:ok, pid} = BufferProcess.start_link(content: "hello")

      BufferProcess.add_block_decoration(pid, 0,
        placement: :below,
        render: fn _width -> [{"note", []}] end
      )

      assert BufferProcess.render_snapshot(pid, 0, 10).decorations.block_decorations != []

      BufferProcess.replace_content(pid, "goodbye")

      assert BufferProcess.render_snapshot(pid, 0, 10).decorations.block_decorations == []
    end
  end

  # ── Per-consumer consume_edit_deltas ──────────────────────────────────────────────

  describe "per-consumer consume_edit_deltas" do
    test "two consumers independently receive the full set of deltas from the same edit" do
      {:ok, pid} = BufferProcess.start_link(content: "hello")
      BufferProcess.move_to(pid, {0, 5})
      BufferProcess.insert_char(pid, "x")
      BufferProcess.insert_char(pid, "y")

      # Both consumers should see the same 2 deltas
      lsp_deltas = consume_edit_deltas(pid, :lsp)
      hl_deltas = consume_edit_deltas(pid, :highlight)

      assert Enum.count(lsp_deltas) == 2
      assert Enum.count(hl_deltas) == 2
      assert Enum.map(lsp_deltas, & &1.inserted_text) == ["x", "y"]
      assert Enum.map(hl_deltas, & &1.inserted_text) == ["x", "y"]
    end

    test "consume_edit_deltas with consumer_id returns deltas since that consumer's last read" do
      {:ok, pid} = BufferProcess.start_link(content: "hello")
      BufferProcess.move_to(pid, {0, 5})
      BufferProcess.insert_char(pid, "a")
      BufferProcess.insert_char(pid, "b")

      # First flush gets both deltas
      assert [d1, d2] = consume_edit_deltas(pid, :lsp)
      assert d1.inserted_text == "a"
      assert d2.inserted_text == "b"

      # Insert more
      BufferProcess.insert_char(pid, "c")

      # Second flush gets only the new one
      assert [d3] = consume_edit_deltas(pid, :lsp)
      assert d3.inserted_text == "c"
    end

    test "consumers can read at different rates without losing deltas" do
      {:ok, pid} = BufferProcess.start_link(content: "")
      BufferProcess.insert_char(pid, "a")
      BufferProcess.insert_char(pid, "b")
      BufferProcess.insert_char(pid, "c")

      # :lsp reads all 3
      lsp_first = consume_edit_deltas(pid, :lsp)
      assert Enum.count(lsp_first) == 3

      # More edits
      BufferProcess.insert_char(pid, "d")
      BufferProcess.insert_char(pid, "e")

      # :highlight hasn't read yet, should get all 5
      hl_all = consume_edit_deltas(pid, :highlight)
      assert Enum.count(hl_all) == 5
      assert Enum.map(hl_all, & &1.inserted_text) == ["a", "b", "c", "d", "e"]

      # :lsp should get only the 2 new ones
      lsp_second = consume_edit_deltas(pid, :lsp)
      assert Enum.count(lsp_second) == 2
      assert Enum.map(lsp_second, & &1.inserted_text) == ["d", "e"]
    end

    test "log is trimmed after all consumers have read" do
      {:ok, pid} = BufferProcess.start_link(content: "")
      BufferProcess.insert_char(pid, "a")
      BufferProcess.insert_char(pid, "b")

      # Both consumers flush
      consume_edit_deltas(pid, :lsp)
      consume_edit_deltas(pid, :highlight)

      # Once both registered consumers have caught up, the log is trimmed.
      # A new consumer registering after the fact needs a full sync because
      # there is no retained history for its baseline.
      assert :reset_required = BufferProcess.consume_edit_deltas(pid, :late_arrival)
    end

    test "new consumer starts from sequence 0 and gets entire log" do
      {:ok, pid} = BufferProcess.start_link(content: "")
      BufferProcess.insert_char(pid, "a")
      BufferProcess.insert_char(pid, "b")
      BufferProcess.insert_char(pid, "c")

      # :lsp reads all 3
      consume_edit_deltas(pid, :lsp)

      # More edits
      BufferProcess.insert_char(pid, "d")
      BufferProcess.insert_char(pid, "e")

      # New consumer never registered before, but the complete history is still retained.
      new_deltas = consume_edit_deltas(pid, :new_consumer)
      assert Enum.map(new_deltas, & &1.inserted_text) == ["a", "b", "c", "d", "e"]
    end

    test "undo reaches every consumer as one more edit" do
      {:ok, pid} = BufferProcess.start_link(content: "hello")
      BufferProcess.move_to(pid, {0, 5})
      BufferProcess.insert_char(pid, "a")
      BufferProcess.insert_char(pid, "b")

      # :lsp reads
      assert [_, _] = consume_edit_deltas(pid, :lsp)

      # More edits then undo
      BufferProcess.insert_char(pid, "c")
      BufferProcess.undo(pid)

      # Each consumer gets what it has not read yet, the undo last.
      assert [%{inserted_text: "c"}, %{inserted_text: ""}] = consume_edit_deltas(pid, :lsp)

      assert [_a, _b, %{inserted_text: "c"}, %{inserted_text: ""}] =
               consume_edit_deltas(pid, :highlight)
    end

    test "replace_content reaches every consumer as one more edit" do
      {:ok, pid} = BufferProcess.start_link(content: "hello")
      BufferProcess.move_to(pid, {0, 5})
      BufferProcess.insert_char(pid, "!")
      BufferProcess.replace_content(pid, "goodbye")

      for consumer <- [:lsp, :highlight] do
        assert [%{inserted_text: "!"}, %{inserted_text: "goodbye"}] =
                 consume_edit_deltas(pid, consumer)
      end
    end

    test "flush with no edits returns empty list" do
      {:ok, pid} = BufferProcess.start_link(content: "hello")
      assert [] = consume_edit_deltas(pid, :lsp)
    end

    test "flush same consumer twice with no intervening edits returns empty" do
      {:ok, pid} = BufferProcess.start_link(content: "hello")
      BufferProcess.insert_char(pid, "!")
      assert [_] = consume_edit_deltas(pid, :lsp)
      assert [] = consume_edit_deltas(pid, :lsp)
    end

    test "change log is capped at 1000 entries when only one consumer is registered" do
      {:ok, pid} = BufferProcess.start_link(content: "")

      # Insert more than 1000 chars with only :lsp reading periodically
      for _ <- 1..1100, do: BufferProcess.insert_char(pid, "x")

      # The first reader is already behind the bounded non-destructive horizon.
      assert :reset_required = BufferProcess.consume_edit_deltas(pid, :lsp)

      # A late-arriving consumer is also behind compacted history.
      assert :reset_required = BufferProcess.consume_edit_deltas(pid, :late_arrival)
    end
  end

  # ── Buffer-local options ──────────────────────────────────────────────────

  describe "buffer-local options" do
    test "local overrides are isolated and visible through option APIs" do
      {:ok, a} = BufferProcess.start_link(content: "alpha")
      {:ok, b} = BufferProcess.start_link(content: "bravo")

      assert BufferProcess.get_option(a, :tab_width) == 2
      assert BufferProcess.local_options(a)[:wrap] == true
      assert BufferProcess.local_option_overrides(a) == %{}

      assert {:ok, 8} = BufferProcess.set_option(a, :tab_width, 8)

      assert BufferProcess.get_option(a, :tab_width) == 8
      assert BufferProcess.get_option(b, :tab_width) == 2
      assert BufferProcess.local_options(a)[:tab_width] == 8
      assert BufferProcess.local_option_overrides(a) == %{tab_width: 8}
    end

    test "set_option rejects invalid or unknown options without changing existing values" do
      {:ok, pid} = BufferProcess.start_link(content: "hello")

      assert {:error, _} = BufferProcess.set_option(pid, :tab_width, -1)
      assert {:error, _} = BufferProcess.set_option(pid, :nonexistent, true)
      assert BufferProcess.get_option(pid, :tab_width) == 2
    end

    test "filetype reseeding preserves explicit overrides and updates defaults" do
      Options.set_for_filetype(:go, :tab_width, 8)

      on_exit(fn ->
        try do
          Options.set_for_filetype(:go, :tab_width, 2)
        catch
          :exit, _ -> :ok
        end
      end)

      {:ok, seeded} = BufferProcess.start_link(content: "package main", filetype: :go)
      assert BufferProcess.get_option(seeded, :tab_width) == 8
      BufferProcess.set_option(seeded, :tab_width, 3)
      assert BufferProcess.get_option(seeded, :tab_width) == 3

      {:ok, reseeded} = BufferProcess.start_link(content: "hello", filetype: :text)
      assert BufferProcess.get_option(reseeded, :tab_width) == 2
      BufferProcess.set_filetype(reseeded, :go)
      assert BufferProcess.get_option(reseeded, :tab_width) == 8

      {:ok, explicit} = BufferProcess.start_link(content: "hello")
      BufferProcess.set_option(explicit, :clipboard, :none)
      BufferProcess.set_filetype(explicit, :python)
      assert BufferProcess.get_option(explicit, :clipboard) == :none
    end

    test "get_option falls back to builtin defaults when a private options server dies" do
      options_server = start_supervised!({Options, name: nil})
      assert {:ok, 4} = Options.set_for_filetype(options_server, :text, :tab_width, 4)
      :ok = GenServer.stop(options_server)

      {:ok, pid} =
        BufferProcess.start_link(
          content: "hello",
          filetype: :text,
          options_server: options_server
        )

      assert BufferProcess.get_option(pid, :tab_width) == 2
    end

    test "set_filetype reseeds from the buffer's private options server" do
      options_server = start_supervised!({Options, name: nil})
      assert {:ok, 11} = Options.set_for_filetype(options_server, :go, :tab_width, 11)

      {:ok, pid} =
        BufferProcess.start_link(
          content: "hello",
          filetype: :text,
          options_server: options_server
        )

      assert BufferProcess.get_option(pid, :tab_width) == 2

      BufferProcess.set_filetype(pid, :go)

      assert BufferProcess.get_option(pid, :tab_width) == 11
    end
  end

  describe "face_overrides/1 and remap_face/3" do
    test "sets, clears, and preserves independent face overrides" do
      {:ok, pid} = BufferProcess.start_link()
      assert BufferProcess.face_overrides(pid) == %{}

      :ok = BufferProcess.remap_face(pid, "keyword", fg: 0xFF0000)
      :ok = BufferProcess.remap_face(pid, "comment", italic: false)

      assert BufferProcess.face_overrides(pid) == %{
               "keyword" => [fg: 0xFF0000],
               "comment" => [italic: false]
             }

      :ok = BufferProcess.clear_face_override(pid, "comment")
      assert BufferProcess.face_overrides(pid) == %{"keyword" => [fg: 0xFF0000]}
    end
  end

  describe "find_and_replace/3" do
    test "replacing text updates content and marks dirty" do
      {:ok, pid} =
        BufferProcess.start_link(content: "defmodule Foo do\n  def hello, do: :world\nend\n")

      assert {:ok, _} =
               BufferProcess.find_and_replace(
                 pid,
                 "def hello, do: :world",
                 "def hello, do: :earth",
                 @minga
               )

      assert BufferProcess.content(pid) =~ "def hello, do: :earth"
      assert BufferProcess.dirty?(pid)
    end

    test "replacement edge cases update exact content" do
      cases = [
        {"multi-line replacement", "line1\nline2\nline3\n", "line1\nline2",
         "replaced1\nreplaced2\nreplaced3", "replaced1\nreplaced2\nreplaced3\nline3\n"},
        {"start of buffer", "target rest of file", "target", "replaced", "replaced rest of file"},
        {"end of buffer", "start of file target", "target", "replaced", "start of file replaced"},
        {"whole buffer", "everything", "everything", "replaced", "replaced"},
        {"line count change", "before\nsingle line\nafter", "single line",
         "line A\nline B\nline C", "before\nline A\nline B\nline C\nafter"},
        {"unicode", "I like café and naïve", "café", "tea", "I like tea and naïve"}
      ]

      for {name, content, old_text, new_text, expected} <- cases do
        {:ok, pid} = BufferProcess.start_link(content: content)
        assert {:ok, _} = BufferProcess.find_and_replace(pid, old_text, new_text, @minga), name
        assert BufferProcess.content(pid) == expected, name
      end
    end

    test "replacement errors leave content unchanged" do
      cases = [
        {"not found", "hello world", [], "nonexistent", "replacement", "not found"},
        {"ambiguous", "foo\nbar\nfoo\n", [], "foo", "baz", "2 times"},
        {"read-only", "hello", [read_only: true], "hello", "world", "read-only"},
        {"empty old_text", "hello", [], "", "something", "empty"}
      ]

      for {name, content, opts, old_text, new_text, expected_message} <- cases do
        {:ok, pid} = BufferProcess.start_link(Keyword.merge([content: content], opts))

        assert {:error, msg} = BufferProcess.find_and_replace(pid, old_text, new_text, @minga),
               name

        assert msg =~ expected_message, name
        assert BufferProcess.content(pid) == content, name
      end
    end

    test "Minga's replacement is one step that your undo leaves alone" do
      {:ok, pid} = BufferProcess.start_link(content: "aaa bbb ccc")
      BufferProcess.find_and_replace(pid, "bbb", "BBB", @minga)
      assert BufferProcess.content(pid) == "aaa BBB ccc"
      assert [{@minga, [_one_region]}] = BufferProcess.minga_changes(pid, "task-1")

      BufferProcess.undo(pid)
      assert BufferProcess.content(pid) == "aaa BBB ccc"

      assert {:ok, 1} = BufferProcess.undo_agent_session(pid)
      assert BufferProcess.content(pid) == "aaa bbb ccc"
    end

    test "two rapid find_and_replace calls produce two independent undo entries" do
      {:ok, pid} = BufferProcess.start_link(content: "aaa bbb ccc")
      BufferProcess.find_and_replace(pid, "aaa", "AAA", :user)
      BufferProcess.find_and_replace(pid, "ccc", "CCC", :user)
      assert BufferProcess.content(pid) == "AAA bbb CCC"

      BufferProcess.undo(pid)
      assert BufferProcess.content(pid) == "AAA bbb ccc"

      BufferProcess.undo(pid)
      assert BufferProcess.content(pid) == "aaa bbb ccc"
    end

    test "concurrent find_and_replace calls are serialized cleanly" do
      content = "aaa\nbbb\nccc\nddd\neee"
      {:ok, pid} = BufferProcess.start_link(content: content)

      task_a = Task.async(fn -> BufferProcess.find_and_replace(pid, "aaa", "AAA", @minga) end)
      task_b = Task.async(fn -> BufferProcess.find_and_replace(pid, "eee", "EEE", @minga) end)

      results = Task.await_many([task_a, task_b])
      assert Enum.all?(results, &match?({:ok, _}, &1))

      final = BufferProcess.content(pid)
      assert final =~ "AAA"
      assert final =~ "EEE"
      assert final =~ "bbb"
      assert final =~ "ccc"
      assert final =~ "ddd"
    end
  end

  describe "pid_for_path/1" do
    test "returns :not_found for unknown or pathless buffers" do
      _pid = start_supervised!({BufferProcess, content: "scratch"})

      assert :not_found = BufferProcess.pid_for_path("/no/such/file.ex")
      assert :not_found = BufferProcess.pid_for_path("/nonexistent")
    end

    test "registered buffers are findable by independent file paths", %{tmp_dir: dir} do
      path_a = Path.join(dir, "a.ex")
      path_b = Path.join(dir, "b.ex")
      File.write!(path_a, "aaa")
      File.write!(path_b, "bbb")

      pid_a = start_supervised!({BufferProcess, file_path: path_a}, id: :buf_a)
      pid_b = start_supervised!({BufferProcess, file_path: path_b}, id: :buf_b)

      assert {:ok, ^pid_a} = BufferProcess.pid_for_path(path_a)
      assert {:ok, ^pid_b} = BufferProcess.pid_for_path(path_b)
    end

    test "path-changing APIs unregister the old path and register the new path", %{tmp_dir: dir} do
      cases = [
        {:open, fn pid, path -> BufferProcess.open(pid, path) end},
        {:save_as, fn pid, path -> BufferProcess.save_as(pid, path) end}
      ]

      for {name, operation} <- cases do
        path_a = Path.join(dir, "#{name}_a.ex")
        path_b = Path.join(dir, "#{name}_b.ex")
        File.write!(path_a, "aaa")
        File.write!(path_b, "bbb")
        pid = start_supervised!({BufferProcess, file_path: path_a}, id: {:path_case, name})

        assert {:ok, ^pid} = BufferProcess.pid_for_path(path_a)

        operation.(pid, path_b)

        assert :not_found = BufferProcess.pid_for_path(path_a)
        assert {:ok, ^pid} = BufferProcess.pid_for_path(path_b)
      end
    end
  end

  describe "pid_for_file/1" do
    test "a buffer opened through a final symlink is found by the real path and the link", %{
      tmp_dir: dir
    } do
      real = Path.join(dir, "real.ex")
      link = Path.join(dir, "link.ex")
      File.write!(real, "real")
      File.ln_s!("real.ex", link)

      pid = start_supervised!({BufferProcess, file_path: link})

      assert {:ok, ^pid} = Buffer.pid_for_file(real)
      assert {:ok, ^pid} = Buffer.pid_for_file(link)
      assert :not_found = Buffer.pid_for_path(real)
      assert BufferProcess.file_path(pid) == link
    end

    test "a buffer opened through a directory symlink is found by the real path", %{tmp_dir: dir} do
      File.mkdir_p!(Path.join(dir, "lib"))
      real = Path.join(dir, "lib/real.ex")
      File.write!(real, "real")
      File.ln_s!("lib", Path.join(dir, "linked"))

      pid = start_supervised!({BufferProcess, file_path: Path.join(dir, "linked/real.ex")})

      assert {:ok, ^pid} = Buffer.pid_for_file(real)
    end

    test "a buffer for a file not yet created is found through its symlinked parent", %{
      tmp_dir: dir
    } do
      File.mkdir_p!(Path.join(dir, "lib"))
      File.ln_s!("lib", Path.join(dir, "linked"))

      pid = start_supervised!({BufferProcess, file_path: Path.join(dir, "linked/new.ex")})

      assert {:ok, ^pid} = Buffer.pid_for_file(Path.join(dir, "lib/new.ex"))
    end

    test "a buffer follows its link when the link is retargeted on disk", %{tmp_dir: dir} do
      old_target = Path.join(dir, "old.ex")
      new_target = Path.join(dir, "new.ex")
      link = Path.join(dir, "link.ex")
      File.write!(old_target, "old")
      File.write!(new_target, "new")
      File.ln_s!("old.ex", link)

      pid = start_supervised!({BufferProcess, file_path: link})
      assert {:ok, ^pid} = Buffer.pid_for_file(old_target)

      File.rm!(link)
      File.ln_s!("new.ex", link)

      assert {:ok, ^pid} = Buffer.pid_for_file(new_target)
      assert {:ok, ^pid} = Buffer.pid_for_file(link)
      assert :not_found = Buffer.pid_for_file(old_target)
    end

    test "a buffer opened through a dangling link is found once the target is created", %{
      tmp_dir: dir
    } do
      target = Path.join(dir, "new.ex")
      link = Path.join(dir, "link.ex")
      File.ln_s!("new.ex", link)

      pid = start_supervised!({BufferProcess, file_path: link})

      File.write!(target, "new")

      assert {:ok, ^pid} = Buffer.pid_for_file(target)
      assert {:ok, ^pid} = Buffer.pid_for_file(link)
    end

    test "buffers opened by both names select the same buffer from either name", %{tmp_dir: dir} do
      real = Path.join(dir, "real.ex")
      link = Path.join(dir, "link.ex")
      File.write!(real, "real")
      File.ln_s!("real.ex", link)

      by_link = start_supervised!({BufferProcess, file_path: link}, id: :by_link)
      by_real = start_supervised!({BufferProcess, file_path: real}, id: :by_real)

      assert {:ok, selected} = Buffer.pid_for_file(real)
      assert {:ok, ^selected} = Buffer.pid_for_file(link)
      assert selected in [by_link, by_real]
    end

    test "changing a buffer's path moves its file registration", %{tmp_dir: dir} do
      path_a = Path.join(dir, "a.ex")
      path_b = Path.join(dir, "b.ex")
      File.write!(path_a, "aaa")
      pid = start_supervised!({BufferProcess, file_path: path_a})

      assert :ok = BufferProcess.retarget_path(pid, path_b)

      assert :not_found = Buffer.pid_for_file(path_a)
      assert {:ok, ^pid} = Buffer.pid_for_file(path_b)
    end
  end

  describe "find_and_replace/4 with boundary" do
    test "allows edits within inclusive boundaries" do
      cases = [
        {"middle", "line0\nline1\nline2\nline3\nline4", "line2", "REPLACED", {1, 3}, "REPLACED"},
        {"boundary start", "line0\nline1\nline2\nline3\nline4", "line2", "OK", {2, 4}, "OK"},
        {"boundary end", "line0\nline1\nline2\nline3\nline4", "line4", "OK", {2, 4}, "OK"},
        {"nil boundary", "line0\nline1\nline2", "line0", "OK", nil, "OK"},
        {"multi-line", "aaa\nbbb\nccc\nddd\neee", "bbb\nccc\nddd", "OK", {1, 3}, "OK"},
        {"single-line zero", "only_line", "only_line", "replaced", {0, 0}, "replaced"},
        {"unicode", "café\n日本語\ntarget\nmore", "target", "hit", {2, 2}, "hit"}
      ]

      for {name, content, old_text, new_text, boundary, expected_fragment} <- cases do
        {:ok, pid} = BufferProcess.start_link(content: content)

        assert {:ok, _} =
                 BufferProcess.find_and_replace(pid, old_text, new_text, @minga, boundary),
               name

        assert BufferProcess.content(pid) =~ expected_fragment, name
      end
    end

    test "rejects edits outside the allowed boundary" do
      cases = [
        {"line before boundary", "line0\nline1\nline2\nline3\nline4", "line0", "NOPE", {1, 3},
         ["outside boundary", "lines 0-0", "1-3"]},
        {"span crosses boundary", "aaa\nbbb\nccc\nddd", "bbb\nccc\nddd", "NOPE", {1, 2},
         ["outside boundary"]}
      ]

      for {name, content, old_text, new_text, boundary, messages} <- cases do
        {:ok, pid} = BufferProcess.start_link(content: content)

        assert {:error, msg} =
                 BufferProcess.find_and_replace(pid, old_text, new_text, @minga, boundary),
               name

        assert Enum.all?(messages, &String.contains?(msg, &1)), name
        assert BufferProcess.content(pid) == content, name
      end
    end

    test "ambiguous match returns ambiguous error, not boundary error" do
      {:ok, pid} = BufferProcess.start_link(content: "foo\nfoo")

      assert {:error, msg} = BufferProcess.find_and_replace(pid, "foo", "bar", @minga, {0, 0})
      assert msg =~ "2 times"
    end
  end

  defp conditional_batch(pid, edits, source \\ @minga) do
    {content, version} = BufferProcess.content_with_version(pid)
    identity = {:buffer, "/conditional-batch-test"}
    expected = Minga.Buffer.FileMutation.revision(content, version, identity)
    BufferProcess.conditional_mutate(pid, expected, {:edit, edits}, identity, source)
  end
end
