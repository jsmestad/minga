defmodule MingaEditor.Input.HandlerTest do
  use ExUnit.Case, async: true

  @moduletag :tmp_dir

  alias Minga.Buffer.Process, as: BufferProcess
  alias MingaEditor.State, as: EditorState
  alias MingaEditor.State.Buffers
  alias MingaEditor.Shell.Traditional.ModalWorkflow
  alias MingaEditor.State.ModalOverlay
  alias MingaEditor.State.ModalOverlay.Conflict, as: ConflictPayload
  alias MingaEditor.VimState
  alias MingaEditor.Frontend.Protocol
  alias MingaEditor.Input.ConflictPrompt
  alias MingaEditor.Input.GlobalBindings
  alias MingaEditor.Input.ModeFSM

  # Minimal editor state for testing handlers in isolation.
  # Handlers only inspect/modify the fields they care about.
  defp base_state(opts \\ []) do
    buf_opts = Keyword.get(opts, :buffer_opts, content: "hello\nworld")
    {:ok, buf} = BufferProcess.start_link(buf_opts)

    %EditorState{
      frontend: %MingaEditor.State.Frontend{port_manager: self()},
      workspace: %MingaEditor.Session.State{
        editing: VimState.new(),
        buffers: %Buffers{
          active: buf,
          list: [buf],
          active_index: 0
        }
      },
      interaction: %MingaEditor.State.Interaction{}
    }
  end

  describe "ConflictPrompt" do
    test "passes through when no conflict is pending" do
      state = base_state()
      assert {:passthrough, _} = ConflictPrompt.handle_key(state, ?j, 0)
    end

    test "handles 'r' key during conflict by reloading", %{tmp_dir: tmp_dir} do
      path = Path.join(tmp_dir, "reload.txt")
      File.write!(path, "hello\nworld")
      state = base_state(buffer_opts: [file_path: path])
      buf = state.workspace.buffers.active
      state = ModalWorkflow.open(state, {:conflict, ConflictPayload.new(buf, path)})

      assert {:handled, new_state} = ConflictPrompt.handle_key(state, ?r, 0)
      refute ModalOverlay.match(new_state.shell_runtime.state.modal, :conflict)
      assert new_state.shell_runtime.state.notice.message =~ "reloaded"
    end

    test "handles 'k' key during conflict by keeping local", %{tmp_dir: tmp_dir} do
      path = Path.join(tmp_dir, "conflict_test.txt")
      File.write!(path, "hello\nworld")
      state = base_state(buffer_opts: [file_path: path])
      buf = state.workspace.buffers.active
      state = ModalWorkflow.open(state, {:conflict, ConflictPayload.new(buf, path)})

      assert {:handled, new_state} = ConflictPrompt.handle_key(state, ?k, 0)

      refute ModalOverlay.match(
               MingaEditor.Shell.Runtime.state(new_state.shell_runtime).modal,
               :conflict
             )
    end

    test "an answer held with Control, Alt or Command is not an answer" do
      state = base_state()
      buf = state.workspace.buffers.active
      state = ModalWorkflow.open(state, {:conflict, ConflictPayload.new(buf, "/tmp/test.txt")})

      for key <- [?r, ?k], mods <- [0x02, 0x04, 0x08] do
        assert {:handled, kept} = ConflictPrompt.handle_key(state, key, mods)
        assert ModalOverlay.match(kept.shell_runtime.state.modal, :conflict)
      end
    end

    test "swallows unrecognized keys during conflict" do
      state = base_state()
      buf = state.workspace.buffers.active
      state = ModalWorkflow.open(state, {:conflict, ConflictPayload.new(buf, "/tmp/test.txt")})

      assert {:handled, new_state} = ConflictPrompt.handle_key(state, ?x, 0)
      # State unchanged except for swallowing the key
      assert MingaEditor.Shell.Runtime.state(new_state.shell_runtime).modal ==
               MingaEditor.Shell.Runtime.state(state.shell_runtime).modal
    end
  end

  describe "GlobalBindings" do
    test "handles Ctrl+S through save command status" do
      state = base_state()
      ctrl = Protocol.mod_ctrl()

      assert {:handled, new_state} = GlobalBindings.handle_key(state, ?s, ctrl)

      assert MingaEditor.Shell.Traditional.NoticeWorkflow.message(new_state) ==
               "No file name — use :w <filename>"
    end

    test "passes through non-global keys" do
      state = base_state()
      assert {:passthrough, _} = GlobalBindings.handle_key(state, ?j, 0)
    end
  end

  describe "ModeFSM" do
    test "always handles (never passes through)" do
      state = base_state()
      assert {:handled, _} = ModeFSM.handle_key(state, ?j, 0)
    end
  end
end
