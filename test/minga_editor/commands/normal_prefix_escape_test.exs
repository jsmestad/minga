defmodule MingaEditor.Commands.NormalPrefixEscapeTest do
  use Minga.Test.EditorCase, async: true, rendering: :disabled

  @content "oak\npine\ncedar\nelm"

  test "2g<Esc> leaves the next normal command uncounted" do
    ctx = start_editor(@content)

    send_keys_sync(ctx, "2g<Esc>x")

    assert buffer_content(ctx) == "ak\npine\ncedar\nelm"
  end

  test "counted macro replay remains stable after cancelled prefix" do
    ctx = start_editor(@content)

    send_keys_sync(ctx, "qaIq<Esc>j2g<Esc>q")
    send_keys_sync(ctx, "3@a")

    assert buffer_content(ctx) == "qoak\nqpine\nqcedar\nqelm"
  end

  test "uncounted prefix control also replays three times" do
    ctx = start_editor(@content)

    send_keys_sync(ctx, "qaIq<Esc>jg<Esc>q")
    send_keys_sync(ctx, "3@a")

    assert buffer_content(ctx) == "qoak\nqpine\nqcedar\nqelm"
  end
end
