defmodule MingaEditor.Input.KeyboardOwnerTraceTest do
  use Minga.Test.EditorCase, async: true

  alias MingaEditor.FocusOwner
  alias MingaEditor.Frontend.Protocol
  alias MingaEditor.WindowTree

  test "an untagged key follows live pane focus even when its previous owner showed the same buffer" do
    ctx = start_editor("abcdef\nsecond line")
    split = send_keys_sync(ctx, ":vsplit<CR>")
    [left, right] = WindowTree.leaves(split.workspace.windows.tree)
    assert split.workspace.windows.map[left].content == split.workspace.windows.map[right].content

    focus(ctx, right)
    send_keys_sync(ctx, "3l")
    focus(ctx, left)
    send_keys_sync(ctx, "0")
    initial = editor_state(ctx)
    assert %{surface: :editor, window_id: ^left} = FocusOwner.derive(initial)
    assert buffer_cursor(ctx) == {0, 0}
    assert initial.workspace.windows.map[right].cursor == {0, 3}

    # A raw key contains no pane witness. The very same packet can belong to a
    # click-then-type sequence (the click's focus request precedes the key), or
    # to a key captured on the old frame while an independent focus change is
    # already queued at the editor. BEAM sees only the ordered messages.
    assert {:ok, key} = Protocol.decode_event(<<0x01, ?l::32, 0::8, 42::32>>)
    assert key == {:key_press, ?l, 0, 42}
    generation = initial.workspace.windows.map[right].accessibility_generation
    send(ctx.editor, {:minga_input, {:gui_action, {:focus_window, right, generation}}})
    send(ctx.editor, {:minga_input, key})

    final = editor_state(ctx)
    assert %{surface: :editor, window_id: ^right} = FocusOwner.derive(final)
    assert buffer_cursor(ctx) == {0, 4}
    assert final.workspace.windows.map[left].cursor == {0, 0}
    assert buffer_content(ctx) == "abcdef\nsecond line"
  end

  defp focus(ctx, id) do
    generation = editor_state(ctx).workspace.windows.map[id].accessibility_generation
    send_gui_action(ctx, {:focus_window, id, generation})
  end
end
