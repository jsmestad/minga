defmodule MingaEditor.Commands.BufferManagementSaveQuitTest do
  @moduledoc false

  # Mutates Application env (:minga, :shutdown_fn); must not run concurrently with other tests.
  use Minga.Test.EditorCase, async: false, rendering: :disabled

  alias Minga.Buffer
  alias Minga.Buffer.Process, as: BufferProcess
  alias Minga.Config.Options
  alias Minga.Frontend.WaitRequestCompletion
  alias Minga.Frontend.WaitRequests
  alias Minga.Session.ControllableSwapBackend
  alias Minga.Session.Swap
  alias MingaAgent.ProjectView
  alias MingaEditor.Commands.BufferManagement
  alias MingaEditor.Frontend.Protocol
  alias MingaEditor.State, as: EditorState
  alias MingaEditor.State.Frontend, as: FrontendState
  alias MingaEditor.State.QuitPrompt
  alias MingaEditor.Shell.Traditional.State, as: TraditionalState
  alias MingaEditor.State.Buffers
  alias MingaEditor.State.Tab.Context, as: TabContext
  alias MingaEditor.State.TabBar

  @moduletag :tmp_dir

  setup_all do
    case Process.whereis(WaitRequests) do
      nil ->
        {:ok, tracker} = WaitRequests.start_link()
        on_exit(fn -> GenServer.stop(tracker, :normal) end)

      _pid ->
        :ok
    end

    :ok
  end

  setup do
    previous_shutdown_fn = Application.get_env(:minga, :shutdown_fn)
    test_pid = self()

    # credo:disable-for-next-line Minga.Credo.NoGlobalStateInTestCheck
    Application.put_env(:minga, :shutdown_fn, fn status -> send(test_pid, {:shutdown, status}) end)

    on_exit(fn ->
      case previous_shutdown_fn do
        # credo:disable-for-next-line Minga.Credo.NoGlobalStateInTestCheck
        nil -> Application.delete_env(:minga, :shutdown_fn)
        # credo:disable-for-next-line Minga.Credo.NoGlobalStateInTestCheck
        shutdown_fn -> Application.put_env(:minga, :shutdown_fn, shutdown_fn)
      end
    end)

    :ok
  end

  test "failed :wq keeps the active tab open and preserves the save notice" do
    ctx = start_editor("")
    send_ex_sync(ctx, "new")
    active_before = active_buffer(ctx)
    labels_before = tab_labels(ctx)

    send_ex_sync(ctx, "wq")

    assert active_buffer(ctx) == active_before
    assert tab_labels(ctx) == labels_before
    assert notice_message(ctx) == "No file name — use :w <filename>"
    refute_received {:shutdown, 0}
  end

  test "last Agent tab quit waits for a running file tree operation" do
    ctx = start_editor("")
    file_tab = editor_state(ctx).shell_runtime.state.tab_bar.active_id
    state = put_inactive_agent_tab(ctx, "Agent")
    agent_tab = state.shell_runtime.state.tab_bar.active_id

    :sys.replace_state(ctx.editor, fn state ->
      {:ok, tabs} = TabBar.remove(state.shell_runtime.state.tab_bar, file_tab)
      install_tab_bar(state, tabs)
    end)

    effect = %Minga.Test.EffectProbe{
      test_pid: self(),
      label: :file_tree_busy,
      payloads: [],
      action: :wait
    }

    assert {:ok, _, :running} = MingaEditor.FileTree.Mutation.schedule(editor_state(ctx), effect)
    assert_receive {:effect_started, :file_tree_busy, worker, []}

    quit = fn state -> BufferManagement.execute(state, :quit) end

    :sys.replace_state(ctx.editor, quit)
    assert notice_message(ctx) =~ "File tree operation in progress"
    assert editor_state(ctx).shell_runtime.state.tab_bar.active_id == agent_tab
    refute_received {:shutdown, 0}

    send(worker, {:release_effect, :file_tree_busy})
    assert_receive {:effect_applied, :file_tree_busy, {:completed, []}}
    :sys.replace_state(ctx.editor, quit)
    assert_receive {:shutdown, 0}
  end

  test "force quit reports a failed review swap discard and leaves the generation recoverable",
       %{tmp_dir: root} do
    path = Path.join(root, "discard-failed.txt")
    swap_dir = Path.join(root, "swap")
    File.write!(path, "saved text")
    ctx = start_editor("", swap_dir: swap_dir)

    buffer =
      start_supervised!(
        {BufferProcess,
         file_path: path,
         swap_dir: swap_dir,
         swap_backend: ControllableSwapBackend,
         swap_backend_options: [controller: self()]},
        id: make_ref()
      )

    assert :ok = Buffer.replace_content(buffer, "reviewed later", :agent)
    save = Task.async(fn -> Buffer.save(buffer) end)
    # The save writes its pending review checkpoint before the file, then promotes it.
    assert_receive {:swap_prepare, ^buffer, generation, ^path, "reviewed later"}
    send(buffer, {:swap_prepare_result, generation, :ok})
    assert_receive {:swap_prepare, ^buffer, generation, ^path, ""}
    send(buffer, {:swap_prepare_result, generation, :ok})
    assert :ok = Task.await(save)

    assert :ok = Buffer.replace_content(buffer, "discarded text", :agent)
    send(buffer, :write_swap)
    assert_receive {:swap_prepare, worker, generation, ^path, "discarded text"}
    send(worker, {:swap_prepare_result, generation, :ok})
    assert_receive {:swap_published, ^buffer, ^worker, ^generation, ^path, "discarded text", :ok}

    log =
      ExUnit.CaptureLog.capture_log(fn ->
        quit = Task.async(fn -> send_ex_sync(ctx, "qa!") end)
        assert_receive {:swap_prepare, ^buffer, generation, ^path, ""}
        send(buffer, {:swap_prepare_result, generation, {:error, :disk_full}})
        Task.await(quit)
      end)

    assert_receive {:shutdown, 1}
    refute_received {:shutdown, 0}
    assert log =~ "Quit did not discard the swap for #{path}: :disk_full"

    assert {:ok, %{kind: :dirty}, "discarded text"} =
             Swap.read(Swap.swap_path(path, swap_dir: swap_dir))

    cleanup = Task.async(fn -> BufferProcess.release_swap(buffer, swap_dir) end)
    assert_receive {:swap_prepare, ^buffer, generation, ^path, ""}
    send(buffer, {:swap_prepare_result, generation, :ok})
    assert :ok = Task.await(cleanup)
  end

  test "successful :wq saves and closes the active tab", %{tmp_dir: root} do
    first_path = Path.join(root, "first.txt")
    second_path = Path.join(root, "second.txt")
    File.write!(first_path, "first")
    File.write!(second_path, "second")

    ctx = start_editor("first", file_path: first_path)
    :ok = MingaEditor.open_file(ctx.editor, second_path)
    second_buffer = active_buffer(ctx)
    :ok = Buffer.insert_text(second_buffer, " edited")

    send_ex_sync(ctx, "wq")

    assert File.read!(second_path) == " editedsecond"
    assert [_remaining_tab] = visible_file_tabs(ctx, active_workspace_id(ctx))
    refute "second.txt" in tab_labels(ctx)
    refute_received {:shutdown, 0}
  end

  test "LSP format timeout lets :wq save and close only through the continuation", %{
    tmp_dir: root
  } do
    path = Path.join(root, "lsp-timeout-wq.txt")
    File.write!(path, "file")
    ctx = start_editor("file", file_path: path)
    buffer = active_buffer(ctx)
    client = fake_lsp_client(self())
    Minga.LSP.SyncServer.put_clients(buffer, [client])
    on_exit(fn -> Minga.LSP.SyncServer.remove_buffer(buffer) end)

    assert {:ok, _previous} = BufferProcess.set_option(buffer, :format_on_save, true)
    :ok = Buffer.insert_text(buffer, " edited")

    send_ex_sync(ctx, "wq")

    assert_receive {:format_request, ref, _caller}
    assert File.read!(path) == "file"
    refute_received {:shutdown, 0}

    send(ctx.editor, {:lsp_format_timeout, ref})
    :sys.get_state(ctx.editor)

    assert_receive {:shutdown, 0}
    assert File.read!(path) == " editedfile"
  end

  test "the quit prompt's s formats on save like :w and the native Quit before it saves and quits",
       %{
         tmp_dir: root
       } do
    path = Path.join(root, "quit-prompt-format.txt")
    File.write!(path, "file")
    ctx = start_editor("file", file_path: path)
    buffer = active_buffer(ctx)
    client = fake_lsp_client(self())
    Minga.LSP.SyncServer.put_clients(buffer, [client])
    on_exit(fn -> Minga.LSP.SyncServer.remove_buffer(buffer) end)

    assert {:ok, _previous} = BufferProcess.set_option(buffer, :format_on_save, true)
    :ok = Buffer.insert_text(buffer, " edited")

    send_keys_sync(ctx, "<Space>qq")
    assert %QuitPrompt{origin: :editor, unsaved: 1} = pending_quit(ctx)
    send_keys_sync(ctx, "s")

    assert_receive {:format_request, ref, _caller}
    assert File.read!(path) == "file"
    refute_received {:shutdown, 0}

    send(ctx.editor, {:lsp_response, ref, {:ok, []}})
    :sys.get_state(ctx.editor)

    assert_receive {:shutdown, 0}
    assert File.read!(path) == " editedfile"
  end

  test "async :wq restores the completion-time active file tab after the user switches tabs", %{
    tmp_dir: root
  } do
    first_path = Path.join(root, "first.txt")
    c_path = Path.join(root, "c.txt")
    b_path = Path.join(root, "b.txt")
    File.write!(first_path, "first")
    File.write!(c_path, "c")
    File.write!(b_path, "b")

    ctx = start_editor("first", file_path: first_path)
    first_buffer = active_buffer(ctx)
    client = fake_lsp_client(self())
    Minga.LSP.SyncServer.put_clients(first_buffer, [client])
    on_exit(fn -> Minga.LSP.SyncServer.remove_buffer(first_buffer) end)

    assert {:ok, _previous} = BufferProcess.set_option(first_buffer, :format_on_save, true)
    :ok = Buffer.insert_text(first_buffer, " edited")
    :ok = MingaEditor.open_file(ctx.editor, c_path)
    c_buffer = active_buffer(ctx)
    :ok = MingaEditor.open_file(ctx.editor, b_path)
    b_buffer = active_buffer(ctx)
    run_command(ctx, "tab_prev")
    assert active_buffer(ctx) == c_buffer
    run_command(ctx, "tab_prev")
    assert active_buffer(ctx) == first_buffer

    send_ex_sync(ctx, "wq")

    assert_receive {:format_request, ref, _caller}
    assert File.read!(first_path) == "first"
    run_command(ctx, "tab_next")
    run_command(ctx, "tab_next")
    assert active_buffer(ctx) == b_buffer

    send(ctx.editor, {:lsp_format_timeout, ref})
    :sys.get_state(ctx.editor)

    assert File.read!(first_path) == " editedfirst"
    refute "first.txt" in tab_labels(ctx)
    assert "c.txt" in tab_labels(ctx)
    assert "b.txt" in tab_labels(ctx)
    assert active_buffer(ctx) == b_buffer
    refute_received {:shutdown, 0}
  end

  test "async :wq restores a completion-time active agent tab without shutdown", %{
    tmp_dir: root
  } do
    first_path = Path.join(root, "first.txt")
    c_path = Path.join(root, "c.txt")
    File.write!(first_path, "first")
    File.write!(c_path, "c")

    ctx = start_editor("first", file_path: first_path)
    first_buffer = active_buffer(ctx)
    client = fake_lsp_client(self())
    Minga.LSP.SyncServer.put_clients(first_buffer, [client])
    on_exit(fn -> Minga.LSP.SyncServer.remove_buffer(first_buffer) end)

    assert {:ok, _previous} = BufferProcess.set_option(first_buffer, :format_on_save, true)
    :ok = Buffer.insert_text(first_buffer, " edited")
    :ok = MingaEditor.open_file(ctx.editor, c_path)
    c_buffer = active_buffer(ctx)
    state = put_inactive_agent_tab(ctx, "Agent B")
    agent_tab_id = state.shell_runtime.state.tab_bar.active_id
    run_command(ctx, "tab_prev")
    assert active_buffer(ctx) == c_buffer
    run_command(ctx, "tab_prev")
    assert active_buffer(ctx) == first_buffer

    send_ex_sync(ctx, "wq")

    assert_receive {:format_request, ref, _caller}
    :sys.replace_state(ctx.editor, &MingaEditor.TabWorkflow.switch(&1, agent_tab_id))
    assert TabBar.active(editor_state(ctx).shell_runtime.state.tab_bar).kind == :agent
    send(ctx.editor, {:lsp_format_timeout, ref})
    :sys.get_state(ctx.editor)

    tb = editor_state(ctx).shell_runtime.state.tab_bar
    assert File.read!(first_path) == " editedfirst"
    refute "first.txt" in tab_labels(ctx)
    assert "c.txt" in tab_labels(ctx)
    assert TabBar.active(tb).kind == :agent
    assert tb.active_id == agent_tab_id
    refute_received {:shutdown, 0}
  end

  test "async :wq with the last file tab restores a completion-time active agent tab", %{
    tmp_dir: root
  } do
    first_path = Path.join(root, "first.txt")
    File.write!(first_path, "first")

    ctx = start_editor("first", file_path: first_path)
    first_buffer = active_buffer(ctx)
    client = fake_lsp_client(self())
    Minga.LSP.SyncServer.put_clients(first_buffer, [client])
    on_exit(fn -> Minga.LSP.SyncServer.remove_buffer(first_buffer) end)

    assert {:ok, _previous} = BufferProcess.set_option(first_buffer, :format_on_save, true)
    :ok = Buffer.insert_text(first_buffer, " edited")
    first_tab_id = editor_state(ctx).shell_runtime.state.tab_bar.active_id
    state = put_inactive_agent_tab(ctx, "Agent B")
    agent_tab_id = state.shell_runtime.state.tab_bar.active_id
    :sys.replace_state(ctx.editor, &MingaEditor.TabWorkflow.switch(&1, first_tab_id))
    assert active_buffer(ctx) == first_buffer

    send_ex_sync(ctx, "wq")

    assert_receive {:format_request, ref, _caller}
    :sys.replace_state(ctx.editor, &MingaEditor.TabWorkflow.switch(&1, agent_tab_id))
    send(ctx.editor, {:lsp_format_timeout, ref})
    :sys.get_state(ctx.editor)

    tb = editor_state(ctx).shell_runtime.state.tab_bar
    assert File.read!(first_path) == " editedfirst"
    refute "first.txt" in tab_labels(ctx)
    assert TabBar.active(tb).kind == :agent
    assert tb.active_id == agent_tab_id
    refute_received {:shutdown, 0}
  end

  test "async :wq falls back when the completion-time preferred tab disappeared", %{
    tmp_dir: root
  } do
    first_path = Path.join(root, "first.txt")
    c_path = Path.join(root, "c.txt")
    b_path = Path.join(root, "b.txt")
    File.write!(first_path, "first")
    File.write!(c_path, "c")
    File.write!(b_path, "b")

    ctx = start_editor("first", file_path: first_path)
    first_buffer = active_buffer(ctx)
    client = fake_lsp_client(self())
    Minga.LSP.SyncServer.put_clients(first_buffer, [client])
    on_exit(fn -> Minga.LSP.SyncServer.remove_buffer(first_buffer) end)

    assert {:ok, _previous} = BufferProcess.set_option(first_buffer, :format_on_save, true)
    :ok = Buffer.insert_text(first_buffer, " edited")
    :ok = MingaEditor.open_file(ctx.editor, c_path)
    c_buffer = active_buffer(ctx)
    c_tab_id = editor_state(ctx).shell_runtime.state.tab_bar.active_id
    :ok = MingaEditor.open_file(ctx.editor, b_path)
    b_tab_id = editor_state(ctx).shell_runtime.state.tab_bar.active_id
    run_command(ctx, "tab_prev")
    run_command(ctx, "tab_prev")
    assert active_buffer(ctx) == first_buffer

    send_ex_sync(ctx, "wq")

    assert_receive {:format_request, ref, _caller}

    :sys.replace_state(ctx.editor, fn state ->
      {:ok, tb} = TabBar.remove(state.shell_runtime.state.tab_bar, b_tab_id)
      state |> install_tab_bar(tb) |> MingaEditor.TabWorkflow.switch(c_tab_id)
    end)

    assert active_buffer(ctx) == c_buffer

    send(ctx.editor, {:lsp_format_timeout, ref})
    :sys.get_state(ctx.editor)

    assert File.read!(first_path) == " editedfirst"
    refute "first.txt" in tab_labels(ctx)
    assert "c.txt" in tab_labels(ctx)
    refute "b.txt" in tab_labels(ctx)
    assert active_buffer(ctx) == c_buffer
    refute_received {:shutdown, 0}
  end

  test "async :wq completion does not close the current tab when the origin tab disappeared", %{
    tmp_dir: root
  } do
    first_path = Path.join(root, "first.txt")
    second_path = Path.join(root, "second.txt")
    File.write!(first_path, "first")
    File.write!(second_path, "second")

    ctx = start_editor("first", file_path: first_path)
    first_buffer = active_buffer(ctx)
    client = fake_lsp_client(self())
    Minga.LSP.SyncServer.put_clients(first_buffer, [client])
    on_exit(fn -> Minga.LSP.SyncServer.remove_buffer(first_buffer) end)

    assert {:ok, _previous} = BufferProcess.set_option(first_buffer, :format_on_save, true)
    :ok = Buffer.insert_text(first_buffer, " edited")
    origin_tab_id = :sys.get_state(ctx.editor).shell_runtime.state.tab_bar.active_id
    :ok = MingaEditor.open_file(ctx.editor, second_path)
    second_buffer = active_buffer(ctx)
    run_command(ctx, "tab_prev")

    send_ex_sync(ctx, "wq")

    assert_receive {:format_request, ref, _caller}
    run_command(ctx, "tab_next")
    assert active_buffer(ctx) == second_buffer

    :sys.replace_state(ctx.editor, fn state ->
      {:ok, tb} = TabBar.remove(state.shell_runtime.state.tab_bar, origin_tab_id)
      install_tab_bar(state, tb)
    end)

    send(ctx.editor, {:lsp_format_timeout, ref})
    :sys.get_state(ctx.editor)

    assert File.read!(first_path) == " editedfirst"
    refute "first.txt" in tab_labels(ctx)
    assert "second.txt" in tab_labels(ctx)
    assert active_buffer(ctx) == second_buffer
    refute_received {:shutdown, 0}
  end

  test "failed :wqa does not shut down and stops before later buffers", %{tmp_dir: root} do
    later_path = Path.join(root, "later.txt")
    File.write!(later_path, "later")

    ctx = start_editor("")
    first_buffer = active_buffer(ctx)
    :ok = Buffer.insert_text(first_buffer, "first")
    :ok = MingaEditor.open_file(ctx.editor, later_path)
    later_buffer = active_buffer(ctx)
    :ok = Buffer.insert_text(later_buffer, " changed")

    send_ex_sync(ctx, "wqa")

    refute_received {:shutdown, 0}
    assert Buffer.dirty?(later_buffer)
    assert File.read!(later_path) == "later"
  end

  test "successful :wqa saves every current-workspace dirty buffer and invokes shutdown", %{
    tmp_dir: root
  } do
    first_path = Path.join(root, "first.txt")
    second_path = Path.join(root, "second.txt")
    File.write!(first_path, "first")
    File.write!(second_path, "second")

    ctx = start_editor("first", file_path: first_path)
    first_buffer = active_buffer(ctx)
    :ok = MingaEditor.open_file(ctx.editor, second_path)
    second_buffer = active_buffer(ctx)
    :ok = Buffer.insert_text(first_buffer, " edited")
    :ok = Buffer.insert_text(second_buffer, " edited")

    send_ex_sync(ctx, "wqa")

    assert File.read!(first_path) == " editedfirst"
    assert File.read!(second_path) == " editedsecond"
    refute Buffer.dirty?(first_buffer)
    refute Buffer.dirty?(second_buffer)
    assert_received {:shutdown, 0}
  end

  test "successful :wqa saves dirty inactive-tab-only buffer and invokes shutdown", %{
    tmp_dir: root
  } do
    active_path = Path.join(root, "active.txt")
    inactive_path = Path.join(root, "inactive.txt")
    File.write!(active_path, "active")
    File.write!(inactive_path, "inactive")

    ctx = start_editor("active", file_path: active_path)
    {:ok, inactive_buffer} = BufferProcess.start_link(file_path: inactive_path)
    :ok = Buffer.insert_text(inactive_buffer, " edited")
    put_inactive_file_tab(ctx, inactive_buffer, "inactive.txt")

    send_ex_sync(ctx, "wqa")

    assert File.read!(inactive_path) == " editedinactive"
    refute Buffer.dirty?(inactive_buffer)
    assert_received {:shutdown, 0}
  end

  test "native clean quit proceeds through the editor input handler without a prompt" do
    ctx = start_editor("")
    assert {:ok, event} = Protocol.decode_event(<<0x0D, 10::32>>)

    send(ctx.editor, {:minga_input, event})
    state = editor_state(ctx)

    assert state.session.application_quit == {:proceeding, 10}
    assert_received {:shutdown, 0}
  end

  test "native dirty quit ignores confirm_quit false and Cancel preserves the buffer" do
    ctx = start_editor("draft")
    buffer = active_buffer(ctx)
    :ok = Buffer.insert_text(buffer, " changed")
    state = editor_state(ctx)

    previous_confirm_quit =
      Minga.Config.Options.get(state.interaction.options_server, :confirm_quit)

    on_exit(fn ->
      Minga.Config.Options.set(
        state.interaction.options_server,
        :confirm_quit,
        previous_confirm_quit
      )
    end)

    assert {:ok, false} =
             Minga.Config.Options.set(state.interaction.options_server, :confirm_quit, false)

    state = BufferManagement.handle_application_quit_request(state, 11)
    assert state.session.application_quit == {:awaiting_decision, 11}
    assert %QuitPrompt{origin: {:application, 11}, unsaved: 1} = state.session.pending_quit
    refute_received {:shutdown, 0}

    state = BufferManagement.execute(state, :quit_prompt_cancel)
    assert state.session.application_quit == :idle
    assert state.session.pending_quit == nil
    assert Buffer.dirty?(buffer)
    assert Buffer.content(buffer) == " changeddraft"
    refute_received {:shutdown, 0}
  end

  test "native quit inventories dirty inactive buffers", %{tmp_dir: root} do
    active_path = Path.join(root, "native-active.txt")
    inactive_path = Path.join(root, "native-inactive.txt")
    File.write!(active_path, "active")
    File.write!(inactive_path, "inactive")

    ctx = start_editor("active", file_path: active_path)
    {:ok, inactive_buffer} = BufferProcess.start_link(file_path: inactive_path)
    :ok = Buffer.insert_text(inactive_buffer, " edited")
    state = put_inactive_file_tab(ctx, inactive_buffer, "native-inactive.txt")

    state = BufferManagement.handle_application_quit_request(state, 12)

    assert state.session.application_quit == {:awaiting_decision, 12}
    assert Buffer.dirty?(inactive_buffer)
    refute_received {:shutdown, 0}
  end

  test "native quit shows the quit prompt only once Needs decision is delivered under backpressure" do
    ctx = start_editor("draft")
    buffer = active_buffer(ctx)
    :ok = Buffer.insert_text(buffer, " changed")
    port = lifecycle_port(self(), [:unwritable, :accepted, :accepted])
    state = install_lifecycle_port(editor_state(ctx), port)

    state = BufferManagement.handle_application_quit_request(state, 31)

    assert state.session.application_quit == {:responding, 31, :inventory, :needs_decision}

    # The prompt waits until the frontend has Needs decision, so no answer can arrive before the request waits for it.
    assert state.session.pending_quit == nil
    assert_receive {:lifecycle_attempt, :unwritable, <<0x1A, _::binary>>}
    assert_receive {:retry_application_quit_response, 31, :needs_decision, 1, "", ""}

    state =
      BufferManagement.retry_application_quit_response(state, 31, :needs_decision, 1, "", "")

    assert state.session.application_quit == {:awaiting_decision, 31}
    assert_receive {:lifecycle_attempt, :accepted, <<0x1A, _::binary>>}
    assert %QuitPrompt{origin: {:application, 31}} = state.session.pending_quit

    state = BufferManagement.execute(state, :quit_prompt_cancel)

    assert state.session.pending_quit == nil
    assert state.session.application_quit == :idle
    assert_receive {:lifecycle_attempt, :accepted, <<0x1A, _::binary>>}
    assert Buffer.dirty?(buffer)
    refute_received {:shutdown, 0}
  end

  test "native clean quit re-inventories buffers before retrying Proceeding admission" do
    ctx = start_editor("clean")
    buffer = active_buffer(ctx)
    port = lifecycle_port(self(), [:unwritable, :accepted, :accepted])
    state = install_lifecycle_port(editor_state(ctx), port)

    state = BufferManagement.handle_application_quit_request(state, 32)

    assert state.session.application_quit == {:responding, 32, :inventory, :proceeding}
    assert_receive {:lifecycle_attempt, :unwritable, <<0x1A, _::binary>>}
    refute_received {:shutdown, 0}

    assert_receive {:retry_application_quit_response, 32, :proceeding, 0, "", ""}
    :ok = Buffer.insert_text(buffer, " changed")

    state =
      BufferManagement.retry_application_quit_response(
        state,
        32,
        :proceeding,
        0,
        "",
        ""
      )

    assert state.session.application_quit == {:awaiting_decision, 32}
    assert %QuitPrompt{origin: {:application, 32}, unsaved: 1} = state.session.pending_quit

    assert_receive {:lifecycle_attempt, :accepted,
                    <<0x1A, _payload_size::16, 32::32, 0, _::binary>>}

    refute_received {:shutdown, 0}

    state = BufferManagement.execute(state, :quit_prompt_discard)

    assert state.session.application_quit == {:proceeding, 32}
    assert_received {:shutdown, 0}
  end

  test "native Save re-saves buffers changed before retrying Proceeding admission", %{
    tmp_dir: root
  } do
    path = Path.join(root, "native-save-backpressure.txt")
    File.write!(path, "original")
    ctx = start_editor("original", file_path: path)
    buffer = active_buffer(ctx)
    :ok = Buffer.insert_text(buffer, " first")
    port = lifecycle_port(self(), [:accepted, :unwritable, :accepted])
    state = install_lifecycle_port(editor_state(ctx), port)

    state = BufferManagement.handle_application_quit_request(state, 38)
    assert state.session.application_quit == {:awaiting_decision, 38}
    assert_receive {:lifecycle_attempt, :accepted, <<0x1A, _::binary>>}

    state = BufferManagement.execute(state, :quit_prompt_save)
    assert state.session.application_quit == {:responding, 38, :save, :proceeding}
    assert_receive {:lifecycle_attempt, :unwritable, <<0x1A, _::binary>>}
    refute_received {:shutdown, 0}
    assert_receive {:retry_application_quit_response, 38, :proceeding, 0, "", ""}

    :ok = Buffer.insert_text(buffer, " second")
    assert Buffer.dirty?(buffer)

    state =
      BufferManagement.retry_application_quit_response(
        state,
        38,
        :proceeding,
        0,
        "",
        ""
      )

    assert state.session.application_quit == {:proceeding, 38}
    refute Buffer.dirty?(buffer)
    assert File.read!(path) == Buffer.content(buffer)
    assert_receive {:lifecycle_attempt, :accepted, <<0x1A, _::binary>>}
    assert_received {:shutdown, 0}
  end

  test "native Discard preserves authorization while Proceeding admission is retried", %{
    tmp_dir: root
  } do
    path = Path.join(root, "native-discard-backpressure.txt")
    File.write!(path, "original")
    ctx = start_editor("original", file_path: path)
    buffer = active_buffer(ctx)
    :ok = Buffer.insert_text(buffer, " first")
    port = lifecycle_port(self(), [:accepted, :unwritable, :accepted])
    state = install_lifecycle_port(editor_state(ctx), port)

    state = BufferManagement.handle_application_quit_request(state, 39)
    assert_receive {:lifecycle_attempt, :accepted, <<0x1A, _::binary>>}
    state = BufferManagement.execute(state, :quit_prompt_discard)

    assert state.session.application_quit == {:responding, 39, :discard, :proceeding}
    assert_receive {:lifecycle_attempt, :unwritable, <<0x1A, _::binary>>}
    refute_received {:shutdown, 0}
    assert_receive {:retry_application_quit_response, 39, :proceeding, 0, "", ""}

    :ok = Buffer.insert_text(buffer, " second")

    state =
      BufferManagement.retry_application_quit_response(
        state,
        39,
        :proceeding,
        0,
        "",
        ""
      )

    assert state.session.application_quit == {:proceeding, 39}
    assert Buffer.dirty?(buffer)
    assert File.read!(path) == "original"
    assert_receive {:lifecycle_attempt, :accepted, <<0x1A, _::binary>>}
    assert_received {:shutdown, 0}
  end

  test "disconnected transport cancels without a prompt, and cancels a clean quit, without shutdown" do
    dirty_ctx = start_editor("draft")
    dirty_buffer = active_buffer(dirty_ctx)
    :ok = Buffer.insert_text(dirty_buffer, " changed")
    dirty_state = install_lifecycle_port(editor_state(dirty_ctx), nil)

    dirty_state = BufferManagement.handle_application_quit_request(dirty_state, 33)
    assert dirty_state.session.pending_quit == nil
    dirty_state = BufferManagement.execute(dirty_state, :quit_prompt_discard)

    assert dirty_state.session.application_quit == :idle
    assert state_notice_message(dirty_state) =~ "frontend communication is unavailable"
    refute_received {:shutdown, 0}

    clean_ctx = start_editor("clean")
    clean_state = install_lifecycle_port(editor_state(clean_ctx), nil)

    clean_state = BufferManagement.handle_application_quit_request(clean_state, 34)

    assert clean_state.session.application_quit == :idle
    assert state_notice_message(clean_state) =~ "frontend communication is unavailable"
    refute_received {:shutdown, 0}
  end

  test "native Save refuses an untitled buffer and permits retry" do
    ctx = start_editor("draft")
    buffer = active_buffer(ctx)
    :ok = Buffer.insert_text(buffer, " changed")

    state = editor_state(ctx)
    state = BufferManagement.handle_application_quit_request(state, 13)
    state = BufferManagement.handle_application_quit_decision(state, 13, :save)

    assert state.session.application_quit == :idle
    assert Buffer.dirty?(buffer)
    assert state_notice_message(state) =~ "A destination is required"
    refute_received {:shutdown, 0}

    retried = BufferManagement.handle_application_quit_request(state, 14)
    assert retried.session.application_quit == {:awaiting_decision, 14}
  end

  test "native Save writes every dirty buffer before orderly shutdown", %{tmp_dir: root} do
    first_path = Path.join(root, "native-first.txt")
    second_path = Path.join(root, "native-second.txt")
    File.write!(first_path, "first")
    File.write!(second_path, "second")

    ctx = start_editor("first", file_path: first_path)
    first_buffer = active_buffer(ctx)
    :ok = MingaEditor.open_file(ctx.editor, second_path)
    second_buffer = active_buffer(ctx)
    :ok = Buffer.insert_text(first_buffer, " edited")
    :ok = Buffer.insert_text(second_buffer, " edited")

    state = editor_state(ctx)
    state = BufferManagement.handle_application_quit_request(state, 15)
    state = BufferManagement.handle_application_quit_decision(state, 15, :save)

    assert state.session.application_quit == {:proceeding, 15}
    assert File.read!(first_path) == " editedfirst"
    assert File.read!(second_path) == " editedsecond"
    refute Buffer.dirty?(first_buffer)
    refute Buffer.dirty?(second_buffer)
    assert_received {:shutdown, 0}
  end

  test "native Save waits for asynchronous formatting response before shutdown", %{
    tmp_dir: root
  } do
    path = Path.join(root, "native-async.txt")
    File.write!(path, "original")
    ctx = start_editor("original", file_path: path)
    buffer = active_buffer(ctx)
    client = fake_lsp_client(self())
    Minga.LSP.SyncServer.put_clients(buffer, [client])
    on_exit(fn -> Minga.LSP.SyncServer.remove_buffer(buffer) end)
    assert {:ok, _previous} = BufferProcess.set_option(buffer, :format_on_save, true)
    :ok = Buffer.insert_text(buffer, " edited")

    assert {:ok, request} = Protocol.decode_event(<<0x0D, 20::32>>)
    assert {:ok, save} = Protocol.decode_event(<<0x0E, 20::32, 0>>)
    assert {:ok, duplicate_discard} = Protocol.decode_event(<<0x0E, 20::32, 1>>)
    assert {:ok, duplicate_cancel} = Protocol.decode_event(<<0x0E, 20::32, 2>>)
    send(ctx.editor, {:minga_input, request})
    assert editor_state(ctx).session.application_quit == {:awaiting_decision, 20}
    send(ctx.editor, {:minga_input, save})

    assert_receive {:format_request, ref, _caller}
    send(ctx.editor, {:minga_input, duplicate_discard})
    send(ctx.editor, {:minga_input, duplicate_cancel})
    assert editor_state(ctx).session.application_quit == {:saving, 20}
    refute_received {:shutdown, 0}
    assert File.read!(path) == "original"

    send(ctx.editor, {:lsp_response, ref, {:ok, []}})
    state = editor_state(ctx)

    assert state.session.application_quit == {:proceeding, 20}
    assert File.read!(path) == " editedoriginal"
    assert_received {:shutdown, 0}
  end

  test "native Save cancels when the configured formatter executable is missing", %{
    tmp_dir: root
  } do
    path = Path.join(root, "native-missing-formatter.ex")
    File.write!(path, "original")
    Options.set_for_filetype(:elixir, :formatter, "minga-missing-formatter-for-quit-test")
    on_exit(&reset_options/0)
    ctx = start_editor("original", file_path: path)
    buffer = active_buffer(ctx)
    assert Buffer.filetype(buffer) == :elixir
    assert {:ok, _previous} = BufferProcess.set_option(buffer, :format_on_save, true)
    :ok = Buffer.insert_text(buffer, " edited")

    state = editor_state(ctx)
    state = BufferManagement.handle_application_quit_request(state, 35)
    state = BufferManagement.handle_application_quit_decision(state, 35, :save)

    assert state.session.application_quit == :idle
    assert Buffer.dirty?(buffer)
    assert File.read!(path) == "original"

    assert state_notice_message(state) =~
             "formatter not found: minga-missing-formatter-for-quit-test"

    refute_received {:shutdown, 0}
  end

  test "native Save cancels when the formatter scheduler is unavailable", %{tmp_dir: root} do
    path = Path.join(root, "native-unavailable-scheduler.ex")
    File.write!(path, "original")
    Options.set_for_filetype(:elixir, :formatter, "cat")
    on_exit(&reset_options/0)
    ctx = start_editor("original", file_path: path)
    buffer = active_buffer(ctx)
    assert {:ok, _previous} = BufferProcess.set_option(buffer, :format_on_save, true)
    :ok = Buffer.insert_text(buffer, " edited")

    state = %{editor_state(ctx) | effect_scheduler: nil}
    state = BufferManagement.handle_application_quit_request(state, 36)
    state = BufferManagement.handle_application_quit_decision(state, 36, :save)

    assert state.session.application_quit == :idle
    assert Buffer.dirty?(buffer)
    assert File.read!(path) == "original"
    assert state_notice_message(state) =~ "formatter scheduler unavailable"
    refute_received {:shutdown, 0}
  end

  test "native Save cancels when the formatter scheduler rejects admission", %{tmp_dir: root} do
    path = Path.join(root, "native-rejected-format.ex")
    File.write!(path, "original")
    Options.set_for_filetype(:elixir, :formatter, "cat")
    on_exit(&reset_options/0)
    ctx = start_editor("original", file_path: path)
    buffer = active_buffer(ctx)
    assert {:ok, _previous} = BufferProcess.set_option(buffer, :format_on_save, true)
    :ok = Buffer.insert_text(buffer, " edited")
    scheduler = rejecting_effect_scheduler(self(), :owner_unavailable)

    state = %{editor_state(ctx) | effect_scheduler: scheduler}
    state = BufferManagement.handle_application_quit_request(state, 37)
    state = BufferManagement.handle_application_quit_decision(state, 37, :save)

    assert_receive {:format_schedule_rejected, :owner_unavailable}
    assert state.session.application_quit == :idle
    assert Buffer.dirty?(buffer)
    assert File.read!(path) == "original"
    assert state_notice_message(state) =~ "format was not scheduled: owner_unavailable"
    refute_received {:shutdown, 0}
  end

  test "native Save includes a dirty buffer opened while the chooser is pending", %{tmp_dir: root} do
    first_path = Path.join(root, "native-chooser-first.txt")
    replacement_path = Path.join(root, "native-chooser-replacement.txt")
    File.write!(first_path, "first")
    File.write!(replacement_path, "replacement")
    ctx = start_editor("first", file_path: first_path)
    first_buffer = active_buffer(ctx)
    :ok = Buffer.insert_text(first_buffer, " edited")

    assert {:ok, request} = Protocol.decode_event(<<0x0D, 21::32>>)
    assert {:ok, save} = Protocol.decode_event(<<0x0E, 21::32, 0>>)
    send(ctx.editor, {:minga_input, request})
    assert editor_state(ctx).session.application_quit == {:awaiting_decision, 21}

    :ok = MingaEditor.open_file(ctx.editor, replacement_path)
    replacement_buffer = active_buffer(ctx)
    :ok = Buffer.insert_text(replacement_buffer, " edited")
    send(ctx.editor, {:minga_input, save})
    state = editor_state(ctx)

    assert state.session.application_quit == {:proceeding, 21}
    assert File.read!(first_path) == " editedfirst"
    assert File.read!(replacement_path) == " editedreplacement"
    assert_received {:shutdown, 0}
  end

  test "native Save failure identifies the buffer and keeps every buffer open", %{tmp_dir: root} do
    path = Path.join(root, "native-conflict.txt")
    File.write!(path, "original")
    ctx = start_editor("original", file_path: path)
    buffer = active_buffer(ctx)
    :ok = Buffer.insert_text(buffer, " edited")
    File.write!(path, "external")

    state = editor_state(ctx)
    state = BufferManagement.handle_application_quit_request(state, 16)
    state = BufferManagement.handle_application_quit_decision(state, 16, :save)

    assert state.session.application_quit == :idle
    assert Buffer.dirty?(buffer)
    assert Buffer.content(buffer) == " editedoriginal"

    assert state_notice_message(state) ==
             "Quit cancelled: native-conflict.txt: file changed outside Minga"

    assert File.read!(path) == "external"
    refute_received {:shutdown, 0}
  end

  test "native Discard explicitly cancels wait requests before shutdown", %{tmp_dir: root} do
    path = Path.join(root, "native-discard.txt")
    File.write!(path, "original")
    ctx = start_editor("original", file_path: path)
    buffer = active_buffer(ctx)
    :ok = Buffer.insert_text(buffer, " edited")
    request_id = "native-discard-#{System.unique_integer([:positive])}"
    :ok = WaitRequests.register(buffer, path, request_id, self())

    state = editor_state(ctx)
    state = BufferManagement.handle_application_quit_request(state, 17)
    state = BufferManagement.handle_application_quit_decision(state, 17, :discard)

    assert state.session.application_quit == {:proceeding, 17}

    assert_receive %WaitRequestCompletion{
      request_id: ^request_id,
      outcome: {:cancelled, "discarded after native quit confirmation"}
    }

    assert File.read!(path) == "original"
    assert_received {:shutdown, 0}
  end

  test "duplicate and stale native requests and decisions cannot resolve the pending attempt" do
    ctx = start_editor("draft")
    buffer = active_buffer(ctx)
    :ok = Buffer.insert_text(buffer, " changed")
    state = editor_state(ctx)

    state = BufferManagement.handle_application_quit_request(state, 18)
    duplicate = BufferManagement.handle_application_quit_request(state, 18)
    stale_request = BufferManagement.handle_application_quit_request(duplicate, 19)

    stale_decision =
      BufferManagement.handle_application_quit_decision(stale_request, 19, :discard)

    assert duplicate.session.application_quit == {:awaiting_decision, 18}
    assert stale_request.session.application_quit == {:awaiting_decision, 18}
    assert stale_decision.session.application_quit == {:awaiting_decision, 18}
    assert Buffer.dirty?(buffer)
    refute_received {:shutdown, 0}
  end

  test ":quit_all asks for confirmation when only inactive tab inventory is dirty", %{
    tmp_dir: root
  } do
    active_path = Path.join(root, "active.txt")
    inactive_path = Path.join(root, "inactive.txt")
    File.write!(active_path, "active")
    File.write!(inactive_path, "inactive")

    ctx = start_editor("active", file_path: active_path)
    {:ok, inactive_buffer} = BufferProcess.start_link(file_path: inactive_path)
    :ok = Buffer.insert_text(inactive_buffer, " edited")
    state = put_inactive_file_tab(ctx, inactive_buffer, "inactive.txt")

    result = BufferManagement.execute(state, :quit_all)

    assert %QuitPrompt{origin: :editor, unsaved: 1, working: []} = result.session.pending_quit
    refute_received {:shutdown, 0}
  end

  test "confirmed :quit_all cancels wait requests for dirty inactive tab inventory", %{
    tmp_dir: root
  } do
    active_path = Path.join(root, "active.txt")
    inactive_path = Path.join(root, "inactive.txt")
    File.write!(active_path, "active")
    File.write!(inactive_path, "inactive")

    ctx = start_editor("active", file_path: active_path)
    {:ok, inactive_buffer} = BufferProcess.start_link(file_path: inactive_path)
    :ok = Buffer.insert_text(inactive_buffer, " edited")
    state = put_inactive_file_tab(ctx, inactive_buffer, "inactive.txt")
    request_id = "save-quit-test-#{System.unique_integer([:positive])}"
    :ok = WaitRequests.register(inactive_buffer, inactive_path, request_id, self())

    state =
      state
      |> BufferManagement.execute(:quit_all)
      |> BufferManagement.execute(:quit_prompt_discard)

    assert %EditorState{} = state

    assert_receive %WaitRequestCompletion{
      request_id: ^request_id,
      outcome: {:cancelled, "discarded after quit confirmation"}
    }

    assert_received {:shutdown, 0}
  end

  test "active buffer exit is a failed :wq" do
    ctx = start_editor("")
    state = editor_state(ctx)
    buffer = state.workspace.buffers.active
    monitor_ref = Process.monitor(buffer)
    :ok = GenServer.stop(buffer)
    assert_receive {:DOWN, ^monitor_ref, :process, ^buffer, _reason}

    result = BufferManagement.execute(state, {:execute_ex_command, {:save_quit, []}})

    assert %EditorState{} = result

    assert String.starts_with?(
             MingaEditor.Shell.Traditional.NoticeWorkflow.message(result),
             "Save failed:"
           )

    refute_received {:shutdown, 0}
  end

  test "buffer exit stops :wqa without shutdown" do
    ctx = start_editor("")
    state = editor_state(ctx)
    buffer = state.workspace.buffers.active
    monitor_ref = Process.monitor(buffer)
    :ok = GenServer.stop(buffer)
    assert_receive {:DOWN, ^monitor_ref, :process, ^buffer, _reason}

    result = BufferManagement.execute(state, {:execute_ex_command, {:save_quit_all, []}})

    assert %EditorState{} = result
    refute_received {:shutdown, 0}
  end

  describe "quit prompt" do
    test "SPC q q, :qa and :q on the last tab quit at once when nothing is at stake" do
      for command <- [:quit_all, :quit] do
        ctx = start_editor("clean")

        state = BufferManagement.execute(editor_state(ctx), command)

        assert state.session.pending_quit == nil
        assert_received {:shutdown, 0}
      end
    end

    test ":q with another tab open closes the tab without asking, even with unsaved text", %{
      tmp_dir: root
    } do
      other_path = Path.join(root, "other.txt")
      File.write!(other_path, "other")
      ctx = start_editor("draft")
      :ok = Buffer.insert_text(active_buffer(ctx), " changed")
      {:ok, other} = BufferProcess.start_link(file_path: other_path)
      _state = put_inactive_file_tab(ctx, other, "other.txt")
      tabs_before = length(tab_labels(ctx))

      state = BufferManagement.execute(editor_state(ctx), :quit)

      assert state.session.pending_quit == nil
      assert length(TabBar.visible_file_tabs(state.shell_runtime.state.tab_bar)) < tabs_before
      refute_received {:shutdown, 0}
    end

    test "s saves every unsaved file, then quits", %{tmp_dir: root} do
      path = Path.join(root, "save.txt")
      other_path = Path.join(root, "other.txt")
      File.write!(path, "original")
      File.write!(other_path, "other")
      ctx = start_editor("original", file_path: path)
      :ok = Buffer.insert_text(active_buffer(ctx), "saved ")
      {:ok, other} = BufferProcess.start_link(file_path: other_path)
      :ok = Buffer.insert_text(other, "also ")
      state = put_inactive_file_tab(ctx, other, "other.txt")

      state = BufferManagement.execute(state, :quit_all)
      assert %QuitPrompt{origin: :editor, unsaved: 2} = state.session.pending_quit
      refute_received {:shutdown, 0}

      state = MingaEditor.Input.Router.route_key(state, ?s, 0)

      assert state.session.pending_quit == nil
      assert File.read!(path) == "saved original"
      assert File.read!(other_path) == "also other"
      assert_received {:shutdown, 0}
    end

    test "s cancels the quit and says why when a file cannot be saved" do
      ctx = start_editor("")
      send_ex_sync(ctx, "new")
      :ok = Buffer.insert_text(active_buffer(ctx), "untitled")

      state =
        editor_state(ctx)
        |> BufferManagement.execute(:quit_all)
        |> MingaEditor.Input.Router.route_key(?s, 0)

      assert state.session.pending_quit == nil
      assert state_notice_message(state) =~ "Quit cancelled:"
      assert state_notice_message(state) =~ "Use :w <filename> before quitting"
      assert Buffer.dirty?(active_buffer(ctx))
      refute_received {:shutdown, 0}
    end

    test "d drops your unsaved edits and quits", %{tmp_dir: root} do
      path = Path.join(root, "discard.txt")
      File.write!(path, "original")
      ctx = start_editor("original", file_path: path)
      :ok = Buffer.insert_text(active_buffer(ctx), "dropped ")

      state =
        editor_state(ctx)
        |> BufferManagement.execute(:quit)
        |> MingaEditor.Input.Router.route_key(?d, 0)

      assert state.session.pending_quit == nil
      assert File.read!(path) == "original"
      assert_received {:shutdown, 0}
    end

    test "esc cancels and keeps everything; other keys do nothing", %{tmp_dir: root} do
      path = Path.join(root, "cancel.txt")
      File.write!(path, "original")
      ctx = start_editor("original", file_path: path)
      buffer = active_buffer(ctx)
      :ok = Buffer.insert_text(buffer, "kept ")

      state = BufferManagement.execute(editor_state(ctx), :quit_all)
      prompt = state.session.pending_quit

      for key <- [?y, ?n, ?q, ?x] do
        assert MingaEditor.Input.Router.route_key(state, key, 0).session.pending_quit == prompt
      end

      assert MingaEditor.Input.Router.route_key(state, ?s, 0x02).session.pending_quit == prompt

      state = MingaEditor.Input.Router.route_key(state, 27, 0)

      assert state.session.pending_quit == nil
      assert Buffer.content(buffer) == "kept original"
      assert Buffer.dirty?(buffer)
      refute_received {:shutdown, 0}
    end

    test "each answer is a choice a click resolves, only for the prompt that offered it" do
      ctx = start_editor("draft")
      :ok = Buffer.insert_text(active_buffer(ctx), " changed")
      state = BufferManagement.execute(editor_state(ctx), :quit_all)
      %QuitPrompt{generation: generation} = state.session.pending_quit

      target = fn generation, id ->
        %MingaEditor.Target{
          surface: :command_completion,
          intent: :accept,
          generation: generation,
          item_id: id
        }
      end

      assert MingaEditor.FocusOwner.derive(state).generation == generation

      for {id, choice} <- [
            {"Save all and quit", :save},
            {"Discard and quit", :discard},
            {"Cancel", :cancel}
          ] do
        assert MingaEditor.Target.resolve(state, target.(generation, id)) ==
                 {:ok, {:quit_prompt, choice}}
      end

      assert MingaEditor.Target.resolve(state, target.(generation + 1, "Cancel")) ==
               {:error, :stale_generation}

      :sys.replace_state(ctx.editor, fn _ -> state end)
      send(ctx.editor, {:minga_input, {:gui_action, target.(generation + 1, "Discard and quit")}})
      assert %QuitPrompt{} = pending_quit(ctx)

      send(ctx.editor, {:minga_input, {:gui_action, target.(generation, "Cancel")}})
      assert pending_quit(ctx) == nil
      refute_received {:shutdown, 0}
    end

    test "Minga working asks even with nothing unsaved, and names the task" do
      ctx = start_editor("clean")

      :sys.replace_state(ctx.editor, fn state ->
        {tb, workspace} =
          TabBar.add_workspace(state.shell_runtime.state.tab_bar, "Fix the parser")

        install_tab_bar(state, TabBar.set_workspace_agent_status(tb, workspace.id, :thinking))
      end)

      state = BufferManagement.execute(editor_state(ctx), :quit_all)

      assert %QuitPrompt{unsaved: 0, working: ["Fix the parser"]} = state.session.pending_quit

      assert QuitPrompt.question(state.session.pending_quit) =~
               "Minga is working on Fix the parser"

      refute_received {:shutdown, 0}

      native = BufferManagement.handle_application_quit_request(editor_state(ctx), 40)

      assert %QuitPrompt{origin: {:application, 40}, working: ["Fix the parser"]} =
               native.session.pending_quit

      _state = MingaEditor.Input.Router.route_key(state, ?d, 0)
      assert_received {:shutdown, 0}
    end
  end

  describe "staged agent edits quit guard" do
    test ":qa is blocked while an agent workspace holds staged edits", %{tmp_dir: root} do
      {ctx, path, view} = staged_agent_edit_editor(root, stage?: true)

      send_ex_sync(ctx, "qa")

      refute_received {:shutdown, 0}
      assert File.read!(path) == "one\ntwo\n"
      assert {:ok, [%{path: "notes.md"}]} = ProjectView.diff(view)

      assert notice_message(ctx) ==
               "1 agent-edited file is not on disk. Publish or discard them (SPC a p) before quitting. :qa!, :q! and :cq quit and discard them."
    end

    test "native application quit is cancelled while edits are staged", %{tmp_dir: root} do
      {ctx, _path, _view} = staged_agent_edit_editor(root, stage?: true)

      state = BufferManagement.handle_application_quit_request(editor_state(ctx), 21)

      assert state.session.application_quit == :idle
      refute_received {:shutdown, 0}
      assert state_notice_message(state) =~ "1 agent-edited file is not on disk"
    end

    test ":qa! explicitly discards staged edits and quits", %{tmp_dir: root} do
      {ctx, path, view} = staged_agent_edit_editor(root, stage?: true)
      changeset = view.ref.changeset
      monitor = Process.monitor(changeset)

      send_ex_sync(ctx, "qa!")

      assert_received {:shutdown, 0}
      assert_receive {:DOWN, ^monitor, :process, ^changeset, :normal}
      assert File.read!(path) == "one\ntwo\n"
    end

    test ":wqa saves but does not quit while edits are staged", %{tmp_dir: root} do
      {ctx, path, view} = staged_agent_edit_editor(root, stage?: true)

      send_ex_sync(ctx, "wqa")

      refute_received {:shutdown, 0}
      assert File.read!(path) == "one\ntwo\n"
      assert {:ok, [%{path: "notes.md"}]} = ProjectView.diff(view)
      assert notice_message(ctx) =~ "1 agent-edited file is not on disk"
    end

    test ":wq on the last tab saves but does not quit while edits are staged", %{tmp_dir: root} do
      {ctx, path, view} = staged_agent_edit_editor(root, stage?: true)

      send_ex_sync(ctx, "wq")

      refute_received {:shutdown, 0}
      assert File.read!(path) == "one\ntwo\n"
      assert {:ok, [%{path: "notes.md"}]} = ProjectView.diff(view)
      assert notice_message(ctx) =~ "1 agent-edited file is not on disk"
    end

    test ":q! on the last tab explicitly discards staged edits and quits", %{tmp_dir: root} do
      {ctx, path, view} = staged_agent_edit_editor(root, stage?: true)
      changeset = view.ref.changeset
      monitor = Process.monitor(changeset)

      send_ex_sync(ctx, "q!")

      assert_received {:shutdown, 0}
      assert_receive {:DOWN, ^monitor, :process, ^changeset, :normal}
      assert File.read!(path) == "one\ntwo\n"
    end

    test ":cq explicitly discards staged edits and aborts", %{tmp_dir: root} do
      {ctx, path, view} = staged_agent_edit_editor(root, stage?: true)
      changeset = view.ref.changeset
      monitor = Process.monitor(changeset)

      send_ex_sync(ctx, "cq")

      assert_received {:shutdown, 1}
      assert_receive {:DOWN, ^monitor, :process, ^changeset, :normal}
      assert File.read!(path) == "one\ntwo\n"
    end

    test ":qa quits when the agent workspace has nothing staged", %{tmp_dir: root} do
      {ctx, _path, _view} = staged_agent_edit_editor(root, stage?: false)

      send_ex_sync(ctx, "qa")

      assert_received {:shutdown, 0}
    end

    test ":qa typed in agent chat navigation quits without touching the file buffer", %{
      tmp_dir: root
    } do
      {ctx, path, _view} = staged_agent_edit_editor(root, stage?: false)
      state = open_agent_tab(ctx)
      assert state.workspace.keymap_scope == :agent
      refute state.workspace.agent_ui.panel.input_focused

      send_keys_sync(ctx, ":qa<CR>")

      assert_received {:shutdown, 0}
      assert buffer_content(ctx) == "one\ntwo\n"
      assert File.read!(path) == "one\ntwo\n"
    end
  end

  defp staged_agent_edit_editor(root, opts) do
    path = Path.join(root, "notes.md")
    File.write!(path, "one\ntwo\n")
    ctx = start_editor("one\ntwo\n", file_path: path)
    {:ok, view} = ProjectView.overlay(root)

    if Keyword.fetch!(opts, :stage?) do
      {:ok, source} = ProjectView.resolve_source(view, "notes.md")
      {:ok, content} = ProjectView.read_file(view, "notes.md")
      token = Minga.Buffer.FileMutation.revision(content, nil, {:project_view, source.source_id})

      {:ok, _receipt} =
        ProjectView.conditional_mutate(view, "notes.md", token, {:edit, [{"two", "TWO"}]})
    end

    :sys.replace_state(ctx.editor, fn state ->
      {tb, workspace} = TabBar.add_workspace(state.shell_runtime.state.tab_bar, "Agent")
      install_tab_bar(state, TabBar.set_workspace_project_view(tb, workspace.id, view))
    end)

    {ctx, path, view}
  end

  defp put_inactive_file_tab(ctx, buffer, label) do
    :sys.replace_state(ctx.editor, fn state ->
      tb = state.shell_runtime.state.tab_bar
      {tb, tab} = TabBar.insert(tb, :file, label)

      workspace =
        MingaEditor.Session.State.set_buffers(
          state.workspace,
          %Buffers{active: buffer, list: [buffer], active_index: 0}
        )

      tb = TabBar.update_context(tb, tab.id, TabContext.snapshot(workspace))
      install_tab_bar(state, tb)
    end)
  end

  defp put_inactive_agent_tab(ctx, label) do
    :sys.replace_state(ctx.editor, fn state ->
      tb = state.shell_runtime.state.tab_bar
      {tb, tab} = TabBar.insert(tb, :agent, label)

      context =
        TabContext.new_agent(
          state.frontend.terminal_viewport,
          state.workspace.file_tree.project_root
        )

      tb = tb |> TabBar.update_context(tab.id, context) |> TabBar.switch_to(tab.id)
      install_tab_bar(state, tb)
    end)
  end

  # Inserts an agent tab behind the active file tab, then switches to it
  # through the tab workflow so its context is restored like a user switch.
  defp open_agent_tab(ctx) do
    :sys.replace_state(ctx.editor, fn state ->
      {tb, tab} = TabBar.insert(state.shell_runtime.state.tab_bar, :agent, "Agent")

      context =
        TabContext.new_agent(
          state.frontend.terminal_viewport,
          state.workspace.file_tree.project_root
        )

      state
      |> install_tab_bar(TabBar.update_context(tb, tab.id, context))
      |> MingaEditor.TabWorkflow.switch(tab.id)
    end)
  end

  defp install_tab_bar(state, %TabBar{} = tb) do
    shell_state =
      TraditionalState.install_tab_bar(
        MingaEditor.Shell.Runtime.state(state.shell_runtime),
        tb
      )

    %{
      state
      | shell_runtime:
          MingaEditor.Shell.Runtime.install_traditional_state(state.shell_runtime, shell_state)
    }
  end

  defp install_lifecycle_port(
         %{frontend: %FrontendState{} = frontend} = state,
         port_manager
       ) do
    %{state | frontend: %FrontendState{frontend | port_manager: port_manager}}
  end

  defp lifecycle_port(parent, outcomes) do
    start_supervised!(
      {Task, fn -> lifecycle_port_loop(parent, outcomes) end},
      id: make_ref()
    )
  end

  defp lifecycle_port_loop(parent, [outcome | remaining]) do
    receive do
      {:"$gen_call", from, {:send_lifecycle_command, command}} ->
        send(parent, {:lifecycle_attempt, outcome, command})
        GenServer.reply(from, outcome)
        lifecycle_port_loop(parent, remaining)
    end
  end

  defp lifecycle_port_loop(parent, []), do: lifecycle_port_loop(parent, [:accepted])

  defp rejecting_effect_scheduler(parent, reason) do
    start_supervised!(
      {Task, fn -> rejecting_effect_scheduler_loop(parent, reason) end},
      id: make_ref()
    )
  end

  defp rejecting_effect_scheduler_loop(parent, reason) do
    receive do
      {:"$gen_call", from, {:schedule, _request}} ->
        send(parent, {:format_schedule_rejected, reason})
        GenServer.reply(from, {:error, reason})
        rejecting_effect_scheduler_loop(parent, reason)
    end
  end

  defp reset_options do
    Options.reset()
    Options.set(:clipboard, :none)
  end

  defp fake_lsp_client(parent) do
    start_supervised!(
      {Task, fn -> fake_lsp_client_loop(parent) end},
      id: {:fake_lsp_client, make_ref()}
    )
  end

  defp fake_lsp_client_loop(parent) do
    receive do
      {:"$gen_call", from, :capabilities} ->
        GenServer.reply(from, %{"documentFormattingProvider" => true})
        fake_lsp_client_loop(parent)

      {:"$gen_call", from, :encoding} ->
        GenServer.reply(from, :utf16)
        fake_lsp_client_loop(parent)

      {:"$gen_cast", {:cancel_request, ref}} ->
        send(parent, {:cancel_request, ref})
        fake_lsp_client_loop(parent)

      {:"$gen_cast", {:async_request, "textDocument/formatting", _params, caller, ref}} ->
        send(parent, {:format_request, ref, caller})
        fake_lsp_client_loop(parent)
    end
  end

  defp state_notice_message(state) do
    MingaEditor.Shell.Traditional.NoticeWorkflow.message(state)
  end

  # gt / gT retired with tabs (docs/design/keys.md); the tab commands stay reachable by name.
  defp run_command(%{editor: editor}, name) do
    send(editor, {:minga_input, {:gui_action, {:execute_command, name}}})
    :sys.get_state(editor)
  end
end
