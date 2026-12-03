defmodule MingaEditor.ResidencePromotionTest do
  @moduledoc """
  A window reaches its resident form on its own after it opens or resizes (#4689).

  A window that becomes eligible for residence paints windowed first and is promoted on the next frame
  (first-paint-then-promote, #2679). These tests send no input after the open or the resize, so only the
  follow-up frame the editor schedules for itself can promote the window.
  """

  use Minga.Test.EditorCase, async: true

  alias Minga.Buffer.Process, as: BufferProcess
  alias Minga.Test.HeadlessPort
  alias MingaEditor.State.Windows

  @lines 60

  defp content(lines), do: Enum.map_join(0..(lines - 1), "\n", &"line #{&1} of the window")

  defp frontend_window(ctx) do
    id = Windows.active_struct(editor_state(ctx).workspace.windows).id
    HeadlessPort.window(ctx.port, id)
  end

  # The frontend holds a resident store when the window header marks its rows sequential (unwrapped) or wrapped.
  defp resident?(window),
    do: Map.get(window, :sequential_rows, false) or Map.get(window, :wrapped_rows, false)

  # The editor asks itself for the follow-up frame by message. The state read is a call queued behind any such
  # message, so once it returns, a frame that asked again would have left another request in the mailbox.
  defp promotion_requested?(ctx) do
    _ = editor_state(ctx)
    {:messages, messages} = Process.info(ctx.editor, :messages)
    :residence_promotion in messages
  end

  test "an opened window is resident with no further input, and the promotion asks for no further frame" do
    ctx = start_editor(content(@lines), height: 24)
    _ = editor_state(ctx)

    window = frontend_window(ctx)
    assert resident?(window)
    assert length(window.rows) == @lines
    refute promotion_requested?(ctx)
  end

  test "a window over the resident line limit stays windowed and asks for no follow-up" do
    lines = 65_537
    ctx = start_editor(String.duplicate("x\n", lines - 1) <> "x", height: 24)
    BufferProcess.set_option(editor_state(ctx).workspace.buffers.active, :wrap, false)
    send_keys_sync(ctx, "j")

    refute promotion_requested?(ctx)
    window = frontend_window(ctx)
    refute resident?(window)
    assert length(window.rows) < lines
  end

  test "an unwrapped window is resident again after a resize with no further input" do
    ctx = start_editor(content(@lines), height: 24)
    BufferProcess.set_option(editor_state(ctx).workspace.buffers.active, :wrap, false)
    ctx = send_resize(ctx, 70, 20)
    _ = editor_state(ctx)

    window = frontend_window(ctx)
    assert resident?(window)
    assert length(window.rows) == @lines
    refute promotion_requested?(ctx)
  end

  test "a wrapped window is resident again after a resize with no further input" do
    ctx = start_editor(content(@lines), height: 24)
    BufferProcess.set_option(editor_state(ctx).workspace.buffers.active, :wrap, true)
    ctx = send_resize(ctx, 20, 16)
    _ = editor_state(ctx)

    window = frontend_window(ctx)
    assert window.wrapped_rows
    assert Enum.sum_by(window.rows, & &1.source_lines) == @lines
    refute promotion_requested?(ctx)
  end
end
