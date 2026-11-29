defmodule Minga.Keymap.Scope.UserOverrideTest do
  @moduledoc "Tests for user-defined scope overrides via Keymap.Active."
  use ExUnit.Case, async: true

  alias Minga.Keymap.Active, as: KeymapActive
  alias Minga.Keymap.Scope

  setup do
    keymap_server = start_supervised!({KeymapActive, name: nil})
    previous_keymap_server = Process.put(:minga_config_keymap, keymap_server)

    on_exit(fn ->
      if is_nil(previous_keymap_server) do
        Process.delete(:minga_config_keymap)
      else
        Process.put(:minga_config_keymap, previous_keymap_server)
      end
    end)

    :ok
  end

  @spec test_keymap_server() :: GenServer.server()
  defp test_keymap_server, do: Process.get(:minga_config_keymap, KeymapActive)

  describe "scope overrides take priority over scope defaults" do
    test "user override for agent scope normal mode wins" do
      # y is :agent_copy_code_block by default
      assert {:command, :agent_copy_code_block} =
               Scope.resolve_key(:agent, :normal, {?y, 0}, keymap_server: test_keymap_server())

      # Override it
      KeymapActive.bind(
        test_keymap_server(),
        {:agent, :normal},
        "y",
        :my_custom_yank,
        "Custom yank"
      )

      # Now the override takes priority
      assert {:command, :my_custom_yank} =
               Scope.resolve_key(:agent, :normal, {?y, 0}, keymap_server: test_keymap_server())
    end

    test "user override for the picker scope works" do
      assert :not_found =
               Scope.resolve_key(:picker, :insert, {?n, 0x02},
                 keymap_server: test_keymap_server()
               )

      KeymapActive.bind(test_keymap_server(), {:picker, :insert}, "C-n", :picker_next, "Next")

      assert {:command, :picker_next} =
               Scope.resolve_key(:picker, :insert, {?n, 0x02},
                 keymap_server: test_keymap_server()
               )
    end

    test "user override for file_tree scope works" do
      # q is :tree_close by default
      assert {:command, :tree_close} =
               Scope.resolve_key(:file_tree, :normal, {?q, 0},
                 keymap_server: test_keymap_server()
               )

      KeymapActive.bind(
        test_keymap_server(),
        {:file_tree, :normal},
        "q",
        :custom_close,
        "Custom close"
      )

      assert {:command, :custom_close} =
               Scope.resolve_key(:file_tree, :normal, {?q, 0},
                 keymap_server: test_keymap_server()
               )
    end

    test "non-overridden keys still work from scope defaults" do
      KeymapActive.bind(test_keymap_server(), {:agent, :normal}, "y", :my_yank, "My yank")

      # q should still be agent_close from the default scope keymap
      assert {:command, :agent_close} =
               Scope.resolve_key(:agent, :normal, {?q, 0}, keymap_server: test_keymap_server())
    end

    test "user can add new keys to a scope" do
      # tilde is not bound in agent scope by default
      assert :not_found =
               Scope.resolve_key(:agent, :normal, {?~, 0}, keymap_server: test_keymap_server())

      KeymapActive.bind(
        test_keymap_server(),
        {:agent, :normal},
        "~",
        :toggle_debug,
        "Toggle debug"
      )

      assert {:command, :toggle_debug} =
               Scope.resolve_key(:agent, :normal, {?~, 0}, keymap_server: test_keymap_server())
    end
  end

  describe "single_key_bindings/3" do
    @ctrl 0x02
    @arrow_down 57_353
    @arrow_down_mac 0xF701

    defp picker_keys(command) do
      for {key, ^command} <-
            Scope.single_key_bindings(:picker, :insert, keymap_server: test_keymap_server()),
          do: key
    end

    test "lists the default single keys of a command" do
      assert picker_keys(:picker_next) ==
               Enum.sort([{?j, @ctrl}, {@arrow_down, 0}, {@arrow_down_mac, 0}])

      assert {?k, @ctrl} in picker_keys(:picker_prev)
      refute {?j, 0} in picker_keys(:picker_next)
    end

    test "a user binding adds its key" do
      KeymapActive.bind(test_keymap_server(), {:picker, :insert}, "C-n", :picker_next, "Next")

      assert {?n, @ctrl} in picker_keys(:picker_next)
      assert {?j, @ctrl} in picker_keys(:picker_next)
    end

    test "a user binding that takes a default key removes it from the old command" do
      KeymapActive.bind(test_keymap_server(), {:picker, :insert}, "C-j", :picker_select, "Open")

      refute {?j, @ctrl} in picker_keys(:picker_next)
      assert {@arrow_down, 0} in picker_keys(:picker_next)
      assert {?j, @ctrl} in picker_keys(:picker_select)
    end

    test "every listed key resolves to the command" do
      KeymapActive.bind(test_keymap_server(), {:picker, :insert}, "C-j", :picker_prev, "Previous")

      bindings = Scope.single_key_bindings(:picker, :insert, keymap_server: test_keymap_server())

      for {key, command} <- bindings do
        assert {:command, ^command} =
                 Scope.resolve_key(:picker, :insert, key, keymap_server: test_keymap_server())
      end
    end

    test "an unknown scope or an unbound command has no keys" do
      context = [keymap_server: test_keymap_server()]

      assert Scope.single_key_bindings(:no_such_scope, :insert, context) == []
      assert picker_keys(:no_such_command) == []

      refute Enum.any?(Scope.single_key_bindings(:picker, :visual, context), fn {_key, command} ->
               command in [:picker_next, :picker_prev]
             end)
    end

    test "a picker with nothing to filter moves with plain j and k, which a picker that takes text types" do
      context = [keymap_server: test_keymap_server()]

      list_keys = Map.new(Scope.single_key_bindings(:picker, :normal, context))
      text_keys = Map.new(Scope.single_key_bindings(:picker, :insert, context))

      assert list_keys[{?j, 0}] == :picker_next
      assert list_keys[{?k, 0}] == :picker_prev
      refute Map.has_key?(text_keys, {?j, 0})
      refute Map.has_key?(text_keys, {?k, 0})
    end
  end

  describe ":keymap_server context routes to the requested server" do
    # Discriminating tests: bind on server A, resolve against server B, prove
    # the override is consulted. Without this, a regression that ignored the
    # context would still pass the producer-and-asserter-share-a-server tests.
    test "binding on server_a is not visible when resolving against server_b" do
      server_a = start_supervised!({KeymapActive, name: nil}, id: :server_a)
      server_b = start_supervised!({KeymapActive, name: nil}, id: :server_b)

      KeymapActive.bind(server_a, {:agent, :normal}, "~", :only_on_a, "Only A")

      assert {:command, :only_on_a} =
               Scope.resolve_key(:agent, :normal, {?~, 0}, keymap_server: server_a)

      # Server B has no override for `~`, so the agent default applies (which
      # is :not_found for tilde, per the scope defaults).
      assert :not_found =
               Scope.resolve_key(:agent, :normal, {?~, 0}, keymap_server: server_b)
    end

    test "different bindings on server_a and server_b are honored independently" do
      server_a = start_supervised!({KeymapActive, name: nil}, id: :server_a)
      server_b = start_supervised!({KeymapActive, name: nil}, id: :server_b)

      KeymapActive.bind(server_a, {:agent, :normal}, "y", :yank_a, "Yank A")
      KeymapActive.bind(server_b, {:agent, :normal}, "y", :yank_b, "Yank B")

      assert {:command, :yank_a} =
               Scope.resolve_key(:agent, :normal, {?y, 0}, keymap_server: server_a)

      assert {:command, :yank_b} =
               Scope.resolve_key(:agent, :normal, {?y, 0}, keymap_server: server_b)
    end
  end

  describe "keymap_node/3" do
    test "answers every key the way resolve_key/4 does, with a user override on top" do
      server = test_keymap_server()
      KeymapActive.bind(server, {:picker, :insert}, "C-o", :my_picker_open, "Open mine")
      # ⌃J moves to the next item by default; the override must win it.
      KeymapActive.bind(server, {:picker, :insert}, "C-j", :my_picker_next, "Next mine")

      for vim_state <- [:insert, :normal] do
        context = [keymap_server: server, picker_split: false]
        node = Scope.keymap_node(:picker, vim_state, context)

        assert map_size(node.children) > 0

        for {key, child} <- node.children do
          expected = Scope.resolve_key(:picker, vim_state, key, context)

          case expected do
            {:command, command} -> assert child.command == command
            {:prefix, prefix} -> assert child.children == prefix.children
          end
        end
      end

      insert = Scope.keymap_node(:picker, :insert, keymap_server: server, picker_split: false)
      assert %{command: :my_picker_open} = insert.children[{?o, 0x02}]
      assert %{command: :my_picker_next} = insert.children[{?j, 0x02}]

      # Every key a press resolves is in the trie: the defaults that were not overridden show through.
      assert insert.children[{?k, 0x02}].command ==
               elem(
                 Scope.resolve_key(:picker, :insert, {?k, 0x02},
                   keymap_server: server,
                   picker_split: false
                 ),
                 1
               )
    end
  end

  describe "the editor's ⌘." do
    test "stops Minga from a file in Vim Normal and in CUA, as SPC a s does" do
      for vim_state <- [:normal, :cua] do
        assert {:command, :agent_abort} == Scope.resolve_key(:editor, vim_state, {?., 0x08})
      end
    end
  end
end
