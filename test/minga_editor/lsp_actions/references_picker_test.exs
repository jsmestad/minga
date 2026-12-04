defmodule MingaEditor.LspActions.ReferencesPickerTest do
  @moduledoc "Real picker proof for negotiated LSP reference columns."

  # async: false because these tests register fake clients in the singleton LSP SyncServer ETS table.
  use Minga.Test.EditorCase, async: false, rendering: :disabled

  alias Minga.LSP.SyncServer
  alias MingaEditor.LspActions
  alias MingaEditor.State.Feedback
  alias MingaEditor.State.OperationFeedback
  alias MingaEditor.State.Picker, as: PickerState
  alias MingaEditor.UI.Picker
  alias MingaEditor.UI.Picker.LocationSource

  @moduletag :tmp_dir

  @content "package main\n\nfunc target() {}\nfunc main() {\n _ = \"😀\"; target()\n target()\n}\n"

  test "filtered and reordered UTF-16 reference rows land on the target identifier", %{
    tmp_dir: tmp_dir
  } do
    path = Path.join(tmp_dir, "main.go")
    File.write!(path, @content)
    ctx = start_editor(@content, file_path: path)

    editor_state(ctx)
    install_references(ctx, path)

    opened = picker(editor_state(ctx))
    queried = send_keys_sync(ctx, "main.go")
    filtered = picker(queried)
    assert filtered.picker.query == "main.go"
    assert Picker.count(filtered.picker) == 3

    destination_index =
      Enum.find_index(filtered.picker.filtered, fn %{id: {_, line, _}} -> line == 4 end)

    assert destination_index == 1
    moved = send_keys_sync(ctx, "<C-j>")
    selected = picker(moved)
    assert selected.picker.selected == destination_index
    assert {^path, 4, 11} = Picker.selected_item(selected.picker).id

    confirmed = send_keys_sync(ctx, "<CR>")
    assert confirmed.shell_runtime.state.modal == :none
    assert Minga.Buffer.cursor(ctx.buffer) == {4, 13}
    assert line_at(ctx, 4) |> binary_part(13, 6) == "target"
    assert opened.query_generation == selected.query_generation
  end

  test "picker Enter opens a different target document before converting its column", %{
    tmp_dir: tmp_dir
  } do
    source_path = Path.join(tmp_dir, "main.go")
    target_path = Path.join(tmp_dir, "target.go")
    File.write!(source_path, @content)
    target_content = "package main\n\nfunc target() {}\n"
    File.write!(target_path, target_content)
    ctx = start_editor(@content, file_path: source_path)

    install_references(ctx, [
      location(source_path, 4, 11, 17),
      location(target_path, 2, 5, 11)
    ])

    selected = picker(send_keys_sync(ctx, "target.go:3"))
    assert {^target_path, 2, 5} = Picker.selected_item(selected.picker).id

    confirmed = send_keys_sync(ctx, "<CR>")
    assert Minga.Buffer.file_path(confirmed.workspace.buffers.active) == target_path
    assert Minga.Buffer.cursor(confirmed.workspace.buffers.active) == {2, 5}
  end

  test "single reference reply jumps directly with the negotiated column", %{tmp_dir: tmp_dir} do
    path = Path.join(tmp_dir, "single.go")
    File.write!(path, @content)
    ctx = start_editor(@content, file_path: path)
    editor_state(ctx)

    :sys.replace_state(ctx.editor, fn state ->
      {feedback, operation} =
        OperationFeedback.start(
          state.feedback.operation_feedback,
          :lsp_references,
          "lsp:references:" <> path,
          "Finding references…",
          cancelable?: false
        )

      state = %{state | feedback: Feedback.accept_operation_feedback(state.feedback, feedback)}

      LspActions.handle_references_response(
        state,
        {:ok, [location(path, 4, 11, 17)]},
        operation.id
      )
    end)

    assert Minga.Buffer.cursor(ctx.buffer) == {4, 13}
  end

  test "correlated request encoding drives a non-ASCII cross-file picker jump", %{
    tmp_dir: tmp_dir
  } do
    source_path = Path.join(tmp_dir, "main.go")
    target_path = Path.join(tmp_dir, "target.go")
    File.write!(source_path, @content)
    File.write!(target_path, @content)
    ctx = start_editor(@content, file_path: source_path)
    parent = self()
    client = spawn_link(fn -> reference_client(parent, :utf16) end)
    SyncServer.put_clients(ctx.buffer, [client])
    Minga.Buffer.move_to(ctx.buffer, {4, 13})

    :sys.replace_state(ctx.editor, &LspActions.find_references/1)
    assert_receive {:references_request, _params, ref}
    send(client, {:set_encoding, :utf8})
    assert_receive {:encoding_changed, :utf8}

    send(
      ctx.editor,
      {:lsp_response, ref,
       {:ok, [location(source_path, 4, 11, 17), location(target_path, 4, 11, 17)]}}
    )

    selected = picker(send_keys_sync(ctx, "target.go:5"))
    assert {^target_path, 4, 11} = Picker.selected_item(selected.picker).id
    confirmed = send_keys_sync(ctx, "<CR>")
    active = confirmed.workspace.buffers.active
    assert Minga.Buffer.file_path(active) == target_path
    assert Minga.Buffer.cursor(active) == {4, 13}
  end

  test "correlated UTF-8 request stays byte-based after client switches to UTF-16", %{
    tmp_dir: tmp_dir
  } do
    source_path = Path.join(tmp_dir, "utf8-main.go")
    target_path = Path.join(tmp_dir, "utf8-target.go")
    File.write!(source_path, @content)
    File.write!(target_path, @content)
    ctx = start_editor(@content, file_path: source_path)
    parent = self()
    client = spawn_link(fn -> reference_client(parent, :utf8) end)
    SyncServer.put_clients(ctx.buffer, [client])
    Minga.Buffer.move_to(ctx.buffer, {4, 13})

    :sys.replace_state(ctx.editor, &LspActions.find_references/1)
    assert_receive {:references_request, _params, ref}
    send(client, {:set_encoding, :utf16})
    assert_receive {:encoding_changed, :utf16}

    send(
      ctx.editor,
      {:lsp_response, ref,
       {:ok, [location(source_path, 4, 11, 17), location(target_path, 4, 11, 17)]}}
    )

    selected = picker(send_keys_sync(ctx, "utf8-target.go:5"))
    assert {^target_path, 4, 11} = Picker.selected_item(selected.picker).id
    confirmed = send_keys_sync(ctx, "<CR>")
    active = confirmed.workspace.buffers.active
    assert Minga.Buffer.file_path(active) == target_path
    assert Minga.Buffer.cursor(active) == {4, 11}
  end

  test "ASCII reference remains a byte-aligned UTF-16 control", %{tmp_dir: tmp_dir} do
    path = Path.join(tmp_dir, "main.go")
    File.write!(path, @content)
    ctx = start_editor(@content, file_path: path)
    install_references(ctx, path)

    send_keys_sync(ctx, "main.go")
    selected = picker(send_keys_sync(ctx, "<C-j><C-j>"))
    assert {^path, 5, 1} = Picker.selected_item(selected.picker).id

    confirmed = send_keys_sync(ctx, "<CR>")
    assert Minga.Buffer.cursor(confirmed.workspace.buffers.active) == {5, 1}
    assert line_at(ctx, 5) |> binary_part(1, 6) == "target"
  end

  test "reference request uses the negotiated UTF-8 byte column", %{tmp_dir: tmp_dir} do
    path = Path.join(tmp_dir, "utf8.go")
    content = "_ = \"😀\"; target()\n"
    File.write!(path, content)
    ctx = start_editor(content, file_path: path)
    parent = self()
    client = spawn_link(fn -> utf8_client(parent) end)
    Minga.Buffer.move_to(ctx.buffer, {0, 12})
    SyncServer.put_clients(ctx.buffer, [client])

    on_exit(fn ->
      SyncServer.remove_buffer(ctx.buffer)
      Process.exit(client, :normal)
    end)

    :sys.replace_state(ctx.editor, &LspActions.find_references/1)

    assert_receive {:references_request, %{"position" => %{"line" => 0, "character" => 12}}}
  end

  test "UTF-8 source positions and ordinary location rows keep byte columns", %{
    tmp_dir: tmp_dir
  } do
    path = Path.join(tmp_dir, "plain.go")
    File.write!(path, @content)
    ctx = start_editor(@content, file_path: path)

    utf8_item = %MingaEditor.UI.Picker.Item{
      id: {path, 4, 13},
      label: "utf8",
      meta: %{lsp_encoding: :utf8}
    }

    LocationSource.on_select(utf8_item, editor_state(ctx))
    assert Minga.Buffer.cursor(ctx.buffer) == {4, 13}

    Minga.Buffer.move_to(ctx.buffer, {0, 0})

    ordinary_item = %MingaEditor.UI.Picker.Item{
      id: {path, 4, 13},
      label: "ordinary"
    }

    LocationSource.on_select(ordinary_item, editor_state(ctx))
    assert Minga.Buffer.cursor(ctx.buffer) == {4, 13}
  end

  defp install_references(ctx, path) when is_binary(path) do
    install_references(ctx, [
      location(path, 2, 5, 11),
      location(path, 4, 11, 17),
      location(path, 5, 1, 7)
    ])
  end

  defp install_references(ctx, refs) when is_list(refs) do
    path = Minga.Buffer.file_path(ctx.buffer)

    :sys.replace_state(ctx.editor, fn state ->
      {feedback, operation} =
        OperationFeedback.start(
          state.feedback.operation_feedback,
          :lsp_references,
          "lsp:references:" <> path,
          "Finding references…",
          cancelable?: false
        )

      state = %{state | feedback: Feedback.accept_operation_feedback(state.feedback, feedback)}
      LspActions.handle_references_response(state, {:ok, refs}, operation.id)
    end)
  end

  defp reference_client(parent, encoding) do
    receive do
      {:"$gen_call", from, :encoding} ->
        GenServer.reply(from, encoding)
        reference_client(parent, encoding)

      {:set_encoding, next_encoding} ->
        send(parent, {:encoding_changed, next_encoding})
        reference_client(parent, next_encoding)

      {:"$gen_cast", {:async_request, "textDocument/references", params, _caller, ref}} ->
        send(parent, {:references_request, params, ref})
        reference_client(parent, encoding)
    end
  end

  defp utf8_client(parent) do
    receive do
      {:"$gen_call", from, :encoding} ->
        GenServer.reply(from, :utf8)
        utf8_client(parent)

      {:"$gen_cast", {:async_request, "textDocument/references", params, _caller, _ref}} ->
        send(parent, {:references_request, params})
        utf8_client(parent)
    end
  end

  defp location(path, line, character, ending) do
    %{
      "uri" => "file://#{path}",
      "range" => %{
        "start" => %{"line" => line, "character" => character},
        "end" => %{"line" => line, "character" => ending}
      }
    }
  end

  defp picker(state) do
    assert {:picker, %{picker_ui: %PickerState{source: LocationSource} = picker_state}} =
             state.shell_runtime.state.modal

    picker_state
  end

  defp line_at(ctx, line), do: ctx.buffer |> Minga.Buffer.lines_at([line]) |> Map.fetch!(line)
end
