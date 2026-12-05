defmodule MingaEditor.Input.PickerFocusTest do
  use Minga.Test.EditorCase, async: true

  test "the first g after closing the picker starts a new sequence" do
    ctx = start_editor("first\nsecond\nx")
    send_keys_sync(ctx, "Gg")
    assert buffer_cursor(ctx) == {2, 0}

    open_buffer_picker(ctx)
    send_keys_sync(ctx, "<Esc>")
    refute picker_open?(ctx)

    send_keys_sync(ctx, "g")
    assert buffer_cursor(ctx) == {2, 0}

    send_keys_sync(ctx, "g")
    assert buffer_cursor(ctx) == {0, 0}
  end

  test "typing in the picker does not leave a Vim count for the next motion" do
    ctx = start_editor("first\nsecond\nthird")
    send_keys_sync(ctx, "2")

    open_buffer_picker(ctx)
    send_keys_sync(ctx, "g")
    assert picker_state(ctx).query == "g"

    send_keys_sync(ctx, "<Esc>j")
    assert buffer_cursor(ctx) == {1, 0}
  end

  test "dot repeat keeps the last change and does not record a count the picker canceled" do
    ctx = start_editor("abcdefgh")
    send_keys_sync(ctx, "x2")

    open_buffer_picker(ctx)
    send_keys_sync(ctx, "<Esc>.")
    assert buffer_content(ctx) == "cdefgh"

    send_keys_sync(ctx, "2")
    open_buffer_picker(ctx)
    send_keys_sync(ctx, "<Esc>x")
    assert buffer_content(ctx) == "defgh"

    send_keys_sync(ctx, ".")
    assert buffer_content(ctx) == "efgh"
  end

  test "macro replay does not restore a count canceled by the picker" do
    ctx = start_editor("abcdef")
    send_keys_sync(ctx, "qa2")

    open_buffer_picker(ctx)
    send_keys_sync(ctx, "<Esc>xq")
    assert buffer_content(ctx) == "bcdef"

    send_keys_sync(ctx, "@a")
    assert buffer_content(ctx) == "cdef"
  end

  test "macro replay cancels the old leader and its count together" do
    ctx = start_editor("abcdef")
    send_keys_sync(ctx, "qa2<Space>")

    open_buffer_picker(ctx)
    send_keys_sync(ctx, "<Esc>xq")
    assert buffer_content(ctx) == "bcdef"

    send_keys_sync(ctx, "@a")
    assert buffer_content(ctx) == "cdef"
  end

  test "closing the picker does not resume a pending delete, even on macro replay" do
    content = "first word\nsecond\nthird"
    ctx = start_editor(content)
    send_keys_sync(ctx, "qad")

    open_buffer_picker(ctx)
    send_keys_sync(ctx, "<Esc>wq")
    assert buffer_content(ctx) == content
    assert buffer_cursor(ctx) == {0, 6}

    send_keys_sync(ctx, "gg0@a")
    assert buffer_content(ctx) == content
    assert buffer_cursor(ctx) == {0, 6}
  end

  test "native picker text stays in the query and closing the picker resumes Insert" do
    ctx = start_editor("first")
    send_keys_sync(ctx, "A!")

    open_buffer_picker(ctx)
    %{picker_ui: %{query_generation: generation}} = modal_picker!(ctx)
    send_gui_action(ctx, {:picker_query_changed, generation, 1, "note"})
    assert picker_state(ctx).query == "note"
    assert buffer_content(ctx) == "first!"

    send_keys_sync(ctx, "<Esc>?")
    assert buffer_content(ctx) == "first!?"
  end

  defp open_buffer_picker(ctx) do
    send_gui_action(ctx, {:execute_command, "buffer_list"})
    assert picker_open?(ctx)
  end
end
