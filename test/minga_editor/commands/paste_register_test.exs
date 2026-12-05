defmodule MingaEditor.Commands.PasteRegisterTest do
  @moduledoc """
  Regression coverage for counted register puts through the real editor key path.
  """

  use Minga.Test.EditorCase, async: true, rendering: :disabled

  test "counted named paste after uses the selected register for every copy" do
    ctx = start_editor("ALPHA\nBETA\nTARGET\n")

    send_keys_sync(ctx, ~S["ayyjyyj"a2p])

    assert buffer_content(ctx) == "ALPHA\nBETA\nTARGET\nALPHA\nALPHA\n"
  end

  test "counted named paste repeats a multiline payload without interleaving copies" do
    ctx = start_editor("A\nB\nTARGET\n")

    send_keys_sync(ctx, ~S[gg"ayyj"Ayyj"a2p])

    assert buffer_content(ctx) == "A\nB\nTARGET\nA\nB\nA\nB\n"
  end

  test "counted charwise p and P keep adjacent text together" do
    p_ctx = start_editor("X\nabc\n")
    send_keys_sync(p_ctx, ~S[gg0"ay$j0"a2p])
    assert buffer_content(p_ctx) == "X\naXXbc\n"

    before_ctx = start_editor("X\nabc\n")
    send_keys_sync(before_ctx, ~S[gg0"ay$j0"a2P])
    assert buffer_content(before_ctx) == "X\nXXabc\n"
  end

  test "a leading line terminator selects the last character before the inserted break" do
    for terminator <- ["\n", "\r\n"], keys <- [~S["ap], ~S[l"aP]] do
      ctx = start_editor("界bcd")
      payload = terminator <> "β"

      :sys.replace_state(ctx.editor, fn state ->
        MingaEditor.Commands.Helpers.put_in_register(state, "a", payload, :charwise)
      end)

      send_keys_sync(ctx, keys)

      assert buffer_content(ctx) == "界" <> payload <> "bcd"
      assert buffer_cursor(ctx) == {0, 0}
    end
  end

  test "characterwise puts stay on the same row across CRLF terminators" do
    for {content, keys, expected, cursor} <- [
          {"X\r\n\r\nabc", "xjp", "\r\nX\r\nabc", {1, 0}},
          {"X\r\n\r\nabc", "xjP", "\r\nX\r\nabc", {1, 0}},
          {"X\r\n", "xjp", "\r\nX", {1, 0}},
          {"X\r\n", "xjP", "\r\nX", {1, 0}},
          {"X\r\nab界\r\nnext", "xj$p", "\r\nab界X\r\nnext", {1, 5}}
        ] do
      ctx = start_editor(content)
      send_keys_sync(ctx, keys)

      assert buffer_content(ctx) == expected
      assert buffer_cursor(ctx) == cursor
    end
  end

  test "counted puts preserve repeated blank line payloads" do
    cases = [
      {~S[gg"ayyj"a2p], "\nTARGET\n\n\nTAIL\n"},
      {~S[ggyyj2p], "\nTARGET\n\n\nTAIL\n"},
      {~S[gg"ayyj"a2P], "\n\n\nTARGET\nTAIL\n"},
      {~S[ggyyj2P], "\n\n\nTARGET\nTAIL\n"}
    ]

    for {keys, expected} <- cases do
      ctx = start_editor("\nTARGET\nTAIL\n")
      send_keys_sync(ctx, keys)
      assert buffer_content(ctx) == expected
    end
  end

  test "counted linewise p and P preserve adjacent blank rows per copy" do
    p_ctx = start_editor("FIRST\n\nTARGET\nTAIL\n")
    send_keys_sync(p_ctx, ~S[gg"a2yyjj"a2p])

    assert buffer_content(p_ctx) == "FIRST\n\nTARGET\nFIRST\n\nFIRST\n\nTAIL\n"

    before_ctx = start_editor("FIRST\n\nTARGET\nTAIL\n")
    send_keys_sync(before_ctx, ~S[gg"a2yyjj"a2P])

    assert buffer_content(before_ctx) == "FIRST\n\nFIRST\n\nFIRST\n\nTARGET\nTAIL\n"
  end

  test "counted named paste before uses the selected register for every copy" do
    ctx = start_editor("ALPHA\nBETA\nTARGET\n")

    send_keys_sync(ctx, ~S["ayyjyyj"a2P])

    assert buffer_content(ctx) == "ALPHA\nBETA\nALPHA\nALPHA\nTARGET\n"
  end

  test "count before register selection survives until paste" do
    ctx = start_editor("ALPHA\nBETA\nTARGET\n")

    send_keys_sync(ctx, ~S["ayyjyyj2"ap])

    assert buffer_content(ctx) == "ALPHA\nBETA\nTARGET\nALPHA\nALPHA\n"
  end

  test "counted unnamed paste still repeats the unnamed register" do
    ctx = start_editor("ALPHA\nBETA\nTARGET\n")

    send_keys_sync(ctx, ~S[yyjyyj2p])

    assert buffer_content(ctx) == "ALPHA\nBETA\nTARGET\nBETA\nBETA\n"
  end

  test "a later unrelated command sees the unnamed register after named paste" do
    ctx = start_editor("ALPHA\nBETA\nTARGET\n")

    send_keys_sync(ctx, ~S["ayyjyyj"a2pgg2p])

    assert buffer_content(ctx) ==
             "ALPHA\nBETA\nBETA\nBETA\nTARGET\nALPHA\nALPHA\n"
  end
end
