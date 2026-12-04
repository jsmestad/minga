defmodule MingaEditor.Remote.SessionClient.Attachment do
  @moduledoc false

  alias MingaEditor.Remote.SessionClient

  @derive {Inspect, except: [:capability, :reservation]}
  @enforce_keys [:pid, :id, :session, :capability]
  defstruct [:reservation | @enforce_keys]

  @type t :: %__MODULE__{
          pid: pid(),
          id: String.t(),
          session: pid(),
          capability: reference(),
          reservation: reference() | nil
        }
  @type operation ::
          {:prompt, String.t() | [ReqLLM.Message.ContentPart.t()]}
          | {:continue, {String.t(), String.t()}}
          | {:stop, MingaAgent.Session.stop_target()}
          | {:volatile_follow_up, String.t() | [ReqLLM.Message.ContentPart.t()]}
          | {:question, MingaAgent.Question.Target.t(), MingaAgent.Question.response()}
          | {:composer, MingaAgent.Session.remote_composer_operation()}
          | {:approve, MingaAgent.Session.approval_target(),
             MingaAgent.Session.approval_decision()}
          | :detach
          | :begin_oauth
          | {:complete_oauth, String.t(), String.t()}
          | {:system_message, String.t(), :info | :error}

  # The attach worker may return before the editor can commit the result. The
  # deadline also reaps a subscriber whose attaching task was cancelled.
  @pending_timeout 15_000
  @call_timeout 16_000

  @spec start(pid(), String.t(), pid()) :: {:ok, t()}
  def start(editor, id, session) do
    capability = make_ref()
    endpoint = spawn(fn -> init(editor, id, session, capability) end)
    {:ok, %__MODULE__{pid: endpoint, id: id, session: session, capability: capability}}
  end

  @spec prepared(t(), reference() | nil) :: t()
  def prepared(%__MODULE__{} = attachment, reservation),
    do: %{attachment | reservation: reservation}

  @spec bind(t(), pid(), String.t() | nil) :: :ok | {:error, term()}
  def bind(%__MODULE__{session: session} = attachment, session, token),
    do: control(attachment, {:bind, token})

  def bind(%__MODULE__{}, _changed, _token), do: {:error, :stale_attachment}

  @spec commit(t()) :: :ok
  def commit(attachment), do: post(attachment, :commit)

  @spec catch_up(t(), String.t() | nil, non_neg_integer()) :: term()
  def catch_up(attachment, token, cursor), do: control(attachment, {:catch_up, token, cursor})

  @spec release(t(), String.t(), reference()) :: :ok
  def release(attachment, server, completion),
    do: post(attachment, {:release, server, completion})

  @spec retire(t()) :: :ok
  def retire(attachment), do: post(attachment, :retire)

  @spec run(t(), operation()) :: term()
  def run(attachment, operation) do
    case control(attachment, {:run, operation}) do
      {:error, :attachment_unavailable} -> {:error, :not_driver}
      result -> result
    end
  end

  defp control(%__MODULE__{pid: endpoint, capability: capability}, operation) do
    {:ok, reply} =
      :gen.call(endpoint, :attachment_control, {capability, operation}, @call_timeout)

    reply
  catch
    :exit, _reason -> {:error, :attachment_unavailable}
  end

  defp post(%__MODULE__{pid: endpoint, capability: capability}, operation) do
    send(endpoint, {:attachment_cast, capability, operation})
    :ok
  end

  # The broker sends its receipt directly here. A generic OTP debug log would
  # retain incoming messages outside any status redaction callback.
  defp init(editor, id, session, capability) do
    loop(%{
      id: id,
      editor: editor,
      editor_monitor: Process.monitor(editor),
      remote_monitor: Process.monitor(session),
      deadline: :erlang.start_timer(@pending_timeout, self(), :unclaimed),
      session: session,
      capability: capability,
      phase: :unbound,
      token: nil,
      receipt: nil,
      events: :queue.new()
    })
  end

  defp loop(state) do
    case next(state) do
      {:noreply, state} -> loop(state)
      :stop -> :ok
    end
  end

  defp next(%{capability: capability} = state) do
    receive do
      {:attachment_control, {caller, _tag} = from, {^capability, operation}}
      when is_pid(caller) and node(caller) == node() ->
        case handle_control(operation, state) do
          {:reply, result, state} ->
            :gen.reply(from, result)
            {:noreply, state}

          {:detach, result} ->
            :gen.reply(from, result)
            :stop
        end

      {:attachment_control, {caller, _tag} = from, _operation} when is_pid(caller) ->
        :gen.reply(from, {:error, :not_driver})
        {:noreply, state}

      {:attachment_cast, ^capability, operation} ->
        handle_lifecycle(operation, state)

      message ->
        handle_event(message, state)
    end
  catch
    # A failed broker call may raise with the last arguments in its reason or
    # stack. Retire the endpoint without publishing any of those diagnostics.
    _kind, _reason ->
      Minga.Log.error(:distribution, "Remote attachment stopped after an internal failure")
      notify_retirement(state, :attachment_failed)
      :stop
  end

  defp handle_control({:bind, token}, %{phase: :unbound} = state),
    do: {:reply, :ok, %{state | token: token, phase: :pending}}

  defp handle_control({:catch_up, token, cursor}, %{phase: :live} = state) do
    result =
      SessionClient.attach_snapshot(
        self(),
        state.id,
        state.session,
        token || state.token,
        cursor
      )

    {:reply, result, state}
  end

  defp handle_control({:run, operation}, %{phase: :live} = state) do
    result = perform(state, operation, state.receipt)

    case {operation, result} do
      {:detach, :ok} -> {:detach, :ok}
      _other -> {:reply, result, state}
    end
  end

  defp handle_control({:run, _operation}, state), do: {:reply, {:error, :not_driver}, state}
  defp handle_control(_operation, state), do: {:reply, {:error, :stale_attachment}, state}

  defp handle_lifecycle(:commit, %{phase: :pending} = state) do
    Process.cancel_timer(state.deadline)
    for event <- :queue.to_list(state.events), do: forward(state, event)
    state = %{state | phase: :live, deadline: nil, events: :queue.new()}
    ready(state)
    {:noreply, state}
  end

  defp handle_lifecycle({:release, server, completion}, %{phase: :pending} = state),
    do:
      release_if_authorized(%{
        state
        | phase: {:releasing, server, completion},
          events: :queue.new()
      })

  defp handle_lifecycle(:retire, _state), do: :stop
  defp handle_lifecycle(_operation, state), do: {:noreply, state}

  defp handle_event({:agent_question_attachment, session, receipt}, %{session: session} = state)
       when is_binary(receipt) and byte_size(receipt) == 32 do
    state = %{state | receipt: receipt}
    ready(state)
    release_if_authorized(state)
  end

  defp handle_event({:agent_event, session, event}, %{session: session, phase: phase} = state) do
    case phase do
      :live ->
        forward(state, event)
        {:noreply, state}

      {:releasing, _, _} ->
        {:noreply, state}

      _uncommitted ->
        {:noreply, %{state | events: :queue.in(event, state.events)}}
    end
  end

  defp handle_event({:DOWN, ref, :process, _, _}, %{editor_monitor: ref}), do: :stop

  defp handle_event({:DOWN, ref, :process, _, reason}, %{remote_monitor: ref} = state) do
    reason =
      if reason in [:noconnection, :noproc, :normal, :shutdown],
        do: reason,
        else: :attachment_failed

    notify_retirement(state, reason)
    :stop
  end

  defp handle_event({:timeout, ref, :unclaimed}, %{deadline: ref} = state) do
    notify_retirement(state, :attachment_timeout)
    :stop
  end

  defp handle_event(_message, state), do: {:noreply, state}

  defp notify_retirement(%{phase: :live} = state, reason),
    do: send(state.editor, {:remote_agent_down, self(), state.session, reason})

  defp notify_retirement(%{phase: {:releasing, _, _}} = state, _reason),
    do: report_release(state, :uncertain)

  defp notify_retirement(_state, _reason), do: :ok

  defp release_if_authorized(%{phase: {:releasing, _, _}, token: token, receipt: receipt} = state)
       when is_binary(token) and is_binary(receipt),
       do: release_with_receipt(state, token, receipt)

  defp release_if_authorized(state), do: {:noreply, state}

  defp release_with_receipt(state, token, receipt) do
    result =
      case Process.read_timer(state.deadline) do
        remaining when is_integer(remaining) and remaining > 0 ->
          SessionClient.release(state.session, state.id, token, {self(), receipt}, remaining)

        _elapsed ->
          {:error, :attachment_timeout}
      end

    report_release(state, if(result == :ok, do: :detached, else: :uncertain))
    :stop
  end

  defp report_release(%{phase: {:releasing, server, completion}} = state, result) do
    send(state.editor, {:remote_agent_released, {state.id, server}, self(), completion, result})
  end

  defp forward(state, event),
    do: send(state.editor, {:remote_agent_event, self(), state.session, event})

  defp ready(%{phase: :live, receipt: receipt} = state) when is_binary(receipt),
    do: send(state.editor, {:remote_agent_authority_ready, self(), state.session})

  defp ready(_state), do: :ok

  defp perform(%{session: session}, {:prompt, content}, _receipt),
    do: SessionClient.send_prompt(session, content, self())

  defp perform(%{session: session}, {:stop, target}, _receipt),
    do: MingaAgent.Session.stop_turn(session, target)

  defp perform(%{session: session}, {:volatile_follow_up, content}, _receipt),
    do: MingaAgent.Session.queue_follow_up(session, content)

  defp perform(%{session: session}, {:approve, target, decision}, _receipt),
    do: SessionClient.approve(session, target, decision, self())

  defp perform(%{session: session, id: id}, :detach, receipt),
    do: SessionClient.detach(node(session), id, if(receipt, do: {self(), receipt}, else: self()))

  defp perform(%{session: session}, :begin_oauth, _receipt),
    do: SessionClient.begin_oauth(session, self())

  defp perform(%{session: session}, {:complete_oauth, ref, pasted}, _receipt),
    do: SessionClient.complete_oauth(session, ref, pasted, self())

  defp perform(%{session: session}, {:system_message, message, level}, _receipt),
    do: SessionClient.add_system_message(session, message, level, self())

  defp perform(%{session: session, id: id}, {:composer, operation}, receipt)
       when is_binary(receipt),
       do: SessionClient.composer({session, id}, {self(), receipt}, operation)

  defp perform(%{session: session}, {:continue, target}, receipt)
       when is_binary(receipt),
       do: SessionClient.continue_stopped(session, target, {self(), receipt})

  defp perform(%{session: session}, {:question, target, response}, receipt)
       when is_binary(receipt),
       do: SessionClient.respond_to_question(session, target, response, {self(), receipt})

  defp perform(_state, _operation, _receipt), do: {:error, :not_driver}
end
