defmodule MingaEditor.Frontend.Manager.OutputHandler do
  @moduledoc "Owns non-suspending Port admission, bounded frame retention, and recovery correlation."

  alias Minga.Protocol.Opcodes
  alias Minga.Telemetry
  alias MingaEditor.Frontend.FrameTransaction
  alias MingaEditor.Frontend.Manager
  alias MingaEditor.Frontend.Manager.OutputPressure
  alias MingaEditor.Frontend.Manager.PendingFrame
  alias MingaEditor.Frontend.Manager.State
  alias MingaEditor.Frontend.Protocol

  @clipboard_write Opcodes.clipboard_write()
  @file_location_action Opcodes.gui_file_location_action()
  @presentation_operation Opcodes.presentation_operation()

  # File location actions (reveal in Finder, open a terminal) are separate user requests, so they queue in order
  # instead of replacing each other. The bound keeps a long stall from holding an unlimited number of them.
  @queued_file_location_actions 16

  @typedoc "Internal output admission or terminal transport-failure disposition."
  @type output_result ::
          {:continue, Manager.frame_admission(), State.t()} | {:transport_failure, State.t()}

  @typedoc "Internal retry disposition."
  @type retry_result :: {:continue, State.t()} | {:transport_failure, State.t()}

  @doc """
  Attempts one command batch without suspending the Port owner.

  A frame batch sent while the frontend cannot receive it, before its `ready` handshake or after the transport disconnected, returns `{:refused, :not_ready}`: it is discarded, never retained, and will never be acknowledged. `:unwritable` is reserved for output the transport could not take now, which is retained or coalesced under output pressure, and for non-frame commands without a port.
  """
  @spec admit_commands(State.t(), [binary()]) :: output_result()
  def admit_commands(%{port: nil} = state, commands) do
    case PendingFrame.from_commands(commands) do
      {:ok, _frame} -> {:continue, {:refused, :not_ready}, state}
      {:error, _reason} -> {:continue, :unwritable, state}
    end
  end

  def admit_commands(state, commands) do
    log_frame_transaction_violation(commands)

    case PendingFrame.from_commands(commands) do
      {:ok, _frame} when not state.ready -> {:continue, {:refused, :not_ready}, state}
      {:ok, frame} -> admit_frame(state, frame)
      {:error, _reason} -> admit_control(state, commands)
    end
  end

  @doc "Attempts one lifecycle command without adding it to retained output."
  @spec admit_lifecycle_command(State.t(), binary()) :: {Manager.lifecycle_admission(), State.t()}
  def admit_lifecycle_command(%{port: nil} = state, _command), do: {:disconnected, state}

  def admit_lifecycle_command(state, command) when is_binary(command) do
    if output_pending?(state.output_pressure) do
      {:unwritable, state}
    else
      {write_batch(state, command), state}
    end
  end

  @doc """
  Attempts one final command ahead of retained output.

  The stopping owner abandons retained frames, so the command does not wait
  behind them. Admission stays non-suspending.
  """
  @spec admit_final_command(State.t(), binary()) :: Manager.admission()
  def admit_final_command(%{port: nil}, _command), do: :unwritable
  def admit_final_command(state, command) when is_binary(command), do: write_batch(state, command)

  @doc "Retries the retained current frame for the matching timer token."
  @spec retry(State.t(), reference()) :: retry_result()
  def retry(state, token) do
    case OutputPressure.consume_retry(state.output_pressure, token) do
      {:ok, output_pressure} ->
        retry_result(attempt_output(%{state | output_pressure: output_pressure}))

      :stale ->
        {:continue, state}
    end
  end

  @doc "Broadcasts a correlated acknowledgement or rejects it as stale."
  @spec frame_applied(
          State.t(),
          Protocol.input_event(),
          non_neg_integer(),
          non_neg_integer()
        ) :: State.t()
  def frame_applied(state, event, generation, frame_seq) do
    case OutputPressure.acknowledge(state.output_pressure, generation, frame_seq) do
      {:accepted, output_pressure} ->
        broadcast(state.subscribers, {:minga_input, event})
        %{state | output_pressure: output_pressure}

      :stale ->
        Minga.Log.debug(
          :port,
          "Ignored stale frontend acknowledgement generation #{generation} frame #{frame_seq}"
        )

        state
    end
  end

  @doc "Clears retained output when the frontend transport disconnects."
  @spec disconnect(State.t()) :: State.t()
  def disconnect(state) do
    state = MingaEditor.Frontend.Manager.AgentNotifications.disconnect(state)
    %{state | port: nil, ready: false, output_pressure: OutputPressure.new()}
  end

  @doc "Attempts and, if needed, retains one out-of-band control write."
  @spec write_control(State.t(), binary()) :: output_result()
  def write_control(%{port: nil} = state, _batch), do: {:continue, :unwritable, state}
  def write_control(state, batch), do: admit_control_batch(state, first_opcode(batch), batch)

  @spec admit_frame(State.t(), PendingFrame.t()) :: output_result()
  defp admit_frame(state, frame) do
    if OutputPressure.obsolete_frame?(state.output_pressure, frame) do
      {:continue, :unwritable, state}
    else
      case OutputPressure.enqueue(state.output_pressure, frame) do
        {:attempt, output_pressure} ->
          attempt_output(%{state | output_pressure: output_pressure})

        {:coalesced, output_pressure} ->
          {:continue, :unwritable, %{state | output_pressure: output_pressure}}
      end
    end
  end

  @spec attempt_output(State.t()) :: output_result()
  defp attempt_output(state) do
    now = System.monotonic_time(:millisecond)

    case OutputPressure.classify_timeout(
           state.output_pressure,
           now,
           state.output_failure_ms,
           state.output_unresponsive_ms
         ) do
      :continue ->
        attempt_next_output(state)

      {:recover_frame, failed} ->
        {:continue, :unwritable, require_keyframe_recovery(state, failed)}

      :transport_failure ->
        {:transport_failure, fail_transport(state)}
    end
  end

  @spec attempt_next_output(State.t()) :: output_result()
  defp attempt_next_output(state) do
    case OutputPressure.next_control(state.output_pressure) do
      nil -> attempt_current(state)
      {key, batch} -> attempt_control(state, key, batch)
    end
  end

  @spec attempt_current(State.t()) :: output_result()
  defp attempt_current(%{output_pressure: %{current: nil}} = state) do
    output_pressure = OutputPressure.settled(state.output_pressure)
    {:continue, :accepted, %{state | output_pressure: output_pressure}}
  end

  defp attempt_current(%{output_pressure: %{current: current}} = state) do
    case write_batch(state, current.batch) do
      :accepted -> current_admitted(state)
      :unwritable -> current_unwritable(state, current)
    end
  end

  @spec current_admitted(State.t()) :: output_result()
  defp current_admitted(state) do
    {admitted, output_pressure} = OutputPressure.admitted(state.output_pressure)
    state = %{state | output_pressure: output_pressure}

    case output_pressure.current do
      nil ->
        attempt_output(state)

      successor ->
        admit_successor(state, successor, admitted)
    end
  end

  @spec admit_successor(State.t(), PendingFrame.t(), PendingFrame.t()) :: output_result()
  defp admit_successor(state, successor, admitted) do
    if PendingFrame.follows?(successor, admitted) do
      preserve_initial_admission(attempt_output(state))
    else
      {:continue, :accepted, require_keyframe_recovery(state, successor)}
    end
  end

  @spec current_unwritable(State.t(), PendingFrame.t()) :: output_result()
  defp current_unwritable(state, _current) do
    now = System.monotonic_time(:millisecond)
    retry_or_recover_current(state, now)
  end

  @spec retry_or_recover_current(State.t(), integer()) :: output_result()
  defp retry_or_recover_current(state, now) do
    case OutputPressure.classify_timeout(
           state.output_pressure,
           now,
           state.output_failure_ms,
           state.output_unresponsive_ms
         ) do
      :continue ->
        {:continue, :unwritable, ensure_retry(state, now)}

      {:recover_frame, failed} ->
        {:continue, :unwritable, require_keyframe_recovery(state, failed)}

      :transport_failure ->
        {:transport_failure, fail_transport(state)}
    end
  end

  @spec ensure_retry(State.t(), integer()) :: State.t()
  defp ensure_retry(state, now) do
    if OutputPressure.retry_scheduled?(state.output_pressure) do
      state
    else
      token = make_ref()
      Process.send_after(self(), {:retry_frontend_output, token}, state.output_retry_ms)
      output_pressure = OutputPressure.mark_unwritable(state.output_pressure, now, token)
      %{state | output_pressure: output_pressure}
    end
  end

  @spec require_keyframe_recovery(State.t(), PendingFrame.t()) :: State.t()
  defp require_keyframe_recovery(state, failed) do
    stats = OutputPressure.stats(state.output_pressure)
    output_pressure = OutputPressure.require_recovery(state.output_pressure, failed)

    Minga.Log.warning(
      :port,
      "Frontend output remained unwritable for frame #{failed.frame_seq}; requesting keyframe recovery"
    )

    broadcast(
      state.subscribers,
      {:minga_input, {:request_keyframe, stats.last_applied_frame_seq, failed.generation}}
    )

    %{state | output_pressure: output_pressure}
  end

  @spec admit_control(State.t(), [binary()]) :: output_result()
  defp admit_control(state, []), do: {:continue, write_batch(state, <<>>), state}

  defp admit_control(state, [first | _commands] = commands),
    do: admit_control_batch(state, first_opcode(first), IO.iodata_to_binary(commands))

  @spec admit_control_batch(State.t(), non_neg_integer(), binary()) ::
          output_result()
  # A presentation operation is never retained. Its caller reports `:unwritable` to the IPC client as a failed
  # operation, so delivering it later would apply an operation the client was told had failed. It also never jumps
  # ahead of output that is already waiting.
  defp admit_control_batch(state, @presentation_operation, batch) do
    if output_pending?(state.output_pressure) do
      {:continue, :unwritable, state}
    else
      case write_batch(state, batch) do
        :accepted -> {:continue, :accepted, settle_output(state)}
        :unwritable -> {:continue, :unwritable, state}
      end
    end
  end

  defp admit_control_batch(state, opcode, batch) do
    if output_pending?(state.output_pressure) do
      retain_control(state, opcode, batch)
    else
      case write_batch(state, batch) do
        :accepted -> {:continue, :accepted, settle_output(state)}
        :unwritable -> retain_control(state, opcode, batch)
      end
    end
  end

  @spec attempt_control(State.t(), OutputPressure.control_key(), binary()) ::
          output_result()
  defp attempt_control(state, key, batch) do
    case write_batch(state, batch) do
      :accepted ->
        output_pressure = OutputPressure.control_admitted(state.output_pressure, key)
        attempt_output(%{state | output_pressure: output_pressure})

      :unwritable ->
        retry_or_recover_current(state, System.monotonic_time(:millisecond))
    end
  end

  @spec retain_control(State.t(), non_neg_integer(), binary()) ::
          output_result()
  defp retain_control(state, opcode, batch) do
    output_pressure = retain(state.output_pressure, opcode, batch)
    state = %{state | output_pressure: output_pressure}
    retry_or_recover_current(state, System.monotonic_time(:millisecond))
  end

  @spec fail_transport(State.t()) :: State.t()
  defp fail_transport(state) do
    output_pressure = OutputPressure.fail_transport(state.output_pressure)
    %{state | output_pressure: output_pressure}
  end

  @spec settle_output(State.t()) :: State.t()
  defp settle_output(state) do
    output_pressure = OutputPressure.settled(state.output_pressure)
    %{state | output_pressure: output_pressure}
  end

  @spec retry_result(output_result()) :: retry_result()
  defp retry_result({:continue, _admission, state}), do: {:continue, state}
  defp retry_result({:transport_failure, state}), do: {:transport_failure, state}

  @spec preserve_initial_admission(output_result()) :: output_result()
  defp preserve_initial_admission({:continue, _successor_admission, state}),
    do: {:continue, :accepted, state}

  defp preserve_initial_admission({:transport_failure, state}),
    do: {:transport_failure, state}

  @spec output_pending?(OutputPressure.t()) :: boolean()
  defp output_pending?(%OutputPressure{current: current} = pressure),
    do: current != nil or OutputPressure.controls_pending?(pressure)

  @spec retain(OutputPressure.t(), non_neg_integer(), binary()) :: OutputPressure.t()
  defp retain(pressure, @file_location_action, batch) do
    OutputPressure.queue_control(
      pressure,
      @file_location_action,
      System.unique_integer([:monotonic, :positive]),
      batch,
      @queued_file_location_actions
    )
  end

  defp retain(pressure, opcode, batch),
    do: OutputPressure.retain_control(pressure, control_key(opcode, batch), batch)

  @spec control_key(non_neg_integer(), binary()) :: OutputPressure.control_key()
  defp control_key(
         @clipboard_write,
         <<@clipboard_write, _payload_length::32, target::8, _payload::binary>>
       ),
       do: {@clipboard_write, target}

  defp control_key(opcode, _batch), do: opcode

  @spec first_opcode(binary()) :: non_neg_integer()
  defp first_opcode(<<opcode, _::binary>>), do: opcode
  defp first_opcode(<<>>), do: 0

  @spec write_batch(State.t(), binary()) :: Manager.admission()
  defp write_batch(state, batch) do
    Telemetry.span_with_stop_metadata([:minga, :port, :write], %{}, fn ->
      admission = port_admission(state, batch)
      {admission, %{byte_count: byte_size(batch), admission: admission}}
    end)
  end

  @spec port_admission(State.t(), binary()) :: Manager.admission()
  defp port_admission(state, batch) do
    if state.port_commander.(state.port, batch, [:nosuspend]),
      do: :accepted,
      else: :unwritable
  rescue
    ArgumentError -> :unwritable
  end

  @spec log_frame_transaction_violation([binary()]) :: :ok
  defp log_frame_transaction_violation(commands) do
    case FrameTransaction.validate(commands) do
      :ok ->
        :ok

      {:error, reason} ->
        Minga.Log.warning(
          :port,
          "Frontend command batch violates frame transaction: #{FrameTransaction.format_error(reason)}"
        )
    end
  end

  @spec broadcast([pid()], term()) :: :ok
  defp broadcast(subscribers, message) do
    Enum.each(subscribers, &send(&1, message))
  end
end
