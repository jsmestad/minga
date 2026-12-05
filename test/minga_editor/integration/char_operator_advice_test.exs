defmodule MingaEditor.Integration.CharOperatorAdviceTest do
  # Editor command advice is registered in the shared config advice table.
  use Minga.Test.EditorCase, async: false, rendering: :disabled

  alias Minga.Buffer
  alias Minga.Config.Advice
  alias MingaEditor.Editing
  alias MingaEditor.State.Registers

  setup do
    on_exit(fn -> Advice.reset() end)
    :ok
  end

  test "a change whose target disappears in before advice does not enter insert or replace the register" do
    ctx = start_editor("a,b")
    send_keys_sync(ctx, "yy")
    :ok = Minga.Events.subscribe(:mode_changed, __MODULE__, ctx.events_registry)

    :ok =
      Advice.register(:before, :change_motion, fn state ->
        :ok = Buffer.replace_content(ctx.buffer, "abc")
        :ok = Buffer.move_to(ctx.buffer, {0, 0})
        state
      end)

    send_keys_sync(ctx, "cf,")
    assert buffer_content(ctx) == "abc"
    assert editor_mode(ctx) == :normal
    assert unnamed_register(ctx) == {"a,b\n", :linewise}
    assert_receive {:minga_event, :mode_changed, %Minga.Events.ModeEvent{new: :operator_pending}}
    assert_receive {:minga_event, :mode_changed, %Minga.Events.ModeEvent{new: :normal}}
    refute_received {:minga_event, :mode_changed, %Minga.Events.ModeEvent{new: :insert}}
  end

  test "around advice can move the cursor and the committed range is the range that is registered" do
    ctx = start_editor("a,b,c")

    :ok =
      Advice.register(:around, :delete_motion, fn execute, state ->
        :ok = Buffer.move_to(ctx.buffer, {0, 2})
        execute.(state)
      end)

    send_keys_sync(ctx, "df,")
    assert buffer_content(ctx) == "a,c"
    assert buffer_cursor(ctx) == {0, 2}
    assert unnamed_register(ctx) == {"b,", :charwise}
  end

  @tag :tmp_dir
  test "a change whose advised active buffer has no target never enters insert", %{tmp_dir: root} do
    original = Path.join(root, "original.txt")
    other = Path.join(root, "other.txt")
    File.write!(original, "a,b")
    File.write!(other, "abc")
    ctx = start_editor("a,b", file_path: original, project_root: root)
    send_keys_sync(ctx, ":e #{other}<CR>")
    other_buffer = active_buffer(ctx)
    send_keys_sync(ctx, ":e #{original}<CR>")
    original_buffer = active_buffer(ctx)
    send_keys_sync(ctx, "yy")

    :ok =
      Advice.register(:before, :change_motion, fn state ->
        MingaEditor.Commands.execute(state, :buffer_next)
      end)

    send_keys_sync(ctx, "cf,")
    assert active_buffer(ctx) == other_buffer
    assert Buffer.content(other_buffer) == "abc"
    assert Buffer.content(original_buffer) == "a,b"
    assert editor_mode(ctx) == :normal
    assert unnamed_register(ctx) == {"a,b\n", :linewise}
  end

  for {command, keys} <- [{:delete_motion, "df,"}, {:change_motion, "cf,"}] do
    test "#{command} rejects a protected range without writing registers or entering insert" do
      ctx = start_editor("a,b")
      send_keys_sync(ctx, "yy")

      :ok =
        Advice.register(:before, unquote(command), fn state ->
          :ok = Buffer.set_read_only(ctx.buffer, true)
          state
        end)

      send_keys_sync(ctx, unquote(keys))
      assert buffer_content(ctx) == "a,b"
      assert editor_mode(ctx) == :normal
      assert unnamed_register(ctx) == {"a,b\n", :linewise}
    end
  end

  for {command, keys, expected} <- [
        {:indent_motion, ">f,", "abc\n    c,d"},
        {:dedent_motion, "<f,", "abc\nc,d"},
        {:reindent_motion, "=f,", "abc\nc,d"},
        {:comment_motion, "gcf,", "abc\n  # c,d"}
      ] do
    test "#{command} resolves the retargeted line after around advice" do
      ctx = start_editor("abc\n  c,d")

      :ok =
        Advice.register(:around, unquote(command), fn execute, state ->
          :ok = Buffer.move_to(ctx.buffer, {1, 2})
          execute.(state)
        end)

      send_keys_sync(ctx, unquote(keys))
      assert buffer_content(ctx) == unquote(expected)
      assert {1, _} = buffer_cursor(ctx)
      assert editor_mode(ctx) == :normal
    end

    test "#{command} does not edit a missing target after before advice" do
      ctx = start_editor("  a,b")

      :ok =
        Advice.register(:before, unquote(command), fn state ->
          :ok = Buffer.replace_content(ctx.buffer, "  untouched")
          :ok = Buffer.move_to(ctx.buffer, {0, 0})
          state
        end)

      send_keys_sync(ctx, unquote(keys))
      assert buffer_content(ctx) == "  untouched"
      assert buffer_cursor(ctx) == {0, 0}
      assert editor_mode(ctx) == :normal
    end

    test "#{command} does not edit or move a protected target after advice" do
      ctx = start_editor("  a,b")

      :ok =
        Advice.register(:before, unquote(command), fn state ->
          :ok = Buffer.set_read_only(ctx.buffer, true)
          state
        end)

      send_keys_sync(ctx, unquote(keys))
      assert buffer_content(ctx) == "  a,b"
      assert buffer_cursor(ctx) == {0, 0}
      assert editor_mode(ctx) == :normal
    end
  end

  @tag :tmp_dir
  test "a line operator resolves its search in the buffer selected by advice", %{tmp_dir: root} do
    original = Path.join(root, "source.txt")
    other = Path.join(root, "target.txt")
    File.write!(original, "unchanged")
    File.write!(other, "  c,d")
    ctx = start_editor("unchanged", file_path: original, project_root: root)
    send_keys_sync(ctx, ":e #{other}<CR>")
    other_buffer = active_buffer(ctx)
    send_keys_sync(ctx, ":e #{original}<CR>")
    original_buffer = active_buffer(ctx)

    :ok =
      Advice.register(:before, :dedent_motion, fn state ->
        MingaEditor.Commands.execute(state, :buffer_next)
      end)

    send_keys_sync(ctx, "<f,")
    assert active_buffer(ctx) == other_buffer
    assert Buffer.content(other_buffer) == "c,d"
    assert Buffer.content(original_buffer) == "unchanged"
    assert editor_mode(ctx) == :normal
  end

  test "character comment toggles the resolved line in one addition or removal" do
    ctx = start_editor("  a,b\nother")
    send_keys_sync(ctx, "gcf,")
    assert buffer_content(ctx) == "  # a,b\nother"
    send_keys_sync(ctx, "gcf,")
    assert buffer_content(ctx) == "  a,b\nother"
  end

  test "character reindent inserts the previous line's indentation at its resolved target" do
    ctx = start_editor("  abc\nc,d")
    send_keys_sync(ctx, "j=f,")
    assert buffer_content(ctx) == "  abc\n  c,d"
    assert buffer_cursor(ctx) == {1, 2}
  end

  defp unnamed_register(ctx) do
    ctx |> editor_state() |> Editing.registers() |> Registers.get("")
  end
end
