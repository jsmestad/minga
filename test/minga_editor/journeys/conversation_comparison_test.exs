defmodule MingaEditor.Journeys.ConversationComparisonTest do
  use Minga.Test.EditorCase, async: true

  alias Minga.Buffer
  alias Minga.Editing.Scroll
  alias MingaEditor.Agent.PromptBuffer
  alias MingaEditor.Agent.UIState
  alias MingaEditor.Agent.UIState.{Panel, TranscriptProjection}
  alias MingaEditor.Commands.Agent
  alias MingaEditor.LayoutPreset
  alias MingaEditor.Session.State, as: SessionState
  alias MingaEditor.State.{Conversation, Conversations, Windows}
  alias Minga.Test.TranscriptFixture
  alias MingaEditor.UI.Picker.{Context, RemoteFileConflictSource}
  alias MingaEditor.WindowFocus

  setup do: %{dir: Minga.Test.TempDir.create!()}

  test "remote Show diff uses the captured unsaved text, preserves focus on close, and leaves conflict decisions alone",
       %{dir: dir} do
    path = Path.join(dir, "remote.txt")
    File.write!(path, "unchanged disk")
    ctx = start_editor("unchanged disk", file_path: path, input_only: true)
    local = text("local")
    remote = text("remote")
    assert :ok = Buffer.insert_text(ctx.buffer, local)
    captured = Buffer.content(ctx.buffer)
    from = editor_state(ctx)
    author = Buffer.author_at(ctx.buffer, {1, 0})
    cursor = Buffer.cursor(ctx.buffer)
    proposal = %{buffer: ctx.buffer, path: path, local_content: captured, content: remote}

    row =
      from
      |> Context.from_editor_state(proposal)
      |> RemoteFileConflictSource.candidates()
      |> Enum.find(&(&1.label == "Show diff"))

    :sys.replace_state(ctx.editor, &RemoteFileConflictSource.on_select(row, &1))
    comparison = active_window_buffer(ctx)
    assert comparison != ctx.buffer
    assert Buffer.read_only?(comparison)
    assert Buffer.content(comparison) =~ "-local line 90"
    assert Buffer.content(comparison) =~ "+remote line 90"
    assert Buffer.content(ctx.buffer) == captured
    assert Buffer.dirty?(ctx.buffer)
    assert Buffer.author_at(ctx.buffer, {1, 0}) == author
    assert File.read!(path) == "unchanged disk"

    send_keys_sync(ctx, "q")
    assert editor_state(ctx).workspace.windows.active == from.workspace.windows.active
    assert Buffer.cursor(ctx.buffer) == cursor
  end

  test "the proposal command reads the focused conversation's transcript, not a newer cached task",
       %{dir: dir} do
    path = Path.join(dir, "existing.txt")
    original = text("original")
    File.write!(path, original)
    ctx = start_editor(original, file_path: path, input_only: true)

    :sys.replace_state(ctx.editor, fn state ->
      alpha = Conversation.new("alpha", proposal_ui(path, text("alpha")))
      newer = Conversation.new("beta", proposal_ui(path, text("beta")))

      state =
        state
        |> Conversations.open(alpha)
        |> Conversations.open(newer)
        |> Conversations.remember("alpha")
        |> LayoutPreset.apply(:agent_right, "alpha")

      # Deliberately leave the last projected panel out of sync with the window.
      state = %{state | workspace: SessionState.set_agent_ui(state.workspace, newer.ui)}

      {chat, _} = Windows.find_conversation(state.workspace.windows, "alpha")
      WindowFocus.focus(state, chat)
    end)

    :sys.replace_state(ctx.editor, &Agent.scope_apply_code_block/1)
    comparison = active_window_buffer(ctx)
    assert Buffer.read_only?(comparison)
    assert Buffer.content(comparison) =~ "+alpha line 90"
    refute Buffer.content(comparison) =~ "beta line"
    assert File.read!(path) == original
    assert Buffer.content(ctx.buffer) == original
    refute Buffer.dirty?(ctx.buffer)

    send_keys_sync(ctx, "q")
    assert Conversations.focused_id(editor_state(ctx)) == "alpha"

    :sys.replace_state(ctx.editor, fn state ->
      state |> Conversations.close("alpha") |> Agent.scope_apply_code_block()
    end)

    refute active_window_buffer(ctx) == comparison
    assert File.read!(path) == original
  end

  test "a leader replaces an unfinished Agent chord even when canceled", %{dir: dir} do
    path = Path.join(dir, "proposal.txt")
    contents = "from the selected proposal"
    ctx = start_editor("source", input_only: true)

    :sys.replace_state(ctx.editor, fn state ->
      conversation = Conversation.new("proposal", proposal_ui(path, contents))

      state
      |> Conversations.open(conversation)
      |> Conversations.open_in_split(conversation.id)
    end)

    typed = send_keys_sync(ctx, "g<SPC><Esc>ax")
    refute File.exists?(path)
    assert editor_mode(ctx) == :insert
    assert PromptBuffer.input_text(typed.workspace.agent_ui) == "x"

    # Complete the leader instead of canceling it. Stop has no turn to stop here.
    send_keys_sync(ctx, "<Esc><Esc>g<SPC>asa")
    refute File.exists?(path)
    assert editor_mode(ctx) == :insert

    send_keys_sync(ctx, "<Esc><Esc>ga")
    assert File.read!(path) == contents
  end

  defp text(label), do: Enum.map_join(1..90, "\n", &"#{label} line #{&1}")

  defp proposal_ui(path, content) do
    transcript =
      TranscriptFixture.projection([{:assistant, "`#{path}`\n```text\n#{content}\n```"}])

    row =
      Enum.find(0..(TranscriptProjection.line_count(transcript) - 1), fn row ->
        match?({_, _, _, :code}, TranscriptProjection.line_at(transcript, row))
      end)

    panel =
      Panel.new()
      |> Panel.install_transcript(transcript, :keep)
      |> Panel.set_scroll(Scroll.new(row))

    UIState.replace_panel(UIState.new(), panel)
  end
end
