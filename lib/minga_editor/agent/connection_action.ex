defmodule MingaEditor.Agent.ConnectionAction do
  @moduledoc """
  Executes model selection, connection retry, exact cancellation, model route checks, and sign-out outside the Editor.

  Every request retains the exact target offered by a named conversation. Session validates that target at the mutation boundary; canonical connection events update presentation. Completions cannot change focus or update a replacement attachment.
  """

  @behaviour MingaEditor.Effect

  alias MingaAgent.Credentials
  alias MingaAgent.ModelSelection
  alias MingaAgent.Session
  alias MingaAgent.Session.{ConnectionSnapshot, ConnectionTarget}
  alias MingaEditor.Agent.UIState
  alias MingaEditor.Effect.Outcome
  alias MingaEditor.Effect.Policy
  alias MingaEditor.Effect.Request
  alias MingaEditor.EffectScheduler
  alias MingaEditor.Shell.Traditional.NoticeWorkflow
  alias MingaEditor.Shell.Traditional.Workflow
  alias MingaEditor.State, as: EditorState
  alias MingaEditor.State.{Conversation, Conversations}

  @type intent ::
          {:model, String.t() | ModelSelection.t()}
          | :retry
          | {:cancel, reference()}
          | {:check_route, route_id :: String.t(), short_name :: String.t()}
          | {:sign_out, provider :: String.t()}
  @type t :: %__MODULE__{
          target: ConnectionTarget.t(),
          intent: intent()
        }

  @enforce_keys [:target, :intent]
  defstruct [:target, :intent]

  @doc "Captures the focused named conversation's connection without querying Session."
  @spec origin(EditorState.t()) ::
          {:ok, Conversation.id(), ConnectionSnapshot.t()} | {:error, :connection_unavailable}
  def origin(%EditorState{} = state) do
    with id when is_binary(id) <- focused_conversation(state),
         {:ok,
          %Conversation{
            session: session,
            ui: %{
              connection:
                %ConnectionSnapshot{target: %{session: session, session_id: id}} = snapshot
            }
          }} <- Conversations.fetch(state, id) do
      {:ok, id, snapshot}
    else
      _unavailable -> {:error, :connection_unavailable}
    end
  end

  @doc "Reads the exact attached presentation; a reused ID or changed route is not the same target."
  @spec owner(EditorState.t(), ConnectionTarget.t()) :: {:ok, UIState.t()} | :stale
  def owner(%EditorState{} = state, %ConnectionTarget{session_id: id, session: pid} = target) do
    case Conversations.fetch(state, id) do
      {:ok, %Conversation{session: ^pid, ui: %UIState{connection: %{target: ^target}} = ui}} ->
        {:ok, ui}

      _unavailable ->
        :stale
    end
  end

  @doc "Projects a result into its owning conversation and reports whether it has focus."
  @spec project(EditorState.t(), ConnectionTarget.t(), (UIState.t() -> UIState.t())) ::
          {:active | :background, EditorState.t()} | :unowned
  def project(%EditorState{} = state, %ConnectionTarget{session_id: id} = target, update) do
    case owner(state, target) do
      {:ok, ui} ->
        updated = update.(ui)

        next =
          if state.last_conversation == id,
            do: Workflow.install_agent_ui(state, updated),
            else: Conversations.put_ui(state, id, updated)

        if focused_conversation(state) == id, do: {:active, next}, else: {:background, next}

      :stale ->
        :unowned
    end
  end

  @spec focused_conversation(EditorState.t()) :: Conversation.id() | nil
  defp focused_conversation(%EditorState{workspace: %{windows: windows}}),
    do: Conversations.window_id(windows, windows.active)

  @doc "Checks that an offered action still belongs to the focused connection."
  @spec offered?(EditorState.t(), ConnectionTarget.t()) :: boolean()
  def offered?(%EditorState{} = state, %ConnectionTarget{} = target) do
    match?({:ok, _, %{target: ^target}}, origin(state))
  end

  @doc "Captures a command's origin before scheduling its requested mutation."
  @spec schedule_current(EditorState.t(), intent()) :: EditorState.t()
  def schedule_current(state, intent) do
    case origin(state) do
      {:ok, _id, snapshot} ->
        schedule(state, snapshot.target, intent)

      {:error, :connection_unavailable} ->
        NoticeWorkflow.publish(
          state,
          unavailable_message(MingaEditor.State.Conversations.session(state))
        )
    end
  end

  @spec unavailable_message(pid() | nil) :: String.t()
  defp unavailable_message(nil), do: "No agent session; model selection was not changed."

  defp unavailable_message(_session),
    do: "Connection details are unavailable. Reopen the conversation."

  @doc "Schedules one explicitly targeted mutation without queuing stale user actions."
  @spec schedule(EditorState.t(), ConnectionTarget.t(), intent()) :: EditorState.t()
  def schedule(%EditorState{} = state, %ConnectionTarget{} = target, intent) do
    if offered?(state, target),
      do: schedule_offered(state, target, intent),
      else:
        NoticeWorkflow.publish(
          state,
          "The conversation or model changed. Reopen the connection menu."
        )
  end

  @spec schedule_offered(EditorState.t(), ConnectionTarget.t(), intent()) :: EditorState.t()
  defp schedule_offered(state, %ConnectionTarget{session: session} = target, {:cancel, ref})
       when node(session) == node() do
    :ok = Session.request_connection_cancel(session, target, ref)
    state
  end

  defp schedule_offered(state, %ConnectionTarget{session: session}, intent)
       when node(session) != node() and (intent == :retry or elem(intent, 0) == :cancel) do
    NoticeWorkflow.publish(state, "Manage the connection on the host running this agent session.")
  end

  defp schedule_offered(state, %ConnectionTarget{} = target, intent) do
    state =
      case intent do
        {:check_route, _route, name} -> NoticeWorkflow.publish(state, "Checking #{name}…")
        _ -> state
      end

    effect = %__MODULE__{target: target, intent: intent}
    request = Request.new(effect, resource(effect), Policy.fifo(0))
    admit(state, request, state.effect_scheduler)
  end

  @impl true
  @spec run(t()) :: {:ok, :applied | {:notice, String.t()}} | {:error, term()}
  def run(%__MODULE__{target: target, intent: intent}) do
    case execute(target, intent) do
      :ok -> {:ok, :applied}
      {:notice, message} -> {:ok, {:notice, message}}
      {:error, reason} -> {:error, reason}
    end
  catch
    :exit, _reason -> {:error, :session_unavailable}
  end

  @impl true
  @spec apply(EditorState.t(), Outcome.t()) :: {EditorState.t(), Outcome.t()}
  def apply(state, %Outcome{request: %{effect: %__MODULE__{} = effect}} = outcome) do
    case owner(state, effect.target) do
      {:ok, _ui} -> {apply_owned(state, effect.target, outcome.value), outcome}
      :stale -> {state, Outcome.stale(outcome, :connection_origin_removed)}
    end
  end

  @impl true
  @spec render?(Outcome.t()) :: boolean()
  def render?(%Outcome{value: {:failed, _reason}}), do: true
  def render?(%Outcome{value: {:completed, {:notice, _message}}}), do: true
  def render?(%Outcome{}), do: false

  @spec execute(ConnectionTarget.t(), intent()) ::
          :ok | {:notice, String.t()} | {:error, term()}
  defp execute(target, {:model, selection}),
    do: Session.set_model_for_target(target.session, target, selection)

  defp execute(target, :retry), do: Session.retry_connection(target.session, target)

  defp execute(target, {:check_route, route_id, name}) do
    # minga:allow-blocking — runs in ConnectionAction.run/1 under EffectScheduler, not in the Editor
    case Session.check_inference_route(target.session, route_id) do
      {:ok, entry} -> {:notice, route_check_message(name, entry.status)}
      {:error, :not_found} -> {:error, "#{name} is no longer available. Reopen /model."}
      {:error, :unsupported} -> {:error, "#{name} needs the Native agent backend."}
    end
  end

  # Removes the local ChatGPT sign-in or a stored API key, then asks the Session to resolve its
  # credentials again. An environment key is never removed.
  defp execute(target, {:sign_out, provider}) do
    case Credentials.revoke(provider) do
      :ok ->
        Session.refresh_credentials(target.session)
        {:notice, sign_out_message(provider)}

      {:error, :oauth_file_busy} ->
        {:error, "ChatGPT is refreshing its sign-in. Sign out again in a moment."}

      {:error, _reason} ->
        {:error, "Could not remove the #{provider_name(provider)} credential."}
    end
  end

  @spec sign_out_message(String.t()) :: String.t()
  defp sign_out_message("openai_codex"), do: "Signed out of ChatGPT."

  defp sign_out_message(provider),
    do:
      "Removed the stored #{provider} API key. #{Credentials.env_var_for(provider)} still applies when set."

  @spec provider_name(String.t()) :: String.t()
  defp provider_name("openai_codex"), do: "ChatGPT"
  defp provider_name(provider), do: provider

  @spec route_check_message(String.t(), MingaAgent.InferenceRoute.Status.t()) :: String.t()
  defp route_check_message(name, %{availability: {:ready, account}}),
    do: "#{name} is ready: #{account}."

  defp route_check_message(_name, status),
    do: MingaEditor.UI.Picker.AgentConnectionSource.setup_readiness(status)

  @spec resource(t()) :: term()
  defp resource(%__MODULE__{target: target}), do: {:agent_connection, target.session}

  @spec admit(EditorState.t(), Request.t(), pid() | nil) :: EditorState.t()
  defp admit(state, request, nil), do: fail_admission(state, request)

  defp admit(state, request, scheduler) do
    case EffectScheduler.schedule(scheduler, request) do
      {:ok, _id, _disposition} -> state
      {:error, _reason} -> fail_admission(state, request)
    end
  catch
    :exit, _reason -> fail_admission(state, request)
  end

  @spec fail_admission(EditorState.t(), Request.t()) :: EditorState.t()
  defp fail_admission(state, request) do
    {state, _outcome} = __MODULE__.apply(state, Outcome.failed(request, :scheduler_unavailable))
    MingaEditor.schedule_render(state, 16)
  end

  @spec apply_owned(EditorState.t(), ConnectionTarget.t(), Outcome.value()) :: EditorState.t()
  defp apply_owned(state, target, {:failed, reason}),
    do: report_result(state, target, failure_message(reason), :error)

  defp apply_owned(state, target, {:completed, {:notice, message}}),
    do: report_result(state, target, message, :info)

  defp apply_owned(state, _target, _value), do: state

  @doc "Shows a connection result without publishing an inactive conversation's notice."
  @spec report_result(EditorState.t(), ConnectionTarget.t(), String.t(), :error | :info) ::
          EditorState.t()
  def report_result(state, target, message, kind) do
    case project(state, target, &UIState.push_toast(&1, message, kind)) do
      {:active, updated} -> NoticeWorkflow.publish(updated, message)
      {:background, updated} -> updated
      :unowned -> state
    end
  end

  @spec failure_message(term()) :: String.t()
  defp failure_message(:scheduler_unavailable),
    do: "Connection action is busy or unavailable. Try again."

  defp failure_message(:session_unavailable),
    do: "The original agent session is unavailable. Reconnect before retrying."

  defp failure_message(:stale_target),
    do: "The conversation or model changed. Reopen the connection menu."

  defp failure_message(:already_committed),
    do: "Credentials were already saved. Cancellation did not undo them."

  defp failure_message(:superseded),
    do: "This connection action was replaced. Reopen the connection menu."

  defp failure_message(reason) when is_binary(reason), do: reason

  defp failure_message(_reason),
    do: "The connection action failed. Reopen the connection menu to retry."
end
