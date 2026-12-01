defmodule MingaAgent.Tools.LspCodeActionsTest do
  # async: false because this test registers a fake client in the shared SyncServer singleton.
  use ExUnit.Case, async: false

  alias Minga.Buffer
  alias Minga.Buffer.Process, as: BufferProcess
  alias Minga.LSP.SyncServer
  alias MingaAgent.ProjectView
  alias MingaAgent.Tool.Context, as: ToolContext
  alias MingaAgent.Tools.LspCodeActions

  describe "execute/3 without LSP client" do
    test "returns error when no buffer exists" do
      {:error, result} =
        LspCodeActions.execute(
          ToolContext.new(project_root: "/nonexistent"),
          "/nonexistent/file.ex",
          10
        )

      assert result =~ "No buffer open"
      assert result =~ "file must be open"
    end
  end

  describe "execute/3 with edits" do
    @tag :tmp_dir
    test "returns an error when the target buffer is read-only", %{tmp_dir: tmp_dir} do
      path = Path.join(tmp_dir, "read_only.ex")
      File.write!(path, "old_name\n")

      buffer =
        start_supervised!(
          {BufferProcess, file_path: path, content: "old_name\n", read_only: true}
        )

      action = %{
        "title" => "Replace name",
        "edit" => workspace_edit(path, "new_name")
      }

      client = start_fake_client(%{"textDocument/codeAction" => {:ok, [action]}})
      attach_clients(buffer, [client])

      assert {:error, result} =
               LspCodeActions.execute(direct_context(tmp_dir), path, 0, apply: 1)

      assert result =~ "Failed to apply"
      assert result =~ "buffer is read-only"
      assert Buffer.content(buffer) == "old_name\n"
    end

    @tag :tmp_dir
    test "does not execute a command after its workspace edit fails", %{tmp_dir: tmp_dir} do
      path = Path.join(tmp_dir, "read_only_command.ex")
      File.write!(path, "old_name\n")

      buffer =
        start_supervised!(
          {BufferProcess, file_path: path, content: "old_name\n", read_only: true}
        )

      action = %{
        "title" => "Replace and organize",
        "edit" => workspace_edit(path, "new_name"),
        "command" => %{"command" => "source.organizeImports"}
      }

      client = start_fake_client(%{"textDocument/codeAction" => {:ok, [action]}})
      attach_clients(buffer, [client])

      assert {:error, result} =
               LspCodeActions.execute(direct_context(tmp_dir), path, 0, apply: 1)

      assert result =~ "buffer is read-only"
      refute_receive {:lsp_request, "workspace/executeCommand"}
    end

    @tag :tmp_dir
    test "stages a closed-file edit in the session's project view", %{tmp_dir: tmp_dir} do
      source_path = Path.join(tmp_dir, "source.ex")
      target_path = Path.join(tmp_dir, "closed.ex")
      File.write!(source_path, "source\n")
      File.write!(target_path, "old_name\n")

      source = start_supervised!({BufferProcess, file_path: source_path, content: "source\n"})
      action = %{"title" => "Replace name", "edit" => workspace_edit(target_path, "new_name")}
      client = start_fake_client(%{"textDocument/codeAction" => {:ok, [action]}})
      attach_clients(source, [client])
      context = context(tmp_dir)

      assert {:ok, result} = LspCodeActions.execute(context, source_path, 0, apply: 1)
      assert result =~ "1 edits across 1 files"
      assert File.read!(target_path) == "old_name\n"

      assert {:ok, "new_name\n"} =
               ProjectView.read_file(context.router_context.project_view, "closed.ex")
    end

    @tag :tmp_dir
    test "propagates execute-command failures after applying workspace edits", %{tmp_dir: tmp_dir} do
      path = Path.join(tmp_dir, "command.ex")
      File.write!(path, "old_name\n")
      buffer = start_supervised!({BufferProcess, file_path: path, content: "old_name\n"})

      action = %{
        "title" => "Replace and organize",
        "edit" => workspace_edit(path, "new_name"),
        "command" => %{"command" => "source.organizeImports"}
      }

      responses = %{
        "textDocument/codeAction" => {:ok, [action]},
        "workspace/executeCommand" => {:error, %{"message" => "command rejected"}}
      }

      client = start_fake_client(responses)
      attach_clients(buffer, [client])

      context = context(tmp_dir)

      assert {:error, result} = LspCodeActions.execute(context, path, 0, apply: 1)
      assert result =~ "Applied \"Replace and organize\": 1 edits across 1 files"
      assert result =~ "source.organizeImports"
      assert result =~ "command rejected"
      assert Buffer.content(buffer) == "old_name\n"

      assert {:ok, "new_name\n"} =
               ProjectView.read_file(context.router_context.project_view, "command.ex")
    end

    @tag :tmp_dir
    test "rejects a versioned edit for a closed file", %{tmp_dir: tmp_dir} do
      source_path = Path.join(tmp_dir, "source_versioned.ex")
      target_path = Path.join(tmp_dir, "closed_versioned.ex")
      File.write!(source_path, "source\n")
      File.write!(target_path, "old_name\n")
      source = start_supervised!({BufferProcess, file_path: source_path, content: "source\n"})

      action = %{
        "title" => "Versioned replacement",
        "edit" => versioned_workspace_edit(target_path, "new_name", 7)
      }

      client = start_fake_client(%{"textDocument/codeAction" => {:ok, [action]}})
      attach_clients(source, [client])

      assert {:error, result} = LspCodeActions.execute(context(tmp_dir), source_path, 0, apply: 1)
      assert result =~ "cannot verify document version"
      assert File.read!(target_path) == "old_name\n"
    end

    @tag :tmp_dir
    test "empty closed-file edit does not write or change metadata", %{tmp_dir: tmp_dir} do
      source_path = Path.join(tmp_dir, "source_empty.ex")
      target_path = Path.join(tmp_dir, "closed_empty.ex")
      File.write!(source_path, "source\n")
      File.write!(target_path, "unchanged\n")
      source = start_supervised!({BufferProcess, file_path: source_path, content: "source\n"})
      before_stat = File.stat!(target_path)

      action = %{"title" => "Empty edit", "edit" => empty_workspace_edit(target_path)}
      client = start_fake_client(%{"textDocument/codeAction" => {:ok, [action]}})
      attach_clients(source, [client])

      assert {:ok, "Code action \"Empty edit\": no edits to apply"} =
               LspCodeActions.execute(context(tmp_dir), source_path, 0, apply: 1)

      assert File.stat!(target_path) == before_stat
      assert File.read!(target_path) == "unchanged\n"
    end

    @tag :tmp_dir
    test "rejects a versioned empty edit when the open-buffer version does not match", %{
      tmp_dir: tmp_dir
    } do
      path = Path.join(tmp_dir, "empty_version_mismatch.ex")
      File.write!(path, "source\n")
      buffer = start_supervised!({BufferProcess, file_path: path, content: "source\n"})
      version = Buffer.version(buffer)
      dirty? = Buffer.dirty?(buffer)
      undo_source = BufferProcess.last_undo_source(buffer)

      action = %{
        "title" => "Empty version mismatch",
        "edit" => versioned_empty_workspace_edit(path, 2)
      }

      client = start_fake_client(%{"textDocument/codeAction" => {:ok, [action]}})
      attach_clients(buffer, [client])

      assert {:error, result} = LspCodeActions.execute(context(tmp_dir), path, 0, apply: 1)
      assert result =~ "version_mismatch"
      assert Buffer.content(buffer) == "source\n"
      assert Buffer.version(buffer) == version
      assert Buffer.dirty?(buffer) == dirty?
      assert BufferProcess.last_undo_source(buffer) == undo_source
    end

    @tag :tmp_dir
    test "rejects a versioned empty edit for a closed file without touching metadata", %{
      tmp_dir: tmp_dir
    } do
      source_path = Path.join(tmp_dir, "empty_closed_source.ex")
      target_path = Path.join(tmp_dir, "empty_closed_target.ex")
      File.write!(source_path, "source\n")
      File.write!(target_path, "unchanged\n")
      source = start_supervised!({BufferProcess, file_path: source_path, content: "source\n"})
      before_stat = File.stat!(target_path)

      action = %{
        "title" => "Closed empty version",
        "edit" => versioned_empty_workspace_edit(target_path, 7)
      }

      client = start_fake_client(%{"textDocument/codeAction" => {:ok, [action]}})
      attach_clients(source, [client])

      assert {:error, result} = LspCodeActions.execute(context(tmp_dir), source_path, 0, apply: 1)
      assert result =~ "cannot verify document version"
      assert File.stat!(target_path) == before_stat
      assert File.read!(target_path) == "unchanged\n"
    end

    @tag :tmp_dir
    test "neutral empty document does not inflate mixed code-action counts", %{tmp_dir: tmp_dir} do
      source_path = Path.join(tmp_dir, "mixed_source.ex")
      target_path = Path.join(tmp_dir, "mixed_empty.ex")
      File.write!(source_path, "old_name\n")
      File.write!(target_path, "unchanged\n")
      source = start_supervised!({BufferProcess, file_path: source_path, content: "old_name\n"})
      before_stat = File.stat!(target_path)

      action = %{
        "title" => "Mixed edit",
        "edit" => mixed_workspace_edit(source_path, target_path, "new_name")
      }

      client = start_fake_client(%{"textDocument/codeAction" => {:ok, [action]}})
      attach_clients(source, [client])

      context = context(tmp_dir)

      assert {:ok, "Applied \"Mixed edit\": 1 edits across 1 files"} =
               LspCodeActions.execute(context, source_path, 0, apply: 1)

      assert Buffer.content(source) == "old_name\n"

      assert {:ok, "new_name\n"} =
               ProjectView.read_file(context.router_context.project_view, "mixed_source.ex")

      assert File.stat!(target_path) == before_stat
      assert File.read!(target_path) == "unchanged\n"
    end
  end

  @spec context(String.t()) :: ToolContext.t()
  defp context(project_root) do
    {:ok, view} = ProjectView.overlay(project_root)
    on_exit(fn -> ProjectView.close(view) end)
    ToolContext.new(project_root: project_root, project_view: view)
  end

  # A direct view does not stage, so open-buffer edits change the live buffer.
  @spec direct_context(String.t()) :: ToolContext.t()
  defp direct_context(project_root) do
    {:ok, view} = ProjectView.direct(project_root)
    on_exit(fn -> ProjectView.close(view) end)
    ToolContext.new(project_root: project_root, project_view: view)
  end

  @spec workspace_edit(String.t(), String.t()) :: map()
  defp workspace_edit(path, new_text) do
    %{
      "changes" => %{
        "file://#{path}" => [
          %{
            "range" => %{
              "start" => %{"line" => 0, "character" => 0},
              "end" => %{"line" => 0, "character" => 8}
            },
            "newText" => new_text
          }
        ]
      }
    }
  end

  @spec versioned_workspace_edit(String.t(), String.t(), non_neg_integer()) :: map()
  defp versioned_workspace_edit(path, new_text, version) do
    %{
      "documentChanges" => [
        %{
          "textDocument" => %{"uri" => "file://#{path}", "version" => version},
          "edits" => workspace_edit(path, new_text)["changes"]["file://#{path}"]
        }
      ]
    }
  end

  @spec empty_workspace_edit(String.t()) :: map()
  defp empty_workspace_edit(path) do
    %{
      "documentChanges" => [
        %{"textDocument" => %{"uri" => "file://#{path}", "version" => nil}, "edits" => []}
      ]
    }
  end

  @spec versioned_empty_workspace_edit(String.t(), non_neg_integer()) :: map()
  defp versioned_empty_workspace_edit(path, version) do
    %{
      "documentChanges" => [
        %{
          "textDocument" => %{"uri" => "file://#{path}", "version" => version},
          "edits" => []
        }
      ]
    }
  end

  @spec mixed_workspace_edit(String.t(), String.t(), String.t()) :: map()
  defp mixed_workspace_edit(source_path, empty_path, new_text) do
    %{
      "documentChanges" => [
        %{
          "textDocument" => %{"uri" => "file://#{source_path}", "version" => nil},
          "edits" => workspace_edit(source_path, new_text)["changes"]["file://#{source_path}"]
        },
        %{
          "textDocument" => %{"uri" => "file://#{empty_path}", "version" => nil},
          "edits" => []
        }
      ]
    }
  end

  @spec start_fake_client(%{String.t() => {:ok, term()} | {:error, term()}}) :: pid()
  defp start_fake_client(responses) do
    owner = self()
    client = spawn(fn -> fake_client_loop(responses, owner) end)
    on_exit(fn -> Process.exit(client, :kill) end)
    client
  end

  @spec fake_client_loop(%{String.t() => {:ok, term()} | {:error, term()}}, pid()) :: no_return()
  defp fake_client_loop(responses, owner) do
    receive do
      {:"$gen_call", from, :encoding} ->
        GenServer.reply(from, :utf16)
        fake_client_loop(responses, owner)

      {:"$gen_call", from,
       {:validate_document_version, _uri, _wire_version, _buffer, _revision, _sequence}} ->
        GenServer.reply(from, {:error, :version_mismatch})
        fake_client_loop(responses, owner)

      {:"$gen_cast", {:async_request, method, _params, caller, ref}} ->
        send(owner, {:lsp_request, method})
        send(caller, {:lsp_response, ref, Map.fetch!(responses, method)})
        fake_client_loop(responses, owner)
    end
  end

  # Registers fake clients in the shared SyncServer registry and removes only this buffer's entry.
  defp attach_clients(buffer, clients) do
    SyncServer.put_clients(buffer, clients)
    on_exit(fn -> SyncServer.remove_buffer(buffer) end)
  end
end
