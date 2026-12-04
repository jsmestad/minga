defmodule MingaEditor.Commands.AgentSplitToggleTest do
  use Minga.Test.EditorCase, async: true

  alias MingaEditor.Agent.PromptBuffer
  alias MingaEditor.Commands.Agent, as: AgentCommands
  alias MingaEditor.Handlers.GuiActionHandler
  alias MingaEditor.Input.Hover
  alias MingaEditor.Shell.Traditional.{HoverPopupWorkflow, NoticeWorkflow}
  alias MingaEditor.State.Conversations
  alias MingaEditor.HoverPopup
  alias MingaEditor.State.Windows
  alias MingaEditor.Window
  alias MingaEditor.WindowTree

  test "cold toggle focuses the composer; later input and q go to the right pane" do
    editor = open_editor()
    source = editor_state(editor).workspace.buffers.active

    send_keys_sync(editor, "<SPC>av")
    {id, session} = attached_conversation(editor)
    assert editor_mode(editor) == :insert
    send_keys_sync(editor, "unsent text<Esc><Esc>q")

    state = editor_state(editor)
    assert %Window{content: {:buffer, ^source}} = Windows.active_struct(state.workspace.windows)
    refute Windows.find_conversation(state.workspace.windows, id)
    assert buffer_content(editor) == "source text\nsecond line\n"

    send_keys_sync(editor, "<SPC>av")
    reopened = editor_state(editor)
    assert Conversations.focused_id(reopened) == id
    assert Conversations.session(reopened) == session
    assert PromptBuffer.prompt_text(reopened.workspace.agent_ui) == "unsent text"
  end

  test "pointer Close returns from a focused sibling to the chat launcher and its cursor" do
    editor = open_editor(rendering: :enabled)
    split = send_keys_sync(editor, "j02l:vsplit<CR>")
    launcher = split.workspace.windows.active
    [sibling] = WindowTree.leaves(split.workspace.windows.tree) -- [launcher]

    send_keys_sync(editor, "gg04l<SPC>av")
    {id, session} = attached_conversation(editor)
    send_keys_sync(editor, "private draft")

    windows = editor_state(editor).workspace.windows

    send_gui_action(
      editor,
      {:focus_window, sibling, windows.map[sibling].accessibility_generation}
    )

    assert active_window_id(editor) == sibling
    assert buffer_cursor(editor) == {1, 2}

    send_gui_action(editor, {:execute_command, "agent_close"})
    closed = editor_state(editor)
    assert active_window_id(editor) == launcher
    assert buffer_cursor(editor) == {0, 4}
    assert closed.workspace.windows.map[sibling].cursor == {1, 2}
    refute Windows.find_conversation(closed.workspace.windows, id)

    reopened = send_keys_sync(editor, "<SPC>av")
    assert Conversations.focused_id(reopened) == id
    assert Conversations.session(reopened) == session
    assert PromptBuffer.prompt_text(reopened.workspace.agent_ui) == "private draft"
  end

  test "new task opens a second conversation without taking the first draft" do
    editor = open_editor()
    send_keys_sync(editor, "<SPC>av")
    {alpha, alpha_session} = attached_conversation(editor)
    send_keys_sync(editor, "draft for alpha<Esc><Esc>q<SPC>anBeta goal<CR>")

    {beta, beta_session} = attached_conversation(editor)
    refute beta == alpha

    send_keys_sync(editor, "idraft for beta<Esc><Esc>q")
    state = editor_state(editor)
    reopened_alpha = AgentCommands.open_session(state, alpha)
    assert Conversations.focused_id(reopened_alpha) == alpha
    assert Conversations.session(reopened_alpha) == alpha_session
    assert PromptBuffer.prompt_text(reopened_alpha.workspace.agent_ui) == "draft for alpha"

    reopened_beta = AgentCommands.open_session(reopened_alpha, beta)
    assert Conversations.focused_id(reopened_beta) == beta
    assert Conversations.session(reopened_beta) == beta_session
    assert PromptBuffer.prompt_text(reopened_beta.workspace.agent_ui) == "draft for beta"
  end

  test "Return and click open the hover's exact session and its tool jump" do
    editor = open_editor()
    send_keys_sync(editor, "<SPC>av")
    {id, session} = attached_conversation(editor)

    send_keys_sync(editor, "<Esc><Esc>q")
    source = editor_state(editor)

    for input <- [:return, :click] do
      popup =
        "Written by Minga"
        |> HoverPopup.new(0, 3)
        |> HoverPopup.with_open_action({:open_session, id, "tc_auth"})
        |> HoverPopup.focus()

      state = HoverPopupWorkflow.show(source, popup)

      activated =
        case input do
          :return ->
            {:handled, activated} = Hover.handle_key(state, 13, 0)
            activated

          :click ->
            GuiActionHandler.dispatch(state, {:hover_open_action, popup.offer_id, :open})
        end

      assert Conversations.focused_id(activated) == id
      assert Conversations.session(activated) == session

      assert activated.workspace.agent_ui.panel.transcript.provenance_jump.target ==
               {:tool_call_id, "tc_auth"}
    end
  end

  test "a missing named session does not open the last conversation instead" do
    editor = open_editor()
    send_keys_sync(editor, "<SPC>av")
    {previous, _session} = attached_conversation(editor)
    send_keys_sync(editor, "<Esc><Esc>q")
    source = editor_state(editor).workspace.windows.active
    missing = "unknown-#{System.unique_integer([:positive])}"

    :sys.replace_state(editor.editor, &AgentCommands.open_session(&1, missing, "tc"))

    updated =
      wait_until(editor, &(NoticeWorkflow.message(&1) == "That conversation is unavailable"))

    assert updated.workspace.windows.active == source
    refute Windows.find_conversation(updated.workspace.windows, previous)
  end

  defp open_editor(opts \\ []) do
    start_editor(
      "source text\nsecond line\n",
      Keyword.merge(
        [
          agent_provider_module: Minga.Test.StubProvider,
          rendering: :disabled,
          width: 120,
          height: 40
        ],
        opts
      )
    )
  end

  defp attached_conversation(editor) do
    state = wait_until(editor, &is_pid(Conversations.session(&1)), max_attempts: 100)
    id = Conversations.focused_id(state)
    session = Conversations.session(state)
    assert MingaAgent.Session.session_id(session) == id
    on_exit(fn -> MingaAgent.SessionManager.stop_session(id) end)
    {id, session}
  end
end
