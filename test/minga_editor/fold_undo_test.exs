defmodule MingaEditor.FoldUndoTest do
  @moduledoc """
  A closed fold follows undo and redo, as it follows the edit they reverse (#4433).
  """

  use Minga.Test.EditorCase, async: true

  alias MingaEditor.FoldMap
  alias MingaEditor.State.Windows

  # The buffer publishes a change after it replies, and the editor moves folds when that event arrives. Reading the
  # buffer first waits for the publish; reading the editor state then waits for the editor to handle it.
  defp closed_folds(ctx) do
    _content = buffer_content(ctx)
    window = Windows.active_struct(editor_state(ctx).workspace.windows)
    Enum.map(FoldMap.folds(window.fold_map), &{&1.start_line, &1.end_line})
  end

  test "a closed fold below an inserted line stays closed, on the right lines, through undo and redo" do
    content = Enum.map_join(0..19, "\n", &"line #{&1}")
    ctx = start_editor(content)
    buffer = editor_state(ctx).workspace.buffers.active

    send(ctx.editor, {:minga_highlight, {:fold_ranges, buffer, [{10, 15}]}})
    send_keys_sync(ctx, "zM")
    assert closed_folds(ctx) == [{10, 15}]

    # One command, so it is one undo step however slowly the keys arrive. Typed text joins an undo step only
    # within a time window.
    send_keys_sync(ctx, "ggyyP")
    assert closed_folds(ctx) == [{11, 16}]

    send_keys_sync(ctx, "u")
    assert buffer_content(ctx) == content
    assert closed_folds(ctx) == [{10, 15}]

    send_keys_sync(ctx, "<C-r>")
    assert closed_folds(ctx) == [{11, 16}]
  end

  test "undoing a line added inside a closed fold opens the fold, so the cursor the undo restores is in view" do
    content = Enum.map_join(0..19, "\n", &"line #{&1}")
    ctx = start_editor(content)
    buffer = editor_state(ctx).workspace.buffers.active

    send(ctx.editor, {:minga_highlight, {:fold_ranges, buffer, [{10, 15}]}})
    send_keys_sync(ctx, "12GyyPzM")
    assert closed_folds(ctx) == [{10, 16}]

    send_keys_sync(ctx, "u")
    assert buffer_content(ctx) == content
    assert closed_folds(ctx) == []
  end

  test "a closed fold below replaced text stays closed and moves with it, as after a formatter's save" do
    content = Enum.map_join(0..19, "\n", &"line #{&1}")
    ctx = start_editor(content)
    buffer = editor_state(ctx).workspace.buffers.active

    send(ctx.editor, {:minga_highlight, {:fold_ranges, buffer, [{10, 15}]}})
    send_keys_sync(ctx, "zM")
    assert closed_folds(ctx) == [{10, 15}]

    # The replacement rewrites line 2 and adds a line after it, as a formatter that splits a long line does.
    replaced =
      content
      |> String.split("\n")
      |> List.replace_at(2, "line 2,\n  continued")
      |> Enum.join("\n")

    # A formatter's replacement arrives with a language-server source, not as the user's own edit.
    assert :ok = Minga.Buffer.replace_content(buffer, replaced, :lsp)
    assert closed_folds(ctx) == [{11, 16}]
  end
end
