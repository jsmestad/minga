defmodule MingaEditor.InputBarrierTest do
  @moduledoc """
  An input barrier (#4656) asks the editor for a frame that echoes its sequence once every earlier event is handled.

  A frontend that waits for that frame knows the BEAM has drained its input, even when the input changed nothing on
  screen; the debug driver's `waitFrame` relies on it.
  """
  use Minga.Test.EditorCase, async: true

  alias Minga.Test.HeadlessPort

  test "a barrier commits a frame that echoes its sequence, after the input sent before it" do
    ctx = start_editor("one\ntwo\nthree")
    ref = HeadlessPort.prepare_await(ctx.port, 9_001)

    send(ctx.editor, {:minga_input, {:key_press, ?j, 0, 41}})
    send(ctx.editor, {:minga_input, {:input_barrier, 9_001}})

    assert {:ok, %{input_seq: 9_001}} = HeadlessPort.collect_frame(ref)
    assert buffer_cursor(ctx) == {1, 0}
  end

  test "a barrier with nothing to change still commits its frame" do
    ctx = start_editor("hello")
    ref = HeadlessPort.prepare_await(ctx.port, 7)

    send(ctx.editor, {:minga_input, {:input_barrier, 7}})

    assert {:ok, %{input_seq: 7}} = HeadlessPort.collect_frame(ref)
  end
end
