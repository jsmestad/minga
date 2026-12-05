defmodule MingaEditor.Integration.LineOriginOperatorAdviceTest do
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

  for {command, keys} <- [{:delete_motion, "d0"}, {:change_motion, "c^"}] do
    test "#{keys} rejected by advice preserves content, register, and last change" do
      ctx = start_editor("one two\nfour five")
      send_keys_sync(ctx, "yyiX<Esc>w")
      assert :ok = Minga.Events.subscribe(:mode_changed, __MODULE__, ctx.events_registry)

      :ok =
        Advice.register(:before, unquote(command), fn state ->
          :ok = Buffer.set_read_only(ctx.buffer, true)
          state
        end)

      send_keys_sync(ctx, unquote(keys))
      assert buffer_content(ctx) == "Xone two\nfour five"
      assert buffer_cursor(ctx) == {0, 5}
      assert register_entry(ctx) == {"one two\n", :linewise}
      assert editor_mode(ctx) == :normal

      assert_receive {:minga_event, :mode_changed,
                      %Minga.Events.ModeEvent{new: :operator_pending}}

      assert_receive {:minga_event, :mode_changed, %Minga.Events.ModeEvent{new: :normal}}
      refute_received {:minga_event, :mode_changed, %Minga.Events.ModeEvent{new: :insert}}

      send_keys_sync(ctx, "y0")
      assert register_entry(ctx) == {"Xone ", :charwise}
      assert buffer_cursor(ctx) == {0, 0}

      :ok = Buffer.set_read_only(ctx.buffer, false)
      send_keys_sync(ctx, "j0.")
      assert buffer_content(ctx) == "Xone two\nXfour five"
    end
  end

  test "line origin is resolved against text and cursor changed by advice" do
    ctx = start_editor("old text")

    :ok =
      Advice.register(:around, :delete_motion, fn execute, state ->
        :ok = Buffer.replace_content(ctx.buffer, "  é界 λ")
        :ok = Buffer.move_to(ctx.buffer, {0, 8})
        execute.(state)
      end)

    send_keys_sync(ctx, "d^")
    assert buffer_content(ctx) == "  λ"
    assert buffer_cursor(ctx) == {0, 2}
    assert register_entry(ctx) == {"é界 ", :charwise}
    send_keys_sync(ctx, "u")
    assert buffer_content(ctx) == "  é界 λ"
    assert buffer_cursor(ctx) == {0, 8}
  end

  defp register_entry(ctx) do
    ctx |> editor_state() |> Editing.registers() |> Registers.get("")
  end
end
