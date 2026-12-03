defmodule MingaAgent.Tools.Shell do
  @moduledoc """
  Runs a shell command in the project root directory.

  Commands execute via a BEAM Port for incremental output streaming.
  When an `on_output` callback is provided, output is debounced and
  flushed at most every 200ms to avoid flooding the UI. If the command
  produces no output for 3 seconds, a "running..." indicator is sent.
  Stdout and stderr are merged. The exit code is included in the result
  so the caller knows if the command succeeded.
  """

  @typedoc "Options for shell execution."
  @type execute_opts :: [
          on_output: (String.t() -> :ok),
          on_exit_status: (integer() -> :ok),
          running_indicator_ms: pos_integer(),
          env: [{String.t(), String.t()}],
          artifact_store: GenServer.server() | nil,
          capture_key: term() | nil,
          helper_path: String.t(),
          sandbox: MingaAgent.Tools.SandboxPolicy.t(),
          monotonic_ms: (-> integer())
        ]

  alias MingaAgent.ArtifactStore.Capture
  alias MingaAgent.Tool.Output
  alias MingaAgent.Tools.OutputCapture
  alias MingaAgent.Tools.SandboxBackend.Resolver, as: SandboxResolver
  alias MingaAgent.Tools.OutputLimit
  alias MingaAgent.Tools.Shell.OutputReader

  @type result :: {:ok, String.t() | Output.t()} | {:error, term()}
  @typep capture :: {GenServer.server(), Capture.t()} | nil
  @typep transport :: OutputReader.t()

  @debounce_ms 200
  @running_indicator_ms 3_000
  @max_output_bytes OutputLimit.default_max_bytes()

  @doc """
  Runs `command` in the given `cwd` with a `timeout_secs` limit.

  The command is passed to `/bin/sh -c` for shell expansion (pipes, globs, etc.).
  Returns `{:ok, output}` with the combined stdout/stderr and exit code.

  Options:
    - `:on_output` — callback function invoked with batched output chunks.
      Debounced to at most one call every #{@debounce_ms}ms. If the command
      produces no output for #{@running_indicator_ms}ms, a "running..."
      indicator is sent.
    - `:on_exit_status` — callback invoked once with the command's exit code when it
      finishes before the deadline. Not invoked on timeout, start failure, or when
      uncaptured output reaches the byte limit and the command is stopped.
    - `:running_indicator_ms` — override the silence threshold before sending
      a "running..." indicator (default: #{@running_indicator_ms})
    - `:monotonic_ms` — clock for output collection, in the VM's monotonic
      millisecond time domain. Startup and teardown always use the VM clock.
    - `:env` — additional environment variables to include in the command process.
  """
  @spec execute(String.t(), String.t(), pos_integer(), execute_opts()) :: result()
  def execute(command, cwd, timeout_secs, opts \\ [])
      when is_binary(command) and is_binary(cwd) and is_integer(timeout_secs) do
    run(command, cwd, timeout_secs, opts, nil)
  end

  @doc """
  Admits durable retention before running the command once. Raw stdout/stderr
  stream directly to ArtifactStore; only the model/UI preview is capped at 51KB.
  Quota, timeout and storage failures stop the producer and cannot report a
  complete capture. The returned reference addresses only raw producer bytes,
  including trailing whitespace, never status text or presentation markers.
  """
  @spec capture(String.t(), String.t(), pos_integer(), execute_opts()) :: result()
  def capture(command, cwd, timeout_secs, opts)
      when is_binary(command) and is_binary(cwd) and is_integer(timeout_secs) do
    store = Keyword.get(opts, :artifact_store)

    with {:ok, capture} <- OutputCapture.begin_stream(store, Keyword.get(opts, :capture_key)) do
      run(command, cwd, timeout_secs, opts, {store, capture})
    end
  end

  @spec run(String.t(), String.t(), pos_integer(), execute_opts(), capture()) :: result()
  defp run(command, cwd, timeout_secs, opts, capture) do
    now = System.monotonic_time(:millisecond)
    clock = Keyword.get(opts, :monotonic_ms, fn -> System.monotonic_time(:millisecond) end)

    state = %{
      deadline: now + timeout_secs * 1_000,
      clock: clock,
      on_output: Keyword.get(opts, :on_output),
      on_exit_status: Keyword.get(opts, :on_exit_status),
      indicator_ms: Keyword.get(opts, :running_indicator_ms, @running_indicator_ms),
      acc: empty_output_state(),
      pending: empty_output_state(),
      last_flush: now,
      last_data: now,
      stream_state: {0, false, ""},
      capture: capture
    }

    case open_output(command, cwd, Keyword.get(opts, :env, []), capture, state.deadline, opts) do
      {:ok, port} -> collect_output(port, state)
      {:error, message} -> failed_start(state, message)
    end
  end

  @spec open_output(
          String.t(),
          String.t(),
          [{String.t(), String.t()}],
          capture(),
          integer(),
          execute_opts()
        ) :: {:ok, transport()} | {:error, term()}
  defp open_output(command, cwd, env, _capture, deadline, opts) do
    case apply_sandbox(command, opts) do
      {:ok, wrapped} ->
        OutputReader.open(wrapped, cwd, safe_env_charlist(env), deadline, opts)

      {:error, reason} ->
        {:error, reason}
    end
  rescue
    error -> {:error, Exception.message(error)}
  end

  @spec apply_sandbox(String.t(), execute_opts()) :: {:ok, String.t()} | {:error, term()}
  defp apply_sandbox(command, opts) do
    case Keyword.get(opts, :sandbox) do
      nil -> {:ok, command}
      policy -> SandboxResolver.wrap(policy, command)
    end
  end

  @spec failed_start(collect_state(), term()) :: result()
  defp failed_start(%{capture: nil}, :timeout), do: {:error, {:incomplete, :timeout, ""}}

  defp failed_start(state, :timeout),
    do: finish_capture(state, {:incomplete, :timeout}, "\n[command timed out]")

  defp failed_start(%{capture: nil}, message), do: {:error, message}

  defp failed_start(state, message),
    do:
      finish_capture(
        state,
        {:incomplete, :capture_failed},
        "\n[command failed: #{inspect(message)}]"
      )

  @typep output_state ::
           {chunks :: [binary()], retained_bytes :: non_neg_integer(), truncated? :: boolean()}
  @typep stream_state ::
           {sent_bytes :: non_neg_integer(), truncated? :: boolean(), utf8_tail :: binary()}
  @typep collect_state :: %{
           deadline: integer(),
           clock: (-> integer()),
           on_output: (String.t() -> :ok) | nil,
           on_exit_status: (integer() -> :ok) | nil,
           indicator_ms: pos_integer(),
           acc: output_state(),
           pending: output_state(),
           last_flush: integer(),
           last_data: integer(),
           stream_state: stream_state(),
           capture: capture()
         }

  @spec collect_output(transport(), collect_state()) :: result()
  defp collect_output(reader, state) do
    remaining = max(state.deadline - state.clock.(), 0)

    if remaining == 0 do
      timeout_result(reader, state)
    else
      case OutputReader.next(reader, min(remaining, wait_ms(state))) do
        {:data, data, reader} -> handle_port_data(reader, data, state)
        {:exit_status, status, reader} -> handle_port_exit(reader, status, state)
        {:wait, reader} -> handle_port_wait(reader, state)
        {:error, reason, reader} -> transport_failure(reader, reason, state)
      end
    end
  end

  # Pending output is due one debounce window after the previous flush, not after its own arrival.
  # Waiting a full window from arrival would hold the first chunk for up to two windows.
  @spec wait_ms(collect_state()) :: non_neg_integer()
  defp wait_ms(%{on_output: nil}), do: @debounce_ms

  defp wait_ms(state) do
    if output_state_empty?(state.pending) do
      @debounce_ms
    else
      max(state.last_flush + @debounce_ms - state.clock.(), 0)
    end
  end

  @spec transport_failure(OutputReader.t(), term(), collect_state()) :: result()
  defp transport_failure(reader, reason, %{capture: nil} = state) do
    close_output(reader)
    flush_if_needed(state)
    {:error, reason}
  end

  defp transport_failure(reader, reason, state) do
    close_output(reader)
    flush_if_needed(state)

    finish_capture(
      state,
      {:incomplete, :capture_failed},
      "\n[output transport failed: #{inspect(reason)}]"
    )
  end

  @spec close_output(transport()) :: :ok
  defp close_output(reader), do: OutputReader.close(reader)

  @spec handle_port_data(transport(), binary(), collect_state()) :: result()
  defp handle_port_data(port, data, state) do
    now = state.clock.()

    if now >= state.deadline do
      timeout_result(port, state)
    else
      state = %{state | acc: retain_output(state.acc, data), last_data: now}

      case append_capture(state.capture, data) do
        :ok ->
          state = retain_pending(data, state)
          continue_after_append(port, state)

        {:error, reason} ->
          close_output(port)
          flush_if_needed(state)

          finish_capture(
            state,
            {:incomplete, reason},
            "\n[capture incomplete: #{inspect(reason)}]"
          )
      end
    end
  end

  @spec continue_after_append(transport(), collect_state()) :: result()
  defp continue_after_append(port, state) do
    now = state.clock.()

    if now >= state.deadline do
      timeout_result(port, state)
    else
      continue_or_finish_quota(port, now, state)
    end
  end

  @spec append_capture(capture(), binary()) :: :ok | {:error, term()}
  defp append_capture(nil, _data), do: :ok

  defp append_capture({store, capture}, data),
    do: OutputCapture.append_stream(store, capture, data)

  @spec continue_or_finish_quota(transport(), integer(), collect_state()) :: result()
  defp continue_or_finish_quota(port, _now, %{capture: nil, acc: {_chunks, _bytes, true}} = state) do
    flush_if_needed(state)
    close_output(port)
    output = state.acc |> output_state_to_binary() |> String.trim_trailing()
    {:ok, output}
  end

  defp continue_or_finish_quota(port, now, state),
    do: maybe_flush_pending_and_continue(port, now, state)

  @spec handle_port_exit(transport(), integer(), collect_state()) :: result()
  defp handle_port_exit(port, exit_code, state) do
    if state.clock.() >= state.deadline do
      timeout_result(port, state)
    else
      if state.on_exit_status, do: state.on_exit_status.(exit_code)
      finish_exit(state, exit_code)
    end
  end

  @spec finish_exit(collect_state(), integer()) :: result()
  defp finish_exit(%{capture: nil} = state, exit_code) do
    flush_if_needed(state)
    output = state.acc |> output_state_to_binary() |> String.trim_trailing()

    result = if exit_code == 0, do: output, else: "#{output}\n[exit code: #{exit_code}]"
    {:ok, result}
  end

  defp finish_exit(state, exit_code) do
    flush_if_needed(state)
    status_text = if exit_code == 0, do: "", else: "\n[exit code: #{exit_code}]"
    finish_capture(state, :complete, status_text)
  end

  @spec finish_capture(collect_state(), :complete | {:incomplete, term()}, String.t()) :: result()
  defp finish_capture(%{capture: {store, capture}} = state, status, status_text) do
    if status_text != "" and state.on_output != nil, do: state.on_output.(status_text)

    OutputCapture.finish_stream(
      store,
      capture,
      output_state_content(state.acc),
      status,
      status_text
    )
  end

  @spec handle_port_wait(transport(), collect_state()) :: result()
  defp handle_port_wait(port, state) do
    now = state.clock.()

    if now >= state.deadline do
      timeout_result(port, state)
    else
      {pending, last_flush, last_data, stream_state} =
        maybe_flush_or_indicate(
          state.on_output,
          state.pending,
          state.last_flush,
          state.last_data,
          now,
          state.indicator_ms,
          state.stream_state
        )

      collect_output(port, %{
        state
        | pending: pending,
          last_flush: last_flush,
          last_data: last_data,
          stream_state: stream_state
      })
    end
  end

  @spec timeout_result(transport(), collect_state()) :: result()
  defp timeout_result(port, %{capture: nil} = state) do
    flush_if_needed(state)
    close_output(port)
    output = state.acc |> output_state_to_binary() |> String.trim_trailing()
    {:error, {:incomplete, :timeout, output}}
  end

  defp timeout_result(port, state) do
    flush_if_needed(state)
    close_output(port)
    finish_capture(state, {:incomplete, :timeout}, "\n[command timed out]")
  end

  @spec flush_if_needed(collect_state()) :: :ok
  defp flush_if_needed(%{on_output: nil}), do: :ok
  defp flush_if_needed(%{pending: pending}) when pending == {[], 0, false}, do: :ok

  defp flush_if_needed(state) do
    _stream_state = flush_pending(state.on_output, state.pending, state.stream_state)
    :ok
  end

  @spec retain_pending(binary(), collect_state()) :: collect_state()
  defp retain_pending(_data, %{on_output: nil} = state), do: state

  defp retain_pending(data, state) do
    %{state | pending: retain_output(state.pending, data, pending_limit(state.stream_state))}
  end

  @spec maybe_flush_pending_and_continue(transport(), integer(), collect_state()) :: result()
  defp maybe_flush_pending_and_continue(port, now, state) do
    if state.on_output != nil and now - state.last_flush >= @debounce_ms do
      stream_state = flush_pending(state.on_output, state.pending, state.stream_state)

      collect_output(port, %{
        state
        | pending: empty_output_state(),
          last_flush: now,
          stream_state: stream_state
      })
    else
      collect_output(port, state)
    end
  end

  @spec maybe_flush_or_indicate(
          (String.t() -> :ok) | nil,
          output_state(),
          integer(),
          integer(),
          integer(),
          pos_integer(),
          stream_state()
        ) :: {output_state(), integer(), integer(), stream_state()}
  defp maybe_flush_or_indicate(
         nil,
         pending,
         last_flush,
         last_data,
         _now,
         _indicator_ms,
         stream_state
       ) do
    {pending, last_flush, last_data, stream_state}
  end

  defp maybe_flush_or_indicate(
         on_output,
         pending,
         last_flush,
         last_data,
         now,
         indicator_ms,
         stream_state
       ) do
    if not output_state_empty?(pending) and now - last_flush >= @debounce_ms do
      stream_state = flush_pending(on_output, pending, stream_state)
      {empty_output_state(), now, last_data, stream_state}
    else
      if output_state_empty?(pending) and now - last_data >= indicator_ms do
        stream_state = emit_stream_chunk(on_output, "[running...]\n", stream_state)
        {empty_output_state(), now, now, stream_state}
      else
        {pending, last_flush, last_data, stream_state}
      end
    end
  end

  @spec flush_pending((String.t() -> :ok), output_state(), stream_state()) :: stream_state()
  defp flush_pending(on_output, pending, stream_state) do
    stream_state = emit_stream_chunk(on_output, output_state_content(pending), stream_state)
    maybe_emit_stream_truncation(on_output, stream_state, elem(pending, 2))
  end

  @spec maybe_emit_stream_truncation((String.t() -> :ok), stream_state(), boolean()) ::
          stream_state()
  defp maybe_emit_stream_truncation(_on_output, stream_state, false), do: stream_state

  defp maybe_emit_stream_truncation(_on_output, {_sent_bytes, true, _tail} = stream_state, true),
    do: stream_state

  defp maybe_emit_stream_truncation(on_output, _stream_state, true) do
    on_output.("\n\n[stream truncated at #{div(@max_output_bytes, 1000)}KB]\n")
    {@max_output_bytes, true, ""}
  end

  @spec emit_stream_chunk((String.t() -> :ok), binary(), stream_state()) :: stream_state()
  defp emit_stream_chunk(_on_output, _batch, {_sent_bytes, true, _tail} = stream_state),
    do: stream_state

  defp emit_stream_chunk(on_output, batch, {sent_bytes, false, tail}) do
    {batch, tail} = split_valid_prefix(tail <> batch)
    remaining = @max_output_bytes - sent_bytes

    if byte_size(batch) <= remaining do
      prefix = batch
      if prefix != "", do: on_output.(prefix)
      {sent_bytes + byte_size(prefix), false, tail}
    else
      chunk = OutputLimit.utf8_prefix(batch, remaining)
      if chunk != "", do: on_output.(chunk)
      on_output.("\n\n[stream truncated at #{div(@max_output_bytes, 1000)}KB]\n")
      {@max_output_bytes, true, ""}
    end
  end

  @spec split_valid_prefix(binary()) :: {String.t(), binary()}
  defp split_valid_prefix(batch) do
    case :unicode.characters_to_binary(batch) do
      text when is_binary(text) -> {text, ""}
      {:incomplete, text, tail} -> {text, tail}
      {:error, _text, _rest} -> {String.replace_invalid(batch), ""}
    end
  end

  @spec empty_output_state() :: output_state()
  defp empty_output_state, do: {[], 0, false}

  @spec output_state_empty?(output_state()) :: boolean()
  defp output_state_empty?({[], 0, false}), do: true
  defp output_state_empty?(_output_state), do: false

  @spec pending_limit(stream_state()) :: non_neg_integer()
  defp pending_limit({sent_bytes, _truncated?, _tail}), do: max(@max_output_bytes - sent_bytes, 0)

  @spec retain_output(output_state(), binary()) :: output_state()
  defp retain_output(output_state, data), do: retain_output(output_state, data, @max_output_bytes)

  @spec retain_output(output_state(), binary(), non_neg_integer()) :: output_state()
  defp retain_output({_chunks, _retained_bytes, true} = output_state, _data, _max_bytes),
    do: output_state

  defp retain_output({chunks, retained_bytes, false}, data, max_bytes) do
    remaining = max(max_bytes - retained_bytes, 0)

    if byte_size(data) <= remaining do
      {[data | chunks], retained_bytes + byte_size(data), false}
    else
      prefix = data |> binary_part(0, remaining) |> :binary.copy()
      chunks = if prefix == "", do: chunks, else: [prefix | chunks]
      {chunks, max_bytes, true}
    end
  end

  @spec output_state_content(output_state()) :: binary()
  defp output_state_content({chunks, _retained_bytes, _truncated?}) do
    chunks |> Enum.reverse() |> IO.iodata_to_binary()
  end

  @spec output_state_to_binary(output_state()) :: String.t()
  defp output_state_to_binary({_chunks, _retained_bytes, truncated?} = output_state) do
    output = output_state_content(output_state)

    if truncated? do
      OutputLimit.utf8_prefix(output, byte_size(output)) <>
        "\n\n[truncated at #{div(@max_output_bytes, 1000)}KB]"
    else
      output
    end
  end

  @spec safe_env_charlist([{String.t(), String.t()}]) :: [{charlist(), charlist()}]
  defp safe_env_charlist(extra_env) do
    base = [
      {"PAGER", "cat"},
      {"GIT_PAGER", "cat"},
      {"TERM", "dumb"}
    ]

    Enum.map(base ++ extra_env, fn {key, value} ->
      {String.to_charlist(key), String.to_charlist(value)}
    end)
  end
end
