defmodule MingaEditor.Agent.DraftWorkflowTest do
  use ExUnit.Case, async: true

  alias Minga.Buffer
  alias MingaAgent.Session
  alias MingaEditor.Agent.{DraftSave, PromptBuffer}
  alias MingaEditor.Agent.DraftWorkflow
  alias MingaEditor.Agent.UIState
  alias MingaEditor.Session.State, as: Workspace
  alias MingaEditor.EffectScheduler
  alias MingaEditor.State
  alias MingaEditor.State.Interaction
  alias MingaEditor.State.{Conversation, Conversations}

  @tag :tmp_dir
  test "quit flushes distinct unsent drafts from retained closed conversations", %{tmp_dir: dir} do
    entries =
      for {id, text} <- [{"a", "alpha draft"}, {"b", "beta draft"}] do
        session =
          start_supervised!(
            {Session,
             session_id: id,
             session_store_dir: dir,
             provider: Minga.Test.SessionMockProvider,
             hooks_enabled?: false},
            id: {:session, id}
          )

        buffer = start_supervised!({Buffer, content: ""}, id: {:draft, id})
        marker = Buffer.inspection_marker(buffer)
        save = DraftSave.loading({session, id}, buffer, make_ref(), marker)
        save = DraftSave.loaded(save, 0, marker, nil)

        ui =
          UIState.new()
          |> UIState.attach_prompt_buffer(buffer)
          |> UIState.project_draft_save(save)
          |> PromptBuffer.set_prompt_text(text)

        {id, text, session, Conversation.new(id, ui) |> Conversation.attach(session)}
      end

    state =
      Enum.reduce(
        entries,
        %State{workspace: %Workspace{}, frontend: %State.Frontend{rendering: :disabled}},
        fn
          {_, _, _, entry}, acc -> Conversations.open(acc, entry)
        end
      )

    assert {:error, with_pending_saves} = DraftWorkflow.before_close(state, :all)

    confirmed =
      Enum.reduce(entries, with_pending_saves, fn {id, _, session, _}, acc ->
        assert_receive {:composer_draft_result, ^session, ^id, {^id, _}, {:ok, 1}} = ack, 1000
        assert {:noreply, confirmed} = MingaEditor.handle_info(ack, acc)
        confirmed
      end)

    assert {:ok, _} = DraftWorkflow.before_close(confirmed, :all)

    for {id, text, session, _} <- entries do
      read = make_ref()
      :ok = Session.request_composer_draft(session, id, read, :read)
      assert_receive {:composer_draft_result, ^session, ^id, ^read, {:ok, 1, %{text: ^text}}}
      refute Enum.any?(Session.messages(session), &match?({:user, _}, &1))
    end
  end

  test "the mention worker replies with an error when its editor's project call exits" do
    project =
      start_supervised!(
        {Task,
         fn ->
           receive do
             {:"$gen_call", _from, :workspace_root} -> exit(:timeout)
           end
         end},
        restart: :temporary
      )

    tasks = start_supervised!(Task.Supervisor)
    scheduler = start_supervised!({EffectScheduler, task_supervisor: tasks})

    state = %State{
      workspace: %Workspace{},
      interaction: Interaction.new(project_server: project),
      effect_scheduler: scheduler
    }

    assert :ok =
             DraftWorkflow.read_mentions_off_editor(
               state,
               "see @lib/a.ex",
               UIState.new(),
               &{:read, &1}
             )

    assert_receive {:read, {:error, "Could not read the files the message names."}}
  end
end
