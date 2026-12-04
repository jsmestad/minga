defmodule MingaEditor.StatusBar.DataTest do
  use ExUnit.Case, async: true

  alias Minga.Buffer.Process, as: BufferProcess
  alias Minga.Git.Buffer, as: GitBuffer
  alias Minga.Git.Stub, as: GitStub
  alias Minga.Config.ModelineSegments
  alias Minga.Config.Options
  alias Minga.Mode.VisualState
  alias MingaAgent.ToolApproval.{Preview, Public, Target}
  alias MingaEditor.Agent.Activity
  alias MingaEditor.Agent.PendingApproval
  alias MingaEditor.Agent.UIState
  alias MingaEditor.LayoutPreset
  alias MingaEditor.Shell.Traditional.Workflow
  alias MingaEditor.Shell.Traditional.WhichKeyWorkflow
  alias MingaEditor.StatusBar.Data
  alias Minga.RenderModel.UI.StatusBar.Cursor, as: StatusCursor
  alias Minga.RenderModel.UI.StatusBar.Data, as: SemanticStatusData
  alias Minga.RenderModel.UI.StatusBar.File, as: StatusFile
  alias MingaEditor.StatusBar.Data.Agent, as: StatusAgent
  alias MingaEditor.StatusBar.Data.Buffer, as: StatusBuffer
  alias MingaEditor.StatusBar.Data.Common
  alias MingaEditor.Shell.Registry
  alias MingaEditor.Shell.Runtime
  alias MingaEditor.State, as: EditorState
  alias MingaEditor.State.Agent, as: AgentState
  alias MingaEditor.State.AgentConnection
  alias MingaEditor.State.Buffers
  alias MingaEditor.State.{Conversation, Conversations}
  alias MingaEditor.State.Feedback
  alias MingaEditor.State.OperationFeedback
  alias MingaEditor.State.Tab
  alias MingaEditor.State.TabBar
  alias MingaEditor.State.Windows
  alias MingaEditor.Window
  alias MingaEditor.WindowTree
  alias MingaEditor.Session.State, as: SessionState

  @conversation_id "status-bar-fixture"

  # Stands in for a session that is busy for the whole render: it reports every
  # call to the test process and never replies.
  defmodule SilentSession do
    use GenServer

    @spec start_link(pid()) :: GenServer.on_start()
    def start_link(observer), do: GenServer.start_link(__MODULE__, observer)

    @impl GenServer
    def init(observer), do: {:ok, observer}

    @impl GenServer
    def handle_call(request, _from, observer) do
      send(observer, {:session_called, self(), request})
      {:noreply, observer}
    end
  end

  test "from_state carries the selected global operation separately from plain messages" do
    state = state_with_tab_bar(TabBar.new(Tab.new_file(1, "main.ex")))

    {operation_feedback, operation} =
      OperationFeedback.start(
        state.feedback.operation_feedback,
        :lsp_references,
        "main.ex",
        "Finding references..."
      )

    state = %{
      state
      | feedback: Feedback.accept_operation_feedback(state.feedback, operation_feedback)
    }

    assert %Data{common: %Common{} = common, content: %StatusBuffer{}} = Data.from_state(state)
    assert common.selected_operation == operation
    assert common.notice == nil
  end

  test "from_state leaves GUI modeline segments detached by default" do
    state = state_with_tab_bar(TabBar.new(Tab.new_file(1, "main.ex")))
    data = Data.from_state(state)

    assert %Data{
             common: %Common{status: %SemanticStatusData{} = status},
             content: %StatusBuffer{}
           } = data

    assert status.modeline_segments == nil
  end

  describe "pending_keys (showcmd)" do
    test "is empty in a fresh normal-mode state" do
      state = state_with_tab_bar(TabBar.new(Tab.new_file(1, "main.ex")))
      %Data{common: %Common{status: status}, content: %StatusBuffer{}} = Data.from_state(state)
      assert status.pending_keys == ""
    end

    test "echoes an accumulated count from FSM state" do
      state =
        state_with_tab_bar(TabBar.new(Tab.new_file(1, "main.ex")))
        |> then(fn state ->
          then(state, fn state ->
            %{
              state
              | workspace:
                  then(
                    state.workspace,
                    &MingaEditor.Session.State.set_editing(
                      &1,
                      MingaEditor.VimState.set_mode_state(&1.editing, %{
                        state.workspace.editing.mode_state
                        | count: 2
                      })
                    )
                  )
            }
          end)
        end)

      %Data{common: %Common{status: status}, content: %StatusBuffer{}} = Data.from_state(state)
      assert status.pending_keys == "2"
    end

    test "prefixes the active register selection" do
      state =
        state_with_tab_bar(TabBar.new(Tab.new_file(1, "main.ex")))
        |> MingaEditor.Editing.set_active_register("a")

      %Data{common: %Common{status: status}, content: %StatusBuffer{}} = Data.from_state(state)
      assert status.pending_keys == "\"a"
    end

    test "echoes a pending operator in operator-pending mode" do
      op_state = %Minga.Mode.OperatorPendingState{operator: :delete}

      state =
        state_with_tab_bar(TabBar.new(Tab.new_file(1, "main.ex")))
        |> then(fn state ->
          %{
            state
            | workspace:
                then(state.workspace, fn workspace ->
                  MingaEditor.Session.State.transition_mode(
                    workspace,
                    :operator_pending,
                    op_state
                  )
                end)
          }
        end)

      %Data{common: %Common{status: status}, content: %StatusBuffer{}} = Data.from_state(state)
      assert status.pending_keys == "d"
    end

    test "composes the register prefix with operator-pending FSM state" do
      op_state = %Minga.Mode.OperatorPendingState{operator: :delete, op_count: 2}

      state =
        state_with_tab_bar(TabBar.new(Tab.new_file(1, "main.ex")))
        |> MingaEditor.Editing.set_active_register("a")
        |> then(fn state ->
          %{
            state
            | workspace:
                then(state.workspace, fn workspace ->
                  MingaEditor.Session.State.transition_mode(
                    workspace,
                    :operator_pending,
                    op_state
                  )
                end)
          }
        end)

      %Data{common: %Common{status: status}, content: %StatusBuffer{}} = Data.from_state(state)
      assert status.pending_keys == "\"a2d"
    end

    test "keeps echoing while the which-key popup is showing" do
      state =
        state_with_tab_bar(TabBar.new(Tab.new_file(1, "main.ex")))
        |> then(fn state ->
          then(state, fn state ->
            %{
              state
              | workspace:
                  then(
                    state.workspace,
                    &MingaEditor.Session.State.set_editing(
                      &1,
                      MingaEditor.VimState.set_mode_state(&1.editing, %{
                        state.workspace.editing.mode_state
                        | count: 2
                      })
                    )
                  )
            }
          end)
        end)
        |> WhichKeyWorkflow.begin(%{}, [])

      state = WhichKeyWorkflow.reveal(state, state.shell_runtime.state.whichkey.generation)
      %Data{common: %Common{status: status}, content: %StatusBuffer{}} = Data.from_state(state)
      assert status.pending_keys == "2"
    end
  end

  test "with_modeline_segments preserves agent status command output" do
    state =
      TabBar.new(Tab.new_file(1, "main.ex"))
      |> state_with_tab_bar()
      |> with_conversation(self(), :thinking)

    %Data{common: %Common{} = common, content: %StatusBuffer{}} = data = Data.from_state(state)
    data = %{data | common: %{common | agent_status_command: "sonnet | thinking"}}

    assert %Data{
             common: %Common{status: %SemanticStatusData{modeline_segments: segments}},
             content: %StatusBuffer{}
           } = Data.with_modeline_segments(data, state.appearance.theme)

    text = modeline_text(segments)

    assert String.contains?(text, "Minga working sonnet | thinking")
    refute String.contains?(text, "Thinking")
  end

  test "with_modeline_segments attaches GUI modeline segments from supplied registry" do
    table = :"status_bar_data_modeline_segments_#{System.unique_integer([:positive])}"
    start_supervised!({ModelineSegments, name: table})

    assert :ok =
             ModelineSegments.register(
               table,
               :status_bar_data_modeline_test,
               [side: :left],
               fn ctx ->
                 text =
                   if ctx.data.diagnostic_counts == nil, do: " NIL_DIAGS ", else: " ZERO_DIAGS "

                 {text, ctx.info_fg, ctx.bar_bg, [], nil}
               end,
               :config
             )

    state = state_with_tab_bar(TabBar.new(Tab.new_file(1, "main.ex")))
    data = Data.from_state(state)

    assert %Data{
             common: %Common{
               status: %SemanticStatusData{modeline_segments: %{left: left, right: right}}
             },
             content: same_content
           } = Data.with_modeline_segments(data, state.appearance.theme, table)

    assert same_content == data.content

    assert Enum.find_value(left ++ right, fn
             %{id: :status_bar_data_modeline_test, text: text} -> text
             _segment -> nil
           end) == " NIL_DIAGS "
  end

  test "multi-buffer modeline uses typed buffer index and count from common data" do
    first = start_buffer("first", :text)
    second = start_buffer("second", :text)

    state =
      state_with_tab_bar(TabBar.new(Tab.new_file(1, "second.txt")))
      |> then(fn %{workspace: %SessionState{} = workspace} = state ->
        %{
          state
          | workspace: %SessionState{
              workspace
              | buffers: %Buffers{list: [first, second], active_index: 1, active: second},
                windows: %Windows{
                  tree: WindowTree.new(1),
                  map: %{1 => Window.new(1, second, 24, 80)},
                  active: 1,
                  next_id: 2
                }
            }
        }
      end)

    data = Data.from_state(state)
    modeline_data = Data.to_modeline_data(data)

    assert %Data{common: %Common{buf_index: 2, buf_count: 2}, content: %StatusBuffer{}} = data
    assert %{buf_index: 2, buf_count: 2} = modeline_data

    segmented = Data.with_modeline_segments(data, state.appearance.theme)

    assert %Data{
             common: %Common{status: %SemanticStatusData{modeline_segments: segments}},
             content: %StatusBuffer{}
           } = segmented

    # The file segment names the file only; the buffer count lives in the switcher.
    refute String.contains?(modeline_text(segments), "[2/2]")
  end

  test "projects running background tasks without counting their parent or an idle sibling" do
    parent = self()
    working = start_supervised!({SilentSession, self()}, id: :working_child)
    idle = start_supervised!({SilentSession, self()}, id: :idle_child)
    state = state_with_tab_bar(TabBar.new(Tab.new_file(1, "main.ex")))

    connection =
      state.agent_connection
      |> AgentConnection.follow_task(parent, 0, title: "parent")
      |> AgentConnection.follow_task(working, 0, parent: parent, title: "write tests")
      |> AgentConnection.follow_task(idle, 0, parent: parent, title: "write docs")
      |> AgentConnection.observe_task_event(parent, {:status_changed, :thinking}, 1)
      |> AgentConnection.observe_task_event(working, {:status_changed, :thinking}, 1)

    data = Data.from_state(%{state | agent_connection: connection}) |> Data.to_modeline_data()

    assert data.background_subagent_count == 1
    assert data.active_background_subagent_label == "write tests"
  end

  describe "agent session metadata" do
    # The common data (status command context) and the agent content both
    # used to ask the session for :metadata on every frame.
    test "a busy session never blocks the render and the last known turn count shows" do
      session = start_supervised!({SilentSession, self()})
      {state, _buf} = state_with_buffer("source", nil, :text)

      state =
        state
        |> with_conversation(session)
        |> focus_conversation()
        |> MingaEditor.AgentLifecycle.cache_messages([
          {:user, "first"},
          {:assistant, "answer"},
          {:user, "second", []},
          {:assistant, "more"}
        ])

      assert %Data{content: %StatusAgent{} = agent} = Data.from_state(state)
      assert agent.message_count == 2

      :sys.get_state(session)
      refute_received {:session_called, ^session, _request}
    end
  end

  test "the modeline follows source and conversation focus without losing the attached turn status" do
    {state, buf} = state_with_buffer("héllo\nworld", nil, :elixir)
    source_id = state.workspace.windows.active
    state = with_conversation(state, self(), :thinking)

    assert %Data{common: buffer_common, content: %StatusBuffer{}} = Data.from_state(state)
    state = focus_conversation(state)

    assert %Data{common: agent_common, content: %StatusAgent{} = agent_data} =
             Data.from_state(state)

    assert agent_common.status.file.name == ""
    assert agent_data.session_status == :thinking

    workspace = SessionState.focus_window(state.workspace, source_id, nil)
    assert workspace.buffers.active == buf

    assert %Data{common: ^buffer_common, content: %StatusBuffer{}} =
             Data.from_state(%{state | workspace: workspace})
  end

  test "a failed start reads as needs you, never as an Agent error" do
    {state, _buf} = state_with_buffer("hello", nil, :elixir)
    failure = MingaEditor.Agent.StartFailure.timed_out(MingaEditor.Agent.StartRequest.default())

    state =
      state
      |> with_conversation(nil)
      |> focus_conversation()
      |> Workflow.install_agent_error("provider exploded")
      |> Workflow.install_agent_ui(UIState.fail_start(state.workspace.agent_ui, failure))

    assert %Data{common: common, content: %StatusAgent{session_status: :needs_you}} =
             Data.from_state(state)

    assert common.status.agent.agent_status == :needs_you
  end

  test "a conversation without a file omits the filename while project Home names itself" do
    buffer_state =
      put_in(
        state_with_tab_bar(TabBar.new(Tab.new_file(1, "main.ex"))).workspace.launchpad,
        MingaEditor.State.Launchpad.new(place: :outside, projects: [])
      )

    assert %Data{
             common: %Common{status: %SemanticStatusData{file: %StatusFile{name: "*home*"}}},
             content: %StatusBuffer{}
           } = Data.from_state(buffer_state)

    agent_data = Data.from_state(with_agent_chat_window(buffer_state))

    assert %Data{
             common: %Common{
               status: %SemanticStatusData{
                 file: %StatusFile{name: "", filetype: :text},
                 cursor: %StatusCursor{line: 0, col: 0, line_count: 1}
               }
             },
             content: %StatusAgent{}
           } = agent_data

    assert agent_data.common.raw_diagnostic_counts == nil
    assert agent_data.common.status.diagnostics.counts == {0, 0, 0, 0}
    assert Data.to_modeline_data(agent_data).diagnostic_counts == nil

    theme = MingaEditor.UI.Theme.get!(:doom_one)

    %{left: left, right: right} =
      Data.with_modeline_segments(agent_data, theme).common.status.modeline_segments

    ids = Enum.map(left ++ right, & &1.id)
    assert :mode in ids
    refute :filename in ids
  end

  test "threads active_tool_name from state into modeline data and clears it on status changes" do
    {state, _buf} = state_with_buffer("hello", nil, :elixir)

    state =
      state
      |> with_conversation(self())
      |> focus_conversation()
      |> Workflow.install_agent_state(%AgentState{session: self()})
      |> Workflow.install_agent_status(:tool_executing)
      |> Workflow.install_agent_tool("read_file")

    data = Data.from_state(state) |> Data.to_modeline_data()

    assert data.agent_status == :tool_executing
    assert data.active_tool_name == "read_file"

    state = Workflow.install_agent_status(state, :idle)
    idle_data = Data.from_state(state) |> Data.to_modeline_data()

    assert idle_data.agent_status == :idle
    assert idle_data.active_tool_name == nil
  end

  test "uses options server values when no active buffer is available" do
    options = start_supervised!({Options, name: nil})
    {:ok, _} = Options.set_for_filetype(options, :text, :indent_with, :tabs)
    {:ok, _} = Options.set_for_filetype(options, :text, :tab_width, 4)

    state = %EditorState{
      frontend: %MingaEditor.State.Frontend{port_manager: self()},
      interaction: %MingaEditor.State.Interaction{options_server: options},
      workspace: %SessionState{},
      shell_runtime:
        Runtime.new(Registry.get(:traditional), %MingaEditor.Shell.Traditional.State{})
    }

    %Data{common: %Common{status: status}, content: %StatusBuffer{}} = Data.from_state(state)

    assert status.indent.type == :tabs
    assert status.indent.size == 4
  end

  test "buffer-local indent options override filetype defaults" do
    options = start_supervised!({Options, name: nil})
    {:ok, _} = Options.set_for_filetype(options, :elixir, :indent_with, :spaces)
    {:ok, _} = Options.set_for_filetype(options, :elixir, :tab_width, 2)

    {state, buf} = state_with_buffer("hello", options, :elixir)
    BufferProcess.set_option(buf, :indent_with, :tabs)
    BufferProcess.set_option(buf, :tab_width, 4)

    %Data{common: %Common{status: status}, content: %StatusBuffer{}} = Data.from_state(state)

    assert status.indent.type == :tabs
    assert status.indent.size == 4
  end

  test "active buffer merge conflict count appears in modeline data" do
    {state, _buf} =
      state_with_buffer("<<<<<<< HEAD\nours\n=======\ntheirs\n>>>>>>> branch", nil, :text)

    data = Data.from_state(state) |> Data.to_modeline_data()

    assert data.merge_conflict_count == 1
  end

  test "active buffer merge conflict count remains owned by the current buffer when tracked" do
    root = Path.join(System.tmp_dir!(), "status-bar-git-#{System.unique_integer([:positive])}")
    GitStub.ensure_table()
    GitStub.set_root(root, root)
    on_exit(fn -> GitStub.clear(root) end)

    {state, buf} = state_with_buffer("resolved", nil, :text)

    {:ok, git_pid} =
      start_supervised(
        {GitBuffer,
         git_root: root,
         file_path: Path.join(root, "conflict.txt"),
         initial_content: "<<<<<<< HEAD\nours\n=======\ntheirs\n>>>>>>> branch"}
      )

    register_tracked_buffer(buf, git_pid)

    data = Data.from_state(state) |> Data.to_modeline_data()

    assert data.merge_conflict_count == 0
  end

  test "visual char selection reports grapheme count" do
    {state, _buf} = state_with_buffer("héllo", nil, :text)

    state =
      then(state, fn state ->
        %{
          state
          | workspace:
              then(state.workspace, fn workspace ->
                MingaEditor.Session.State.transition_mode(workspace, :visual, %VisualState{
                  visual_type: :char,
                  visual_anchor: {0, 0}
                })
              end)
        }
      end)

    %Data{common: %Common{status: status}, content: %StatusBuffer{}} =
      data = Data.from_state(state)

    assert status.selection.mode == :chars
    assert status.selection.size == 5
    assert Data.to_modeline_data(data).selection_info == {:chars, 5}
  end

  test "visual line selection reports selected line count" do
    {state, _buf} = state_with_buffer("one\ntwo\nthree", nil, :text)

    state =
      then(state, fn state ->
        %{
          state
          | workspace:
              then(state.workspace, fn workspace ->
                MingaEditor.Session.State.transition_mode(workspace, :visual, %VisualState{
                  visual_type: :line,
                  visual_anchor: {0, 0}
                })
              end)
        }
      end)

    %Data{common: %Common{status: status}, content: %StatusBuffer{}} =
      data = Data.from_state(state)

    assert status.selection.mode == :lines
    assert status.selection.size == 3
    assert Data.to_modeline_data(data).selection_info == {:lines, 3}
  end

  describe "modeline facts" do
    test "pending task requests count together while the Minga segment describes the focused conversation" do
      session = self()
      background = start_supervised!({SilentSession, self()})
      target = Target.new(@conversation_id, "turn-id", "tool-id")
      approval = Public.new(target, "shell", %{}, Preview.new(:command, "Review", ["pwd"]))
      {state, _buf} = state_with_buffer("source", nil, :text)

      connection =
        state.agent_connection
        |> AgentConnection.follow_task(session, 0, title: "inspect source")
        |> AgentConnection.observe_task_event(session, {:approval_pending, approval}, 1)
        |> AgentConnection.follow_task(background, 0, title: "update notes")
        |> AgentConnection.observe_task_event(background, {:status_changed, :tool_executing}, 1)
        |> AgentConnection.observe_task_event(
          background,
          {:tool_waiting_for_save, "edit-notes", "notes.txt"},
          2
        )

      state =
        %{state | agent_connection: connection}
        |> with_conversation(session)
        |> focus_conversation()
        |> Workflow.install_agent_state(%AgentState{session: session})
        |> Workflow.install_agent_status(:tool_executing)
        |> Workflow.install_agent_approval(PendingApproval.new(session, approval))

      %Data{common: %Common{} = common} = data = Data.from_state(state)
      assert common.needs_you_count == 2
      assert common.status.agent.agent_status == :approval_waiting

      # A private segment table: another async module registers custom segments in the default one.
      table = :"status_bar_data_needs_you_#{System.unique_integer([:positive])}"
      start_supervised!({ModelineSegments, name: table})

      %Data{common: %Common{status: %SemanticStatusData{modeline_segments: segments}}} =
        Data.with_modeline_segments(data, state.appearance.theme, table)

      ids = Enum.map(segments.left, & &1.id)
      assert :needs_you in ids
      assert Enum.find(segments.left, &(&1.id == :minga)).state == :needs_you

      connection = AgentConnection.resolve_task_approval(connection, session, target)

      cleared =
        %{state | agent_connection: connection}
        |> Workflow.resolve_agent_approval(target, session)
        |> Data.from_state()

      assert cleared.common.needs_you_count == 1
      assert cleared.common.status.agent.agent_status == :tool_executing
    end

    @tag :tmp_dir
    test "the unreviewed count reads the project's review index, so unopened files count", %{
      tmp_dir: dir
    } do
      root = Path.join(dir, "project")
      swap_dir = Path.join(dir, "swap")
      File.mkdir_p!(root)
      file = Path.join(root, "unopened.ex")

      review = %{
        kind: :clean,
        dirty: nil,
        saved: {:crypto.hash(:sha256, "x"), "review"},
        text: nil
      }

      review = Map.merge(review, %{unreviewed: true, pending: nil})
      write = [swap_dir: swap_dir, os_pid: 99_999, incarnation: 1, generation: 1, review: review]
      :ok = Minga.Session.Swap.write(file, "", write)

      # A private event bus: the index listens on it, and nothing here broadcasts on the shared one.
      events = :"status_bar_review_index_#{System.unique_integer([:positive])}"
      start_supervised!({Minga.Events, name: events})

      {:ok, index} =
        Minga.Session.ReviewIndex.ensure_started(root,
          events_registry: events,
          swap_opts: [swap_dir: swap_dir, pid_alive?: fn _pid -> false end]
        )

      on_exit(fn ->
        DynamicSupervisor.terminate_child(Minga.Session.ReviewIndex.Supervisor, index)
      end)

      # The index reads its records after it starts; this waits for that read.
      _ = :sys.get_state(index)
      state = state_with_tab_bar(TabBar.new(Tab.new_file(1, "a")))
      file_tree = MingaEditor.State.FileTree.set_project_root(state.workspace.file_tree, root)
      state = %{state | workspace: SessionState.set_file_tree(state.workspace, file_tree)}

      data = Data.from_state(state)
      assert data.common.unreviewed_count == 1
      assert Data.to_modeline_data(data).unreviewed_count == 1

      assert Data.from_state(state_with_tab_bar(TabBar.new(Tab.new_file(1, "a")))).common.unreviewed_count ==
               0
    end

    @tag :tmp_dir
    test "Minga is here when its file is the active buffer's file, however each path is spelled",
         %{tmp_dir: dir} do
      real = Path.join(dir, "real")
      File.mkdir_p!(real)
      File.write!(Path.join(real, "retry.ex"), "")
      File.ln_s!(real, Path.join(dir, "link"))

      buf =
        start_supervised!(
          {BufferProcess,
           [
             file_path: Path.join([dir, "link", "retry.ex"]),
             events_registry: :"data_test_events_#{System.unique_integer([:positive])}"
           ]},
          id: :symlinked_buffer
        )

      task = Minga.Buffer.Author.minga("task-1")
      tool_path = Path.join(real, "retry.ex")

      activity =
        Activity.record_file(%Activity{}, task, tool_path, Minga.Buffer.file_identity(tool_path))

      ui =
        %SessionState{}.agent_ui
        |> UIState.project_connection(connection("task-1"))
        |> UIState.replace_activity(activity)

      state = %EditorState{
        frontend: %MingaEditor.State.Frontend{port_manager: self()},
        workspace: %{workspace_with_buffer(buf) | agent_ui: ui},
        shell_runtime:
          Runtime.new(Registry.get(:traditional), %MingaEditor.Shell.Traditional.State{})
      }

      common = Data.from_state(state).common
      assert {common.minga_file, common.minga_here?} == {tool_path, true}
    end

    test "a config that did not load is carried to the problem segment until a load succeeds" do
      state = state_with_tab_bar(TabBar.new(Tab.new_file(1, "main.ex")))
      assert Data.from_state(state).common.config_problem == nil

      failure = Minga.Config.LoadFailure.new("/tmp/config.exs", "bad config", 3)
      failed = MingaEditor.Handlers.Notifications.report_config_load(state, failure)

      assert Data.from_state(failed).common.config_problem == "bad config"

      cleared = MingaEditor.ConfigReloadEffect.finish(failed, :ok)
      assert Data.from_state(cleared).common.config_problem == nil
    end

    test "a failed reload reports the global config's state, and a rejected or crashed one keeps the last" do
      state = state_with_tab_bar(TabBar.new(Tab.new_file(1, "main.ex")))
      error = {:error, "Config reload error"}

      failure = Minga.Config.LoadFailure.new("/tmp/config.exs", "bad config", 3)
      eval_failed = MingaEditor.ConfigReloadEffect.finish(state, error, {:loaded, failure})
      assert Data.from_state(eval_failed).common.config_problem == "bad config"

      rejected = MingaEditor.ConfigReloadEffect.finish(eval_failed, error, :unchanged)
      assert Data.from_state(rejected).common.config_problem == "bad config"

      # A project or extension error after the global config evaluated is not "defaults".
      evaluated = MingaEditor.ConfigReloadEffect.finish(eval_failed, error, {:loaded, nil})
      assert Data.from_state(evaluated).common.config_problem == nil
      assert MingaEditor.ConfigReloadEffect.finish(state, error).feedback.config_problem == nil
    end

    test "a ready peer and a retry in progress do not hide the failed instance" do
      state = state_with_tab_bar(TabBar.new(Tab.new_file(1, "main.ex")))

      failure = %Minga.Events.LspStatusEvent{
        name: :elixir_ls,
        status: :crashed,
        uri: "file:///failed",
        failure: {:server_exited, 1}
      }

      ready_peer = %{failure | uri: "file:///ready", status: :ready, failure: nil}
      retrying = %{failure | status: :initializing, failure: nil}

      lsp =
        state.lsp
        |> MingaEditor.State.LSP.update_server_status(failure)
        |> MingaEditor.State.LSP.update_server_status(ready_peer)
        |> MingaEditor.State.LSP.update_server_status(retrying)

      data = Data.from_state(%{state | lsp: lsp})
      assert data.common.failed_language_servers == ["elixir_ls"]
      assert data.common.status.language.lsp_status == :error

      ready = %{retrying | status: :ready}
      assert MingaEditor.State.LSP.update_server_status(lsp, ready) == lsp

      ref = make_ref()
      lsp = MingaEditor.State.LSP.begin_reconciliation(lsp, {failure.name, failure.uri}, ref)
      stale = %{ready | reconciliation_ref: make_ref()}
      assert MingaEditor.State.LSP.update_server_status(lsp, stale) == lsp

      lsp = MingaEditor.State.LSP.update_server_status(lsp, %{ready | reconciliation_ref: ref})
      recovered = Data.from_state(%{state | lsp: lsp})
      assert recovered.common.failed_language_servers == []
      assert recovered.common.status.language.lsp_status == :ready
    end
  end

  defp connection(session_id) do
    %MingaAgent.Session.ConnectionSnapshot{
      target: MingaAgent.Session.ConnectionTarget.new(self(), session_id, nil, make_ref()),
      conversation: make_ref(),
      credential_readiness: :checking,
      model_selection: nil,
      provider_phase: :running,
      operation: :idle,
      problem: nil
    }
  end

  defp state_with_tab_bar(tab_bar) do
    %EditorState{
      frontend: %MingaEditor.State.Frontend{port_manager: self()},
      workspace: %SessionState{},
      shell_runtime:
        Runtime.new(
          Registry.get(:traditional),
          %MingaEditor.Shell.Traditional.State{tab_bar: tab_bar}
        )
    }
  end

  defp state_with_buffer(content, options_server, filetype) do
    options_server = options_server || start_supervised!({Options, name: nil})
    buf = start_buffer(content, filetype)
    workspace = workspace_with_buffer(buf)

    state =
      %EditorState{
        frontend: %MingaEditor.State.Frontend{port_manager: self()},
        interaction: %MingaEditor.State.Interaction{options_server: options_server},
        workspace: workspace,
        shell_runtime:
          Runtime.new(Registry.get(:traditional), %MingaEditor.Shell.Traditional.State{})
      }

    {state, buf}
  end

  defp workspace_with_buffer(buf) do
    %SessionState{
      buffers: %Buffers{list: [buf], active_index: 0, active: buf},
      windows: %Windows{
        tree: WindowTree.new(1),
        map: %{1 => Window.new(1, buf, 24, 80)},
        active: 1,
        next_id: 2
      }
    }
  end

  defp with_conversation(state, session, status \\ :idle) do
    conversation =
      @conversation_id
      |> Conversation.new(state.workspace.agent_ui)
      |> Conversation.set_status(status)

    conversation = if session, do: Conversation.attach(conversation, session), else: conversation

    state
    |> Conversations.open(conversation)
    |> Conversations.remember(@conversation_id)
  end

  defp focus_conversation(state) do
    state = LayoutPreset.apply(state, :agent_right, @conversation_id)
    {id, _window} = Windows.find_conversation(state.workspace.windows, @conversation_id)
    %{state | workspace: SessionState.focus_window(state.workspace, id, nil)}
  end

  defp with_agent_chat_window(state) do
    put_in(state.workspace.windows, %{
      state.workspace.windows
      | map: %{
          1 => Window.new_agent_chat(1, "fixture-agent", MingaEditor.Viewport.new(24, 80), nil)
        },
        active: 1
    })
  end

  defp start_buffer(content, filetype) do
    # Use an isolated events registry so edits don't broadcast to the global
    # Git.Tracker, which would race with register_tracked_buffer and overwrite
    # the GitBuffer's conflict state with the buffer's (conflict-free) content.
    registry = :"data_test_events_#{System.unique_integer([:positive])}"

    buf =
      start_supervised!(
        {BufferProcess, [content: "", filetype: filetype, events_registry: registry]},
        id: {:data_test_buffer, System.unique_integer([:positive])}
      )

    :ok = BufferProcess.insert_text(buf, content)
    buf
  end

  defp register_tracked_buffer(buffer, git_pid) do
    Minga.Git.Tracker.put_mapping(buffer, git_pid)
    on_exit(fn -> Minga.Git.Tracker.remove_mapping(buffer) end)
  end

  defp modeline_text(%{left: left, right: right}) do
    Enum.map_join(left ++ right, " ", & &1.text)
  end
end
