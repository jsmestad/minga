defmodule MingaEditor.Commands.FormattingLSPTest do
  @moduledoc "LSP formatting dispatch, replacement, and lifecycle ownership tests."

  use ExUnit.Case, async: true

  alias Minga.Buffer.Process, as: BufferProcess
  alias MingaEditor.Commands.Formatting
  alias MingaEditor.Handlers.LspEventHandler
  alias MingaEditor.State, as: EditorState
  alias MingaEditor.State.Buffers
  alias MingaEditor.State.LSP, as: LSPState
  alias MingaEditor.State.Windows
  alias MingaEditor.VimState
  alias MingaEditor.Window
  alias MingaEditor.WindowTree

  test "dispatch returns while the server remains stalled" do
    state = base_state()
    buffer = state.workspace.buffers.active
    client = fake_client(self())
    register_client(buffer, client)

    new_state = Formatting.format_buffer(state)

    assert_receive {:format_request, ref, caller}
    assert caller == self()
    assert {:ok, operation} = LSPState.fetch_format(new_state.lsp, ref)
    assert operation.buffer == buffer
    assert operation.identity == Minga.Buffer.file_sync_revision(buffer)
    assert operation.encoding == :utf16
  end

  test "a language server's formatting edits are recorded under the formatter source" do
    buffer = start_supervised!({BufferProcess, content: "a(x,y)\n"}, id: make_ref())

    edits = [
      %{
        "range" => %{
          "start" => %{"line" => 0, "character" => 4},
          "end" => %{"line" => 0, "character" => 4}
        },
        "newText" => " "
      }
    ]

    assert {:ok, _version} =
             Formatting.apply_lsp_edits(
               buffer,
               edits,
               BufferProcess.file_sync_revision(buffer),
               :utf8
             )

    assert BufferProcess.content(buffer) == "a(x, y)\n"
    assert BufferProcess.last_undo_source(buffer) == :formatter
  end

  test "format_for_save tracks continuation" do
    state = base_state()
    buffer = state.workspace.buffers.active
    client = fake_client(self())
    register_client(buffer, client)
    version = Minga.Buffer.version(buffer)
    continuation = {:save_after_format, buffer, version, :save}
    caller = self()

    assert {:pending, new_state} = Formatting.format_for_save(state, buffer, continuation)

    assert_receive {:format_request, ref, ^caller}
    assert {:ok, operation} = LSPState.fetch_format(new_state.lsp, ref)
    assert operation.continuation == continuation
  end

  test "format_for_save rejects stale save continuation before sending an LSP request" do
    state = base_state("hello\n")
    buffer = state.workspace.buffers.active
    client = fake_client(self(), fn -> Minga.Buffer.insert_text(buffer, "new ") end)
    register_client(buffer, client)
    version = Minga.Buffer.version(buffer)
    continuation = {:save_after_format, buffer, version, :save}

    assert {:rejected, state} = Formatting.format_for_save(state, buffer, continuation)
    refute_received {:format_request, _, _}
    assert LSPState.newest_format(state.lsp) == nil
    assert Minga.Buffer.version(buffer) > version
    assert Minga.Buffer.content(buffer) == "new hello\n"
    assert File.read!(Minga.Buffer.file_path(buffer)) == "hello\n"

    assert MingaEditor.Shell.Traditional.NoticeWorkflow.message(state) ==
             "Save skipped: buffer changed during formatting"
  end

  test "an unchanged formatting response saves the dirty buffer at the admitted path" do
    state = base_state("hello\n")
    buffer = state.workspace.buffers.active
    path = BufferProcess.file_path(buffer)
    client = fake_client(self())
    register_client(buffer, client)
    :ok = BufferProcess.insert_text(buffer, "new ")
    continuation = {:save_after_format, buffer, BufferProcess.version(buffer), :save}

    assert {:pending, state} = Formatting.format_for_save(state, buffer, continuation)
    assert_receive {:format_request, ref, _caller}
    {state, _effects} = LspEventHandler.handle(state, {:lsp_response, ref, {:ok, []}})

    assert File.read!(path) == "new hello\n"
    refute BufferProcess.dirty?(buffer)
    assert MingaEditor.Shell.Traditional.NoticeWorkflow.message(state) =~ "Wrote"
  end

  for {description, edits} <- [
        {"edits",
         [
           %{
             "range" => %{
               "start" => %{"line" => 0, "character" => 0},
               "end" => %{"line" => 0, "character" => 3}
             },
             "newText" => "OLD"
           }
         ]},
        {"no edits", []},
        {"timeout fallback", :timeout}
      ] do
    test "retargeting a file while format-on-save is pending rejects #{description}" do
      state = base_state("hello\n")
      buffer = state.workspace.buffers.active
      path = BufferProcess.file_path(buffer)
      new_path = path <> ".renamed"
      on_exit(fn -> File.rm(new_path) end)
      client = fake_client(self())
      register_client(buffer, client)

      :ok = BufferProcess.insert_text(buffer, "new ")
      version = BufferProcess.version(buffer)
      continuation = {:save_after_format, buffer, version, :save}
      assert {:pending, state} = Formatting.format_for_save(state, buffer, continuation)
      assert_receive {:format_request, ref, _caller}

      File.rename!(path, new_path)
      assert :ok = Minga.Buffer.retarget_path(buffer, new_path)
      assert BufferProcess.file_path(buffer) == Path.expand(new_path)
      assert BufferProcess.version(buffer) == version
      assert BufferProcess.content(buffer) == "new hello\n"

      message =
        case unquote(Macro.escape(edits)) do
          :timeout -> {:lsp_format_timeout, ref}
          returned_edits -> {:lsp_response, ref, {:ok, returned_edits}}
        end

      {state, _effects} = LspEventHandler.handle(state, message)

      assert BufferProcess.content(buffer) == "new hello\n"
      assert File.read!(new_path) == "hello\n"
      assert BufferProcess.dirty?(buffer)
      assert MingaEditor.Shell.Traditional.NoticeWorkflow.message(state) =~ "Save skipped"
    end
  end

  test "format-on-save rejects responses across repeated reloads and then saves a current response" do
    state = base_state("before\n")
    buffer = state.workspace.buffers.active
    path = BufferProcess.file_path(buffer)
    client = fake_client(self())
    register_client(buffer, client)
    assert :ok = BufferProcess.move_to(buffer, {0, 3})
    requested_version = BufferProcess.version(buffer)
    assert requested_version == 0
    continuation = {:save_after_format, buffer, requested_version, :save}

    assert {:pending, state} = Formatting.format_for_save(state, buffer, continuation)
    assert_receive {:format_request, version_zero_ref, _caller}
    assert {:ok, version_zero_operation} = LSPState.fetch_format(state.lsp, version_zero_ref)
    assert elem(version_zero_operation.identity, 1) == 0

    File.write!(path, "reloaded one\n")
    assert :ok = BufferProcess.reload(buffer)
    first_reload_version = BufferProcess.version(buffer)
    assert first_reload_version > requested_version
    assert BufferProcess.content(buffer) == "reloaded one\n"
    refute BufferProcess.dirty?(buffer)
    before_version_zero_response = buffer_snapshot(buffer)

    stale_edits = [
      %{
        "range" => %{
          "start" => %{"line" => 0, "character" => 0},
          "end" => %{"line" => 0, "character" => 6}
        },
        "newText" => "STALE"
      }
    ]

    {state, _effects} =
      LspEventHandler.handle(state, {:lsp_response, version_zero_ref, {:ok, stale_edits}})

    assert buffer_snapshot(buffer) == before_version_zero_response
    assert File.read!(path) == "reloaded one\n"

    assert MingaEditor.Shell.Traditional.NoticeWorkflow.message(state) ==
             "Save skipped: buffer changed during formatting"

    repeated_reload_continuation =
      {:save_after_format, buffer, first_reload_version, :save}

    assert {:pending, state} =
             Formatting.format_for_save(state, buffer, repeated_reload_continuation)

    assert_receive {:format_request, repeated_reload_ref, _caller}

    assert {:ok, repeated_reload_operation} =
             LSPState.fetch_format(state.lsp, repeated_reload_ref)

    assert elem(repeated_reload_operation.identity, 1) == first_reload_version
    assert first_reload_version > 0

    File.write!(path, "reloaded twice\n")
    assert :ok = BufferProcess.reload(buffer)
    second_reload_version = BufferProcess.version(buffer)
    assert second_reload_version > first_reload_version
    before_repeated_reload_response = buffer_snapshot(buffer)

    {state, _effects} =
      LspEventHandler.handle(state, {:lsp_response, repeated_reload_ref, {:ok, stale_edits}})

    assert buffer_snapshot(buffer) == before_repeated_reload_response
    assert File.read!(path) == "reloaded twice\n"

    assert MingaEditor.Shell.Traditional.NoticeWorkflow.message(state) ==
             "Save skipped: buffer changed during formatting"

    current_version = BufferProcess.version(buffer)
    current_continuation = {:save_after_format, buffer, current_version, :save}
    assert {:pending, state} = Formatting.format_for_save(state, buffer, current_continuation)
    assert_receive {:format_request, current_ref, _caller}

    current_edits = [
      %{
        "range" => %{
          "start" => %{"line" => 0, "character" => 0},
          "end" => %{"line" => 0, "character" => 14}
        },
        "newText" => "CURRENT"
      }
    ]

    {state, _effects} =
      LspEventHandler.handle(state, {:lsp_response, current_ref, {:ok, current_edits}})

    assert BufferProcess.content(buffer) == "CURRENT\n"
    assert File.read!(path) == "CURRENT\n"
    refute BufferProcess.dirty?(buffer)
    assert MingaEditor.Shell.Traditional.NoticeWorkflow.message(state) =~ "Wrote"

    assert :ok = BufferProcess.undo(buffer)
    assert BufferProcess.content(buffer) == "reloaded twice\n"
    assert BufferProcess.dirty?(buffer)
    assert :ok = BufferProcess.redo(buffer)
    assert BufferProcess.content(buffer) == "CURRENT\n"
    refute BufferProcess.dirty?(buffer)
  end

  test "format save timeout rejects an edit after save intent capture" do
    state = base_state("hello\n")
    buffer = state.workspace.buffers.active
    client = fake_client(self())
    register_client(buffer, client)
    version = Minga.Buffer.version(buffer)
    continuation = {:save_after_format, buffer, version, :save}

    assert {:pending, state} = Formatting.format_for_save(state, buffer, continuation)
    assert_receive {:format_request, ref, _caller}

    Minga.Buffer.insert_text(buffer, "new ")
    {state, _effects} = LspEventHandler.handle(state, {:lsp_format_timeout, ref})

    assert Minga.Buffer.content(buffer) == "new hello\n"
    assert File.read!(Minga.Buffer.file_path(buffer)) == "hello\n"

    assert MingaEditor.Shell.Traditional.NoticeWorkflow.message(state) ==
             "Save skipped: buffer changed during formatting"
  end

  test "superseded LSP save continuation does not persist later content" do
    state = base_state("hello\n")
    buffer = state.workspace.buffers.active
    client = fake_client(self())
    register_client(buffer, client)
    version = Minga.Buffer.version(buffer)
    continuation = {:save_after_format, buffer, version, :save}

    assert {:pending, state} = Formatting.format_for_save(state, buffer, continuation)
    assert_receive {:format_request, first_ref, _caller}
    Minga.Buffer.insert_text(buffer, "new ")

    state = Formatting.format_buffer(state)

    assert_receive {:cancel_request, ^first_ref}
    assert_receive {:format_request, second_ref, _caller}
    refute LSPState.format_active?(state.lsp, first_ref)
    assert LSPState.format_active?(state.lsp, second_ref)
    assert File.read!(Minga.Buffer.file_path(buffer)) == "hello\n"

    assert MingaEditor.Shell.Traditional.NoticeWorkflow.message(state) ==
             "Save skipped: buffer changed during formatting"
  end

  test "explicit LSP format cancel terminalizes save continuation" do
    state = base_state("hello\n")
    buffer = state.workspace.buffers.active
    client = fake_client(self())
    register_client(buffer, client)
    version = Minga.Buffer.version(buffer)
    continuation = {:save_after_format, buffer, version, :save}

    assert {:pending, state} = Formatting.format_for_save(state, buffer, continuation)
    assert_receive {:format_request, ref, _caller}
    Minga.Buffer.insert_text(buffer, "new ")

    assert {:canceled, state} = Formatting.cancel_pending_format(state)

    assert_receive {:cancel_request, ^ref}
    refute LSPState.format_active?(state.lsp, ref)
    assert File.read!(Minga.Buffer.file_path(buffer)) == "hello\n"

    assert MingaEditor.Shell.Traditional.NoticeWorkflow.message(state) ==
             "Save skipped: buffer changed during formatting"
  end

  test "format save continuation uses negotiated encoding" do
    state = base_state("a😀b\n")
    buffer = state.workspace.buffers.active
    client = fake_client(self())
    register_client(buffer, client)
    version = Minga.Buffer.version(buffer)
    continuation = {:save_after_format, buffer, version, :save}
    caller = self()

    assert {:pending, state} = Formatting.format_for_save(state, buffer, continuation)
    assert_receive {:format_request, ref, ^caller}

    edits = [
      %{
        "range" => %{
          "start" => %{"line" => 0, "character" => 3},
          "end" => %{"line" => 0, "character" => 4}
        },
        "newText" => "B"
      }
    ]

    {state, _effects} = LspEventHandler.handle(state, {:lsp_response, ref, {:ok, edits}})

    assert Minga.Buffer.content(buffer) == "a😀B\n"
    assert MingaEditor.Shell.Traditional.NoticeWorkflow.message(state) =~ "Wrote"
  end

  test "client exit between capability lookup and request admission does not crash the Editor transition" do
    state = base_state()
    buffer = state.workspace.buffers.active

    client =
      start_supervised!(
        {Task,
         fn ->
           receive do
             {:"$gen_call", from, :capabilities} ->
               GenServer.reply(from, %{"documentFormattingProvider" => true})
           end
         end},
        id: {:exiting_client, make_ref()}
      )

    register_client(buffer, client)

    new_state = Formatting.format_buffer(state)

    assert LSPState.newest_format(new_state.lsp) == nil
  end

  test "a newer request for the same Buffer cancels and replaces the old request" do
    state = base_state()
    buffer = state.workspace.buffers.active
    client = fake_client(self())
    register_client(buffer, client)

    first_state = Formatting.format_buffer(state)
    assert_receive {:format_request, first_ref, _caller}

    second_state = Formatting.format_buffer(first_state)
    assert_receive {:cancel_request, ^first_ref}
    assert_receive {:format_request, second_ref, _caller}
    refute first_ref == second_ref
    refute LSPState.format_active?(second_state.lsp, first_ref)
    assert LSPState.format_active?(second_state.lsp, second_ref)

    edits = [
      %{
        "range" => %{
          "start" => %{"line" => 0, "character" => 0},
          "end" => %{"line" => 0, "character" => 5}
        },
        "newText" => "LATE"
      }
    ]

    {after_late, effects} =
      LspEventHandler.handle(second_state, {:lsp_response, first_ref, {:ok, edits}})

    assert effects == [:render_now]
    assert Minga.Buffer.content(buffer) == "hello\n"
    assert LSPState.format_active?(after_late.lsp, second_ref)
  end

  defp register_client(buffer, client) do
    Minga.LSP.SyncServer.put_clients(buffer, [client])

    on_exit(fn ->
      try do
        Minga.LSP.SyncServer.remove_buffer(buffer)
      rescue
        ArgumentError -> :ok
      end
    end)
  end

  defp fake_client(parent, on_capabilities \\ fn -> :ok end) do
    start_supervised!(
      {Task, fn -> fake_client_loop(parent, on_capabilities) end},
      id: {:fake_client, make_ref()}
    )
  end

  defp fake_client_loop(parent, on_capabilities) do
    receive do
      {:"$gen_call", from, :capabilities} ->
        on_capabilities.()
        GenServer.reply(from, %{"documentFormattingProvider" => true})
        fake_client_loop(parent, on_capabilities)

      {:"$gen_call", from, :encoding} ->
        GenServer.reply(from, :utf16)
        fake_client_loop(parent, on_capabilities)

      {:"$gen_call", from, :sync_kind} ->
        GenServer.reply(from, :full)
        fake_client_loop(parent, on_capabilities)

      {:"$gen_cast", {:cancel_request, ref}} ->
        send(parent, {:cancel_request, ref})
        fake_client_loop(parent, on_capabilities)

      {:"$gen_call", from,
       {:request_document, uri, buffer, snapshot, "textDocument/formatting", _params, caller, ref}} ->
        context = %Minga.LSP.DocumentContext{
          client: self(),
          buffer: buffer,
          uri: uri,
          buffer_file_path: snapshot.file_path,
          buffer_revision: snapshot.version,
          buffer_sequence: snapshot.sequence,
          lsp_version: snapshot.sequence + 1,
          encoding: :utf16
        }

        send(parent, {:format_request, ref, caller})
        GenServer.reply(from, {:ok, ref, context})
        fake_client_loop(parent, on_capabilities)
    end
  end

  defp buffer_snapshot(buffer) do
    %{
      content: BufferProcess.content(buffer),
      cursor: BufferProcess.cursor(buffer),
      version: BufferProcess.version(buffer),
      dirty?: BufferProcess.dirty?(buffer),
      undo_source: BufferProcess.last_undo_source(buffer),
      redo_source: BufferProcess.last_redo_source(buffer)
    }
  end

  defp base_state(content \\ "hello\n") do
    path = Path.join(System.tmp_dir!(), "format-lsp-#{System.unique_integer([:positive])}.ex")
    File.write!(path, content)
    on_exit(fn -> File.rm(path) end)

    buffer =
      start_supervised!(
        {BufferProcess, file_path: path, content: content},
        id: {:buffer, make_ref()}
      )

    workspace = %MingaEditor.Session.State{
      editing: VimState.new(),
      buffers: %Buffers{active: buffer, list: [buffer], active_index: 0},
      windows: %Windows{
        tree: WindowTree.new(1),
        map: %{1 => Window.new(1, buffer, 24, 80)},
        active: 1,
        next_id: 2
      }
    }

    %EditorState{
      frontend: %MingaEditor.State.Frontend{port_manager: self()},
      workspace: workspace
    }
  end
end
