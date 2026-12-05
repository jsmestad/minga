defmodule MingaEditor.LspActions.NavigationTest do
  @moduledoc "Tests definition-family request positions, response dispatch, and navigation."

  # async: false because the fake clients register in the singleton LSP SyncServer ETS table.
  use Minga.Test.EditorCase, async: false, rendering: :disabled

  alias Minga.Buffer
  alias Minga.Events
  alias Minga.LSP.SyncServer
  alias MingaEditor.LspActions
  alias MingaEditor.State, as: EditorState
  alias MingaEditor.Session.State, as: SessionState

  @source "é😀source\n"
  @destination "header\n😀target\n"

  for {encoding, source_col, target_col} <- [{:utf8, 6, 4}, {:utf16, 3, 2}, {:utf32, 2, 1}],
      {command, method, shape} <- [
        {:goto_definition, "textDocument/definition", :location},
        {:goto_type_definition, "textDocument/typeDefinition", :link},
        {:goto_implementation, "textDocument/implementation", :link}
      ] do
    @tag :tmp_dir
    test "#{command} sends and lands on a position negotiated as #{encoding}", %{tmp_dir: dir} do
      {ctx, path, ref} =
        request(dir, unquote(command), unquote(method), unquote(encoding), unquote(source_col))

      target = location(path, 1, unquote(target_col))

      response =
        case unquote(shape) do
          :location -> target
          :link -> [link(target)]
        end

      send(ctx.editor, {:lsp_response, ref, {:ok, response}})
      assert_target(ctx, path)
    end
  end

  @tag :tmp_dir
  test "choosing an implementation in the picker opens the UTF-32 target", %{tmp_dir: dir} do
    {ctx, path, ref} =
      request(dir, :goto_implementation, "textDocument/implementation", :utf32, 2)

    other = location(Path.join(dir, "origin.txt"), 0, 2)
    send(ctx.editor, {:lsp_response, ref, {:ok, [other, link(location(path, 1, 1))]}})

    assert picker_open?(ctx)
    assert active_buffer(ctx) == ctx.buffer
    send_keys_sync(ctx, "dest<CR>")
    assert_target(ctx, path)
  end

  @tag :tmp_dir
  test "accepting Open in Peek Definition jumps to the UTF-16 target", %{tmp_dir: dir} do
    {ctx, path, ref} = request(dir, :peek_definition, "textDocument/definition", :utf16, 3)
    :ok = Events.subscribe(:buffer_opened, ctx.events_registry)
    send(ctx.editor, {:lsp_response, ref, {:ok, location(path, 1, 2)}})

    assert active_buffer(ctx) == ctx.buffer
    send_keys_sync(ctx, "<CR>")
    assert_target(ctx, path)
    target = active_buffer(ctx)

    assert_received {:minga_event, :buffer_opened,
                     %Events.BufferEvent{path: ^path, buffer: ^target}}
  end

  @tag :tmp_dir
  test "Peek Open reports a changed destination without leaving the source", %{tmp_dir: dir} do
    {ctx, path, ref} = request(dir, :peek_definition, "textDocument/definition", :utf16, 3)
    :ok = Events.subscribe(:buffer_opened, ctx.events_registry)
    send(ctx.editor, {:lsp_response, ref, {:ok, location(path, 1, 2)}})

    assert active_buffer(ctx) == ctx.buffer
    File.write!(path, "header\ns\n")
    send_keys_sync(ctx, "<CR>")

    assert active_buffer(ctx) == ctx.buffer
    assert buffer_cursor(ctx) == {0, 6}
    assert minibuffer(ctx) == "Location target changed"
    refute_received {:minga_event, :buffer_opened, %Events.BufferEvent{path: ^path}}
  end

  @tag :tmp_dir
  test "a rejected definition leaves an already-open destination unchanged", %{tmp_dir: dir} do
    {ctx, path} = start_navigation(dir)
    send_keys_sync(ctx, ":e #{path}<CR>")
    target = active_buffer(ctx)
    Buffer.replace_content(target, "header\ns\n")
    Buffer.move_to(target, {0, 1})
    :ok = Minga.API.execute(:buffer_prev, ctx.editor)
    assert active_buffer(ctx) == ctx.buffer

    :ok = Events.subscribe(:buffer_opened, ctx.events_registry)
    attach_client(ctx, {:ok, :utf16})
    ref = send_request(ctx, :goto_definition, "textDocument/definition", 3)
    send(ctx.editor, {:lsp_response, ref, {:ok, location(path, 1, 2)}})

    assert active_buffer(ctx) == ctx.buffer
    assert minibuffer(ctx) == "Location target changed"
    assert Buffer.content(target) == "header\ns\n"
    assert Buffer.cursor(target) == {0, 1}
    refute_received {:minga_event, :buffer_opened, %Events.BufferEvent{path: ^path}}
  end

  @tag :tmp_dir
  test "a canonical definition URI reuses the live text in an open symlink alias", %{tmp_dir: dir} do
    {ctx, path} = start_navigation(dir)
    alias_path = Path.join(dir, "alias.txt")
    File.ln_s!(path, alias_path)
    send_keys_sync(ctx, ":e #{alias_path}<CR>")
    target = active_buffer(ctx)
    assert Buffer.file_path(target) == alias_path
    :ok = Buffer.replace_content(target, "header\né😀target\n")
    :ok = Minga.API.execute(:buffer_prev, ctx.editor)
    assert active_buffer(ctx) == ctx.buffer

    :ok = Events.subscribe(:buffer_opened, ctx.events_registry)
    attach_client(ctx, {:ok, :utf16})
    ref = send_request(ctx, :goto_definition, "textDocument/definition", 3)
    send(ctx.editor, {:lsp_response, ref, {:ok, location(path, 1, 3)}})

    assert active_buffer(ctx) == target
    assert Buffer.content(target) == "header\né😀target\n"
    assert Buffer.cursor(target) == {1, 6}
    refute_received {:minga_event, :buffer_opened, %Events.BufferEvent{path: ^path}}
  end

  @tag :tmp_dir
  test "the implementation picker reports a missing file without moving in the source", %{
    tmp_dir: dir
  } do
    {ctx, path, ref} =
      request(dir, :goto_implementation, "textDocument/implementation", :utf32, 2)

    other = location(Path.join(dir, "origin.txt"), 0, 2)
    send(ctx.editor, {:lsp_response, ref, {:ok, [other, location(path, 1, 1)]}})
    assert picker_open?(ctx)
    File.rm!(path)
    send_keys_sync(ctx, "dest<CR>")

    assert active_buffer(ctx) == ctx.buffer
    assert buffer_cursor(ctx) == {0, 6}
    assert minibuffer(ctx) == "Could not open #{path}"
  end

  @tag :tmp_dir
  test "a definition requested during initialization does not send a default position", %{
    tmp_dir: dir
  } do
    {ctx, _path} = start_navigation(dir)
    attach_client(ctx, {:error, :client_not_ready})
    :ok = Minga.API.execute(:goto_definition, ctx.editor)

    assert minibuffer(ctx) == "Language server is not ready"
    refute_receive {:navigation_request, "textDocument/definition", _params, _ref}
  end

  @tag :tmp_dir
  test "definition navigation survives a stale client entry", %{tmp_dir: dir} do
    {ctx, _path} = start_navigation(dir)
    {client, monitor} = spawn_monitor(fn -> :ok end)
    assert_receive {:DOWN, ^monitor, :process, ^client, :normal}
    register_client(ctx, client)

    :ok = Minga.API.execute(:goto_definition, ctx.editor)
    assert minibuffer(ctx) == "Language server is unavailable"
    assert active_buffer(ctx) == ctx.buffer
  end

  @tag :tmp_dir
  test "a source edit during request preparation cannot admit the reply under the newer revision",
       %{tmp_dir: dir} do
    {ctx, path} = start_navigation(dir)

    attach_client(ctx, {:ok, :utf16}, fn ->
      Buffer.replace_content(ctx.buffer, "abcdefsource\n")
      Buffer.move_to(ctx.buffer, {0, 6})
    end)

    ref = send_request(ctx, :goto_definition, "textDocument/definition", 3)
    send(ctx.editor, {:lsp_response, ref, {:ok, location(path, 1, 2)}})

    assert active_buffer(ctx) == ctx.buffer
    assert buffer_content(ctx) == "abcdefsource\n"
    assert buffer_cursor(ctx) == {0, 6}
  end

  defp stub_state do
    %EditorState{
      frontend: %MingaEditor.State.Frontend{port_manager: nil},
      workspace: %SessionState{}
    }
  end

  describe "handle_type_definition_response/3" do
    test "error sets status message" do
      state =
        LspActions.handle_type_definition_response(stub_state(), {:error, "timeout"}, :utf16)

      assert state.shell_runtime.state.notice.message == "Type definition request failed"
    end

    test "nil result sets status message" do
      state = LspActions.handle_type_definition_response(stub_state(), {:ok, nil}, :utf16)
      assert state.shell_runtime.state.notice.message == "No type definition found"
    end

    test "empty list sets status message" do
      state = LspActions.handle_type_definition_response(stub_state(), {:ok, []}, :utf16)
      assert state.shell_runtime.state.notice.message == "No type definition found"
    end
  end

  describe "handle_implementation_response/3" do
    test "error sets status message" do
      state = LspActions.handle_implementation_response(stub_state(), {:error, "timeout"}, :utf16)
      assert state.shell_runtime.state.notice.message == "Implementation request failed"
    end

    test "nil result sets status message" do
      state = LspActions.handle_implementation_response(stub_state(), {:ok, nil}, :utf16)
      assert state.shell_runtime.state.notice.message == "No implementation found"
    end

    test "empty list sets status message" do
      state = LspActions.handle_implementation_response(stub_state(), {:ok, []}, :utf16)
      assert state.shell_runtime.state.notice.message == "No implementation found"
    end
  end

  defp request(dir, command, method, encoding, source_col) do
    {ctx, path} = start_navigation(dir)
    attach_client(ctx, {:ok, encoding})
    {ctx, path, send_request(ctx, command, method, source_col)}
  end

  defp start_navigation(dir) do
    origin = Path.join(dir, "origin.txt")
    destination = Path.join(dir, "dest.txt")
    File.write!(origin, @source)
    File.write!(destination, @destination)

    ctx = start_editor(@source, file_path: origin, project_root: dir)
    Buffer.move_to(ctx.buffer, {0, 6})
    {ctx, destination}
  end

  defp attach_client(ctx, ready_encoding, before_reply \\ fn -> :ok end) do
    parent = self()

    client =
      start_supervised!({Task, fn -> serve_requests(parent, ready_encoding, before_reply) end})

    register_client(ctx, client)
  end

  defp register_client(ctx, client) do
    SyncServer.put_clients(ctx.buffer, [client])
    on_exit(fn -> SyncServer.remove_buffer(ctx.buffer) end)
  end

  defp send_request(ctx, command, method, source_col) do
    uri = ctx.buffer |> Buffer.file_path() |> SyncServer.path_to_uri()
    :ok = Minga.API.execute(command, ctx.editor)

    assert_receive {:navigation_request, ^method,
                    %{
                      "textDocument" => %{"uri" => ^uri},
                      "position" => %{"line" => 0, "character" => ^source_col}
                    }, ref}

    ref
  end

  defp serve_requests(parent, ready_encoding, before_reply) do
    receive do
      {:"$gen_call", from, :ready_encoding} ->
        before_reply.()
        GenServer.reply(from, ready_encoding)
        serve_requests(parent, ready_encoding, fn -> :ok end)

      {:"$gen_call", from, :capabilities} ->
        GenServer.reply(from, %{})
        serve_requests(parent, ready_encoding, before_reply)

      {:"$gen_cast", {:async_request, method, params, _caller, ref}} ->
        send(parent, {:navigation_request, method, params, ref})
        # Detect a response path that asks the client again instead of using its request encoding.
        next_encoding = if ready_encoding == {:ok, :utf8}, do: :utf16, else: :utf8
        serve_requests(parent, {:ok, next_encoding}, before_reply)
    end
  end

  defp link(%{"uri" => uri, "range" => selection}) do
    %{
      "targetUri" => uri,
      "targetRange" => %{selection | "start" => %{"line" => 1, "character" => 0}},
      "targetSelectionRange" => selection
    }
  end

  defp location(path, line, character) do
    %{
      "uri" => SyncServer.path_to_uri(path),
      "range" => %{
        "start" => %{"line" => line, "character" => character},
        "end" => %{"line" => line, "character" => character + 6}
      }
    }
  end

  defp assert_target(ctx, path) do
    target = active_buffer(ctx)
    assert Buffer.file_path(target) == path
    assert Buffer.content(target) == @destination
    assert {1, byte_col} = Buffer.cursor(target)
    assert byte_col == 4
    assert %{1 => <<_prefix::binary-size(^byte_col), "target">>} = Buffer.lines_at(target, [1])
  end
end
