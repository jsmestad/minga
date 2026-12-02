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
    assert operation.version == Minga.Buffer.version(buffer)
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
             Formatting.apply_lsp_edits(buffer, edits, BufferProcess.version(buffer), :utf8)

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

  test "format_for_save arms LSP against save continuation version after intervening edit" do
    state = base_state("hello\n")
    buffer = state.workspace.buffers.active
    client = fake_client(self(), fn -> Minga.Buffer.insert_text(buffer, "new ") end)
    register_client(buffer, client)
    version = Minga.Buffer.version(buffer)
    continuation = {:save_after_format, buffer, version, :save}
    caller = self()

    assert {:pending, state} = Formatting.format_for_save(state, buffer, continuation)

    assert_receive {:format_request, ref, ^caller}
    assert {:ok, operation} = LSPState.fetch_format(state.lsp, ref)
    assert operation.version == version
    assert Minga.Buffer.version(buffer) > version

    edits = [
      %{
        "range" => %{
          "start" => %{"line" => 0, "character" => 0},
          "end" => %{"line" => 0, "character" => 5}
        },
        "newText" => "HELLO"
      }
    ]

    {state, _effects} = LspEventHandler.handle(state, {:lsp_response, ref, {:ok, edits}})

    assert Minga.Buffer.content(buffer) == "new hello\n"
    assert File.read!(Minga.Buffer.file_path(buffer)) == "hello\n"

    assert MingaEditor.Shell.Traditional.NoticeWorkflow.message(state) ==
             "Save skipped: buffer changed during formatting"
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
    assert version_zero_operation.version == 0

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

    assert repeated_reload_operation.version == first_reload_version
    assert repeated_reload_operation.version > 0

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

  test "client exit between capability and encoding lookup does not crash the Editor transition" do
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

  defp fake_client(parent, on_encoding \\ fn -> :ok end) do
    start_supervised!(
      {Task, fn -> fake_client_loop(parent, on_encoding) end},
      id: {:fake_client, make_ref()}
    )
  end

  defp fake_client_loop(parent, on_encoding) do
    receive do
      {:"$gen_call", from, :capabilities} ->
        GenServer.reply(from, %{"documentFormattingProvider" => true})
        fake_client_loop(parent, on_encoding)

      {:"$gen_call", from, :encoding} ->
        on_encoding.()
        GenServer.reply(from, :utf16)
        fake_client_loop(parent, on_encoding)

      {:"$gen_cast", {:cancel_request, ref}} ->
        send(parent, {:cancel_request, ref})
        fake_client_loop(parent, on_encoding)

      {:"$gen_cast", {:async_request, "textDocument/formatting", _params, caller, ref}} ->
        send(parent, {:format_request, ref, caller})
        fake_client_loop(parent, on_encoding)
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
