defmodule MingaEditor.FoldRangesFrameTest do
  @moduledoc """
  Fold ranges arrive from the parser after a parse's highlights, and the buffer publishes them with the parse's completion. When they arrive with no key press, the editor still commits a frame whose gutter shows the fold marks (#4314).
  """

  use Minga.Test.EditorCase, async: true

  alias Minga.Buffer
  alias Minga.Editing.Fold.Range, as: FoldRange
  alias Minga.Test.HeadlessPort

  test "fold ranges that arrive with no input reach the gutter in a frame of their own" do
    ctx = start_editor("defmodule A do\n  def f, do: 1\nend\n")
    buffer = editor_state(ctx).workspace.buffers.active
    generation = make_ref()
    {_version, sequence} = Buffer.sync_revision(buffer)
    parse = {generation, 1, sequence}

    # The parse's highlights reach the screen first.
    :ok = Buffer.deliver_syntax(buffer, {:registered, generation})
    :ok = Buffer.deliver_syntax(buffer, {:result, parse, {:line_spans, {"", "", "", ""}}})
    _syntax = Buffer.syntax(buffer)
    _state = editor_state(ctx)
    sync_screen(ctx)

    ref = HeadlessPort.prepare_await(ctx.port)
    :ok = Buffer.deliver_syntax(buffer, {:result, parse, {:folds, [FoldRange.new!(0, 2)]}})
    :ok = Buffer.deliver_syntax(buffer, {:result, parse, :parse_complete})

    assert {:ok, frame} = HeadlessPort.collect_frame(ref)
    # The gutter is resident: the frame carries the entries that changed since the last commit.
    marks =
      for %{resident: {_state, _epoch, _total, overrides}} <- Map.values(frame.gutters),
          entry <- Map.values(overrides),
          do: {entry.buf_line, entry.display_type}

    assert {0, :fold_open} in marks
  end
end
