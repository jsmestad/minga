defmodule MingaEditor.Agent.CompactionTest do
  @moduledoc "Behavior tests for the session-keyed agent compaction effect."

  use ExUnit.Case, async: true

  alias MingaEditor.Agent.Compaction
  alias MingaEditor.Agent.UIState
  alias MingaEditor.Agent.UIState.Compaction, as: CompactionState
  alias MingaEditor.Effect.Outcome
  alias MingaEditor.Session.State, as: WorkspaceState
  alias MingaEditor.Shell.Runtime
  alias MingaEditor.Shell.Traditional.State, as: TraditionalState
  alias MingaEditor.State, as: EditorState
  alias MingaEditor.State.{Conversation, Conversations}

  test "request is zero-queue FIFO keyed by session pid" do
    session = fake_session()
    request = Compaction.request(session)

    assert request.resource == {:agent_session, session}
    assert request.policy.mode == :fifo
    assert request.policy.max_queued == 0
  end

  test "failed and canceled outcomes clear matching progress while stale results do not" do
    session = fake_session()
    state = state_for(session)
    request = Compaction.request(session)

    {failed, %Outcome{value: {:failed, _reason}}} =
      Compaction.apply(state, Outcome.failed(request, :provider_error))

    assert failed.workspace.agent_ui.compaction.execution == :idle
    assert failed.workspace.agent_ui.toast.message == "Auto-compact failed: :provider_error"

    state = state_for(session)

    {canceled, %Outcome{value: {:canceled, _reason}}} =
      Compaction.apply(state, Outcome.canceled(request, :requested))

    assert canceled.workspace.agent_ui.compaction.execution == :idle

    other_session = fake_session()
    stale_state = state_for(other_session)

    {unchanged, %Outcome{value: {:stale, :agent_session_changed}}} =
      Compaction.apply(stale_state, Outcome.completed(request, "summary"))

    assert unchanged == stale_state
  end

  test "background outcomes clear progress only on the exact conversation" do
    active_session = fake_session()
    background_session = fake_session()
    state = state_for(active_session)

    state =
      Conversations.open(
        state,
        Conversation.attach(
          Conversation.new("background", state.workspace.agent_ui),
          background_session
        )
      )

    request = Compaction.request(background_session)

    {updated, %Outcome{value: {:failed, _reason}}} =
      Compaction.apply(state, Outcome.failed(request, :provider_error))

    assert {:ok, %Conversation{ui: background_ui}} = Conversations.fetch(updated, "background")
    assert background_ui.compaction.execution == :idle
    assert background_ui.toast.message == "Auto-compact failed: :provider_error"
    assert updated.workspace.agent_ui == state.workspace.agent_ui
  end

  test "scheduler admission failure clears transient progress and surfaces terminal error" do
    session = fake_session()
    state = state_for(session)

    updated = Compaction.schedule(state, session)

    assert updated.workspace.agent_ui.compaction.execution == :idle
    assert updated.workspace.agent_ui.toast.level == :error
    assert updated.workspace.agent_ui.toast.message =~ "admission_failed"
    assert updated.render.render_correlation.timer != nil
    Process.cancel_timer(updated.render.render_correlation.timer)
  end

  defp state_for(session) do
    agent_ui =
      UIState.new()
      |> UIState.replace_compaction(%CompactionState{execution: :requested})

    %EditorState{
      frontend: %MingaEditor.State.Frontend{port_manager: self(), backend: :tui},
      workspace: %WorkspaceState{agent_ui: agent_ui},
      shell_runtime: Runtime.new(Runtime.default_entry(), %TraditionalState{})
    }
    |> Conversations.open(Conversation.attach(Conversation.new("active", agent_ui), session))
    |> Conversations.remember("active")
  end

  defp fake_session do
    pid =
      spawn(fn ->
        receive do
          :stop -> :ok
        end
      end)

    on_exit(fn -> send(pid, :stop) end)
    pid
  end
end
