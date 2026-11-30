defmodule MingaEditor.ExtensionFoldRangesTest do
  @moduledoc """
  Fold ranges an extension gives a window (`Minga.API.set_fold_ranges/2`) work beside the ranges the buffer's parse reports (#4569).
  """

  use Minga.Test.EditorCase, async: true

  alias Minga.Editing.Fold.Range, as: FoldRange
  alias MingaEditor.FoldMap
  alias MingaEditor.State.Windows
  alias Minga.Test.HighlightFixture

  defp closed_folds(ctx) do
    window = Windows.active_struct(editor_state(ctx).workspace.windows)
    Enum.map(FoldMap.folds(window.fold_map), &{&1.start_line, &1.end_line})
  end

  test "extension ranges fold beside the parser's, and replacing them opens only the extension's folds" do
    ctx = start_editor(Enum.map_join(0..19, "\n", &"line #{&1}"))
    buffer = editor_state(ctx).workspace.buffers.active

    HighlightFixture.deliver_folds(buffer, [{10, 15}])
    :ok = Minga.API.set_fold_ranges([FoldRange.new!(2, 5)], ctx.editor)

    send_keys_sync(ctx, "zM")
    assert closed_folds(ctx) == [{2, 5}, {10, 15}]

    :ok = Minga.API.set_fold_ranges([], ctx.editor)
    assert closed_folds(ctx) == [{10, 15}]

    # A reparse that reports the parser's range again keeps it closed beside new extension ranges.
    :ok = Minga.API.set_fold_ranges([FoldRange.new!(2, 5)], ctx.editor)
    HighlightFixture.deliver_folds(buffer, [{10, 15}])
    assert closed_folds(ctx) == [{10, 15}]
  end
end
