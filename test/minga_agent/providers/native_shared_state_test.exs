defmodule MingaAgent.Providers.NativeSharedStateTest do
  # Changes the active project and registers advice in the global tool advice table.
  use ExUnit.Case, async: false

  import MingaAgent.Test.NativeProviderFixture

  alias Minga.Buffer.Process, as: BufferProcess
  alias MingaAgent.Event
  alias MingaAgent.Providers.Native
  alias ReqLLM.Message.ContentPart

  @moduletag :tmp_dir
  @moduletag :heavy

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
    test "tracks an atomic edit batch as a file change through fork routing for an open buffer",
         %{
           tmp_dir: dir
         } do
      path = Path.join(dir, "patch-me.txt")
      absolute_path = path
      File.write!(absolute_path, "one\ntwo\n")
      buffer = start_supervised!({BufferProcess, file_path: absolute_path})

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
                      {:project_view, absolute_path}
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
      events = collect_run_events()

      assert Enum.any?(events, &match?(%Event.ToolStart{name: "edit_file"}, &1))
      assert Enum.any?(events, &match?(%Event.ToolEnd{name: "edit_file", is_error: false}, &1))

      file_changed = Enum.find(events, &match?(%Event.ToolFileChanged{}, &1))
      assert file_changed != nil
      assert file_changed.path == absolute_path
      assert file_changed.before_content == "one\ntwo\n"
      assert file_changed.after_content == "one\nTWO\n"
      assert_receive {:edit_round, %ReqLLM.Message{content: [%ContentPart{text: outbound_text}]}}
      assert outbound_text =~ "advised:"
      refute outbound_text =~ "two"
      refute outbound_text =~ "TWO"
      assert BufferProcess.content(buffer) == "one\ntwo\n"
      assert File.read!(absolute_path) == "one\ntwo\n"
    end
  end
end
