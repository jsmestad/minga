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

  test "counted forward word operators exclude the next word start" do
    ctx = start_editor("one two.three   final")
    send_keys_sync(ctx, "d2w")

    assert buffer_content(ctx) == ".three   final"
    assert unnamed_register(ctx) == {"one two", :charwise}
  end

  test "counted backward word operators exclude the starting cursor character" do
    for {keys, content, register} <- [
          {"3wd2b", "one three   final", "two."},
          {"3wd2B", "three   final", "one two."}
        ] do
      ctx = start_editor("one two.three   final")
      send_keys_sync(ctx, keys)

      assert buffer_content(ctx) == content
      assert unnamed_register(ctx) == {register, :charwise}
    end
  end

  test "counted forward operators handle the final one-character word" do
    ctx = start_editor("a b c")
    send_keys_sync(ctx, "d2w")

    assert buffer_content(ctx) == "c"
    assert unnamed_register(ctx) == {"a b ", :charwise}

    ctx = start_editor("a b c")
    send_keys_sync(ctx, "c2wX<Esc>")

    assert buffer_content(ctx) == "X c"
    assert unnamed_register(ctx) == {"a b", :charwise}
  end

  test "counted changes handle whitespace and one-character words" do
    for {keys, content, register} <- [
          {"c2wX<Esc>", "X c", "a b"},
          {"lc2wX<Esc>", "aXc", " b "},
          {"cwX<Esc>", "X b c", "a"}
        ] do
      ctx = start_editor("a b c")
      send_keys_sync(ctx, keys)

      assert buffer_content(ctx) == content
      assert unnamed_register(ctx) == {register, :charwise}
    end
  end

  test "large counted word motions stop at a saturated document boundary" do
    for keys <- ["100dw", "100dW", "100de", "100dE"] do
      ctx = start_editor("one two.three   final")
      send_keys_sync(ctx, keys)

      assert buffer_content(ctx) == ""
      assert unnamed_register(ctx) == {"one two.three   final", :charwise}
    end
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

  test "counted word operators preserve multiline ranges and linewise boundaries" do
    ctx = start_editor("one two\nthree four")
    send_keys_sync(ctx, "d2w")

    assert buffer_content(ctx) == "\nthree four"
    assert unnamed_register(ctx) == {"one two", :charwise}

    ctx = start_editor("one\ntwo three")
    send_keys_sync(ctx, "y2w")

    assert buffer_content(ctx) == "one\ntwo three"
    assert unnamed_register(ctx) == {"one\ntwo ", :charwise}

    ctx = start_editor("one two\nthree")
    send_keys_sync(ctx, "j0d2b")

    assert buffer_content(ctx) == "three"
    assert unnamed_register(ctx) == {"one two\n", :linewise}
  end

  test "deleting or changing an empty final line does not overwrite the previous delete" do
    ctx = start_editor("kept\nx")
    send_keys_sync(ctx, "Gxd2wc2wZ<Esc>")
    assert buffer_content(ctx) == "kept\nZ"
    assert unnamed_register(ctx) == {"x", :charwise}
  end

  test "a change that cannot move leaves Normal, the register, and the previous dot operation intact" do
    ctx = start_editor("abc")
    send_keys_sync(ctx, "xc2b")
    assert editor_mode(ctx) == :normal
    assert buffer_content(ctx) == "bc"
    assert unnamed_register(ctx) == {"a", :charwise}
    send_keys_sync(ctx, ".")
    assert buffer_content(ctx) == "c"
  end

  test "a counted change records one undo and repeats against the next words" do
    ctx = start_editor("one two three four five")
    send_keys_sync(ctx, "c2wX<Esc>w.")
    assert buffer_content(ctx) == "X X five"
    send_keys_sync(ctx, "u")
    assert buffer_content(ctx) == "X three four five"
  end

  test "EOF fallback and long changes from whitespace keep the Neovim range" do
    for {content, keys, result, register} <- [
          {"one two", "d2w", "", "one two"},
          {"one two three four", "c3wX<Esc>", "X four", "one two three"},
          {" one two three", "c3wX<Esc>", "Xthree", " one two "}
        ] do
      ctx = start_editor(content)
      send_keys_sync(ctx, keys)
      assert buffer_content(ctx) == result
      assert unnamed_register(ctx) == {register, :charwise}
    end
  end

  defp unnamed_register(ctx) do
    ctx
    |> editor_state()
    |> MingaEditor.Editing.registers()
    |> Registers.get("")
  end
end
