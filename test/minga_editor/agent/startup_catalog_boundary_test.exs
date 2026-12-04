defmodule MingaEditor.Agent.StartupCatalogBoundaryTest do
  # Erlang trace patterns are global; serialize this boundary probe.
  use ExUnit.Case, async: false

  alias Minga.Buffer.Process, as: BufferProcess
  alias MingaAgent.ModelCatalog
  alias Minga.Test.TempDir
  alias MingaEditor.Agent.CatalogStartup
  alias MingaEditor.Agent.UIState
  alias MingaEditor.Commands.Agent, as: AgentCommands
  alias MingaEditor.Effect.Outcome
  alias MingaEditor.EffectScheduler
  alias MingaEditor.RenderPipeline.TestHelpers
  alias MingaEditor.Session.State, as: SessionState
  alias MingaEditor.State.Buffers
  alias MingaEditor.State.{Conversation, Conversations, Tab, TabBar, Windows}
  alias MingaEditor.{Viewport, Window, WindowFocus, WindowTree}
  alias MingaEditor.StatusBar.Data

  test "pre-ready readiness routing and status projection do not enter the catalog" do
    state = TestHelpers.base_state(rendering: :disabled)
    session = self()
    id = "fixture-agent"
    ui = UIState.new()
    state = Conversations.open(state, Conversation.new(id, ui) |> Conversation.attach(session))
    state = Conversations.remember(state, id)
    pane = Window.new_agent_chat(1, id, Viewport.new(24, 80), nil)
    windows = Windows.new(WindowTree.new(1), 1, 2, %{1 => pane})
    state = %{state | workspace: %{state.workspace | windows: windows, agent_ui: ui}}

    refute state.session.session_started?

    {panel, calls} =
      trace_catalog(fn ->
        state =
          Enum.reduce([:checking, :configured], state, fn readiness, state ->
            {:noreply, projected} =
              MingaEditor.handle_info(
                {:agent_event, session, {:credentials_status, readiness}},
                state
              )

            assert projected.workspace.agent_ui.panel.credential_readiness == readiness
            assert projected.workspace.agent_ui.panel.model_name == ui.panel.model_name
            Data.from_state(projected)
            projected
          end)

        stale_session = spawn(fn -> :ok end)

        {:noreply, ignored} =
          MingaEditor.handle_info(
            {:agent_event, stale_session, {:credentials_status, :unconfigured}},
            state
          )

        assert ignored.workspace.agent_ui.panel == state.workspace.agent_ui.panel
        Data.from_state(ignored)

        ignored.workspace.agent_ui.panel
      end)

    assert panel.credential_readiness == :configured
    assert calls == []
  end

  test "ordinary first edit and rendering leave deferred model resolution untouched" do
    state = TestHelpers.base_state(rendering: :disabled, content: "startup fixture")

    {state, calls} =
      trace_catalog(fn ->
        {:noreply, state} = MingaEditor.handle_info({:minga_input, {:key_press, ?i, 0}}, state)
        {:noreply, state} = MingaEditor.handle_info({:minga_input, {:key_press, ?X, 0}}, state)
        Data.from_state(state)
        state
      end)

    assert Minga.Buffer.content(state.workspace.buffers.active) == "Xstartup fixture"
    assert calls == []
  end

  test "the probe detects catalog entry even when another test loaded its data" do
    {_models, calls} = trace_catalog(fn -> LLMDB.models() end)
    assert {LLMDB, :models, []} in calls
  end

  test "opening the Agent with no configured model makes no catalog or resolver call in the Editor" do
    _catalog = LLMDB.providers()
    options = start_supervised!({Minga.Config.Options, name: nil})
    state = agent_open_state(options, silent_manager())

    {opened, calls} =
      trace_catalog(fn -> MingaEditor.Commands.Agent.new_agent_session(state) end)

    # Reading the catalog's load epoch decides whether the start must wait; it
    # never loads or walks the catalog.
    assert calls -- [{LLMDB, :epoch, []}] == []
    assert map_size(opened.agent_connection.session_starts) == 1
    assert opened.workspace.agent_ui.chat_lifecycle == :starting

    assert MingaEditor.Agent.UIState.Panel.model_label(opened.workspace.agent_ui.panel) =~
             "Resolving"
  end

  test "the launch preload loads the catalog off the Editor so the next open skips the load" do
    tasks = start_supervised!(Task.Supervisor)
    hold_catalog_load(tasks)
    previous = Application.get_env(:minga, :agent_catalog_preload)
    Application.put_env(:minga, :agent_catalog_preload, true)

    on_exit(fn -> Application.put_env(:minga, :agent_catalog_preload, previous) end)

    options = start_supervised!({Minga.Config.Options, name: nil})
    manager = silent_manager()
    cold = agent_open_state(options, manager)

    # Cold, a start cannot send its request until a catalog load finishes.
    waiting = AgentCommands.new_agent_session(cold)
    assert waiting.agent_connection.session_starts == %{}
    refute_received {:start_requested, ^manager, _opts}

    launched = CatalogStartup.preload(cold)
    assert_receive {:catalog_loading, loader}
    refute loader == self()

    # Keep the first load held until the concurrent request reaches its owner.
    waiter = :gen_server.send_request(ModelCatalog, :load)
    _ = :sys.get_state(ModelCatalog)
    assert Task.Supervisor.children(tasks) == [loader]
    send(loader, :finish_load)

    assert {:reply, {:ok, :ready}} = :gen_server.wait_response(waiter, 2_000)
    refute LLMDB.epoch() == 0

    opened = AgentCommands.new_agent_session(launched)
    assert map_size(opened.agent_connection.session_starts) == 1
    assert_receive {:start_requested, ^manager, _opts}
  end

  for {description, change} <- [
        {"keeps the surviving source folder after the split closes", :unchanged},
        {"refuses a symlink redirected to another directory", :symlink},
        {"refuses a different directory at the original path", :replaced}
      ] do
    test "a deferred conversation #{description}", do: assert_deferred_folder(unquote(change))
  end

  @spec assert_deferred_folder(:unchanged | :symlink | :replaced) :: term()
  defp assert_deferred_folder(change) do
    tasks = start_supervised!(Task.Supervisor)
    hold_catalog_load(tasks)
    scheduler = start_supervised!({EffectScheduler, task_supervisor: tasks})
    :ok = EffectScheduler.attach(scheduler, self())

    assert {:ok, root} = Minga.Project.Root.canonical_path(TempDir.create!())
    folder = Path.join(root, "work")
    File.mkdir!(folder)
    file = Path.join(folder, "notes.txt")
    File.write!(file, "source\n")
    buffer = start_supervised!({BufferProcess, file_path: file})
    buffers = %Buffers{active: buffer, list: [buffer], active_index: 0}

    options = start_supervised!({Minga.Config.Options, name: nil})
    manager = silent_manager()
    state = agent_open_state(options, manager)
    workspace = SessionState.activate_buffer(state.workspace, buffers)
    assert {:ok, source} = Windows.fetch(workspace.windows, 1)
    assert {:ok, tree} = WindowTree.split(workspace.windows.tree, 1, :vertical, 2)

    previous_id = "previous-conversation"
    previous = Window.new_agent_chat(2, previous_id, source.viewport, 99)
    windows = Windows.new(tree, 1, 3, %{1 => source, 2 => previous})

    state =
      %{state | workspace: %{workspace | windows: windows}, effect_scheduler: scheduler}
      |> Conversations.open(Conversation.new(previous_id, UIState.new()))
      |> WindowFocus.focus(2)

    opened = AgentCommands.new_agent_session(state)
    id = Conversations.focused_id(opened)
    assert is_binary(id) and id != previous_id
    assert %Window{launched_from: 1} = Windows.active_struct(opened.workspace.windows)
    assert_receive {:catalog_loading, loader}
    refute_received {:start_requested, ^manager, _opts}

    departed = AgentCommands.return_to_editor(opened)
    assert {:buffer, ^buffer} = Windows.active_struct(departed.workspace.windows).content

    if change != :unchanged do
      original = Path.join(root, "original")
      File.rename!(folder, original)

      case change do
        :symlink -> File.ln_s!(root, folder)
        :replaced -> File.mkdir!(folder)
      end
    end

    send(loader, :finish_load)

    assert_receive {:effect_result, ^scheduler,
                    %Outcome{request: %{handler: CatalogStartup}, value: {:completed, :ready}}} =
                     result,
                   2_000

    assert {:noreply, started} = MingaEditor.handle_info(result, departed)

    if change == :unchanged do
      assert_receive {:start_requested, ^manager, opts}

      assert opts |> Keyword.fetch!(:provider_opts) |> Keyword.fetch!(:working_folder) ==
               {:folder, folder}
    else
      refute_received {:start_requested, ^manager, _opts}
      assert {:ok, %Conversation{ui: ui}} = Conversations.fetch(started, id)

      assert UIState.start_failure(ui).message ==
               "The working folder changed before Minga could start."
    end
  end

  @spec hold_catalog_load(pid()) :: :ok
  defp hold_catalog_load(tasks) do
    original = :sys.get_state(ModelCatalog)
    test = self()
    saved = LLMDB.Catalog.get()
    LLMDB.Catalog.clear!()

    on_exit(fn ->
      :sys.replace_state(ModelCatalog, fn state ->
        %{state | loader: original.loader, task_supervisor: original.task_supervisor}
      end)

      if saved, do: :persistent_term.put(:llm_db_store, saved), else: LLMDB.Catalog.clear!()
    end)

    # Keep the real catalog owner and suspend only the load.
    :sys.replace_state(ModelCatalog, fn state ->
      loader = fn ->
        send(test, {:catalog_loading, self()})
        receive do: (:finish_load -> :ok)
        {:ok, _snapshot} = LLMDB.load_empty()
        {:ok, :ready}
      end

      %{state | loader: loader, task_supervisor: tasks}
    end)

    :ok
  end

  @spec agent_open_state(GenServer.server(), pid()) :: MingaEditor.State.t()
  defp agent_open_state(options, manager) do
    state = TestHelpers.base_state(rendering: :disabled)
    state = MingaEditor.WorkspaceWorkflow.install_tab_bar(state, TabBar.new(Tab.new_file(1, "f")))
    connection = %{state.agent_connection | session_manager: manager}

    %{
      state
      | agent_connection: connection,
        interaction: MingaEditor.State.Interaction.new(options_server: options)
    }
  end

  @spec silent_manager() :: pid()
  defp silent_manager do
    test = self()

    start_supervised!(
      {Task,
       fn ->
         receive do
           {:"$gen_call", _from, {:start_session, opts}} ->
             send(test, {:start_requested, self(), opts})
             receive(do: (:never -> :ok))
         end
       end}
    )
  end

  @spec trace_catalog((-> result)) :: {result, [tuple()]} when result: var
  defp trace_catalog(operation) do
    {:module, LLMDB} = Code.ensure_loaded(LLMDB)
    {:module, MingaAgent.ModelResolver} = Code.ensure_loaded(MingaAgent.ModelResolver)
    :erlang.trace_pattern({LLMDB, :_, :_}, true, [])
    :erlang.trace_pattern({MingaAgent.ModelResolver, :_, :_}, true, [])
    tracer = spawn_link(fn -> collect([]) end)
    :erlang.trace(self(), true, [:call, {:tracer, tracer}])

    try do
      result = operation.()
      :erlang.trace(self(), false, [:call])
      ref = :erlang.trace_delivered(self())
      assert_receive {:trace_delivered, _, ^ref}
      send(tracer, {:take, self()})
      assert_receive {:calls, calls}
      {result, calls}
    after
      :erlang.trace(self(), false, [:call])
      :erlang.trace_pattern({LLMDB, :_, :_}, false, [])
      :erlang.trace_pattern({MingaAgent.ModelResolver, :_, :_}, false, [])
      send(tracer, :stop)
    end
  end

  @spec collect([tuple()]) :: :ok
  defp collect(calls) do
    receive do
      {:trace, _pid, :call, call} ->
        collect([call | calls])

      {:take, owner} ->
        send(owner, {:calls, calls})
        collect([])

      :stop ->
        :ok
    end
  end
end
