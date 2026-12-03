defmodule MingaAgent.Tools.LspRenameTest do
  # async: false because this test registers a fake client in the shared SyncServer singleton.
  use ExUnit.Case, async: false

  alias Minga.Buffer
  alias Minga.Buffer.Process, as: BufferProcess
  alias Minga.LSP.SyncServer
  alias MingaAgent.ProjectView
  alias MingaAgent.Tool.Context, as: ToolContext
  alias MingaAgent.Tools.LspRename

  describe "execute/4 without LSP client" do
    test "returns error when no buffer exists" do
      {:error, result} =
        LspRename.execute(
          ToolContext.new(project_root: "/nonexistent"),
          "/nonexistent/file.ex",
          10,
          5,
          "new_name"
        )

      assert result =~ "No buffer open"
      assert result =~ "file must be open"
    end
  end

  describe "execute/4 with edits" do
    @tag :tmp_dir
    test "returns an error when the target buffer is read-only", %{tmp_dir: tmp_dir} do
      path = Path.join(tmp_dir, "read_only.ex")
      File.write!(path, "old_name\n")

      buffer =
        start_supervised!(
          {BufferProcess, file_path: path, content: "old_name\n", read_only: true}
        )

      responses = %{
        "textDocument/prepareRename" =>
          {:ok,
           %{
             "start" => %{"line" => 0, "character" => 0},
             "end" => %{"line" => 0, "character" => 8}
           }},
        "textDocument/rename" => {:ok, workspace_edit(path, "new_name")}
      }

      client = start_fake_client(responses)
      attach_clients(buffer, [client])

      assert {:error, result} =
               LspRename.execute(context(tmp_dir), path, 0, 0, "new_name")

      assert result =~ "Failed to rename"
      assert result =~ "buffer is read-only"
      assert Buffer.content(buffer) == "old_name\n"
    end

    @tag :tmp_dir
    test "refuses the whole rename when an edit escapes the project through a symlink", %{
      tmp_dir: tmp_dir
    } do
      project = Path.join(tmp_dir, "project")
      outside = Path.join(tmp_dir, "outside")
      File.mkdir_p!(project)
      File.mkdir_p!(outside)
      source_path = Path.join(project, "source.ex")
      victim = Path.join(outside, "victim.ex")
      File.write!(source_path, "old_name\n")
      File.write!(victim, "old_name\n")
      File.ln_s!(outside, Path.join(project, "vendor"))
      linked_path = Path.join(project, "vendor/victim.ex")
      source = start_supervised!({BufferProcess, file_path: source_path, content: "old_name\n"})

      responses = %{
        "textDocument/prepareRename" =>
          {:ok,
           %{
             "start" => %{"line" => 0, "character" => 0},
             "end" => %{"line" => 0, "character" => 8}
           }},
        "textDocument/rename" =>
          {:ok,
           %{
             "changes" =>
               Map.merge(
                 workspace_edit(source_path, "new_name")["changes"],
                 workspace_edit(linked_path, "new_name")["changes"]
               )
           }}
      }

      client = start_fake_client(responses)
      attach_clients(source, [client])

      assert {:error, result} = LspRename.execute(context(project), source_path, 0, 0, "new_name")
      assert result =~ "#{linked_path}: outside the project root"
      assert result =~ "no files were changed"
      assert File.read!(victim) == "old_name\n"
      assert Buffer.content(source) == "old_name\n"
    end

    @tag :tmp_dir
    test "rejects a versioned edit for a closed file", %{tmp_dir: tmp_dir} do
      source_path = Path.join(tmp_dir, "source.ex")
      target_path = Path.join(tmp_dir, "closed.ex")
      File.write!(source_path, "source\n")
      File.write!(target_path, "old_name\n")
      source = start_supervised!({BufferProcess, file_path: source_path, content: "source\n"})

      responses = %{
        "textDocument/prepareRename" =>
          {:ok,
           %{
             "start" => %{"line" => 0, "character" => 0},
             "end" => %{"line" => 0, "character" => 6}
           }},
        "textDocument/rename" => {:ok, versioned_workspace_edit(target_path, "new_name", 7)}
      }

      client = start_fake_client(responses)
      attach_clients(source, [client])

      assert {:error, result} = LspRename.execute(context(tmp_dir), source_path, 0, 0, "new_name")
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

      responses = %{
        "textDocument/prepareRename" =>
          {:ok,
           %{
             "start" => %{"line" => 0, "character" => 0},
             "end" => %{"line" => 0, "character" => 6}
           }},
        "textDocument/rename" => {:ok, empty_workspace_edit(target_path)}
      }

      client = start_fake_client(responses)
      attach_clients(source, [client])

      assert {:error, "Rename returned no edits to apply"} =
               LspRename.execute(context(tmp_dir), source_path, 0, 0, "new_name")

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

      responses = %{
        "textDocument/prepareRename" =>
          {:ok,
           %{
             "start" => %{"line" => 0, "character" => 0},
             "end" => %{"line" => 0, "character" => 6}
           }},
        "textDocument/rename" => {:ok, versioned_empty_workspace_edit(path, 2)}
      }

      client = start_fake_client(responses)
      attach_clients(buffer, [client])

      assert {:error, result} = LspRename.execute(context(tmp_dir), path, 0, 0, "new_name")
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

      responses = %{
        "textDocument/prepareRename" =>
          {:ok,
           %{
             "start" => %{"line" => 0, "character" => 0},
             "end" => %{"line" => 0, "character" => 6}
           }},
        "textDocument/rename" => {:ok, versioned_empty_workspace_edit(target_path, 7)}
      }

      client = start_fake_client(responses)
      attach_clients(source, [client])

      assert {:error, result} = LspRename.execute(context(tmp_dir), source_path, 0, 0, "new_name")
      assert result =~ "cannot verify document version"
      assert File.stat!(target_path) == before_stat
      assert File.read!(target_path) == "unchanged\n"
    end

    @tag :tmp_dir
    test "neutral empty document does not inflate mixed rename counts", %{tmp_dir: tmp_dir} do
      source_path = Path.join(tmp_dir, "mixed_source.ex")
      target_path = Path.join(tmp_dir, "mixed_empty.ex")
      File.write!(source_path, "old_name\n")
      File.write!(target_path, "unchanged\n")
      source = start_supervised!({BufferProcess, file_path: source_path, content: "old_name\n"})
      before_stat = File.stat!(target_path)

      responses = %{
        "textDocument/prepareRename" =>
          {:ok,
           %{
             "start" => %{"line" => 0, "character" => 0},
             "end" => %{"line" => 0, "character" => 8}
           }},
        "textDocument/rename" => {:ok, mixed_workspace_edit(source_path, target_path, "new_name")}
      }

      client = start_fake_client(responses)
      attach_clients(source, [client])

      context = context(tmp_dir)

      assert {:ok, "Renamed to `new_name` across 1 file (1 edits)"} =
               LspRename.execute(context, source_path, 0, 0, "new_name")

      assert Buffer.content(source) == "new_name\n"
      assert File.read!(source_path) == "new_name\n"

      assert File.stat!(target_path) == before_stat
      assert File.read!(target_path) == "unchanged\n"
    end
  end

  @tag :tmp_dir
  test "an unversioned rename cannot use positions from before an in-flight edit", %{
    tmp_dir: root
  } do
    path = Path.join(root, "in_flight.ex")
    File.write!(path, "old_name\n")
    buffer = start_supervised!({BufferProcess, file_path: path})

    client =
      start_fake_client(%{
        "textDocument/prepareRename" => {:ok, %{}},
        "textDocument/rename" => {:pause, self(), {:ok, workspace_edit(path, "new_name")}}
      })

    attach_clients(buffer, [client])
    context = context(root)

    tool = Task.async(fn -> LspRename.execute(context, path, 0, 0, "new_name") end)
    assert_receive {:rename_has_baseline, ^client}
    :ok = Buffer.replace_content(buffer, "user_txt\n", :user)
    send(client, :respond)

    assert {:error, result} = Task.await(tool)
    assert result =~ "Not written: in_flight.ex"
    assert File.read!(path) == "old_name\n"
    assert :ok = Buffer.save(buffer)
    assert File.read!(path) == "user_txt\n"
  end

  @tag :tmp_dir
  test "rename cannot substitute another symbol after prepare succeeds", %{tmp_dir: root} do
    path = Path.join(root, "prepare_race.ex")
    File.write!(path, "old_name\n")
    buffer = start_supervised!({BufferProcess, file_path: path})

    client =
      start_fake_client(%{
        "textDocument/prepareRename" => {:pause, self(), {:ok, %{}}},
        "textDocument/rename" => {:ok, workspace_edit(path, "new_name")}
      })

    attach_clients(buffer, [client])
    context = context(root)
    tool = Task.async(fn -> LspRename.execute(context, path, 0, 0, "new_name") end)
    assert_receive {:rename_has_baseline, ^client}
    :ok = Buffer.replace_content(buffer, "alternate\n", :user)
    :ok = Buffer.save(buffer)
    send(client, :respond)

    assert Task.await(tool) ==
             {:error, "The file changed after prepare rename; no files were changed"}

    assert File.read!(path) == "alternate\n"
  end

  @tag :tmp_dir
  test "rename recomputes a nullable-version edit across open and unopened files", %{
    tmp_dir: root
  } do
    source = Path.join(root, "open.ex")
    target = Path.join(root, "closed.ex")
    File.write!(source, "old_name\n")
    File.write!(target, "old_name\n")
    buffer = start_supervised!({BufferProcess, file_path: source})

    initial = nullable_edit([source, target], "discard_this")
    fresh = nullable_edit([source, target], "new_name")

    client =
      start_fake_client(%{
        "textDocument/prepareRename" => {:ok, %{}},
        "textDocument/rename" => {:sequence, [{:ok, initial}, {:ok, fresh}]}
      })

    attach_clients(buffer, [client])
    assert {:ok, message} = LspRename.execute(context(root), source, 0, 0, "new_name")
    assert message =~ "across 2 files"
    assert File.read!(source) == "new_name\n"
    assert File.read!(target) == "new_name\n"
  end

  @tag :tmp_dir
  test "non-UTF-8 in an unopened target refuses the whole rename by path", %{tmp_dir: root} do
    source = Path.join(root, "open.ex")
    target = Path.join(root, "closed.ex")
    invalid = <<0xFF, "old_name\n">>
    File.write!(source, "old_name\n")
    File.write!(target, invalid)
    buffer = start_supervised!({BufferProcess, file_path: source})

    client =
      start_fake_client(%{
        "textDocument/prepareRename" => {:ok, %{}},
        "textDocument/rename" => {:ok, nullable_edit([source, target], "new_name")}
      })

    attach_clients(buffer, [client])

    assert {:error, message} = LspRename.execute(context(root), source, 0, 0, "new_name")
    assert message =~ "refused before writing: closed.ex: the unopened file is not valid UTF-8"
    assert File.read!(source) == "old_name\n"
    assert Buffer.content(buffer) == "old_name\n"
    assert File.read!(target) == invalid
  end

  for failure <- [:changed_bytes, :new_target] do
    @tag :tmp_dir
    test "a replay with #{failure} refuses the whole rename before writing", %{tmp_dir: root} do
      source = Path.join(root, "open.ex")
      target = Path.join(root, "closed.ex")
      other = Path.join(root, "other.ex")
      Enum.each([source, target, other], &File.write!(&1, "old_name\n"))
      buffer = start_supervised!({BufferProcess, file_path: source})

      initial = nullable_edit([source, target], "new_name")

      replay_paths =
        if unquote(failure) == :new_target, do: [source, target, other], else: [source, target]

      fresh = nullable_edit(replay_paths, "new_name")

      client =
        start_fake_client(%{
          "textDocument/prepareRename" => {:ok, %{}},
          "textDocument/rename" => {:sequence, [{:ok, initial}, {:pause, self(), {:ok, fresh}}]}
        })

      attach_clients(buffer, [client])
      context = context(root)
      tool = Task.async(fn -> LspRename.execute(context, source, 0, 0, "new_name") end)
      assert_receive {:rename_has_baseline, ^client}
      if unquote(failure) == :changed_bytes, do: File.write!(target, "user_txt\n")
      send(client, :respond)

      assert {:error, message} = Task.await(tool)
      assert message =~ "refused before writing"
      assert message =~ "Rerun"
      assert File.read!(source) == "old_name\n"
      assert File.read!(other) == "old_name\n"

      assert File.read!(target) ==
               if(unquote(failure) == :changed_bytes, do: "user_txt\n", else: "old_name\n")
    end
  end

  @spec nullable_edit([String.t()], String.t()) :: map()
  defp nullable_edit(paths, text) do
    %{
      "documentChanges" =>
        Enum.flat_map(paths, &versioned_workspace_edit(&1, text, nil)["documentChanges"])
    }
  end

  @spec context(String.t()) :: ToolContext.t()
  defp context(project_root) do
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
    client = spawn(fn -> fake_client_loop(responses) end)
    on_exit(fn -> Process.exit(client, :kill) end)
    client
  end

  @spec fake_client_loop(%{String.t() => {:ok, term()} | {:error, term()}}) :: no_return()
  defp fake_client_loop(responses) do
    receive do
      {:"$gen_call", from, :encoding} ->
        GenServer.reply(from, :utf16)
        fake_client_loop(responses)

      {:"$gen_call", from,
       {:request_document, uri, buffer, snapshot, method, _params, caller, ref, :workspace}} ->
        observed = %{uri => Minga.LSP.Client.OpenDocument.open(uri, buffer, snapshot)}
        GenServer.reply(from, {:ok, ref, observed})
        {reply, responses} = take_response(responses, method)

        response =
          case reply do
            {:pause, owner, response} ->
              send(owner, {:rename_has_baseline, self()})

              receive do
                :respond -> response
              end

            response ->
              response
          end

        send(caller, {:lsp_response, ref, response})
        fake_client_loop(responses)

      {:"$gen_cast", {:async_request, method, _params, caller, ref}} ->
        send(caller, {:lsp_response, ref, Map.fetch!(responses, method)})
        fake_client_loop(responses)
    end
  end

  @spec take_response(map(), String.t()) :: {term(), map()}
  defp take_response(responses, method) do
    case Map.fetch!(responses, method) do
      {:sequence, [next | rest]} -> {next, Map.put(responses, method, {:sequence, rest})}
      response -> {response, responses}
    end
  end

  # Registers fake clients in the shared SyncServer registry and removes only this buffer's entry.
  defp attach_clients(buffer, clients) do
    SyncServer.put_clients(buffer, clients)
    on_exit(fn -> SyncServer.remove_buffer(buffer) end)
  end
end
