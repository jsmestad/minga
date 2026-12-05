defmodule MingaEditor.Agent.SessionFollowUpTest do
  @moduledoc """
  Work that needs a newly started Agent session never makes the Editor wait for it (#3934 AC 2).

  The test process plays the Editor: it holds the state and feeds the session start's attach event, the manager's reply and the follow-up's reply through `MingaEditor.handle_info/2`. The session's provider start is held, so any call from the Editor to the session would wait behind it.
  """

  use ExUnit.Case, async: true

  alias Minga.Test.AgentSessionStart
  alias Minga.Test.HeldStartProvider
  alias MingaAgent.Session
  alias MingaAgent.SessionStore
  alias MingaEditor.Commands.Agent, as: AgentCommands
  alias MingaEditor.Agent.{ConversationRestore, PromptBuffer, UIState}
  alias MingaEditor.RenderPipeline.TestHelpers
  alias MingaEditor.Effect.Outcome
  alias MingaEditor.EffectScheduler
  alias MingaEditor.State.AgentConnection
  alias MingaEditor.State.{Conversation, Conversations}
  alias MingaEditor.State.Windows
  alias MingaEditor.Commands.AgentSession
  alias MingaEditor.Handlers.GuiActionHandler
  alias MingaEditor.Shell.Traditional.ModalWorkflow
  alias MingaEditor.Shell.Traditional.TasksDrawerWorkflow
  alias MingaEditor.State.ModalOverlay.Picker, as: PickerPayload
  alias MingaEditor.State.Picker, as: PickerState
  alias MingaEditor.UI.Picker
  alias MingaEditor.UI.Picker.AgentSessionSource
  alias MingaEditor.UI.Picker.Item
  alias MingaEditor.UI.Picker.Context

  # The Editor's reply handling for a held session must finish well inside a
  # GenServer call timeout; a blocking call would take the full 5 s.
  @editor_budget_us 1_000_000

  setup do
    dir = Minga.Test.TempDir.create!()
    _catalog = LLMDB.providers()
    %{state: state(dir), dir: dir}
  end

  test "a saved Sessions choice opens beside source and never replaces another record" do
    state = persisted_state()
    source = state.workspace.windows.active
    first = save_record(nil, "first conversation")
    second = save_record(nil, "second conversation")
    opened = state |> TasksDrawerWorkflow.open() |> pick_saved(first) |> await_restore()

    assert Conversations.focused_id(opened) == first

    assert {_, %{launched_from: ^source}} =
             Windows.find_conversation(opened.workspace.windows, first)

    refute TasksDrawerWorkflow.focused?(opened)
    assert {:ok, %{session: first_session}} = Conversations.fetch(opened, first)
    assert {:user, "first conversation"} in Session.messages(first_session)

    second_open =
      opened |> AgentCommands.return_to_editor() |> pick_saved(second) |> await_restore()

    assert Conversations.focused_id(second_open) == second
    assert {:ok, %{session: second_session}} = Conversations.fetch(second_open, second)
    refute first_session == second_session
    assert Session.session_id(first_session) == first
    assert {:user, "second conversation"} in Session.messages(second_session)

    assert length(
             MingaAgent.SessionManager.list_sessions(second_open.agent_connection.session_manager)
           ) == 2
  end

  test "a draft-only choice opens that record without submitting it" do
    state = persisted_state()
    id = unique_id("saved-draft")
    on_exit(fn -> SessionStore.delete(id) end)

    draft = %MingaAgent.DraftSnapshot{
      text: "unsubmitted draft",
      cursor: {0, 0},
      paste_blocks: [],
      attachments: []
    }

    assert {:ok, 1} = SessionStore.save_presentation(id, 0, draft)

    restored = state |> pick_saved(id) |> await_restore()
    assert Conversations.focused_id(restored) == id
    assert {:ok, %{session: session}} = Conversations.fetch(restored, id)
    refute Enum.any?(Session.messages(session), &match?({:user, _}, &1))
    assert {:ok, 1, ^draft} = SessionStore.read_presentation(id)
  end

  test "a missing saved conversation leaves source focused and creates no empty Session" do
    state = persisted_state()
    source = state.workspace.windows.active
    id = unique_id("missing-saved")
    rejected = state |> AgentCommands.open_session(id) |> await_restore()

    assert rejected.workspace.windows.active == source
    assert rejected.shell_runtime.state.notice.message =~ "unavailable"

    assert {:error, :not_found} =
             MingaAgent.SessionManager.get_session(rejected.agent_connection.session_manager, id)
  end

  for completion <- [:at_origin, :after_close] do
    @tag import_completion: completion
    test "legacy history is copied without replacing the original conversation (#{completion})",
         %{import_completion: completion} do
      state = persisted_state()
      source = state.workspace.windows.active
      manager = state.agent_connection.session_manager
      id = unique_id("import-origin")

      assert {:ok, ^id, session} =
               MingaAgent.SessionManager.start_session(manager,
                 session_id: id,
                 provider: Minga.Test.SessionMockProvider
               )

      ui = PromptBuffer.ensure(UIState.new())
      Minga.Buffer.replace_content(ui.panel.prompt_buffer, "original live draft")

      state =
        state
        |> Conversations.open(Conversation.attach(Conversation.new(id, ui), session))
        |> Conversations.remember(id)
        |> MingaEditor.Shell.Traditional.Workflow.install_agent_ui(ui)
        |> Conversations.open_in_split(id)

      {legacy, path, bytes} = legacy_record()
      choice = saved_choice(state, legacy)
      assert %Item{id: {^legacy, {:legacy_import, {^id, ^session}}}} = choice
      pending = AgentSessionSource.on_select(choice, state)

      waiting =
        if completion == :after_close, do: AgentCommands.return_to_editor(pending), else: pending

      settled = settle_through_editor(waiting)

      imported =
        case completion do
          :at_origin ->
            await_restore(settled)

          :after_close ->
            assert settled.workspace.windows.active == source

            assert settled.shell_runtime.state.notice.message ==
                     "Imported conversation saved in Sessions."

            settled
        end

      assert File.read!(path) == bytes
      assert Session.session_id(session) == id
      assert {:ok, %{session: ^session, ui: original_ui}} = Conversations.fetch(imported, id)
      assert PromptBuffer.input_text(original_ui) == "original live draft"

      copy_id =
        SessionStore.list_recoverable()
        |> Enum.find_value(fn
          {:conversation, %{id: copy, title: ^legacy}} when copy != legacy -> copy
          _unrelated -> nil
        end)

      assert is_binary(copy_id)
      on_exit(fn -> SessionStore.delete(copy_id) end)
      assert {:ok, %{messages: messages}} = SessionStore.load(copy_id)
      assert {:user, "legacy prompt"} in messages

      if completion == :at_origin, do: assert(Conversations.focused_id(imported) == copy_id)
    end
  end

  describe "a follow-up that does not succeed" do
    test "a late Inline Ask seed is kept after the deadline was reported", %{state: state} do
      pending =
        AgentSession.start_conversation(state,
          session_start_hook_enabled?: false,
          follow_up: {:seed, [{:user, "answered late"}]}
        )

      provider = assert_provider_held()
      bound = AgentSessionStart.settle(pending)
      session = Conversations.session(bound)
      [token] = Map.keys(bound.agent_connection.session_follow_ups)

      {:noreply, overdue} =
        MingaEditor.handle_info({:agent_session_follow_up_timeout, token}, bound)

      assert overdue.shell_runtime.state.notice.message =~ "history has not been added"
      HeldStartProvider.release(provider)
      restored = settle_through_editor(overdue)
      assert {:user, "answered late"} in Session.messages(session)
      assert restored.agent_connection.session_follow_ups == %{}
    end

    test "a session that exits before answering is reported", %{state: state} do
      opened =
        AgentSession.start_conversation(state,
          session_start_hook_enabled?: false,
          follow_up: {:seed, [{:user, "lost"}]}
        )

      _provider = assert_provider_held()
      bound = AgentSessionStart.settle(opened)
      session = MingaEditor.State.Conversations.session(bound)

      Process.exit(session, :kill)
      assert_receive {:DOWN, _ref, :process, ^session, :killed} = down, 2_000
      {:noreply, reported} = MingaEditor.handle_info(down, bound)

      assert reported.shell_runtime.state.notice.message =~ "stopped before Inline Ask history"
      assert reported.agent_connection.session_follow_ups == %{}
    end
  end

  describe "an Inline Ask seed into a started session" do
    test "does not wait for provider start and seeds once the session answers", %{state: state} do
      messages = [{:user, "What is this?"}, {:assistant, "It authenticates users."}]

      opened =
        AgentSession.start_conversation(state,
          session_start_hook_enabled?: false,
          follow_up: {:seed, messages}
        )

      provider = assert_provider_held()

      {elapsed, bound} = :timer.tc(fn -> AgentSessionStart.settle(opened) end)
      assert elapsed < @editor_budget_us
      session = MingaEditor.State.Conversations.session(bound)
      assert is_pid(session)

      HeldStartProvider.release(provider)
      _seeded = settle_through_editor(bound)

      assert inspect(Session.messages(session)) =~ "It authenticates users."
    end
  end

  # The held provider must not block startup follow-up dispatch from source.
  @spec state(String.t()) :: MingaEditor.State.t()
  defp state(dir) do
    state = TestHelpers.base_state(rendering: :disabled)

    connection = AgentConnection.new(HeldStartProvider, test_pid: self())
    %{state | agent_connection: %{connection | session_manager: held_manager(dir)}}
  end

  defp pick_saved(state, saved) do
    choice = saved_choice(state, saved)
    assert %Item{} = choice

    picker_state =
      %PickerState{
        picker: Picker.new([choice], title: "Sessions"),
        source: AgentSessionSource,
        restore: MingaEditor.UI.Picker.Source.capture_origin(state)
      }
      |> PickerState.begin_query_session()

    opened = ModalWorkflow.open(state, {:picker, PickerPayload.new(picker_state)})

    GuiActionHandler.dispatch(
      opened,
      {:picker_item_activate, picker_state.activation_offer.generation, 1}
    )
  end

  defp persisted_state do
    supervisor = start_supervised!({DynamicSupervisor, strategy: :one_for_one})
    name = :"sessions_picker_#{System.unique_integer([:positive])}"

    manager =
      start_supervised!({MingaAgent.SessionManager, name: name, session_supervisor: supervisor})

    tasks = start_supervised!(Task.Supervisor)
    scheduler = start_supervised!({EffectScheduler, task_supervisor: tasks})
    :ok = EffectScheduler.attach(scheduler, self())
    state = TestHelpers.base_state(rendering: :disabled)
    connection = AgentConnection.new(Minga.Test.SessionMockProvider, [])

    %{
      state
      | agent_connection: %{connection | session_manager: manager},
        effect_scheduler: scheduler
    }
  end

  defp saved_choice(state, id) do
    state
    |> Context.from_editor_state()
    |> AgentSessionSource.candidates()
    |> Enum.find(&match?(%Item{id: {^id, {_, _}}}, &1))
  end

  defp await_restore(%{effect_scheduler: scheduler} = state) do
    assert_receive {:effect_result, ^scheduler,
                    %Outcome{request: %{handler: ConversationRestore}}} =
                     message,
                   3_000

    {:noreply, restored} = MingaEditor.handle_info(message, state)
    restored
  end

  # The manager outlives a session the test kills and stops its sessions when the test ends.
  @spec held_manager(String.t()) :: pid()
  defp held_manager(dir) do
    test = self()

    spawn_link(fn ->
      Process.flag(:trap_exit, true)
      serve_starts(test, dir)
    end)
  end

  @spec serve_starts(pid(), String.t()) :: no_return()
  defp serve_starts(test, dir) do
    receive do
      {:"$gen_call", from, {:start_session, opts}} ->
        opts = Keyword.merge(opts, session_store_dir: dir, hooks_enabled?: false)
        {:ok, session} = Session.start_link(opts)
        GenServer.reply(from, {:ok, opts[:session_id], session})
        serve_starts(test, dir)

      {:EXIT, ^test, reason} ->
        exit(reason)

      {:EXIT, _session, _reason} ->
        serve_starts(test, dir)
    end
  end

  @spec assert_provider_held() :: pid()
  defp assert_provider_held do
    assert_receive {:provider_start_held, provider}, 5_000
    provider
  end

  # Delivers the session's replies through the Editor's message handling until no follow-up is outstanding.
  @spec settle_through_editor(MingaEditor.State.t()) :: MingaEditor.State.t()
  defp settle_through_editor(%{agent_connection: %{session_follow_ups: pending}} = state)
       when map_size(pending) == 0,
       do: state

  defp settle_through_editor(state) do
    receive do
      {[:alias | _ref], _reply} = reply ->
        {:noreply, state} = MingaEditor.handle_info(reply, state)
        settle_through_editor(state)
    after
      5_000 -> flunk("expected the session's follow-up reply")
    end
  end

  defp save_record(dir, question) do
    id = unique_id("saved")
    on_exit(fn -> SessionStore.delete(id, dir) end)

    :ok =
      SessionStore.save(
        %{
          id: id,
          timestamp: DateTime.to_iso8601(DateTime.utc_now()),
          model_name: "test-model",
          messages: [{:user, question}, {:assistant, "reply"}],
          continuation: MingaAgent.Session.Continuation.new(),
          usage: %MingaAgent.TurnUsage{
            input: 1,
            output: 1,
            cache_read: 0,
            cache_write: 0,
            cost: 0.0
          }
        },
        dir
      )

    id
  end

  defp unique_id(prefix), do: "#{prefix}-#{System.unique_integer([:positive])}"

  defp legacy_record do
    id = unique_id("legacy")
    dir = SessionStore.sessions_dir()
    File.mkdir_p!(dir)
    path = Path.join(dir, id <> ".json")
    on_exit(fn -> File.rm(path) end)

    bytes =
      JSON.encode!(%{
        "id" => id,
        "timestamp" => "2026-01-01T00:00:00Z",
        "last_message_at" => "2026-01-01T00:00:00Z",
        "title" => id,
        "model_name" => "test-model",
        "provider_name" => "native",
        "messages" => [%{"type" => "user", "text" => "legacy prompt"}],
        "usage" => %{}
      })

    File.write!(path, bytes)
    {id, path, bytes}
  end
end
