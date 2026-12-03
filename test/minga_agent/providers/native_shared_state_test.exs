defmodule MingaAgent.Providers.NativeSharedStateTest do
  # Changes the active project and registers advice in the global tool advice table.
  use ExUnit.Case, async: false

  import MingaAgent.Test.NativeProviderFixture

  alias Minga.Buffer.Process, as: BufferProcess
  alias MingaAgent.Event
  alias MingaAgent.Providers.Native
  alias ReqLLM.Message.ContentPart

  @moduletag :heavy
  @receive_timeout 10_000

  describe "init, context, and thinking level" do
    test "has no folder, and never the process working directory, when no project is active" do
      if previous_root = Minga.Project.workspace_root() do
        on_exit(fn -> assert {:ok, _snapshot} = Minga.Project.activate(previous_root) end)
      end

      Minga.Project.close()
      assert Minga.Project.root() == nil

      {:ok, pid} = start_provider(project_root: nil)

      assert {:ok, session_state} = Native.get_state(pid)
      assert session_state.project_root == MingaAgent.WorkingFolder.placeholder_root()
      refute session_state.project_root == File.cwd!()
      refute session_state.system_prompt =~ "Project root:"

      assert session_state.system_prompt =~
               "Minga has no folder to work in. Open a file or a folder."
    end
  end

  describe "send_prompt with tool calls" do
    test "tracks an atomic live buffer edit as a file change without exposing raw bytes" do
      {:ok, dir} = Minga.Project.Root.canonical_path(Minga.Test.TempDir.create!())
      path = Path.join(dir, "patch-me.txt")
      File.write!(path, "one\ntwo\n")
      buffer = start_supervised!({BufferProcess, file_path: path})

      :ok =
        Minga.Config.Advice.register(:around, :edit_file, fn inner, state ->
          {:returned, state, result} = inner.(state)
          {:returned, state, {:ok, "advised: " <> inspect(result, limit: :infinity)}}
        end)

      on_exit(fn -> Minga.Config.Advice.reset() end)
      test_pid = self()
      call_count = :counters.new(1, [:atomics])

      client = fn _model, messages, _opts ->
        count = :counters.get(call_count, 1)
        :counters.add(call_count, 1, 1)

        chunks =
          if count == 0 do
            [
              ReqLLM.StreamChunk.tool_call(
                "edit_file",
                %{
                  "path" => path,
                  "expected_revision" =>
                    Minga.Buffer.FileMutation.revision(
                      "one\ntwo\n",
                      nil,
                      {:project_view, path}
                    ),
                  "edits" => [%{"old_text" => "two", "new_text" => "TWO"}]
                },
                %{
                  id: "tc_edit_file",
                  index: 0
                }
              ),
              ReqLLM.StreamChunk.meta(%{finish_reason: :tool_use})
            ]
          else
            send(test_pid, {:edit_round, Enum.find(messages, &(&1.role == :tool))})

            [
              ReqLLM.StreamChunk.text("patched"),
              ReqLLM.StreamChunk.meta(%{finish_reason: :stop})
            ]
          end

        build_stream_response(chunks)
      end

      {:ok, pid} =
        start_provider(
          tmp_dir: dir,
          llm_client: client,
          tools: nil,
          config: agent_config(tool_approval: :none)
        )

      assert :ok = send_prompt(pid, "Patch the file")

      assert_receive {:agent_provider_event, %Event.ToolStart{name: "edit_file"}},
                     @receive_timeout

      assert_receive {:agent_provider_event, %Event.ToolEnd{name: "edit_file", is_error: false}},
                     @receive_timeout

      assert_receive {:agent_provider_event, %Event.ToolFileChanged{} = file_changed},
                     @receive_timeout

      assert file_changed.path == path
      assert file_changed.before_content == "one\ntwo\n"
      assert file_changed.after_content == "one\nTWO\n"

      assert_receive {:edit_round, %ReqLLM.Message{content: [%ContentPart{text: outbound_text}]}},
                     @receive_timeout

      assert outbound_text =~ "advised:"
      refute outbound_text =~ "two"
      refute outbound_text =~ "TWO"
      assert BufferProcess.content(buffer) == "one\nTWO\n"
      assert File.read!(path) == "one\nTWO\n"

      assert [{{:minga, "test-task", "tc_edit_file"}, _regions}] =
               BufferProcess.minga_changes(buffer, "test-task")
    end
  end
end
