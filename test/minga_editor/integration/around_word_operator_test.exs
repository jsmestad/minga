defmodule MingaEditor.Integration.AroundWordOperatorTest do
  # Command advice uses the shared config advice table.
  use Minga.Test.EditorCase, async: false, rendering: :disabled

  alias Minga.Buffer
  alias Minga.Config.Advice
  alias MingaEditor.Editing
  alias MingaEditor.State.Registers

  setup do
    on_exit(fn -> Advice.reset() end)
    :ok
  end

  for {label, keys, contents, col, lock?} <- [
        {"read-only", "caw", "one two", 3, true},
        {"missing following word", "caw", "one   ", 4, false},
        {"missing second word", "c2aw", "one two", 3, false}
      ] do
    test "a change rejected by the buffer (#{label}) retains the register and stays in Normal" do
      ctx = start_editor("one two")
      send_keys_sync(ctx, "yy")
      :ok = Minga.Events.subscribe(:mode_changed, __MODULE__, ctx.events_registry)

      :ok =
        Advice.register(:before, :change_text_object, fn state ->
          :ok = Buffer.replace_content(ctx.buffer, unquote(contents))
          :ok = Buffer.move_to(ctx.buffer, {0, unquote(col)})
          :ok = Buffer.set_read_only(ctx.buffer, unquote(lock?))
          state
        end)

      send_keys_sync(ctx, unquote(keys))
      assert buffer_content(ctx) == unquote(contents)
      assert editor_mode(ctx) == :normal
      assert unnamed_register(ctx) == {"one two\n", :linewise}
      refute_received {:minga_event, :mode_changed, %Minga.Events.ModeEvent{new: :insert}}
    end
  end

  test "before advice changes the resolved word and its register together" do
    ctx = start_editor("one two three")
    :ok = Buffer.move_to(ctx.buffer, {0, 3})

    :ok =
      Advice.register(:before, :delete_text_object, fn state ->
        :ok = Buffer.move_to(ctx.buffer, {0, 7})
        state
      end)

    send_keys_sync(ctx, "daw")
    assert buffer_content(ctx) == "one two"
    assert buffer_cursor(ctx) == {0, 6}
    assert unnamed_register(ctx) == {" three", :charwise}
  end

  defp unnamed_register(ctx) do
    ctx |> editor_state() |> Editing.registers() |> Registers.get("")
  end
end
