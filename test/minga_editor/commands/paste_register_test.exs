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

  for {prefix, put, expected} <- [
        {~S["ayyj"Ayts], "p", "界first\nβsecond\n界first\nβ\nthird"},
        {~S["aytfj"Add], "p", "界first\nthird\n界\nβsecond"},
        {~S["ayyj"AxG0], "p", "界first\nsecond\nthird\n界first\nβ"},
        {~S["aytfj"Ayts], "p", "界first\nβ界βsecond\nthird"},
        {~S["ayyj"Ayy], "p", "界first\nβsecond\n界first\nβsecond\nthird"},
        {~S["ayyj"Ayy"_dd], "p", "界first\nthird\n界first\nβsecond"},
        {~S["aytfj"Ayy], "P", "界first\n界\nβsecond\nβsecond\nthird"}
      ] do
    test "named and unnamed puts after #{inspect(prefix)} insert the same accumulated text" do
      for separator <- ["\n", "\r\n"], reg <- ["", ~S["a]] do
        ctx = start_editor(String.replace("界first\nβsecond\nthird", "\n", separator))

        send_keys_sync(ctx, unquote(prefix) <> reg <> unquote(put))

        assert buffer_content(ctx) == String.replace(unquote(expected), "\n", separator)
      end
    end
  end

  test "append deletes and black-hole yanks still leave register zero as the last yank" do
    ctx = start_editor("界first\nβsecond\nthird")

    send_keys_sync(ctx, ~S["ayyj"Ayts"AxG0"_yy"0p])

    assert buffer_content(ctx) == "界first\nsecond\ntβhird"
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

  test "dot repeats a named linewise put even when the unnamed register is characterwise" do
    ctx = start_editor("ONE\nTWO\nTHREE")
    send_keys_sync(ctx, ~S["ayyj"bywj"ap.])

    assert buffer_content(ctx) == "ONE\nTWO\nTHREE\nONE\nONE"
    assert buffer_cursor(ctx) == {4, 0}
  end

  test "dot overrides the count of a named put regardless of prefix order" do
    for keys <- [~S["ayww"byww"a2p3.], ~S["ayww"byww2"ap3.]] do
      ctx = start_editor("AAA BBB CCC")
      send_keys_sync(ctx, keys)

      assert buffer_content(ctx) == "AAA BBB CAAA AAA AAA AAA AAA CC"
      assert buffer_cursor(ctx) == {0, 28}
    end
  end

  test "dot repeats a counted named put before the cursor" do
    ctx = start_editor("AAA BBB CCC")
    send_keys_sync(ctx, ~S["ayww"byww"a2P.])

    assert buffer_content(ctx) == "AAA BBB AAA AAAAAA AAA  CCC"
    assert buffer_cursor(ctx) == {0, 22}
  end

  test "dot repeats a multi-digit put count in original order" do
    ctx = start_editor("X\nEND")
    send_keys_sync(ctx, "xj12p.")

    assert buffer_content(ctx) == "\nEXXXXXXXXXXXXXXXXXXXXXXXXND"
    assert buffer_cursor(ctx) == {1, 24}
  end

  test "Escape cancels a selected register before a repeated put" do
    ctx = start_editor("AAA BBB CCC")
    send_keys_sync(ctx, ~S["ayww"byww"a<Esc>2p.])

    assert buffer_content(ctx) == "AAA BBB CBBB BBB BBB BBB CC"
    assert buffer_cursor(ctx) == {0, 24}
  end
end
