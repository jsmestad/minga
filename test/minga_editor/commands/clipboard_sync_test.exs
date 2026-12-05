defmodule MingaEditor.Commands.ClipboardSyncTest do
  @moduledoc """
  Tests for clipboard sync via the `clipboard` config option.

  Uses a Hammox mock for the clipboard backend so tests never touch the
  real system clipboard. An Agent acts as in-memory clipboard storage,
  letting read/write stubs behave naturally without external side effects.

  Clipboard behavior is injected via the `clipboard` parameter on
  `put_register/4` and `get_register/2` rather than mutating global
  Options state, so these tests can run `async: true` without leaking
  into other test modules.
  """
  use ExUnit.Case, async: true

  import Hammox

  alias MingaEditor.Session.State, as: SessionState
  alias Minga.Config.Options
  alias MingaEditor.Commands.Helpers
  alias MingaEditor.State

  setup :verify_on_exit!

  # A private owner and in-memory backend keep real clipboard I/O and
  # pending writes isolated across concurrent tests.
  setup do
    Minga.Test.ClipboardFixture.start!()
    agent = start_supervised!({Agent, fn -> nil end})
    test_pid = self()

    stub(Minga.Clipboard.Mock, :write, fn text ->
      Agent.update(agent, fn _ -> text end)
      send(test_pid, {:clipboard_written, text})
      :ok
    end)

    stub(Minga.Clipboard.Mock, :read, fn ->
      Agent.get(agent, & &1)
    end)

    %{clipboard: agent}
  end

  defp make_state do
    %State{
      frontend: %MingaEditor.State.Frontend{port_manager: nil},
      interaction: Minga.Test.ClipboardFixture.interaction(),
      workspace: %MingaEditor.Session.State{}
    }
  end

  defp clipboard_contents(agent) do
    Agent.get(agent, & &1)
  end

  defp wait_for_settlement(worker) do
    monitor = Process.monitor(worker)
    assert_receive {:DOWN, ^monitor, :process, ^worker, _reason}
    :sys.get_state(Minga.Test.ClipboardFixture.server())
  end

  for {first_result, expected_clipboard} <- [{:ok, "FIRST"}, {{:error, :denied}, "PREVIOUS"}] do
    test "latest paste wins throughout queued writes (first result #{inspect(first_result)})", %{
      clipboard: agent
    } do
      Agent.update(agent, fn _ -> "PREVIOUS" end)
      test_pid = self()

      stub(Minga.Clipboard.Mock, :write, fn text ->
        send(test_pid, {:write_started, text, self()})

        receive do
          {:finish, :ok} ->
            Agent.update(agent, fn _ -> text end)
            :ok

          {:finish, error} ->
            error
        end
      end)

      state =
        Helpers.put_register_with_clipboard_override(
          make_state(),
          "FIRST",
          :yank,
          :charwise,
          :unnamedplus
        )

      assert_receive {:write_started, "FIRST", first}
      assert {"FIRST", :charwise, _} = Helpers.get_register(state, :unnamedplus)

      state =
        Helpers.put_register_with_clipboard_override(
          state,
          "SECOND",
          :yank,
          :linewise,
          :unnamedplus
        )

      assert {"SECOND", :linewise, _} = Helpers.get_register(state, :unnamedplus)

      state =
        state
        |> MingaEditor.Editing.set_active_register("+")
        |> Helpers.put_register_with_clipboard_override("THIRD", :yank, :linewise, :none)

      explicit = MingaEditor.Editing.set_active_register(state, "+")
      assert {"THIRD", :charwise, _} = Helpers.get_register(explicit, :none)
      assert {"THIRD", :linewise, _} = Helpers.get_register(state, :unnamedplus)
      assert clipboard_contents(agent) == "PREVIOUS"

      first_result = unquote(Macro.escape(first_result))
      send(first, {:finish, first_result})
      assert_receive {:write_started, "SECOND", second}
      assert clipboard_contents(agent) == unquote(expected_clipboard)
      assert {"THIRD", :linewise, _} = Helpers.get_register(state, :unnamedplus)

      send(second, {:finish, :ok})
      assert_receive {:write_started, "THIRD", third}
      assert clipboard_contents(agent) == "SECOND"
      assert {"THIRD", :charwise, _} = Helpers.get_register(explicit, :none)

      send(third, {:finish, :ok})
      wait_for_settlement(third)
      assert clipboard_contents(agent) == "THIRD"
      assert {"THIRD", :linewise, _} = Helpers.get_register(state, :unnamedplus)

      Agent.update(agent, fn _ -> "EXTERNAL" end)
      assert {"EXTERNAL", :charwise, _} = Helpers.get_register(state, :unnamedplus)
      assert {"EXTERNAL", :charwise, _} = Helpers.get_register(explicit, :none)
    end
  end

  describe "put_register with clipboard: :unnamedplus" do
    test "yy syncs to system clipboard", %{clipboard: agent} do
      sentinel = "yank-sync-#{System.unique_integer([:positive])}"
      state = make_state()

      Helpers.put_register_with_clipboard_override(
        state,
        sentinel,
        :yank,
        :charwise,
        :unnamedplus
      )

      # Clipboard write is async; wait for the Task to complete
      assert_receive {:clipboard_written, ^sentinel}, 200
      assert clipboard_contents(agent) == sentinel
    end

    test "delete syncs to system clipboard", %{clipboard: agent} do
      sentinel = "delete-sync-#{System.unique_integer([:positive])}"
      state = make_state()

      Helpers.put_register_with_clipboard_override(
        state,
        sentinel,
        :delete,
        :charwise,
        :unnamedplus
      )

      assert_receive {:clipboard_written, ^sentinel}, 200
      assert clipboard_contents(agent) == sentinel
    end

    test "named register also syncs to clipboard", %{clipboard: agent} do
      sentinel = "named-sync-#{System.unique_integer([:positive])}"

      state = %{
        make_state()
        | workspace:
            SessionState.set_editing(
              make_state().workspace,
              MingaEditor.VimState.set_registers(
                make_state().workspace.editing,
                MingaEditor.State.Registers.set_active(make_state().workspace.editing.reg, "a")
              )
            )
      }

      Helpers.put_register_with_clipboard_override(
        state,
        sentinel,
        :yank,
        :charwise,
        :unnamedplus
      )

      assert_receive {:clipboard_written, ^sentinel}, 200
      assert clipboard_contents(agent) == sentinel
    end

    test "named append synchronizes the accumulated unnamed register", %{clipboard: agent} do
      state =
        make_state()
        |> Helpers.put_in_register("a", "界first\n", :linewise)
        |> MingaEditor.Editing.set_active_register("A")
        |> Helpers.put_register_with_clipboard_override("β", :yank, :charwise, :unnamedplus)

      assert_receive {:clipboard_written, "界first\nβ\n"}, 200
      assert clipboard_contents(agent) == "界first\nβ\n"
      assert {"界first\nβ\n", :linewise, _} = Helpers.get_register(state, :unnamedplus)
    end

    test "black hole register does not sync to clipboard", %{clipboard: agent} do
      sentinel = "blackhole-guard-#{System.unique_integer([:positive])}"
      Agent.update(agent, fn _ -> sentinel end)

      state = %{
        make_state()
        | workspace:
            SessionState.set_editing(
              make_state().workspace,
              MingaEditor.VimState.set_registers(
                make_state().workspace.editing,
                MingaEditor.State.Registers.set_active(make_state().workspace.editing.reg, "_")
              )
            )
      }

      Helpers.put_register_with_clipboard_override(
        state,
        "should not appear",
        :yank,
        :charwise,
        :unnamedplus
      )

      # Async write should NOT have been triggered for the black hole register
      refute_receive {:clipboard_written, _}, 50
      assert clipboard_contents(agent) == sentinel
    end

    test "explicit + register still works", %{clipboard: agent} do
      sentinel = "explicit-clip-#{System.unique_integer([:positive])}"

      state = %{
        make_state()
        | workspace:
            SessionState.set_editing(
              make_state().workspace,
              MingaEditor.VimState.set_registers(
                make_state().workspace.editing,
                MingaEditor.State.Registers.set_active(make_state().workspace.editing.reg, "+")
              )
            )
      }

      Helpers.put_register_with_clipboard_override(
        state,
        sentinel,
        :yank,
        :charwise,
        :unnamedplus
      )

      assert_receive {:clipboard_written, ^sentinel}, 200
      assert clipboard_contents(agent) == sentinel
    end
  end

  describe "put_register with clipboard: :none" do
    test "yy does not sync to system clipboard", %{clipboard: agent} do
      sentinel = "none-guard-#{System.unique_integer([:positive])}"
      Agent.update(agent, fn _ -> sentinel end)
      state = make_state()

      Helpers.put_register_with_clipboard_override(
        state,
        "should not sync",
        :yank,
        :charwise,
        :none
      )

      refute_receive {:clipboard_written, _}, 50
      assert clipboard_contents(agent) == sentinel
    end

    test "explicit + register still works even with clipboard: :none", %{clipboard: agent} do
      sentinel = "none-explicit-#{System.unique_integer([:positive])}"

      state = %{
        make_state()
        | workspace:
            SessionState.set_editing(
              make_state().workspace,
              MingaEditor.VimState.set_registers(
                make_state().workspace.editing,
                MingaEditor.State.Registers.set_active(make_state().workspace.editing.reg, "+")
              )
            )
      }

      Helpers.put_register_with_clipboard_override(state, sentinel, :yank, :charwise, :none)

      assert_receive {:clipboard_written, ^sentinel}, 200
      assert clipboard_contents(agent) == sentinel
    end
  end

  describe "get_register with clipboard: :unnamedplus" do
    test "paste from unnamed register prefers system clipboard when content differs", %{
      clipboard: agent
    } do
      state = make_state()
      internal = "internal-#{System.unique_integer([:positive])}"
      external = "external-#{System.unique_integer([:positive])}"
      test_pid = self()

      stub(Minga.Clipboard.Mock, :write, fn text ->
        Agent.update(agent, fn _ -> text end)
        send(test_pid, {:clipboard_written, text, self()})
        :ok
      end)

      # Put something in the unnamed register
      state =
        Helpers.put_register_with_clipboard_override(
          state,
          internal,
          :yank,
          :charwise,
          :unnamedplus
        )

      # Wait for the async clipboard write to complete before simulating
      # an external copy, otherwise the Task overwrites our external value.
      assert_receive {:clipboard_written, ^internal, worker}
      wait_for_settlement(worker)

      # Simulate external copy by writing directly to the in-memory clipboard
      Agent.update(agent, fn _ -> external end)

      {text, _type, _state} = Helpers.get_register(state, :unnamedplus)
      assert text == external
    end

    test "paste from unnamed register uses internal when clipboard matches" do
      sentinel = "same-#{System.unique_integer([:positive])}"
      state = make_state()

      state =
        Helpers.put_register_with_clipboard_override(
          state,
          sentinel,
          :yank,
          :charwise,
          :unnamedplus
        )

      # The internal register is used whether the system write is pending or settled.
      {text, _type, _state} = Helpers.get_register(state, :unnamedplus)
      assert text == sentinel
    end

    test "paste from named register ignores clipboard", %{clipboard: agent} do
      Agent.update(agent, fn _ -> "clipboard-noise-#{System.unique_integer([:positive])}" end)
      state = make_state()
      sentinel = "reg-a-#{System.unique_integer([:positive])}"
      state = Helpers.put_in_register(state, "a", sentinel)

      state = %{
        state
        | workspace:
            SessionState.set_editing(
              state.workspace,
              MingaEditor.VimState.set_registers(
                state.workspace.editing,
                MingaEditor.State.Registers.set_active(state.workspace.editing.reg, "a")
              )
            )
      }

      {text, _type, _state} = Helpers.get_register(state, :unnamedplus)
      assert text == sentinel
    end
  end

  describe "clipboard option" do
    test "compile-time default is :unnamedplus" do
      assert Options.default(:clipboard) == :unnamedplus
    end

    test "rejects invalid values" do
      assert {:error, _} = Options.set(:clipboard, :invalid)
    end
  end
end
