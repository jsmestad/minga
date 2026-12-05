defmodule MingaEditor.Frontend.NativeMenuUndoRedoTest do
  use Minga.Test.EditorCase, async: true, rendering: :disabled

  alias Minga.Buffer
  alias Minga.Buffer.Process, as: BufferProcess
  alias Minga.Editing.Completion
  alias Minga.Protocol.Opcodes
  alias MingaEditor.Frontend.Protocol
  alias MingaEditor.Shell.Traditional.ModalWorkflow
  alias MingaEditor.Shell.Traditional.SignatureHelpWorkflow
  alias MingaEditor.SignatureHelp
  alias MingaEditor.State.ModalOverlay.Completion, as: CompletionPayload

  test "native menu Undo and Redo use buffer history while Vim Insert remains active" do
    ctx = start_editor("")
    send_key_sync(ctx, ?i)
    send_key_sync(ctx, ?a)
    before_undo = send_key_sync(ctx, ?b)

    assert Buffer.content(ctx.buffer) == "ab"
    assert Buffer.cursor(ctx.buffer) == {0, 2}
    assert before_undo.workspace.editing.mode == :insert
    assert BufferProcess.last_undo_source(ctx.buffer) == :user

    undone = send_native_menu_command(ctx, "undo")

    assert Buffer.content(ctx.buffer) == ""
    assert Buffer.cursor(ctx.buffer) == {0, 0}
    assert undone.workspace.editing == before_undo.workspace.editing
    assert undone.interaction.editing_model == :vim
    assert undone.shell_runtime.state.modal == before_undo.shell_runtime.state.modal
    assert BufferProcess.last_undo_source(ctx.buffer) == nil
    assert BufferProcess.last_redo_source(ctx.buffer) == :user

    redone = send_native_menu_command(ctx, "redo")

    assert Buffer.content(ctx.buffer) == "ab"
    assert Buffer.cursor(ctx.buffer) == {0, 2}
    assert redone.workspace.editing == before_undo.workspace.editing
    assert redone.interaction.editing_model == :vim
    assert redone.shell_runtime.state.modal == before_undo.shell_runtime.state.modal
    assert BufferProcess.last_undo_source(ctx.buffer) == :user
    assert BufferProcess.last_redo_source(ctx.buffer) == nil

    send_key_sync(ctx, ?c)
    assert Buffer.content(ctx.buffer) == "abc"
    assert editor_mode(ctx) == :insert
  end

  test "native menu Undo and Redo use buffer history in CUA without changing editing model" do
    ctx = start_editor("", editing_model: :cua)
    assert :ok = Buffer.insert_text(ctx.buffer, "ab")
    before_undo = editor_state(ctx)

    assert Buffer.content(ctx.buffer) == "ab"
    assert Buffer.cursor(ctx.buffer) == {0, 2}
    assert before_undo.interaction.editing_model == :cua
    assert BufferProcess.last_undo_source(ctx.buffer) == :user

    undone = send_native_menu_command(ctx, "undo")

    assert Buffer.content(ctx.buffer) == ""
    assert Buffer.cursor(ctx.buffer) == {0, 0}
    assert undone.workspace.editing == before_undo.workspace.editing
    assert undone.interaction.editing_model == :cua
    assert undone.shell_runtime.state.modal == before_undo.shell_runtime.state.modal
    assert BufferProcess.last_redo_source(ctx.buffer) == :user

    redone = send_native_menu_command(ctx, "redo")

    assert Buffer.content(ctx.buffer) == "ab"
    assert Buffer.cursor(ctx.buffer) == {0, 2}
    assert redone.workspace.editing == before_undo.workspace.editing
    assert redone.interaction.editing_model == :cua
    assert redone.shell_runtime.state.modal == before_undo.shell_runtime.state.modal
    assert BufferProcess.last_undo_source(ctx.buffer) == :user
    assert BufferProcess.last_redo_source(ctx.buffer) == nil

    send_key_sync(ctx, ?c)
    assert Buffer.content(ctx.buffer) == "abc"
    assert editor_state(ctx).interaction.editing_model == :cua
  end

  test "native menu Undo and Redo preserve Vim Normal and Visual modes" do
    ctx = start_editor("")
    send_key_sync(ctx, ?i)
    send_key_sync(ctx, ?x)
    normal = send_key_sync(ctx, 27)

    assert normal.workspace.editing.mode == :normal
    assert Buffer.content(ctx.buffer) == "x"

    undone_normal = send_native_menu_command(ctx, "undo")
    assert Buffer.content(ctx.buffer) == ""
    assert undone_normal.workspace.editing == normal.workspace.editing

    redone_normal = send_native_menu_command(ctx, "redo")
    assert Buffer.content(ctx.buffer) == "x"
    assert redone_normal.workspace.editing == normal.workspace.editing

    visual = send_key_sync(ctx, ?v)
    assert visual.workspace.editing.mode == :visual

    undone_visual = send_native_menu_command(ctx, "undo")
    assert Buffer.content(ctx.buffer) == ""
    assert undone_visual.workspace.editing == visual.workspace.editing

    redone_visual = send_native_menu_command(ctx, "redo")
    assert Buffer.content(ctx.buffer) == "x"
    assert redone_visual.workspace.editing == visual.workspace.editing
  end

  test "native menu Undo and Redo leave empty history unchanged" do
    ctx = start_editor("unchanged")
    before = editor_state(ctx)
    version = Buffer.version(ctx.buffer)

    after_undo = send_native_menu_command(ctx, "undo")
    after_redo = send_native_menu_command(ctx, "redo")

    assert Buffer.content(ctx.buffer) == "unchanged"
    assert Buffer.cursor(ctx.buffer) == {0, 0}
    assert Buffer.version(ctx.buffer) == version
    assert after_undo.workspace.editing == before.workspace.editing
    assert after_redo.workspace.editing == before.workspace.editing
    assert BufferProcess.last_undo_source(ctx.buffer) == nil
    assert BufferProcess.last_redo_source(ctx.buffer) == nil
  end

  for {keys, surface} <- [
        {" bm", :output},
        {" aa", :tasks},
        {" cx", :diagnostics},
        {":w", :command_completion}
      ] do
    test "native editing commands do not target a document under #{surface}" do
      ctx = start_editor("original")
      send_keys_sync(ctx, ":vsplit<CR>A!<Esc>")
      assert buffer_content(ctx) == "original!"
      assert has_split?(ctx)

      send_keys_sync(ctx, unquote(keys))
      before = editor_state(ctx)
      assert MingaEditor.FocusOwner.derive(before).surface == unquote(surface)
      cursor = buffer_cursor(ctx)

      send_native_menu_command(ctx, "undo")
      assert buffer_content(ctx) == "original!"
      assert BufferProcess.last_undo_source(ctx.buffer) == :user

      selected = send_native_menu_command(ctx, "select_all")
      assert selected.workspace.editing == before.workspace.editing
      assert buffer_cursor(ctx) == cursor

      # Seed redo history through a real document-focused Undo, then return
      # to the same non-document owner before invoking native Redo.
      send_key_sync(ctx, 7)
      assert MingaEditor.FocusOwner.derive(editor_state(ctx)).surface == :editor
      send_native_menu_command(ctx, "undo")
      assert buffer_content(ctx) == "original"

      send_keys_sync(ctx, unquote(keys))
      assert MingaEditor.FocusOwner.derive(editor_state(ctx)).surface == unquote(surface)
      send_native_menu_command(ctx, "redo")
      assert buffer_content(ctx) == "original"
      assert BufferProcess.last_redo_source(ctx.buffer) == :user
    end
  end

  test "CUA history and selection chords cannot edit a file behind Output" do
    ctx = start_editor("original", editing_model: :cua)
    send_key_sync(ctx, ?!)
    assert buffer_content(ctx) == "!original"
    send_native_menu_command(ctx, "view_messages")
    assert MingaEditor.FocusOwner.derive(editor_state(ctx)).surface == :output

    send_key_sync(ctx, ?z, 2)
    assert buffer_content(ctx) == "!original"
    cursor = buffer_cursor(ctx)
    send_key_sync(ctx, ?a, 2)
    assert buffer_cursor(ctx) == cursor

    send_key_sync(ctx, 7)
    send_key_sync(ctx, ?z, 2)
    assert buffer_content(ctx) == "original"
    send_native_menu_command(ctx, "view_messages")
    send_key_sync(ctx, ?y, 2)
    assert buffer_content(ctx) == "original"
  end

  test "Vim redo chord cannot edit a file behind Output" do
    ctx = start_editor("original")
    send_keys_sync(ctx, "A!<Esc>u bm")
    assert buffer_content(ctx) == "original"
    assert MingaEditor.FocusOwner.derive(editor_state(ctx)).surface == :output

    send_keys_sync(ctx, "<C-r>")
    assert buffer_content(ctx) == "original"
  end

  test "native history follows a real composer, not the file in the other pane" do
    ctx =
      start_editor("original",
        agent_provider_module: Minga.Test.StubProvider,
        width: 120,
        height: 40
      )

    send_keys_sync(ctx, "A!<Esc> av")

    state =
      wait_until(ctx, &is_pid(MingaEditor.State.Conversations.session(&1)), max_attempts: 100)

    id = MingaEditor.State.Conversations.focused_id(state)
    on_exit(fn -> MingaAgent.SessionManager.stop_session(id) end)
    send_keys_sync(ctx, "draft")
    assert has_split?(ctx)
    prompt = editor_state(ctx).workspace.agent_ui.panel.prompt_buffer
    assert Buffer.content(prompt) == "draft"

    covered = send_native_menu_command(ctx, "agent_toggle_help")
    assert MingaEditor.Input.AgentHelp.active?(covered)
    assert covered.workspace.agent_ui.panel.input_focused
    send_native_menu_command(ctx, "undo")
    assert Buffer.content(prompt) == "draft"
    assert buffer_content(ctx) == "original!"

    selected = send_native_menu_command(ctx, "select_all")
    assert selected.workspace.editing == covered.workspace.editing
    send(ctx.editor, {:minga_input, {:gui_action, :cmd_cut}})

    assert MingaEditor.Editing.registers(editor_state(ctx)) ==
             MingaEditor.Editing.registers(covered)

    assert Buffer.content(prompt) == "draft"
    assert buffer_content(ctx) == "original!"

    send_key_sync(ctx, 27)
    refute MingaEditor.Input.AgentHelp.active?(editor_state(ctx))

    send_native_menu_command(ctx, "undo")
    assert Buffer.content(prompt) == ""
    assert buffer_content(ctx) == "original!"

    send_native_menu_command(ctx, "agent_toggle_help")
    send_native_menu_command(ctx, "redo")
    assert Buffer.content(prompt) == ""
    assert buffer_content(ctx) == "original!"
    send_key_sync(ctx, 27)

    send_native_menu_command(ctx, "redo")
    assert Buffer.content(prompt) == "draft"
    assert buffer_content(ctx) == "original!"

    send_keys_sync(ctx, "<Esc><Esc>")
    refute editor_state(ctx).workspace.agent_ui.panel.input_focused
    send_native_menu_command(ctx, "undo")
    assert Buffer.content(prompt) == "draft"
    assert buffer_content(ctx) == "original!"
  end

  test "native edit commands cannot target a file covered by Agent Help" do
    ctx =
      start_editor("original",
        agent_provider_module: Minga.Test.StubProvider,
        rendering: :enabled,
        width: 120,
        height: 40
      )

    send_keys_sync(ctx, "A!<Esc> av")

    state =
      wait_until(ctx, &is_pid(MingaEditor.State.Conversations.session(&1)), max_attempts: 100)

    id = MingaEditor.State.Conversations.focused_id(state)
    on_exit(fn -> MingaAgent.SessionManager.stop_session(id) end)

    {_id, file_window} =
      Enum.find(state.workspace.windows.map, fn {_id, window} ->
        window.content == {:buffer, ctx.buffer}
      end)

    send_gui_action(ctx, {:focus_window, file_window.id, file_window.accessibility_generation})
    assert active_window_id(ctx) == file_window.id

    covered = send_native_menu_command(ctx, "agent_toggle_help")
    assert MingaEditor.Input.AgentHelp.active?(covered)
    assert active_window_id(ctx) == file_window.id

    send_native_menu_command(ctx, "undo")
    assert buffer_content(ctx) == "original!"
    send_native_menu_command(ctx, "select_all")
    assert editor_mode(ctx) == covered.workspace.editing.mode

    send(ctx.editor, {:minga_input, {:gui_action, :cmd_cut}})
    after_cut = editor_state(ctx)
    assert MingaEditor.Editing.registers(after_cut) == MingaEditor.Editing.registers(covered)
    assert buffer_content(ctx) == "original!"

    send_key_sync(ctx, 27)
    refute MingaEditor.Input.AgentHelp.active?(editor_state(ctx))
    send_native_menu_command(ctx, "undo")
    assert buffer_content(ctx) == "original"

    send_native_menu_command(ctx, "agent_toggle_help")
    send_native_menu_command(ctx, "redo")
    assert buffer_content(ctx) == "original"
    send_key_sync(ctx, 27)
    send_native_menu_command(ctx, "redo")
    assert buffer_content(ctx) == "original!"
  end

  test "global Save remains available while Output owns keyboard focus" do
    path = Path.join(Minga.Test.TempDir.create!(), "document.txt")
    File.write!(path, "original")
    ctx = start_editor("original", file_path: path)
    send_keys_sync(ctx, "A!<Esc> bm")
    assert MingaEditor.FocusOwner.derive(editor_state(ctx)).surface == :output

    send_key_sync(ctx, ?s, 2)
    wait_until(ctx, fn _ -> File.read!(path) == "original!" end)
    assert MingaEditor.FocusOwner.derive(editor_state(ctx)).surface == :output
  end

  test "native history cannot edit either file when a captured Quickfix list has focus" do
    root = Minga.Test.TempDir.create!()
    first = Path.join(root, "first.txt")
    second = Path.join(root, "second.txt")
    File.write!(first, "first")
    File.write!(second, "second")
    ctx = start_editor("first", file_path: first, project_root: root)
    send_keys_sync(ctx, ":vsplit<CR>")
    assert :ok = MingaEditor.open_file(ctx.editor, second)
    buffer = active_buffer(ctx)
    refute buffer == ctx.buffer
    send_keys_sync(ctx, "A!<Esc> ff")
    await_picker_fetch(ctx)
    send_keys_sync(ctx, "<C-q>")

    wait_until(ctx, &(MingaEditor.FocusOwner.derive(&1).surface == :quickfix))
    send_native_menu_command(ctx, "undo")
    assert Buffer.content(buffer) == "second!"
    assert buffer_content(ctx) == "first"
    send_native_menu_command(ctx, "select_all")
    assert editor_mode(ctx) == :normal
  end

  test "native Cut cannot delete an inactive file line" do
    ctx = start_editor("first\nsecond")
    send_keys_sync(ctx, " bm")
    before = editor_state(ctx)
    assert MingaEditor.FocusOwner.derive(before).surface == :output
    send(ctx.editor, {:minga_input, {:gui_action, :cmd_cut}})
    after_cut = editor_state(ctx)
    assert MingaEditor.Editing.registers(after_cut) == MingaEditor.Editing.registers(before)
    assert buffer_content(ctx) == "first\nsecond"
  end

  for {label, editing_model} <- [{"Vim Insert", :vim}, {"CUA", :cua}] do
    test "native menu Undo dismisses active completion before the next Enter in #{label}" do
      ctx = start_editor("", editing_model: unquote(editing_model))

      if unquote(editing_model) == :vim do
        send_key_sync(ctx, ?i)
      end

      send_key_sync(ctx, ?a)
      install_completion(ctx, "obsolete")

      assert %Completion{} = ModalWorkflow.completion(editor_state(ctx))

      undone = send_native_menu_command(ctx, "undo")

      assert Buffer.content(ctx.buffer) == ""
      assert ModalWorkflow.completion(undone) == nil

      send_key_sync(ctx, 13)
      assert Buffer.content(ctx.buffer) == "\n"
    end
  end

  test "native menu Undo dismisses active signature help" do
    ctx = start_editor("")
    send_key_sync(ctx, ?i)
    send_key_sync(ctx, ?a)
    install_signature_help(ctx)

    assert %SignatureHelp{} = editor_state(ctx).shell_runtime.state.signature_help

    undone = send_native_menu_command(ctx, "undo")

    assert Buffer.content(ctx.buffer) == ""
    assert undone.shell_runtime.state.signature_help == nil
    assert undone.workspace.editing.mode == :insert
  end

  defp send_native_menu_command(ctx, name) do
    payload =
      <<Opcodes.gui_action(), Opcodes.gui_action_execute_command(), byte_size(name)::16,
        name::binary>>

    assert {:ok, {:gui_action, action}} = Protocol.decode_event(payload)
    send(ctx.editor, {:minga_input, {:gui_action, action}})
    editor_state(ctx)
  end

  defp install_completion(ctx, insert_text) do
    item = %{
      label: insert_text,
      insert_text: insert_text,
      filter_text: insert_text,
      kind: :text,
      detail: "",
      documentation: "",
      sort_text: insert_text,
      text_edit: nil,
      raw: nil
    }

    :sys.replace_state(ctx.editor, fn state ->
      owner = state.shell_runtime.state.tab_bar.active_id
      completion = Completion.new([item], {0, 0})
      payload = CompletionPayload.new(owner, completion: completion)
      ModalWorkflow.open(state, {:completion, payload})
    end)
  end

  defp install_signature_help(ctx) do
    signature_help =
      SignatureHelp.from_response(
        %{"signatures" => [%{"label" => "obsolete(arg)", "parameters" => []}]},
        0,
        0
      )

    :sys.replace_state(ctx.editor, &SignatureHelpWorkflow.show(&1, signature_help))
  end
end
