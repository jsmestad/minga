defmodule MingaEditor.Commands.SubstituteConfirmTest do
  use Minga.Test.EditorCase, async: true, rendering: :disabled

  alias Minga.Buffer
  alias Minga.Editing
  alias MingaEditor.MinibufferData
  alias MingaEditor.Shell.Traditional.NoticeWorkflow

  test "non-global offers advance in document order with only the first match per line" do
    content = "  foo foo\nfoo foo"
    ctx = start_editor(content)

    assert_offer(ctx, send_ex_sync(ctx, "%s/foo/bar/c"), {0, 2}, "1 of 2")
    assert_offer(ctx, send_keys_sync(ctx, "n"), {1, 0}, "2 of 2")
    assert buffer_content(ctx) == content

    state = send_keys_sync(ctx, "y")
    assert Editing.mode(state) == :normal
    assert buffer_content(ctx) == "  foo foo\nbar foo"
    assert buffer_cursor(ctx) == {0, 0}
    assert NoticeWorkflow.message(state) == "1 substitution"
  end

  test "global offers advance in discovery order and commit n, y, a decisions only on exit" do
    content = "  foo foo\nfoo foo"
    ctx = start_editor(content)

    assert_offer(ctx, send_ex_sync(ctx, "%s/foo/bar/gc"), {0, 2}, "1 of 4")
    assert_offer(ctx, send_keys_sync(ctx, "n"), {0, 6}, "2 of 4")
    assert_offer(ctx, send_keys_sync(ctx, "y"), {1, 0}, "3 of 4")
    assert buffer_content(ctx) == content

    state = send_keys_sync(ctx, "a")
    assert Editing.mode(state) == :normal
    assert buffer_content(ctx) == "  foo bar\nbar bar"
    assert buffer_cursor(ctx) == {0, 0}
    assert NoticeWorkflow.message(state) == "3 of 4 substitutions"
  end

  for {replacement, expected} <- [{"WXYZ", "WXYZa"}, {"x", "xa"}, {"", "a"}] do
    test "accept all offers #{inspect(replacement)} once for overlapping literal matches" do
      ctx = start_editor("aaaaa")
      replacement = unquote(replacement)

      assert_offer(
        ctx,
        send_ex_sync(ctx, "%s/aaaa/#{replacement}/gc"),
        {0, 0},
        "1 of 1",
        replacement
      )

      state = send_keys_sync(ctx, "a")
      assert Editing.mode(state) == :normal
      assert buffer_content(ctx) == unquote(expected)
      assert buffer_cursor(ctx) == {0, 0}
      assert NoticeWorkflow.message(state) == "1 substitution"
    end
  end

  test "skipping an overlapping occurrence advances past it, preserving the skipped bytes" do
    ctx = start_editor("aaaaa aaaaa aaaaa")
    assert_offer(ctx, send_ex_sync(ctx, "%s/aaaa/x/gc"), {0, 0}, "1 of 3", "x")
    assert_offer(ctx, send_keys_sync(ctx, "n"), {0, 6}, "2 of 3", "x")
    assert_offer(ctx, send_keys_sync(ctx, "y"), {0, 12}, "3 of 3", "x")

    state = send_keys_sync(ctx, "a")
    assert Editing.mode(state) == :normal
    assert buffer_content(ctx) == "aaaaa xa xa"
    assert NoticeWorkflow.message(state) == "2 of 3 substitutions"
  end

  for answer <- ["y", "a"] do
    @tag :tmp_dir
    test "answering #{answer} after an external reload preserves the reloaded bytes on save", %{
      tmp_dir: dir
    } do
      path = Path.join(dir, "notes.txt")
      File.write!(path, "foo\nfooter")
      ctx = start_editor("foo\nfooter", file_path: path)
      assert_offer(ctx, send_ex_sync(ctx, "%s/foo/bar/gc"), {0, 0}, "1 of 2")

      reloaded = "foo\nfooter\nadded externally"
      File.write!(path, reloaded)
      send(ctx.editor, {:file_changed_on_disk, path, :bulk})
      assert Editing.mode(editor_state(ctx)) == :substitute_confirm
      assert buffer_content(ctx) == reloaded
      version = Buffer.version(ctx.buffer)
      cursor = buffer_cursor(ctx)

      answer = unquote(answer)
      state = send_keys_sync(ctx, answer)
      assert Editing.mode(state) == :normal
      assert NoticeWorkflow.message(state) == "Buffer changed, substitution skipped"
      assert buffer_content(ctx) == reloaded
      assert Buffer.version(ctx.buffer) == version
      assert buffer_cursor(ctx) == cursor

      if answer == "y", do: send_keys_sync(ctx, "n")
      send_ex_sync(ctx, "w")
      assert File.read!(path) == reloaded
      refute Buffer.dirty?(ctx.buffer)
    end
  end

  test "a buffer edit after earlier accepts invalidates the whole confirmation" do
    ctx = start_editor("foo foo")
    assert_offer(ctx, send_ex_sync(ctx, "%s/foo/bar/gc"), {0, 0}, "1 of 2")
    assert_offer(ctx, send_keys_sync(ctx, "y"), {0, 4}, "2 of 2")

    Buffer.replace_content(ctx.buffer, "changed outside the prompt")
    state = send_keys_sync(ctx, "q")
    assert Editing.mode(state) == :normal
    assert NoticeWorkflow.message(state) == "Buffer changed, substitution skipped"
    assert buffer_content(ctx) == "changed outside the prompt"
  end

  for answer <- ["n", "q"] do
    test "#{answer} after a revision change with no accepts reports the stale confirmation" do
      ctx = start_editor("foo")
      assert_offer(ctx, send_ex_sync(ctx, "%s/foo/bar/gc"), {0, 0}, "1 of 1")
      Buffer.replace_content(ctx.buffer, "new content")

      state = send_keys_sync(ctx, unquote(answer))
      assert Editing.mode(state) == :normal
      assert NoticeWorkflow.message(state) == "Buffer changed, substitution skipped"
      assert buffer_content(ctx) == "new content"
    end
  end

  test "a target closed before the editor receives its DOWN cannot accept a pending substitution" do
    ctx = start_editor("foo foo")
    send_ex_sync(ctx, "%s/foo/bar/gc")
    state = send_keys_sync(ctx, "y")
    GenServer.stop(ctx.buffer)

    # Use the state held by an in-flight command, before buffer lifecycle handling
    # can clear the active PID.
    state = MingaEditor.Commands.Search.execute(state, :apply_substitute_confirm)
    assert Editing.mode(state) == :normal
    assert NoticeWorkflow.message(state) == "Buffer closed, substitution skipped"
  end

  test "rejected commits to read-only buffers do not report success or restore the cursor" do
    ctx = start_editor("  foo")
    assert_offer(ctx, send_ex_sync(ctx, "%s/foo/bar/gc"), {0, 2}, "1 of 1")
    Buffer.set_read_only(ctx.buffer, true)
    version = Buffer.version(ctx.buffer)
    state = send_keys_sync(ctx, "a")

    assert Editing.mode(state) == :normal
    assert NoticeWorkflow.message(state) == "Buffer is read-only, substitution skipped"
    assert buffer_content(ctx) == "  foo"
    assert Buffer.version(ctx.buffer) == version
    assert buffer_cursor(ctx) == {0, 2}
  end

  @tag :tmp_dir
  test "switching buffers during confirmation cannot substitute into the newly active document",
       %{tmp_dir: dir} do
    ctx = start_editor("foo foo")
    assert_offer(ctx, send_ex_sync(ctx, "%s/foo/bar/gc"), {0, 0}, "1 of 2")
    path = Path.join(dir, "other.txt")
    File.write!(path, "other content")
    :ok = MingaEditor.open_file(ctx.editor, path)
    other = active_buffer(ctx)
    refute other == ctx.buffer

    state = send_keys_sync(ctx, "a")
    assert Editing.mode(state) == :normal
    assert buffer_content(ctx) == "foo foo"
    assert Buffer.content(other) == "other content"
    assert NoticeWorkflow.message(state) == "Active buffer changed, substitution skipped"
  end

  for {name, key} <- [{"q", "q"}, {"Escape", "<Esc>"}] do
    test "#{name} applies earlier accepts but leaves the current offer unchanged" do
      content = "foo\n  foo"
      ctx = start_editor(content)
      assert_offer(ctx, send_ex_sync(ctx, "%s/foo/bar/gc"), {0, 0}, "1 of 2")
      assert_offer(ctx, send_keys_sync(ctx, "y"), {1, 2}, "2 of 2")
      assert buffer_content(ctx) == content

      state = send_keys_sync(ctx, unquote(key))
      assert Editing.mode(state) == :normal
      assert buffer_content(ctx) == "bar\n  foo"
      assert buffer_cursor(ctx) == {0, 0}
      assert NoticeWorkflow.message(state) == "1 substitution"
    end
  end

  test "y on one offer applies immediately and restores the first offered line" do
    ctx = start_editor("  foo")
    assert_offer(ctx, send_ex_sync(ctx, "%s/foo/bar/c"), {0, 2}, "1 of 1")

    state = send_keys_sync(ctx, "y")
    assert Editing.mode(state) == :normal
    assert buffer_content(ctx) == "  bar"
    assert buffer_cursor(ctx) == {0, 0}
    assert NoticeWorkflow.message(state) == "1 substitution"
  end

  test "n on one offer exits without a content replacement or cursor restore" do
    ctx = start_editor("  foo")
    version = Buffer.version(ctx.buffer)
    assert_offer(ctx, send_ex_sync(ctx, "%s/foo/bar/c"), {0, 2}, "1 of 1")

    state = send_keys_sync(ctx, "n")
    assert Editing.mode(state) == :normal
    assert buffer_content(ctx) == "  foo"
    assert Buffer.version(ctx.buffer) == version
    assert buffer_cursor(ctx) == {0, 2}
    assert NoticeWorkflow.message(state) == "No substitutions made"
  end

  test "no matches leaves the editor in normal mode with a pattern-not-found notice" do
    ctx = start_editor("foo")
    send_keys_sync(ctx, "l")

    state = send_ex_sync(ctx, "%s/baz/bar/gc")
    assert Editing.mode(state) == :normal
    assert buffer_content(ctx) == "foo"
    assert buffer_cursor(ctx) == {0, 1}
    assert NoticeWorkflow.message(state) == "Pattern not found: baz"
  end

  defp assert_offer(ctx, state, position, progress, replacement \\ "bar") do
    assert Editing.mode(state) == :substitute_confirm
    assert buffer_cursor(ctx) == position
    assert NoticeWorkflow.message(state) == nil

    minibuffer = MinibufferData.from_state(state)
    assert minibuffer.prompt == "replace with #{replacement}?"
    assert minibuffer.context == "y/n/a/q (#{progress})"
  end
end
