defmodule MingaEditor.Input.FileTreeFocusTest do
  @moduledoc """
  Focusing the file tree from a focused Agent composer must leave the composer and Insert mode, whichever path focuses the tree (#3955).
  """

  use Minga.Test.EditorCase, async: true

  alias Minga.Config.Options
  alias MingaEditor.FocusOwner
  alias MingaEditor.Layout
  alias MingaEditor.State.Windows

  @moduletag :tmp_dir

  # Open and reveal the tree directly from Insert, or walk left through
  # the source pane to a tree that is already visible.
  @entry_points [
    command_open: :unloaded,
    command_reveal: :hidden,
    window_left: :visible
  ]

  for {entry, tree} <- @entry_points do
    test "#{entry} focuses a Normal-mode tree that owns SPC f f instead of the draft", %{
      tmp_dir: dir
    } do
      ctx = open_editor(dir)
      composer_in_insert(ctx, unquote(tree))
      assert %{prompt: "unsent words"} = agent_chat(ctx)

      focus_tree(ctx, unquote(entry))

      assert editor_mode(ctx) == :normal
      assert %{surface: :file_tree} = FocusOwner.derive(editor_state(ctx))

      send_keys_sync(ctx, "<SPC>ff")

      assert picker_open?(ctx)
      assert %{input_focused?: false, prompt: "unsent words"} = agent_chat(ctx)
    end
  end

  test "clicking the composer after focusing the tree returns keys to the draft", %{
    tmp_dir: dir
  } do
    ctx = open_editor(dir)
    focus_tree(ctx, :command_open)

    click_prompt(ctx)
    send_keys_sync(ctx, "idraft")

    assert %{input_focused?: true, prompt: "draft"} = agent_chat(ctx)
    assert %{surface: :agent} = FocusOwner.derive(editor_state(ctx))
    assert %{visible?: true, focused?: false} = file_tree(ctx)
  end

  test "SPC w l returns from the tree to the chat, then SPC w h walks through source to the tree",
       %{tmp_dir: dir} do
    ctx = open_editor(dir)
    focus_tree(ctx, :command_open)
    wait_until_screen(ctx, fn -> match?(%{rows: [_ | _]}, file_tree(ctx)) end)
    assert %{focused?: true} = file_tree(ctx)

    send_keys_sync(ctx, "<SPC>wl")

    assert %{surface: :agent} = FocusOwner.derive(editor_state(ctx))
    assert %{input_focused?: true} = agent_chat(ctx)
    assert %{visible?: true, focused?: false} = file_tree(ctx)

    send_keys_sync(ctx, "<SPC>wh")

    assert %{surface: :editor} = FocusOwner.derive(editor_state(ctx))
    assert %{input_focused?: false} = agent_chat(ctx)

    send_keys_sync(ctx, "<SPC>wh")

    assert %{surface: :file_tree} = FocusOwner.derive(editor_state(ctx))
    assert %{input_focused?: false} = agent_chat(ctx)
    assert %{focused?: true} = file_tree(ctx)
  end

  defp open_editor(dir) do
    path = Path.join(dir, "focus.txt")
    File.write!(path, "focus")
    options = start_supervised!(Supervisor.child_spec({Options, name: nil}, id: make_ref()))

    ctx =
      start_editor("focus",
        file_path: path,
        project_root: dir,
        shell: :traditional,
        options_server: options,
        agent_provider_module: Minga.Test.StubProvider
      )

    send_keys_sync(ctx, "<SPC>av")

    wait_until(ctx, fn state ->
      match?(%{request: {:ready, _, _}}, state.workspace.agent_ui.draft_save)
    end)

    ctx
  end

  defp composer_in_insert(ctx, :unloaded), do: enter_draft(ctx)

  defp composer_in_insert(ctx, :hidden) do
    send_gui_action(ctx, {:execute_command, "toggle_file_tree"})
    send_gui_action(ctx, {:execute_command, "toggle_file_tree"})
    click_prompt(ctx)
    enter_draft(ctx)
  end

  defp composer_in_insert(ctx, :visible) do
    send_gui_action(ctx, {:execute_command, "toggle_file_tree"})
    click_prompt(ctx)
    enter_draft(ctx)
  end

  defp enter_draft(ctx) do
    unless editor_mode(ctx) == :insert, do: send_keys_sync(ctx, "i")
    send_keys_sync(ctx, "unsent words")
    assert editor_mode(ctx) == :insert
    assert %{input_focused?: true} = agent_chat(ctx)
  end

  defp focus_tree(ctx, command) when command in [:command_open, :command_reveal],
    do: send_gui_action(ctx, {:execute_command, "toggle_file_tree"})

  defp focus_tree(ctx, :window_left) do
    send_gui_action(ctx, {:execute_command, "window_left"})
    assert %{surface: :editor} = FocusOwner.derive(editor_state(ctx))
    send_gui_action(ctx, {:execute_command, "window_left"})
  end

  # Clicks the last row of the Agent chat window, which is the composer.
  defp click_prompt(ctx) do
    state = editor_state(ctx)
    id = state.last_conversation
    {window_id, _window} = Windows.find_conversation(state.workspace.windows, id)
    %{total: {row, col, width, height}} = Map.fetch!(Layout.get(state).window_layouts, window_id)

    send_mouse(
      ctx,
      row + height - 1,
      col + div(width, 2),
      :left
    )
  end
end
