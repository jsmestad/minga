defmodule MingaEditor.Integration.FileJumpOperatorTest do
  use Minga.Test.EditorCase, async: true, rendering: :disabled

  alias Minga.Buffer
  alias MingaEditor.Editing
  alias MingaEditor.State.Registers

  for separator <- ["\n", "\r\n"],
      {terminated?, keys, expected_rows, register, cursor} <- [
        {true, "jdG", ["one", ""], "two\nthree\n", {0, 0}},
        {true, "jd99gg", ["one", ""], "two\nthree\n", {0, 0}},
        {true, "jdgg", ["three", ""], "one\ntwo\n", {0, 0}},
        {true, "jcGX<Esc>", ["one", "X", ""], "two\nthree\n", {1, 0}},
        {true, "dG", [""], "one\ntwo\nthree\n", {0, 0}},
        {false, "jdG", ["one"], "two\nthree\n", {0, 0}},
        {false, "dG", [""], "one\ntwo\nthree\n", {0, 0}}
      ] do
    @tag :tmp_dir
    test "#{keys} edits and saves #{inspect(separator)} lines (terminated=#{terminated?})",
         %{tmp_dir: root} do
      rows =
        if unquote(terminated?), do: ["one", "two", "three", ""], else: ["one", "two", "three"]

      source = Enum.join(rows, unquote(separator))
      expected = Enum.join(unquote(expected_rows), unquote(separator))
      path = Path.join(root, "document.txt")
      File.write!(path, source)
      ctx = start_editor(source, file_path: path, project_root: root)

      send_keys_sync(ctx, unquote(keys))
      assert register_entry(ctx) == {unquote(register), :linewise}
      assert buffer_content(ctx) == expected
      assert buffer_cursor(ctx) == unquote(cursor)
      send_keys_sync(ctx, ":w<CR>")
      assert File.read!(path) == expected
      send_keys_sync(ctx, "u")
      assert buffer_content(ctx) == source
      assert register_entry(ctx) == {unquote(register), :linewise}
    end
  end

  test "yG from a terminated file captures real rows, not the empty EOF position" do
    ctx = start_editor("one\r\ntwø\r\n界\r\n")
    send_keys_sync(ctx, "jyG")
    assert register_entry(ctx) == {"twø\n界\n", :linewise}
    assert buffer_cursor(ctx) == {1, 0}
    assert buffer_content(ctx) == "one\r\ntwø\r\n界\r\n"
  end

  for {keys, removed} <- [
        {"2d3G", "third\nfourth\nfifth\nsixth\n"},
        {"dgg", "first\nsecond\nthird\n"},
        {"2c3GX<Esc>", "third\nfourth\nfifth\nsixth\n"},
        {"cggX<Esc>", "first\nsecond\nthird\n"}
      ] do
    test "#{keys} can be undone in one step" do
      source = "first\nsecond\nthird\nfourth\nfifth\nsixth\nseventh"
      ctx = start_editor(source)
      Buffer.move_to(ctx.buffer, {2, 2})
      send_keys_sync(ctx, unquote(keys))
      assert register_entry(ctx) == {unquote(removed), :linewise}
      send_keys_sync(ctx, "u")
      assert buffer_content(ctx) == source
      assert buffer_cursor(ctx) == {2, 2}
      assert register_entry(ctx) == {unquote(removed), :linewise}
    end
  end

  test "a protected buffer rejects file-jump edits and still permits yank" do
    source = "one\ntwo\nthree"
    ctx = start_editor(source)
    send_keys_sync(ctx, "yyj")
    assert :ok = Buffer.set_read_only(ctx.buffer, true)
    send_keys_sync(ctx, "dG")
    assert buffer_content(ctx) == source
    assert register_entry(ctx) == {"one\n", :linewise}
    assert editor_mode(ctx) == :normal

    send_keys_sync(ctx, "cgg")
    assert buffer_content(ctx) == source
    assert register_entry(ctx) == {"one\n", :linewise}
    assert editor_mode(ctx) == :normal

    send_keys_sync(ctx, "yG")
    assert buffer_content(ctx) == source
    assert register_entry(ctx) == {"one\ntwo\nthree\n", :linewise}
  end

  for {operator, motion} <- [{"d", "G"}, {"c", "gg"}] do
    test "a buffer protected during #{operator}#{motion} preserves content and register" do
      ctx = start_editor("one\ntwo\nthree")
      send_keys_sync(ctx, "yyj" <> unquote(operator))
      assert editor_mode(ctx) == :operator_pending
      assert :ok = Buffer.set_read_only(ctx.buffer, true)
      send_keys_sync(ctx, unquote(motion))
      assert buffer_content(ctx) == "one\ntwo\nthree"
      assert register_entry(ctx) == {"one\n", :linewise}
      assert editor_mode(ctx) == :normal
    end
  end

  defp register_entry(ctx) do
    ctx |> editor_state() |> Editing.registers() |> Registers.get("")
  end
end
