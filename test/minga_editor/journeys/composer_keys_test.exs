defmodule MingaEditor.Journeys.ComposerKeysTest do
  @moduledoc """
  The composer behaves like a Vim buffer: it opens in Insert, `↩` adds a newline while typing, and Normal-mode `↩` or `⌘↩` sends. `⌥↩` queues, `SPC a s` and `⌘.` stop and keep the queue, and `q` closes the split only outside the composer (docs/design/keys.md, Composer; #4055).

  The slow mock provider starts a turn and never finishes it, so a sent prompt leaves Minga working until it is stopped.
  """

  use Minga.Test.EditorCase, async: true

  alias Minga.Config.Options
  alias Minga.Design.Tokens
  alias MingaAgent.Session
  alias MingaAgent.ToolApproval.{Preview, Public, Target}
  alias MingaEditor.Agent.QueueSurface
  alias MingaEditor.Agent.Tasks
  alias MingaEditor.Frontend.Capabilities
  alias MingaEditor.FocusOwner
  alias MingaEditor.Session.ChromeState
  alias MingaEditor.Shell.Runtime
  alias MingaEditor.Shell.Traditional.Modeline
  alias MingaEditor.StatusBar.Data, as: StatusBarData

  @capabilities %Capabilities{frontend_type: :native_gui, semantic_ui: true}
  @alt 0x04
  @cmd 0x08

  setup tags do
    dir = Minga.Test.TempDir.create!()
    path = Path.join(dir, "journey.txt")
    File.write!(path, "A file beside the conversation")
    options = start_supervised!(Supervisor.child_spec({Options, name: nil}, id: make_ref()))

    ctx =
      start_editor("A file beside the conversation",
        file_path: path,
        project_root: dir,
        shell: :traditional,
        capabilities: @capabilities,
        options_server: options,
        input_only: not Map.get(tags, :rendered, false),
        agent_provider_module: Minga.Test.SessionSlowMockProvider,
        agent_arrival_budget_ms: 4_000
      )

    send_keys_sync(ctx, "<SPC>av")

    session =
      if Map.get(tags, :draft_loaded, true) do
        session = await_session(ctx)
        configure_model(ctx)
        session
      end

    %{editor_ctx: ctx, session: session}
  end

  @tag draft_loaded: false
  test "SPC a v opens the conversation with the composer focused in Insert", %{editor_ctx: ctx} do
    state = editor_state(ctx)
    assert state.workspace.agent_ui.panel.input_focused
    assert editor_mode(ctx) == :insert
    assert state.workspace.keymap_scope == :agent
  end

  test "Enter adds a newline in Insert; Normal-mode Enter sends", %{
    editor_ctx: ctx,
    session: session
  } do
    send_keys_sync(ctx, "first<CR>second")
    assert prompt(ctx) == "first\nsecond"
    assert user_messages(session) == []

    send_keys_sync(ctx, "<Esc><CR>")

    # The send is answered in the Editor's mailbox, so the composer clears when the answer lands.
    assert user_messages(session) == ["first\nsecond"]
    await_prompt(ctx, "")
  end

  test "a pending count or operator keeps Enter for Vim instead of sending", %{
    editor_ctx: ctx,
    session: session
  } do
    send_keys_sync(ctx, "one<CR>two<CR>three<Esc>gg2<CR>")
    assert user_messages(session) == []
    assert prompt(ctx) == "one\ntwo\nthree"

    send_keys_sync(ctx, "ggd<CR><Esc>")
    assert user_messages(session) == []
    assert prompt(ctx) == "one\ntwo\nthree"
  end

  test "Cmd+Enter sends from Insert, and sending while Minga works steers", %{
    editor_ctx: ctx,
    session: session
  } do
    send_keys_sync(ctx, "start")
    send_key_sync(ctx, 13, @cmd)
    assert user_messages(session) == ["start"]
    await_working(ctx)

    send_keys_sync(ctx, "steer")
    send_key_sync(ctx, 13, @cmd)
    await_prompt(ctx, "")
    assert Session.get_queued_messages(session) == {["steer"], []}
  end

  test "Alt+Enter queues the next message while Minga works", %{
    editor_ctx: ctx,
    session: session
  } do
    send_keys_sync(ctx, "start")
    send_key_sync(ctx, 13, @cmd)
    await_working(ctx)

    queue(ctx, "later")
    assert Session.get_queued_messages(session) == {[], ["later"]}
  end

  test "queue keys remove, place and recall one message without sending it", %{
    editor_ctx: ctx,
    session: session
  } do
    send_keys_sync(ctx, "start")
    send_key_sync(ctx, 13, @cmd)
    await_working(ctx)

    queue(ctx, "first")
    queue(ctx, "second")
    send_keys_sync(ctx, "<Esc><Esc><SPC>aqq")
    state = await_queue(ctx, ["first", "second"], [])
    assert FocusOwner.derive(state).surface == :queue
    assert StatusBarData.from_state(state).common.status.file.name == "*minga-queue*"

    send_keys_sync(ctx, "d<Esc>jdd")
    await_queue(ctx, ["first"], ["second"])
    assert Session.get_queued_messages(session) == {[], ["first"]}

    send_keys_sync(ctx, "p")
    await_queue(ctx, ["first", "second"], [])

    record = Session.session_id(session)
    target = Target.new(record, "admitted-tool-turn", "still-pending")
    approval = Public.new(target, "shell", %{}, Preview.new(:command, "Review", ["pwd"]))
    send(ctx.editor, {:agent_event, session, {:approval_pending, approval}})

    assert %{pending_approval: %{approval: ^approval}} =
             MingaEditor.Shell.Traditional.State.agent(editor_state(ctx).shell_runtime.state)

    send_keys_sync(ctx, "j<CR>")
    await_prompt(ctx, "second")
    state = await_queue(ctx, ["first"], [])

    assert FocusOwner.derive(state).surface == :agent
    assert state.workspace.agent_ui.panel.input_focused
    assert editor_mode(ctx) == :insert
    assert user_messages(session) == ["start"]

    assert %{pending_approval: %{approval: ^approval}} =
             MingaEditor.Shell.Traditional.State.agent(editor_state(ctx).shell_runtime.state)
  end

  test "a pending dd never removes the next row if the first row leaves", %{
    editor_ctx: ctx,
    session: session
  } do
    send_keys_sync(ctx, "start")
    send_key_sync(ctx, 13, @cmd)
    await_working(ctx)
    queue(ctx, "first")
    queue(ctx, "second")
    send_keys_sync(ctx, "<Esc><Esc><SPC>aqq")
    state = await_queue(ctx, ["first", "second"], [])

    %{origin: {_, ^session, record}, contents: %{pending: [first, _]}} =
      state.workspace.agent_ui.queue

    send_keys_sync(ctx, "d")
    assert {:ok, 0} = Session.change_queued_input(session, record, first.identity, :remove)
    await_queue(ctx, ["second"], ["first"])

    send_keys_sync(ctx, "d")
    assert notice_message(ctx) == "That queued message changed. Review it before trying again."
    assert Session.get_queued_messages(session) == {[], ["second"]}
  end

  test "q returns from an empty queue to the transcript and Enter returns to the composer", %{
    editor_ctx: ctx
  } do
    send_keys_sync(ctx, "<Esc><Esc><SPC>aqq")
    assert FocusOwner.derive(await_queue(ctx, [], [])).surface == :queue

    send_keys_sync(ctx, "q")
    state = editor_state(ctx)
    assert FocusOwner.derive(state).surface == :agent
    refute state.workspace.agent_ui.panel.input_focused

    send_keys_sync(ctx, "<SPC>aqq<CR>")
    state = editor_state(ctx)
    assert FocusOwner.derive(state).surface == :agent
    assert state.workspace.agent_ui.panel.input_focused
  end

  @tag :rendered
  test "a queue click cannot remove a row with a stale conversation or revision", %{
    editor_ctx: ctx,
    session: session
  } do
    send_keys_sync(ctx, "start")
    send_key_sync(ctx, 13, @cmd)
    await_working(ctx)
    queue(ctx, "first")
    queue(ctx, "second")
    queue(ctx, "third")
    send_keys_sync(ctx, "<Esc><Esc><SPC>aqq")

    state = await_queue(ctx, ["first", "second", "third"], [])

    %{
      origin: {workspace, ^session, record},
      contents: %{pending: [first, second, _third]}
    } = state.workspace.agent_ui.queue

    {first_id, _revision} = first.identity
    assert state.workspace.agent_ui.queue.selected_id == first_id

    {id, revision} = second.identity

    send_gui_action(
      ctx,
      {:agent_queue_action, {workspace + 1, record}, :remove, {id, revision}, nil}
    )

    send_gui_action(
      ctx,
      {:agent_queue_action, {workspace, record}, :remove, {id, revision + 1}, nil}
    )

    assert Session.get_queued_messages(session) == {[], ["first", "second", "third"]}

    send_gui_action(ctx, {:agent_queue_action, {workspace, record}, :remove, {id, revision}, nil})
    state = await_queue(ctx, ["first", "third"], ["second"])
    assert state.workspace.agent_ui.queue.selected_id == first_id
    assert Session.get_queued_messages(session) == {[], ["first", "third"]}
  end

  @tag :rendered
  test "keyboard and pointer put a message back into its empty queue from the other queue", %{
    editor_ctx: ctx,
    session: session
  } do
    send_keys_sync(ctx, "start")
    send_key_sync(ctx, 13, @cmd)
    await_working(ctx)
    assert {:queued, :steering} = Session.send_prompt(session, "steer")
    queue(ctx, "later")
    send_keys_sync(ctx, "<Esc><Esc><SPC>aqq")
    await_queue(ctx, ["steer", "later"], [])

    send_keys_sync(ctx, "jdd")
    await_queue(ctx, ["steer"], ["later"])
    send_keys_sync(ctx, "P")
    await_queue(ctx, ["steer", "later"], [])

    send_keys_sync(ctx, "jdd")

    assert %{
             origin: {workspace, ^session, record},
             contents: %{pending: [anchor], removed: [removed]}
           } = await_queue(ctx, ["steer"], ["later"]).workspace.agent_ui.queue

    send_gui_action(
      ctx,
      {:agent_queue_action, {workspace, record}, :paste_after, anchor.identity, removed.identity}
    )

    await_queue(ctx, ["steer", "later"], [])
    assert Session.get_queued_messages(session) == {["steer"], ["later"]}
  end

  for {label, stop} <- [{"SPC a s", "<Esc><Esc><SPC>as"}, {"Cmd+.", :cmd_period}] do
    @tag :rendered
    test "#{label} stops, keeps the queue and the draft, and the modeline says Minga stopped", %{
      editor_ctx: ctx,
      session: session
    } do
      send_keys_sync(ctx, "go")
      send_key_sync(ctx, 13, @cmd)
      await_working(ctx)
      queue(ctx, "later")
      send_keys_sync(ctx, "draft")

      case unquote(stop) do
        :cmd_period -> send_key_sync(ctx, ?., @cmd)
        keys -> send_keys_sync(ctx, keys)
      end

      assert Session.status(session) == :stopped
      assert Session.get_queued_messages(session) == {[], ["later"]}
      assert prompt(ctx) == "draft"

      wait_until(ctx, fn _state -> modeline(ctx) =~ "Minga stopped" end,
        message: "expected the modeline to say Minga stopped"
      )
    end
  end

  for {input, draft} <- [{:keyboard, ""}, {:click, "not yet"}] do
    @tag :rendered
    test "Continue via #{input} resumes the interrupted response without sending the draft or queue",
         %{editor_ctx: ctx, session: session} do
      send_keys_sync(ctx, "go")
      send_key_sync(ctx, 13, @cmd)
      await_working(ctx)
      queue(ctx, "later")
      await_prompt(ctx, "")
      send_keys_sync(ctx, unquote(draft))

      %{stop_target: interrupted} = Session.editor_snapshot(session)
      send_key_sync(ctx, ?., @cmd)

      wait_until(ctx, fn _state -> modeline(ctx) =~ "Minga stopped" end,
        message: "expected the exact stopped turn to be displayed"
      )

      assert %{continue_target: ^interrupted} = Session.editor_snapshot(session)
      {record, _request} = interrupted
      send_gui_action(ctx, {:agent_continue_turn, {record, "another request"}})
      assert Session.status(session) == :stopped

      case unquote(input) do
        :keyboard -> send_keys_sync(ctx, "<Esc><CR>")
        :click -> send_gui_action(ctx, {:agent_continue_turn, interrupted})
      end

      await_working(ctx)
      assert %{stop_target: resumed, continue_target: nil} = Session.editor_snapshot(session)
      assert {^record, _new_request} = resumed
      refute resumed == interrupted
      assert user_messages(session) == ["go"]
      assert Session.get_queued_messages(session) == {[], ["later"]}
      assert prompt(ctx) == unquote(draft)

      assert :ok = Session.stop_turn(session, resumed)
      assert {:error, :stale_turn} = Session.continue_stopped(session, interrupted)
      assert Session.status(session) == :stopped
    end
  end

  for {label, to_front} <- [
        {"the conversation's split is closed", "<Esc><Esc><SPC>av"},
        {"SPC a a went back to the file", "<Esc><Esc><SPC>aa"},
        {"the file's window has the focus", "<Esc><Esc><C-w>h"}
      ] do
    @tag :rendered
    test "SPC a s stops the working turn when #{label}", %{editor_ctx: ctx, session: session} do
      send_keys_sync(ctx, "go")
      send_key_sync(ctx, 13, @cmd)
      await_working(ctx)

      send_keys_sync(ctx, unquote(to_front))
      send_keys_sync(ctx, "<SPC>as")

      wait_until(ctx, fn _state -> Session.status(session) == :stopped end,
        message: "expected SPC a s to stop the turn from a file buffer"
      )

      refute minibuffer(ctx) =~ "no longer active"

      wait_until(ctx, fn _state -> modeline(ctx) =~ "Minga stopped" end,
        message: "expected the modeline of the file in front to say Minga stopped"
      )

      # One fact, one value: the file's modeline, the conversation's row in the Spaces bar and
      # its task (the tasks drawer's row) speak the same state.
      assert spoken_states(ctx, session) == %{modeline: :stopped, space: :stopped, task: :stopped}
    end
  end

  @tag draft_loaded: false
  test "Ctrl+U deletes to the start of the line and no longer scrolls while typing", %{
    editor_ctx: ctx
  } do
    send_keys_sync(ctx, "keep<CR>drop this")
    send_keys_sync(ctx, "<C-u>")
    assert prompt(ctx) == "keep\n"

    send_keys_sync(ctx, "again<C-w>")
    assert prompt(ctx) == "keep\n"
  end

  @tag draft_loaded: false
  test "q in the composer's Normal mode is Vim's; q in chat navigation closes the split", %{
    editor_ctx: ctx
  } do
    send_keys_sync(ctx, "<Esc>qa")
    state = editor_state(ctx)
    assert state.workspace.agent_ui.panel.input_focused
    assert {true, "a"} = Minga.Editing.macro_recording_status(state)
    assert Runtime.active_tab(state.shell_runtime).kind == :agent

    send_keys_sync(ctx, "q<Esc>q")
    state = editor_state(ctx)
    refute state.workspace.agent_ui.panel.input_focused
    refute Runtime.active_tab(state.shell_runtime).kind == :agent
  end

  defp await_session(ctx) do
    state =
      wait_until(
        ctx,
        fn state ->
          session = Runtime.active_session(state.shell_runtime)

          # The composer sends through its saved draft, so wait for that draft to load too.
          is_pid(session) and
            match?(
              %{
                connection: %{provider_phase: :running, target: %{session: ^session}},
                draft_save: %{target: {^session, _}, request: {:ready, _, _}}
              },
              state.workspace.agent_ui
            )
        end,
        max_attempts: 500,
        interval_ms: 20,
        message: "expected SPC a v to attach a running session with its draft loaded"
      )

    Runtime.active_session(state.shell_runtime)
  end

  # A saved conversation queues through its durable draft, so the composer
  # clears once the Session confirms the queued input. The key is pressed right
  # after typing, as a fast typist does (#4260).
  defp queue(ctx, text) do
    send_keys_sync(ctx, text)
    send_key_sync(ctx, 13, @alt)
    await_prompt(ctx, "")
  end

  # A recalled or reloaded draft gets a new composer buffer, and the editor stops the old one after it installs the
  # new one. A poll that read the editor state just before that swap can find its buffer already stopped, so it
  # counts as not yet and the next poll reads the replacement.
  defp await_prompt(ctx, expected) do
    wait_until(ctx, fn state -> polled_prompt(state) == expected end,
      max_attempts: 200,
      message: "expected the composer to read #{inspect(expected)}"
    )
  end

  defp await_queue(ctx, pending, removed) do
    wait_until(
      ctx,
      fn state ->
        case state.workspace.agent_ui.queue do
          %QueueSurface{contents: %{pending: shown_pending, removed: shown_removed}} ->
            Enum.map(shown_pending, & &1.preview) == pending and
              Enum.map(shown_removed, & &1.preview) == removed

          %QueueSurface{} ->
            false
        end
      end,
      max_attempts: 200,
      message: "expected the displayed queue and removed rows to match"
    )
  end

  defp await_working(ctx) do
    wait_until(
      ctx,
      fn state ->
        agent = MingaEditor.Shell.Traditional.State.agent(state.shell_runtime.state)

        # Queue and Stop act on the turn the composer shows, so wait for its targets too.
        agent.runtime.status in [:thinking, :tool_executing] and agent.queue_target != nil and
          agent.stop_target != nil
      end,
      max_attempts: 200,
      message: "expected Minga to be working"
    )
  end

  # The mock provider reports no model selection, so the panel would block sends as
  # "No model configured"; name a configured model the way a picked model does.
  defp configure_model(%{editor: editor}) do
    :sys.replace_state(editor, fn state ->
      ui = MingaEditor.Agent.UIState.set_model_name(state.workspace.agent_ui, "openai:test-model")
      MingaEditor.Shell.Traditional.Workflow.install_agent_ui(state, ui)
    end)

    :ok
  end

  # The state each surface speaks for `session`'s conversation, in the design tokens' words.
  defp spoken_states(ctx, session) do
    state = editor_state(ctx)
    {:ok, task} = Tasks.fetch(state.agent_connection.tasks, session)
    data = state |> StatusBarData.from_state() |> StatusBarData.to_modeline_data()
    %{left: left, right: right} = Modeline.gui_segments(data, state.appearance.theme)
    minga = Enum.find(left ++ right, &(&1.id == :minga))

    space =
      state
      |> ChromeState.from_editor_state()
      |> Map.fetch!(:workspaces)
      |> Enum.find(&(&1.kind == :agent))

    %{
      modeline: minga.state,
      space: Tokens.agent_status_state(space.status),
      task: Tasks.Entry.state(task)
    }
  end

  defp prompt(ctx),
    do: MingaEditor.Agent.PromptBuffer.input_text(editor_state(ctx).workspace.agent_ui)

  defp polled_prompt(state) do
    MingaEditor.Agent.PromptBuffer.input_text(state.workspace.agent_ui)
  catch
    :exit, {reason, {GenServer, :call, _}} when reason in [:noproc, :normal] -> :replaced
  end

  defp user_messages(session) do
    for {:user, text} <- Session.messages(session), do: text
  end
end
