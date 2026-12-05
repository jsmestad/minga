defmodule MingaEditor.Commands.FormattingDocumentSyncTest do
  # async: false because MockLSPServer spawns an OS process.
  use ExUnit.Case, async: false

  alias Minga.Buffer.Process, as: Buffer
  alias Minga.Events
  alias Minga.LSP.Client
  alias Minga.LSP.SyncServer
  alias Minga.Test.MockLSPServer
  alias MingaEditor.Commands.Formatting
  alias MingaEditor.Handlers.LspEventHandler
  alias MingaEditor.Session.State, as: Workspace
  alias MingaEditor.State, as: EditorState
  alias MingaEditor.State.{Buffers, LSP, Windows}
  alias MingaEditor.{VimState, Window, WindowTree}

  setup context do
    events = :formatting_document_sync_events
    start_supervised!(Events.child_spec(name: events))
    Events.subscribe(:lsp_status_changed, events)
    dir = Minga.Test.TempDir.create!()

    path =
      if context[:noncanonical_path] do
        File.mkdir!(Path.join(dir, "nested"))
        dir <> "/nested/../format.txt"
      else
        Path.join(dir, "format.txt")
      end

    original = "a😀  b\r\n"
    File.write!(path, original)

    client =
      start_supervised!(
        {Client,
         server_config: MockLSPServer.server_config(formatting: true),
         root_path: dir,
         events_registry: events}
      )

    assert_receive {:minga_event, :lsp_status_changed, %Events.LspStatusEvent{status: :ready}},
                   10_000

    # Deliver the open snapshot, but hold the normal debounced edit notifications.
    # The document request must synchronize even before those notifications reach SyncServer.
    buffer =
      start_supervised!({Buffer, file_path: path, events_registry: events}, id: :source)

    SyncServer.put_clients(buffer, [client])
    on_exit(fn -> SyncServer.remove_buffer(buffer) end)

    Client.did_open(
      client,
      SyncServer.path_to_uri(path),
      "plaintext",
      buffer,
      Buffer.text_snapshot(buffer)
    )

    :sys.get_state(client)
    %{events: events, buffer: buffer, client: client, path: path, original: original}
  end

  test "formatting synchronizes pending text before requesting edits and retains its pane's buffer",
       %{events: events, buffer: buffer, path: path, original: original} do
    other =
      start_supervised!({Buffer, content: "other pane", events_registry: events}, id: :other)

    :ok = Buffer.insert_text(buffer, "KEEP-ME\r\n")
    assert Buffer.content(buffer) == "KEEP-ME\r\na😀  b\r\n"

    state = Formatting.format_buffer(editor_state(buffer, other))
    %{ref: ref} = LSP.newest_format(state.lsp)

    workspace = Workspace.focus_window(state.workspace, 2, nil)
    state = %{state | workspace: workspace}
    assert state.workspace.buffers.active == other

    assert_receive {:lsp_response, ^ref, {:ok, edits}} = response, 5_000

    assert edits == [
             %{
               "range" => %{
                 "start" => %{"line" => 1, "character" => 5},
                 "end" => %{"line" => 1, "character" => 7}
               },
               "newText" => " "
             }
           ]

    {state, _effects} = LspEventHandler.handle(state, response)
    assert Buffer.content(buffer) == "KEEP-ME\r\na😀 b\r\n"
    assert Buffer.content(other) == "other pane"
    assert state.workspace.buffers.active == other
    assert File.read!(path) == original
    assert :ok = Buffer.undo(buffer)
    assert Buffer.content(buffer) == "KEEP-ME\r\na😀  b\r\n"
  end

  @tag noncanonical_path: true
  test "format-on-save accepts the buffer's exact path spelling when the URI is normalized",
       %{events: events, buffer: buffer, path: path} do
    assert Buffer.file_path(buffer) == path
    refute Path.expand(path) == path

    other =
      start_supervised!({Buffer, content: "other pane", events_registry: events}, id: :other)

    :ok = Buffer.insert_text(buffer, "new ")
    continuation = {:save_after_format, buffer, Buffer.version(buffer), :save}

    assert {:pending, state} =
             Formatting.format_for_save(editor_state(buffer, other), buffer, continuation)

    %{ref: ref} = LSP.newest_format(state.lsp)
    assert_receive {:lsp_response, ^ref, {:ok, [_edit]}} = response, 5_000

    {_, _effects} = LspEventHandler.handle(state, response)
    assert Buffer.content(buffer) == "new a😀 b\r\n"
    assert File.read!(path) == "new a😀 b\r\n"
    refute Buffer.dirty?(buffer)
  end

  test "format request admission refuses a URI captured before the file is retargeted",
       %{buffer: buffer, client: client, path: path, original: original} do
    old_uri = SyncServer.path_to_uri(path)
    new_path = path <> ".renamed"
    version = Buffer.version(buffer)
    params = %{"textDocument" => %{"uri" => old_uri}, "options" => %{}}

    File.rename!(path, new_path)
    assert :ok = Buffer.retarget_path(buffer, new_path)
    assert Buffer.version(buffer) == version

    # The client has already opened the retargeted document. The former URI
    # still exists at the language server until its close notification arrives.
    new_uri = SyncServer.path_to_uri(new_path)
    Client.did_open(client, new_uri, "plaintext", buffer, Buffer.text_snapshot(buffer))
    :sys.get_state(client)

    assert {:error, :stale_document} =
             SyncServer.request_document(
               buffer,
               client,
               version,
               "textDocument/formatting",
               params
             )

    refute_received {:lsp_response, _, _}
    assert Buffer.content(buffer) == original
  end

  defp editor_state(buffer, other) do
    {:ok, tree} = WindowTree.split(WindowTree.new(1), 1, :vertical, 2)

    %EditorState{
      frontend: %MingaEditor.State.Frontend{port_manager: self()},
      workspace: %Workspace{
        editing: VimState.new(),
        buffers: %Buffers{active: buffer, list: [buffer, other], active_index: 0},
        windows: %Windows{
          tree: tree,
          map: %{1 => Window.new(1, buffer, 24, 40), 2 => Window.new(2, other, 24, 40)},
          active: 1,
          next_id: 3
        }
      }
    }
  end
end
