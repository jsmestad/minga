defmodule MingaEditor.Commands.StructuralNavigationTest do
  # Starts the real parser Port under its global production name, so these tests must not run concurrently.
  use ExUnit.Case, async: false

  @moduletag :heavy

  alias Minga.Buffer.Process, as: BufferProcess
  alias Minga.Parser.Manager, as: ParserManager
  alias MingaEditor
  alias MingaEditor.HighlightSync

  @moduletag timeout: 15_000
  @sync_timeout 15_000
  @alt 0x04

  setup do
    start_supervised!({Minga.Parser.Pool, name: ParserManager, parser_path: parser_path()})
    :ok
  end

  # In Normal mode ⌥h and ⌥l alias SPC c v / SPC c V (docs/design/keys.md); parent and child stay commands.
  test "nav_parent moves to parent AST node and reports the node type" do
    {editor, buffer} = start_editor("function add(a, b) {\n  return a + b;\n}\n")
    BufferProcess.move_to(buffer, {0, 20})

    state = run_command(editor, "nav_parent")

    assert BufferProcess.cursor(buffer) == {0, 0}
    assert MingaEditor.Shell.Traditional.NoticeWorkflow.message(state) == "→ function_declaration"
  end

  test "nav_first_child moves to the first child AST node" do
    {editor, buffer} = start_editor("function add(a, b) { return a + b; }\n")
    BufferProcess.move_to(buffer, {0, 0})

    state = run_command(editor, "nav_first_child")

    assert BufferProcess.cursor(buffer) == {0, 9}
    assert MingaEditor.Shell.Traditional.NoticeWorkflow.message(state) == "→ identifier"
  end

  test "Alt+j and Alt+k move between sibling AST nodes" do
    {editor, buffer} = start_editor("f(a, b, c);")
    BufferProcess.move_to(buffer, {0, 2})

    state = send_key(editor, ?j, @alt)
    assert BufferProcess.cursor(buffer) == {0, 5}
    assert MingaEditor.Shell.Traditional.NoticeWorkflow.message(state) == "→ identifier"

    BufferProcess.move_to(buffer, {0, 8})
    state = send_key(editor, ?k, @alt)
    assert BufferProcess.cursor(buffer) == {0, 5}
    assert MingaEditor.Shell.Traditional.NoticeWorkflow.message(state) == "→ identifier"
  end

  test "structural movement keeps visual selection active" do
    {editor, buffer} = start_editor("function add(a, b) { return a + b; }\n")
    BufferProcess.move_to(buffer, {0, 0})

    send_key(editor, ?v)
    state = send_key(editor, ?l, @alt)

    assert BufferProcess.cursor(buffer) == {0, 9}
    assert Minga.Editing.mode(state) == :visual
    assert MingaEditor.Editing.visual_anchor(state) == {0, 0}
    assert MingaEditor.Shell.Traditional.NoticeWorkflow.message(state) == "→ identifier"
  end

  describe "smart selection without a language server" do
    # No LSP client serves these buffers, so SPC c v / SPC c V (and ⌥h / ⌥l) fall back to the syntax tree.
    test "expand selects the next larger syntax node each time and shrink steps back" do
      {editor, buffer} = start_editor("f(a, b, c);")
      BufferProcess.move_to(buffer, {0, 2})

      state = run_command(editor, "selection_expand")
      assert Minga.Editing.mode(state) == :visual
      assert selection(state, buffer) == {{0, 1}, {0, 9}}

      state = run_command(editor, "selection_expand")
      assert selection(state, buffer) == {{0, 0}, {0, 9}}

      state = run_command(editor, "selection_shrink")
      assert selection(state, buffer) == {{0, 1}, {0, 9}}
    end

    test "⌥h expands like SPC c v, starting from the node under the cursor" do
      {editor, buffer} = start_editor("function add(a, b) { return a + b; }\n")
      BufferProcess.move_to(buffer, {0, 9})

      state = send_key(editor, ?h, @alt)
      assert selection(state, buffer) == {{0, 9}, {0, 11}}
    end

    test "after the selection grows by hand, expand never drops what is selected" do
      {editor, buffer} = start_editor("f(a, b, c);")
      BufferProcess.move_to(buffer, {0, 2})

      state = run_command(editor, "selection_expand")
      assert selection(state, buffer) == {{0, 1}, {0, 9}}

      send_key(editor, ?$)
      state = run_command(editor, "selection_expand")
      assert selection(state, buffer) == {{0, 0}, {0, 10}}
    end

    test "a multibyte last character ends the selection on that character" do
      {editor, buffer} = start_editor("const π = 1;\n")
      BufferProcess.move_to(buffer, {0, 6})

      state = run_command(editor, "selection_expand")
      assert selection(state, buffer) == {{0, 6}, {0, 11}}
    end

    test "shrink with nothing to step back to selects the first child of the node at the cursor" do
      {editor, buffer} = start_editor("function add(a, b) { return a + b; }\n")
      BufferProcess.move_to(buffer, {0, 0})

      state = send_key(editor, ?l, @alt)
      assert Minga.Editing.mode(state) == :visual
      assert selection(state, buffer) == {{0, 9}, {0, 11}}
    end
  end

  defp selection(state, buffer),
    do: {MingaEditor.Editing.visual_anchor(state), BufferProcess.cursor(buffer)}

  defp start_editor(content) do
    id = :erlang.unique_integer([:positive])
    events_registry = :"structural_nav_events_#{id}"
    project_root = isolated_project_root(id)
    start_supervised!({Minga.Events, name: events_registry})
    :ok = Minga.Events.subscribe(:buffer_syntax_changed, registry: events_registry)

    {:ok, buffer} =
      BufferProcess.start_link(
        content: content,
        events_registry: events_registry,
        filetype: :javascript
      )

    generation =
      start_supervised!(
        Supervisor.child_spec(
          {MingaEditor,
           name: :"structural_nav_editor_#{id}",
           port_manager: nil,
           buffer: buffer,
           width: 40,
           height: 10,
           editing_model: :vim,
           events_registry: events_registry,
           project_root: project_root,
           suppress_tool_prompts: true},
          id: make_ref()
        )
      )

    {:ok, editor} = MingaEditor.GenerationSupervisor.editor_owner(generation)
    editor_state = :sys.get_state(editor, @sync_timeout)
    _state_with_presentation = HighlightSync.setup_for_buffer(editor_state)
    await_settled(buffer)
    {editor, buffer}
  end

  # The parser sends the buffer every result of its parse and then its completion, which the buffer publishes.
  defp await_settled(buffer) do
    assert_receive {:minga_event, :buffer_syntax_changed,
                    %Minga.Events.BufferSyntaxEvent{buffer: ^buffer, syntax: syntax}},
                   @sync_timeout

    unless Minga.Buffer.Syntax.parse_settled?(syntax), do: await_settled(buffer)
  end

  defp isolated_project_root(id) do
    root = Path.join(System.tmp_dir!(), "minga-structural-nav-#{id}")
    File.mkdir_p!(root)
    root
  end

  defp send_key(editor, codepoint, mods \\ 0) do
    send(editor, {:minga_input, {:key_press, codepoint, mods}})
    :sys.get_state(editor, @sync_timeout)
  end

  defp run_command(editor, name) do
    send(editor, {:minga_input, {:gui_action, {:execute_command, name}}})
    :sys.get_state(editor, @sync_timeout)
  end

  defp parser_path do
    Application.app_dir(:minga, "priv/minga-parser")
  end
end
