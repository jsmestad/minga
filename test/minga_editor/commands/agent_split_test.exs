defmodule MingaEditor.Commands.AgentSplitTest do
  use Minga.Test.EditorCase, async: true

  alias Minga.Buffer
  alias MingaEditor.State.Conversations
  alias MingaEditor.State.Windows
  alias MingaEditor.Window
  alias MingaEditor.WindowTree

  @moduletag :tmp_dir

  test "q returns to the launching pane and cursor without stopping the conversation", ctx do
    editor = editor_with_siblings(ctx)
    launch = active_window(editor)
    send_keys_sync(editor, "2G")

    send_keys_sync(editor, "<SPC>av")
    {id, session} = attached_conversation(editor)
    assert %Window{content: {:agent_chat, ^id}, launched_from: launcher} = active_window(editor)
    assert launcher == launch.id

    send_keys_sync(editor, "<Esc><Esc>q")
    assert active_window(editor).id == launch.id
    assert Buffer.cursor(elem(launch.content, 1)) == {1, 0}
    assert Enum.sort(ordinary_paths(editor)) == Enum.sort([ctx.src, ctx.sibling])

    send_keys_sync(editor, "<SPC>av")
    assert %Window{content: {:agent_chat, ^id}} = active_window(editor)
    assert Conversations.session(editor_state(editor)) == session
  end

  test "a buffered source selection preserves the dirty buffer, its cursor and sibling", ctx do
    saved = File.read!(ctx.src)
    editor = editor_with_siblings(ctx, "2GA dirty<Esc>")

    source_window =
      Enum.find(ordered_windows(editor), fn
        %Window{content: {:buffer, buffer}} -> Buffer.file_path(buffer) == ctx.src
        _ -> false
      end)

    send_keys_sync(editor, "<SPC>av")
    {id, session} = attached_conversation(editor)
    {:buffer, source} = source_window.content
    source_cursor = Buffer.cursor(source)

    assert {:ok, source_state} =
             MingaEditor.Handlers.BufferRegistry.open_from_conversation(
               editor_state(editor),
               source
             )

    assert Windows.active_struct(source_state.workspace.windows).id == source_window.id
    assert Buffer.cursor(source) == source_cursor
    assert Buffer.content(source) =~ "dirty"
    assert File.read!(ctx.src) == saved

    assert Enum.any?(ordered_windows(source_state), fn
             %Window{content: {:buffer, buffer}} -> Buffer.file_path(buffer) == ctx.sibling
             _ -> false
           end)

    reopened = MingaEditor.Commands.Agent.toggle_agent_split(source_state)
    assert Conversations.focused_id(reopened) == id
    assert Conversations.session(reopened) == session

    provenance =
      MingaEditor.Commands.Agent.arm_provenance_jump(reopened, "source-edit", {ctx.src, 2})

    returned = MingaEditor.Commands.Agent.scope_provenance_return(provenance)
    assert Windows.active_struct(returned.workspace.windows).id == source_window.id
    assert Buffer.cursor(source) == {2, 0}
    assert Buffer.content(source) =~ "dirty"
    assert File.read!(ctx.src) == saved
    assert Windows.find_conversation(returned.workspace.windows, id)

    assert MingaEditor.Commands.Agent.toggle_agent_split(returned)
           |> Conversations.focused_id() == id
  end

  test "closing a conversation whose launcher is gone falls back to the first ordinary leaf, then Home",
       ctx do
    editor = editor_with_siblings(ctx)
    launcher = active_window(editor).id
    send_keys_sync(editor, "<SPC>av")
    {id, session} = attached_conversation(editor)
    state = editor_state(editor)

    {:ok, remaining} = Windows.remove_window(state.workspace.windows, launcher)
    first = Windows.first_ordinary(remaining)
    workspace = MingaEditor.Session.State.set_windows(state.workspace, remaining)
    closed = MingaEditor.Commands.Agent.return_to_editor(%{state | workspace: workspace})
    assert closed.workspace.windows.active == first
    assert Conversations.session(closed) == session

    {:ok, only_conversation} = Windows.remove_window(remaining, first)
    workspace = MingaEditor.Session.State.set_windows(state.workspace, only_conversation)
    home = MingaEditor.Commands.Agent.return_to_editor(%{state | workspace: workspace})
    refute Windows.find_conversation(home.workspace.windows, id)
    assert %Window{content: {:empty, :semantic}} = Windows.active_struct(home.workspace.windows)
  end

  setup %{tmp_dir: dir} do
    src = Path.join(dir, "src.txt")
    sibling = Path.join(dir, "sibling.txt")
    File.write!(src, "first line\nsecond line\nthird line\n")
    File.write!(sibling, "sibling line\nlaunching line\n")

    options =
      start_supervised!(
        {Minga.Config.Options, name: :"split_test_options_#{System.unique_integer([:positive])}"}
      )

    Minga.Config.Options.set(options, :auto_save_delay_ms, 0)
    %{src: src, sibling: sibling, options: options}
  end

  defp editor_with_siblings(ctx, source_keys \\ "") do
    editor =
      start_editor(File.read!(ctx.src),
        file_path: ctx.src,
        options_server: ctx.options,
        agent_provider_module: Minga.Test.StubProvider,
        width: 120,
        height: 40
      )

    send_keys_sync(editor, "#{source_keys}<SPC>wv:e #{ctx.sibling}<CR>")
    assert Enum.sort(ordinary_paths(editor)) == Enum.sort([ctx.src, ctx.sibling])
    editor
  end

  defp ordinary_paths(editor) do
    for %Window{content: {:buffer, buffer}} <- ordered_windows(editor),
        do: Buffer.file_path(buffer)
  end

  defp ordered_windows(%{workspace: %{windows: windows}}) do
    Enum.map(WindowTree.leaves(windows.tree), &Map.fetch!(windows.map, &1))
  end

  defp ordered_windows(editor), do: ordered_windows(editor_state(editor))
  defp active_window(editor), do: Windows.active_struct(editor_state(editor).workspace.windows)

  defp attached_conversation(editor) do
    state = wait_until(editor, &is_pid(Conversations.session(&1)), max_attempts: 100)
    session = Conversations.session(state)
    id = Conversations.focused_id(state)
    assert MingaAgent.Session.session_id(session) == id
    on_exit(fn -> MingaAgent.SessionManager.stop_session(id) end)
    {id, session}
  end
end
