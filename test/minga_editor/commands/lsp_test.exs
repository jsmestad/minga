defmodule MingaEditor.Commands.LspTest do
  # Uses the global LSP supervisor and buffer-to-client registry.
  use ExUnit.Case, async: false

  @moduletag timeout: 30_000

  alias Minga.LSP.Supervisor, as: LSPSupervisor
  alias Minga.LSP.SyncServer
  alias Minga.Test.LspIsolation
  alias Minga.Test.MockLSPServer
  alias MingaEditor.Commands.Lsp, as: LspCommands

  import MingaEditor.RenderPipeline.TestHelpers

  setup do
    LspIsolation.stop_lsp_clients()
    on_exit(&LspIsolation.stop_lsp_clients/0)
    :ok
  end

  describe "execute/2 :lsp_info" do
    test "shows 'no language servers running' when none active" do
      state = base_state()
      result = LspCommands.execute(state, :lsp_info)
      assert result.shell_runtime.state.notice.message == "No language servers running"
    end
  end

  describe "execute/2 :lsp_restart" do
    test "shows 'no active buffer' when buffer is nil" do
      state = base_state()

      state = %{
        state
        | workspace: %{state.workspace | buffers: %{state.workspace.buffers | active: nil}}
      }

      result = LspCommands.execute(state, :lsp_restart)
      assert result.shell_runtime.state.notice.message == "No active buffer"
    end

    test "shows 'no LSP server' when no clients attached" do
      state = base_state()
      result = LspCommands.execute(state, :lsp_restart)
      assert result.shell_runtime.state.notice.message == "No LSP server for this buffer"
    end

    test "offers each exact failed root when Restart has no active match" do
      state = base_state()
      roots = ["/projects/one", "/projects/two"]
      lsp = Enum.reduce(roots, state.lsp, &record_failure(&2, :expert, &1))

      result = LspCommands.execute(%{state | lsp: lsp}, :lsp_restart)

      assert {:picker, %{picker_ui: %{picker: picker}}} = result.shell_runtime.state.modal
      assert picker.title == "Restart language server"

      assert Enum.map(picker.items, & &1.id) ==
               [{:expert, "/projects/one"}, {:expert, "/projects/two"}]
    end
  end

  describe "execute/2 :lsp_stop" do
    test "shows 'no active buffer' when buffer is nil" do
      state = base_state()

      state = %{
        state
        | workspace: %{state.workspace | buffers: %{state.workspace.buffers | active: nil}}
      }

      result = LspCommands.execute(state, :lsp_stop)
      assert result.shell_runtime.state.notice.message == "No active buffer"
    end

    test "shows 'no LSP server' when no clients attached" do
      state = base_state()
      result = LspCommands.execute(state, :lsp_stop)
      assert result.shell_runtime.state.notice.message == "No LSP server for this buffer"
    end

    @tag :tmp_dir
    test "stops the failed active root even after its client is gone", %{tmp_dir: dir} do
      events = :"lsp_stop_failed_events_#{System.unique_integer([:positive])}"
      start_supervised!(Minga.Events.child_spec(name: events))
      Minga.Events.subscribe(:lsp_status_changed, events)
      state = base_state(events_registry: events)
      path = Path.join(dir, "file.ex")
      :ok = Minga.Buffer.save_as(state.workspace.buffers.active, path)
      File.write!(Path.join(dir, "mix.exs"), "")
      [config] = Minga.LSP.ServerRegistry.servers_for(:elixir)
      root = Minga.LSP.RootDetector.find_root(path, config.root_markers)
      uri = "file://#{root}"
      name = config.name

      state = %{
        state
        | lsp: record_failure(state.lsp, name, root),
          extension_surfaces: MingaEditor.State.ExtensionSurfaces.new(events_registry: events)
      }

      result = LspCommands.execute(state, :lsp_stop)
      assert result.shell_runtime.state.notice.message == "Stopping #{name}"

      assert_receive {:minga_event, :lsp_status_changed,
                      %Minga.Events.LspStatusEvent{name: ^name, uri: ^uri, status: :stopped}}
    end

    @tag :heavy
    @tag :tmp_dir
    test "stops only the attached root and skips a dead client", %{tmp_dir: root} do
      other_root = Path.join(root, "other")
      File.mkdir!(other_root)
      config = MockLSPServer.server_config()
      {:ok, target} = LSPSupervisor.ensure_client(config, root)
      {:ok, other} = LSPSupervisor.ensure_client(config, other_root)
      {dead, ref} = spawn_monitor(fn -> :ok end)
      assert_receive {:DOWN, ^ref, :process, ^dead, :normal}

      state = base_state()
      buffer = state.workspace.buffers.active
      SyncServer.put_clients(buffer, [dead, target])
      on_exit(fn -> SyncServer.remove_buffer(buffer) end)

      stopped = LspCommands.execute(state, :lsp_stop)

      assert stopped.shell_runtime.state.notice.message == "Stopping mock_lsp"
      :sys.get_state(SyncServer)
      assert LSPSupervisor.find_client({:mock_lsp, root}) == :not_found
      assert LSPSupervisor.find_client({:mock_lsp, other_root}) == {:ok, other}
    end
  end

  describe "execute/2 :lsp_start" do
    test "shows 'no active buffer' when buffer is nil" do
      state = base_state()

      state = %{
        state
        | workspace: %{state.workspace | buffers: %{state.workspace.buffers | active: nil}}
      }

      result = LspCommands.execute(state, :lsp_start)
      assert result.shell_runtime.state.notice.message == "No active buffer"
    end

    test "shows 'no LSP server available' for unsupported filetype" do
      state = base_state(filetype: :unknown)
      result = LspCommands.execute(state, :lsp_start)
      # The test buffer has an unsupported filetype with no configured LSP server
      assert String.contains?(
               result.shell_runtime.state.notice.message,
               "No LSP server available"
             )
    end
  end

  defp record_failure(lsp, name, root) do
    MingaEditor.State.LSP.update_server_status(lsp, %Minga.Events.LspStatusEvent{
      name: name,
      uri: "file://" <> root,
      status: :crashed,
      failure: {:server_exited, 1}
    })
  end
end
