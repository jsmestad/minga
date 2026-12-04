defmodule MingaEditor.Commands.LinewiseRegisterTest do
  @moduledoc """
  Regression coverage for linewise p/P preserving meaningful trailing empty rows.

  These tests drive the real yank and put key commands through a headless editor.
  """

  use Minga.Test.EditorCase, async: true, rendering: :disabled

  test "p preserves a trailing empty row from a linewise yank" do
    ctx = start_editor("FIRST\n\nTARGET\nANCHOR")

    send_keys_sync(ctx, "Vjy")
    send_keys_sync(ctx, "jp")

    assert buffer_content(ctx) == "FIRST\n\nTARGET\nFIRST\n\nANCHOR"
  end

  test "P preserves a trailing empty row from a linewise yank" do
    ctx = start_editor("FIRST\n\nTARGET\nANCHOR")

    send_keys_sync(ctx, "Vjy")
    send_keys_sync(ctx, "jP")

    assert buffer_content(ctx) == "FIRST\n\nFIRST\n\nTARGET\nANCHOR"
  end

  test "p preserves a trailing empty row when the target is at EOF" do
    ctx = start_editor("FIRST\n\nTARGET")

    send_keys_sync(ctx, "Vjy")
    send_keys_sync(ctx, "jGp")

    assert buffer_content(ctx) == "FIRST\n\nTARGET\nFIRST\n"
  end

  test "P preserves a trailing empty row when the target is at EOF" do
    ctx = start_editor("FIRST\n\nTARGET")

    send_keys_sync(ctx, "Vjy")
    send_keys_sync(ctx, "jGP")

    assert buffer_content(ctx) == "FIRST\n\nFIRST\n\nTARGET"
  end

  test "p keeps an all-empty linewise yank" do
    ctx = start_editor("\nTARGET")

    send_keys_sync(ctx, "yyjGp")

    assert buffer_content(ctx) == "\nTARGET\n"
  end

  test "p keeps multiple all-empty linewise yanked rows" do
    ctx = start_editor("\n\nTARGET")

    send_keys_sync(ctx, "Vjy")
    send_keys_sync(ctx, "jp")

    assert buffer_content(ctx) == "\n\nTARGET\n\n"
  end

  test "p keeps nonblank linewise yanks unchanged" do
    ctx = start_editor("FIRST\nSECOND\nTARGET")

    send_keys_sync(ctx, "Vjy")
    send_keys_sync(ctx, "jp")

    assert buffer_content(ctx) == "FIRST\nSECOND\nTARGET\nFIRST\nSECOND"
  end

  test "p keeps characterwise yanks unchanged" do
    ctx = start_editor("AB\nTARGET")

    send_keys_sync(ctx, "vly")
    send_keys_sync(ctx, "jp")

    assert buffer_content(ctx) == "AB\nTAABRGET"
  end
end
