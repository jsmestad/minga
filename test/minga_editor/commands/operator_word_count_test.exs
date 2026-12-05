defmodule MingaEditor.Commands.OperatorWordCountTest do
  use Minga.Test.EditorCase, async: true, input_only: true

  alias MingaEditor.State.Registers

  test "counted d/e and 2de preserve the full word range in the register" do
    for keys <- ["d2e", "2de"] do
      ctx = start_editor("one two three")
      send_keys_sync(ctx, keys)

      assert buffer_content(ctx) == " three"
      assert unnamed_register(ctx) == {"one two", :charwise}
    end
  end

  test "counted yank word-end progresses once before paste" do
    ctx = start_editor("one two three")
    send_keys_sync(ctx, "y2ep")

    assert buffer_content(ctx) == "oone twone two three"
    assert unnamed_register(ctx) == {"one two", :charwise}
  end

  test "counted change word-end inserts after the complete range" do
    ctx = start_editor("one two three")
    send_keys_sync(ctx, "c2eX<Esc>")

    assert buffer_content(ctx) == "X three"
    assert unnamed_register(ctx) == {"one two", :charwise}
  end

  test "change-word counts use Vim end semantics for w, W, and E" do
    for {keys, expected_content, expected_register} <- [
          {"c2wX<Esc>", "X.three   final", "one two"},
          {"c2WX<Esc>", "X   final", "one two.three"},
          {"c2EX<Esc>", "X   final", "one two.three"}
        ] do
      ctx = start_editor("one two.three   final")
      send_keys_sync(ctx, keys)

      assert buffer_content(ctx) == expected_content
      assert unnamed_register(ctx) == {expected_register, :charwise}
    end
  end

  test "backward counted operators at line start are no-ops" do
    for keys <- ["0d2b", "0d2B", "0y2b"] do
      ctx = start_editor("one two.three   final")
      send_keys_sync(ctx, keys)

      assert buffer_content(ctx) == "one two.three   final"
      assert unnamed_register(ctx) == nil
    end
  end

  test "counted word-end crosses lines and handles multibyte words" do
    ctx = start_editor("one\ntwo three")
    send_keys_sync(ctx, "d2e")

    assert buffer_content(ctx) == " three"
    assert unnamed_register(ctx) == {"one\ntwo", :charwise}

    ctx = start_editor("αβ γδ εζ")
    send_keys_sync(ctx, "d2e")

    assert buffer_content(ctx) == " εζ"
    assert unnamed_register(ctx) == {"αβ γδ", :charwise}
  end

  defp unnamed_register(ctx) do
    ctx
    |> editor_state()
    |> MingaEditor.Editing.registers()
    |> Registers.get("")
  end
end
