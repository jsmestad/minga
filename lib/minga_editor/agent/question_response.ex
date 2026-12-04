defmodule MingaEditor.Agent.QuestionResponse do
  @moduledoc "Submits a response to the displayed Session without blocking the editor."

  alias MingaAgent.{Question, Session}
  alias MingaEditor.Agent.PendingQuestion
  alias MingaEditor.EffectScheduler
  alias MingaEditor.Remote.SessionClient
  alias MingaEditor.Shell.Traditional.NoticeWorkflow
  alias MingaEditor.Shell.Traditional.State, as: TraditionalState
  alias MingaEditor.State

  @type authority :: pid() | SessionClient.Attachment.t() | nil

  @doc "Schedules a response against the exact question and current driver attachment."
  @spec submit(State.t(), PendingQuestion.t(), Question.response()) :: State.t()
  def submit(%State{effect_scheduler: nil} = state, pending, _response),
    do: failed(state, pending.offer, :scheduler_unavailable)

  def submit(%State{effect_scheduler: scheduler} = state, pending, response) do
    editor = self()
    driver = driver(state, pending.session, editor)
    supervisor = EffectScheduler.task_supervisor(scheduler)

    case Task.Supervisor.start_child(supervisor, fn ->
           send_response(editor, pending, response, driver)
         end) do
      {:ok, _worker} -> state
      {:error, _reason} -> failed(state, pending.offer, :scheduler_unavailable)
    end
  catch
    :exit, _reason -> failed(state, pending.offer, :scheduler_unavailable)
  end

  @doc "Reports submission failure only in the workspace that still shows the question."
  @spec failed(State.t(), pos_integer(), term()) :: State.t()
  def failed(state, offer, reason) do
    case TraditionalState.agent(state.shell_runtime.state).pending_question do
      %PendingQuestion{offer: ^offer} -> NoticeWorkflow.publish(state, message(reason))
      _changed -> state
    end
  end

  @spec driver(State.t(), pid(), pid()) :: authority()
  defp driver(%State{agent_connection: %{agent_ingest: ingest}}, session, _editor)
       when node(session) == node() and is_pid(ingest),
       do: ingest

  defp driver(state, session, _editor) when node(session) != node(),
    do: SessionClient.driver(state, session)

  defp driver(_state, _session, editor), do: editor

  @spec send_response(pid(), PendingQuestion.t(), Question.response(), authority()) :: :ok
  defp send_response(editor, pending, response, driver) do
    case respond(pending, response, driver) do
      :ok ->
        :ok

      {:error, reason} ->
        send(editor, {:agent_question_response_failed, pending.offer, reason})
        :ok
    end
  end

  @spec respond(PendingQuestion.t(), Question.response(), authority()) :: :ok | {:error, term()}
  defp respond(%PendingQuestion{session: session, target: target}, response, driver)
       when node(session) == node() and is_pid(driver) do
    Session.respond_to_question_as(session, driver, target, response)
  catch
    :exit, _reason -> {:error, :session_unavailable}
  end

  defp respond(%PendingQuestion{target: target}, response, driver),
    do: SessionClient.drive(driver, {:question, target, response})

  @spec message(term()) :: String.t()
  defp message(:invalid_answer), do: "Enter an answer or choose Cancel question."
  defp message(:not_driver), do: "Only the session driver can answer this question."
  defp message(:question_not_found), do: "That Agent question is no longer available."
  defp message(_reason), do: "Could not answer the Agent question. Reopen it to try again."
end
