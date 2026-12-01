defmodule MingaEditor.UI.Picker.SidebarSourceTest do
  use Minga.Test.EditorCase, async: true

  alias Minga.Extension.CodeLease
  alias Minga.Extension.InvocationContext
  alias MingaEditor.Extension.Sidebar
  alias MingaEditor.Extension.Sidebar.Entry
  alias MingaEditor.State.Picker.ActivationOffer
  alias MingaEditor.UI.Picker
  alias MingaEditor.UI.Picker.Item

  @id "test_outline"
  @label "Extension Outline"
  @git_id Entry.git_status_id()

  setup do
    ctx = start_editor("original file")
    source = {:extension, ctx.sidebar_registry}
    :ok = CodeLease.activate_source(source, [__MODULE__])

    on_exit(fn ->
      {:ok, token} = CodeLease.quiesce_source(source)
      CodeLease.complete_unload(token)
    end)

    assert :ok =
             Sidebar.register(ctx.sidebar_registry, source, %{
               id: @id,
               display_name: @label,
               description: "Symbols from the enabled extension",
               action_handler: {__MODULE__, :sidebar_action, [ctx.sidebar_registry, self()]}
             })

    %{ctx: ctx, source: source}
  end

  test "opens a hidden action-only sidebar by key and closes it through the Open menu", %{
    ctx: ctx,
    source: source
  } do
    assert %{visible?: false} = Sidebar.get(ctx.sidebar_registry, @id)

    send_keys_sync(ctx, "<SPC>osunmatched")

    assert %Picker{
             title: "Sidebars",
             empty: %{why: "Try another sidebar name or clear the search."}
           } =
             picker_state(ctx)

    send_keys_sync(ctx, "<Esc><SPC>osoutline")

    assert %Item{
             id: {^source, @id},
             label: @label,
             description: "Symbols from the enabled extension",
             annotation: nil,
             active: false
           } = Picker.selected_item(picker_state(ctx))

    send_keys_sync(ctx, "<CR>")
    assert_receive {:sidebar_action, ^source, "activate"}
    assert %{id: @id} = Sidebar.active_left(ctx.sidebar_registry)
    refute picker_open?(ctx)

    send_gui_action(ctx, {:execute_command, "which_key_open"})
    send_gui_action(ctx, {:which_key_press, "SPC", ?o, 0})
    send_gui_action(ctx, {:which_key_press, "SPC o", ?s, 0})

    {generation, activation_id, item} = offered_outline(ctx, source)
    assert %Item{annotation: nil, active: true} = item
    send_gui_action(ctx, {:picker_item_activate, generation, activation_id})

    assert_receive {:sidebar_action, ^source, "toggle"}
    assert %{visible?: false} = Sidebar.get(ctx.sidebar_registry, @id)
    refute picker_open?(ctx)
    assert buffer_content(ctx) == "original file"
  end

  test "the leader reopens the picker from a focused generic sidebar", %{ctx: ctx, source: source} do
    send_keys_sync(ctx, "<SPC>osoutline<CR>")
    assert_receive {:sidebar_action, ^source, "activate"}
    assert %{id: @id, focused?: true} = Sidebar.active_left(ctx.sidebar_registry)

    send_keys_sync(ctx, "j")
    assert_receive {:sidebar_key, ?j}

    send_keys_sync(ctx, "<SPC>osoutline")
    assert %Item{active: true} = Picker.selected_item(picker_state(ctx))
    assert %{id: @id, focused?: true} = Sidebar.active_left(ctx.sidebar_registry)
    refute_received {:sidebar_key, _}

    send_keys_sync(ctx, "<CR>")
    assert_receive {:sidebar_action, ^source, "toggle"}
    assert Sidebar.active_left(ctx.sidebar_registry) == nil
    assert buffer_content(ctx) == "original file"
  end

  test "selecting active Git Status closes it after Ctrl-G returns focus to the editor", %{
    ctx: ctx,
    source: source
  } do
    assert :ok = Sidebar.register_git_status(ctx.sidebar_registry, source)
    send_keys_sync(ctx, "<SPC>osGit Status<CR>")
    send_key_sync(ctx, ?\a)
    assert %{id: @git_id, focused?: false} = Sidebar.active_left(ctx.sidebar_registry)

    send_gui_action(ctx, {:sidebar_action, @git_id, @git_id, "toggle"})
    assert %{id: @git_id, focused?: true} = Sidebar.active_left(ctx.sidebar_registry)
    send_key_sync(ctx, ?\a)

    send_keys_sync(ctx, "<SPC>osGit Status")

    assert %Item{id: {^source, @git_id}, active: true, annotation: nil} =
             Picker.selected_item(picker_state(ctx))

    send_keys_sync(ctx, "<CR>")
    assert %{visible?: false} = Sidebar.get(ctx.sidebar_registry, @git_id)
    assert buffer_content(ctx) == "original file"
  end

  test "a registered sidebar without a handler is discoverable but cannot run an action", %{
    ctx: ctx,
    source: source
  } do
    assert :ok =
             Sidebar.register(ctx.sidebar_registry, source, %{
               id: "read_only",
               display_name: "Read-only sidebar"
             })

    send_keys_sync(ctx, "<SPC>osRead-only")

    assert %Item{id: {^source, "read_only"}, annotation: "No action handler"} =
             Picker.selected_item(picker_state(ctx))

    send_keys_sync(ctx, "<CR>")
    assert notice_message(ctx) == "Sidebar Read-only sidebar has no action handler"
    assert %{visible?: false} = Sidebar.get(ctx.sidebar_registry, "read_only")
  end

  test "uses the active registry entry at selection rather than the displayed current marker", %{
    ctx: ctx,
    source: source
  } do
    send_keys_sync(ctx, "<SPC>osoutline")
    assert %Item{active: false, annotation: nil} = Picker.selected_item(picker_state(ctx))

    assert :ok = Sidebar.set_visible(ctx.sidebar_registry, source, @id, true)
    send_keys_sync(ctx, "<CR>")

    assert_receive {:sidebar_action, ^source, "toggle"}
    assert %{visible?: false} = Sidebar.get(ctx.sidebar_registry, @id)
  end

  for change <- [:unregistered, :replaced, :quiescing] do
    test "a #{change} sidebar selection reports unavailability without dispatching", %{
      ctx: ctx,
      source: source
    } do
      send_keys_sync(ctx, "<SPC>os")
      {generation, activation_id, _item} = offered_outline(ctx, source)

      case unquote(change) do
        :quiescing ->
          assert {:ok, _token} = CodeLease.quiesce_source(source)
          assert %{source: ^source} = Sidebar.get(ctx.sidebar_registry, @id)

        :unregistered ->
          assert :ok = Sidebar.unregister(ctx.sidebar_registry, source, @id)

        :replaced ->
          assert :ok = Sidebar.unregister(ctx.sidebar_registry, source, @id)

          assert :ok =
                   Sidebar.register(ctx.sidebar_registry, :config, %{
                     id: @id,
                     display_name: "Replacement Outline",
                     action_handler: {__MODULE__, :sidebar_action, [ctx.sidebar_registry, self()]}
                   })
      end

      send_gui_action(ctx, {:picker_item_activate, generation, activation_id})

      assert notice_message(ctx) == "Sidebar Extension Outline is no longer available"
      refute_received {:sidebar_action, _source, _action}
      refute picker_open?(ctx)
    end
  end

  defp offered_outline(ctx, source) do
    offer = modal_picker!(ctx).picker_ui.activation_offer

    {activation_id, _index, item} =
      offer
      |> ActivationOffer.offered_items()
      |> Enum.find(fn {_activation_id, _index, item} -> item.id == {source, @id} end)

    {offer.generation, activation_id, item}
  end

  @doc false
  @spec sidebar_action(MingaEditor.State.t(), String.t(), map(), Sidebar.table(), pid()) ::
          MingaEditor.State.t()
  def sidebar_action(state, action, %{sidebar_id: @id, kind: "generic"}, registry, test_pid)
      when action in ["activate", "toggle"] do
    {:ok, source} = InvocationContext.current_source()
    :ok = Sidebar.set_visible(registry, source, @id, action == "activate")
    :ok = Sidebar.set_focused(registry, source, @id, action == "activate")
    send(test_pid, {:sidebar_action, source, action})
    state
  end

  def sidebar_action(state, "key", %{codepoint: codepoint}, _registry, test_pid) do
    send(test_pid, {:sidebar_key, codepoint})
    state
  end
end
