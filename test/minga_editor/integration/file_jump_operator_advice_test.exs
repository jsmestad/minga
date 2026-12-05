defmodule MingaEditor.Integration.FileJumpOperatorAdviceTest do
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

  test "rejected file-jump change never enters insert, replaces the register, or becomes the last change" do
    ctx = start_editor("abc\nsecond\nthird")
    send_keys_sync(ctx, "jyyggiX<Esc>j")
    :ok = Minga.Events.subscribe(:mode_changed, __MODULE__, ctx.events_registry)

    :ok =
      Advice.register(:before, :change_motion, fn state ->
        :ok = Buffer.set_read_only(ctx.buffer, true)
        state
      end)

    send_keys_sync(ctx, "cG")
    assert buffer_content(ctx) == "Xabc\nsecond\nthird"
    assert editor_mode(ctx) == :normal
    assert register_entry(ctx) == {"second\n", :linewise}
    assert_receive {:minga_event, :mode_changed, %Minga.Events.ModeEvent{new: :operator_pending}}
    assert_receive {:minga_event, :mode_changed, %Minga.Events.ModeEvent{new: :normal}}
    refute_received {:minga_event, :mode_changed, %Minga.Events.ModeEvent{new: :insert}}

    :ok = Buffer.set_read_only(ctx.buffer, false)
    send_keys_sync(ctx, ".")
    assert buffer_content(ctx) == "Xabc\nXsecond\nthird"
  end

  test "around advice can replace the text and move the caret before the file-jump commit" do
    ctx = start_editor("old\ntext")
    advised_content = "first\r\nnew\r\nlast\r\n"

    :ok =
      Advice.register(:around, :delete_motion, fn execute, state ->
        :ok = Buffer.replace_content(ctx.buffer, advised_content)
        :ok = Buffer.move_to(ctx.buffer, {1, 2})
        execute.(state)
      end)

    send_keys_sync(ctx, "dG")
    assert buffer_content(ctx) == "first\r\n"
    assert buffer_cursor(ctx) == {0, 2}
    assert register_entry(ctx) == {"new\nlast\n", :linewise}
    send_keys_sync(ctx, "u")
    assert buffer_content(ctx) == advised_content
    assert buffer_cursor(ctx) == {1, 2}
  end

  @tag :tmp_dir
  test "change uses the current position of the buffer selected by advice", %{tmp_dir: root} do
    original = Path.join(root, "source.txt")
    other = Path.join(root, "target.txt")
    File.write!(original, "unchanged")
    File.write!(other, "first\nsecond\nthird")
    ctx = start_editor("unchanged", file_path: original, project_root: root)
    send_keys_sync(ctx, ":e #{other}<CR>")
    other_buffer = active_buffer(ctx)
    :ok = Buffer.move_to(other_buffer, {1, 2})
    send_keys_sync(ctx, ":e #{original}<CR>")
    original_buffer = active_buffer(ctx)

    :ok =
      Advice.register(:before, :change_motion, fn state ->
        MingaEditor.Commands.execute(state, :buffer_next)
      end)

    send_keys_sync(ctx, "cGX<Esc>")
    assert active_buffer(ctx) == other_buffer
    assert Buffer.content(other_buffer) == "first\nX"
    assert Buffer.content(original_buffer) == "unchanged"
    assert register_entry(ctx) == {"second\nthird\n", :linewise}
    assert editor_mode(ctx) == :normal
    send_keys_sync(ctx, "u")
    assert Buffer.content(other_buffer) == "first\nsecond\nthird"
  end

  defp register_entry(ctx) do
    ctx |> editor_state() |> Editing.registers() |> Registers.get("")
  end
end
