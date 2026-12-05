defmodule MingaEditor.Commands.SubstituteRangeTest do
  use Minga.Test.EditorCase, async: true, rendering: :disabled

  alias MingaEditor.Shell.Traditional.NoticeWorkflow

  test "accepting all current-line offers never replaces matching text on other lines" do
    ctx = start_editor("foo foo\nfoo foo\nfoo foo")
    send_keys_sync(ctx, "j")
    send_ex_sync(ctx, "s/foo/bar/gc")
    assert buffer_cursor(ctx) == {1, 0}
    send_keys_sync(ctx, "a")
    assert buffer_content(ctx) == "foo foo\nbar bar\nfoo foo"
  end

  test "quitting current-line confirmation keeps only the previously accepted match" do
    ctx = start_editor("foo foo\nfoo foo\nfoo foo")
    send_keys_sync(ctx, "j")
    send_ex_sync(ctx, "s/foo/bar/gc")
    send_keys_sync(ctx, "yq")
    assert editor_mode(ctx) == :normal
    assert buffer_content(ctx) == "foo foo\nbar foo\nfoo foo"
  end

  test "ordinary substitution defaults to the current line" do
    ctx = start_editor("foo foo\nfoo foo\nfoo foo")
    send_keys_sync(ctx, "j")
    send_ex_sync(ctx, "s/foo/bar/")
    assert buffer_content(ctx) == "foo foo\nbar foo\nfoo foo"
  end

  test "a match elsewhere does not extend the current-line command" do
    ctx = start_editor("foo\nunchanged\nfoo")
    send_keys_sync(ctx, "j")
    state = send_ex_sync(ctx, "s/foo/bar/gc")
    assert editor_mode(ctx) == :normal
    assert NoticeWorkflow.message(state) == "Pattern not found: foo"
    assert buffer_content(ctx) == "foo\nunchanged\nfoo"
  end

  test "an explicit numeric address restricts ordinary and confirmed substitutions" do
    ctx = start_editor("foo foo\nfoo foo\nfoo foo\nfoo foo")
    send_ex_sync(ctx, "2,3s/foo/bar/gc")
    send_keys_sync(ctx, "a")
    assert buffer_content(ctx) == "foo foo\nbar bar\nbar bar\nfoo foo"
    send_ex_sync(ctx, "2,3s/bar/baz/")
    assert buffer_content(ctx) == "foo foo\nbaz bar\nbaz bar\nfoo foo"
  end

  test "visual line selection restricts confirmed substitutions" do
    ctx = start_editor("foo foo\nfoo foo\nfoo foo\nfoo foo")
    send_keys_sync(ctx, "jVj:s/foo/bar/gc<CR>a")
    assert buffer_content(ctx) == "foo foo\nbar bar\nbar bar\nfoo foo"
  end

  test "visual whole-buffer selection excludes the terminal newline sentinel" do
    ctx = start_editor("foo foo\nfoo foo\n")
    send_keys_sync(ctx, "ggVG:s/foo/bar/gc<CR>")
    assert editor_mode(ctx) == :substitute_confirm
    send_keys_sync(ctx, "a")
    assert editor_mode(ctx) == :normal
    assert buffer_content(ctx) == "bar bar\nbar bar\n"
    send_keys_sync(ctx, "ggVG:s/bar/baz/g<CR>")
    assert buffer_content(ctx) == "baz baz\nbaz baz\n"
  end

  test "the last-line address respects a trailing newline" do
    ctx = start_editor("foo foo\nfoo foo\n")
    send_ex_sync(ctx, "$s/foo/bar/g")
    assert buffer_content(ctx) == "foo foo\nbar bar\n"
  end

  test "an invalid explicit range and unavailable visual range do not change the buffer" do
    ctx = start_editor("foo\nfoo\n")

    for command <- ["1,3s/foo/bar/g", "2,1s/foo/bar/gc", "'<,'>s/foo/bar/gc"] do
      send_ex_sync(ctx, command)
      assert editor_mode(ctx) == :normal
      assert buffer_content(ctx) == "foo\nfoo\n"
    end
  end

  test "percent substitution still covers the whole buffer" do
    ctx = start_editor("foo foo\nfoo foo\nfoo foo")
    send_keys_sync(ctx, "j")
    send_ex_sync(ctx, "%s/foo/bar/gc")
    send_keys_sync(ctx, "a")
    assert buffer_content(ctx) == "bar bar\nbar bar\nbar bar"
  end
end
