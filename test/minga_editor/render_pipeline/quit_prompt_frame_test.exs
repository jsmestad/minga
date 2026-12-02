defmodule MingaEditor.RenderPipeline.QuitPromptFrameTest do
  @moduledoc false

  use Minga.Test.EditorCase, async: true

  alias Minga.Test.HeadlessPort

  test "the rendered minibuffer shows the quit prompt and hides it once the prompt is cancelled" do
    ctx = start_editor("hello")
    send_keys_sync(ctx, "x")

    send_keys_sync(ctx, "<Space>qq")

    assert %{visible?: true, prompt: "Quit Minga? 1 unsaved file"} =
             HeadlessPort.minibuffer(ctx.port)

    send_keys_sync(ctx, "<Esc>")

    assert pending_quit(ctx) == nil
    assert %{visible?: false} = HeadlessPort.minibuffer(ctx.port)
  end
end
