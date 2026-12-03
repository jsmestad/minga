defmodule MingaEditor.Frontend.Manager do
  @moduledoc """
  GenServer that manages the frontend renderer Port.

  Operates in two modes depending on the `MINGA_PORT_MODE` env var:

  - **Spawn mode** (default): BEAM is the parent process. Port.Manager
    spawns the GUI/TUI binary as a child via `Port.open({:spawn_executable, ...})`.
    Used in development and standalone TUI releases.

  - **Connected mode** (`MINGA_PORT_MODE=connected`): BEAM is a child of
    the GUI process. The GUI set up stdin/stdout pipes before launching us.
    Port.Manager opens `{:fd, 0, 1}` as a Port instead of spawning a child.
    Used when launching from `Minga.app` (Finder, Spotlight, Dock).

  Both modes use identical `{:packet, 4}` framing. The protocol layer (event decoding, render commands, subscriber broadcasting) is the same.

  In spawn mode the manager owns the renderer process. When the manager stops, including during `System.stop/1`, it sends `renderer_shutdown` and waits, bounded by `:renderer_exit_timeout_ms`, for the renderer to restore the terminal and exit. The VM therefore never exits while the renderer is still leaving the alternate screen. If the renderer does not exit in time, the manager closes the Port; the renderer also restores the terminal on stdin EOF.

  Output admission always uses `Port.command/3` with `:nosuspend`. An unwritable transport is back-pressure: the macOS frontend hands one packet at a time to its main thread and stops reading while that thread is busy, so a full pipe means the frontend is behind, not gone. The manager retains one current frame, one latest coalesced replacement, the latest control batch per resource, and up to 16 file location actions in order, and retries. A presentation operation is never retained: its caller reports an unwritable write to the IPC client as a failed operation, so it is written now or not at all. A frame-only interval longer than `:output_failure_ms` (50 ms) drops the retained frames and requests correlated keyframe recovery. Retained controls carry effects a later frame does not repeat, so they keep waiting, with frames coalescing behind them, and only an interval longer than `:output_unresponsive_ms` (10 s) ends the transport. A pipe that is actually closed reaches the manager as `:exit_status`, `:eof`, or a Port exit, not as an unwritable write. Synchronous admission calls keep frame binaries out of the manager mailbox while leaving the process free to receive frontend input between attempts.

  Subscribers register via `subscribe/1` and receive messages as:

      {:minga_input, event}

  where `event` is a `MingaEditor.Frontend.Protocol.input_event()`.
  """

  use GenServer

  @behaviour MingaEditor.Frontend.Adapter

  alias Minga.Telemetry
  alias Minga.Telemetry.StartupTimer
  alias MingaEditor.Frontend.Manager.OutputHandler
  alias MingaEditor.Frontend.Manager.OutputPressure
  alias MingaEditor.Frontend.Protocol
  alias MingaEditor.Frontend.TerminalOverrides

  @typedoc "Renderer backend."
  @type backend :: MingaEditor.Frontend.Resolve.backend()

  @typedoc "Non-suspending frontend transport admission result."
  @type admission :: :accepted | :unwritable

  @typedoc "Admission result for a batch that may be a frame transaction; see `MingaEditor.Frontend.Adapter.frame_admission/0`."
  @type frame_admission :: admission() | {:refused, :not_ready}
  @type lifecycle_admission :: :accepted | :unwritable | :disconnected

  @typedoc "One recovery reservation: fresh generation and next usable wire sequence."
  @type recovery_context :: OutputPressure.recovery_context()

  @transport_failure_reason :frontend_output_transport_failure

  # How long retained control messages may stay unwritable before the frontend counts as unresponsive. A busy main
  # thread on a loaded machine stalls reading for tens or hundreds of milliseconds; this is far beyond any such hitch.
  @output_unresponsive_ms 10_000

  # Bounded wait for a spawned renderer to restore the terminal and exit. It stays
  # below the default worker shutdown timeout (5 s) so the supervisor never kills
  # the manager while it waits.
  @renderer_exit_timeout_ms 2_000

  @typedoc "Options for starting the port manager."
  @type start_opt ::
          {:name, GenServer.name() | nil}
          | {:renderer_path, String.t()}
          | {:backend, backend()}
          | {:port_mode, MingaEditor.Frontend.Manager.State.port_mode()}
          | {:port_opener, (term(), [term()] -> port())}
          | {:port_commander, MingaEditor.Frontend.Manager.State.port_commander()}
          | {:command_observer, ([binary()] -> term())}
          | {:output_retry_ms, pos_integer()}
          | {:output_failure_ms, non_neg_integer()}
          | {:output_unresponsive_ms, non_neg_integer()}
          | {:tty_path, String.t() | nil}
          | {:renderer_env, (-> [{charlist(), charlist()}])}
          | {:renderer_exit_timeout_ms, non_neg_integer()}

  alias MingaEditor.Frontend.Manager.State, as: PortState

  @typedoc "Internal state."
  @type state :: PortState.t()

  # ── Client API ──

  @doc "Starts the port manager."
  @impl MingaEditor.Frontend.Adapter
  @spec start_link([start_opt()]) :: GenServer.on_start()
  def start_link(opts \\ []) do
    {name, opts} = Keyword.pop(opts, :name, __MODULE__)
    GenServer.start_link(__MODULE__, opts, name: name)
  end

  @doc "Attempts non-suspending admission of encoded commands to the renderer."
  @impl MingaEditor.Frontend.Adapter
  @spec send_commands(GenServer.server() | nil, [binary()]) :: frame_admission()
  def send_commands(server \\ __MODULE__, commands)
  def send_commands(nil, commands) when is_list(commands), do: :unwritable

  def send_commands(server, commands) when is_list(commands) do
    GenServer.call(server, {:send_commands, commands}, :infinity)
  end

  @doc "Attempts one lifecycle command without retaining it after rejection."
  @spec send_lifecycle_command(GenServer.server() | nil, binary()) :: lifecycle_admission()
  def send_lifecycle_command(server \\ __MODULE__, command)
  def send_lifecycle_command(nil, command) when is_binary(command), do: :disconnected

  def send_lifecycle_command(server, command) when is_binary(command) do
    GenServer.call(server, {:send_lifecycle_command, command}, :infinity)
  catch
    :exit, _reason -> :disconnected
  end

  @doc """
  Like `send_commands/2` but stamps the synchronous admission request with a monotonic send time. The receiver emits a `[:minga, :render, :hop_latency]` (`hop: :send_commands`) sample measuring the Renderer.Server to Port.Manager scheduling delay. Used only for the per-frame render batch on the keystroke path. A `nil` server means no frontend can receive the frame, so the batch is refused with `{:refused, :not_ready}`.
  """
  @spec send_render_commands(GenServer.server() | nil, [binary()]) :: frame_admission()
  def send_render_commands(server \\ __MODULE__, commands)
  def send_render_commands(nil, commands) when is_list(commands), do: {:refused, :not_ready}

  def send_render_commands(server, commands) when is_list(commands) do
    sent_at = System.monotonic_time(:microsecond)
    GenServer.call(server, {:send_render_commands, commands, sent_at}, :infinity)
  end

  @doc "Returns bounded output-pressure diagnostics."
  @spec output_pressure(GenServer.server()) :: OutputPressure.stats()
  def output_pressure(server \\ __MODULE__), do: GenServer.call(server, :output_pressure)

  @doc """
  Atomically reserves `{generation, next_frame_seq}` for the live connection.

  The sequence floor exceeds every admitted or applied wire sequence. The same
  reservation revokes retained old frames and fences later old-generation writes
  and acknowledgements; the renderer remains the sole per-frame sequence writer.
  """
  @spec reserve_recovery_context(GenServer.server()) :: recovery_context()
  def reserve_recovery_context(server \\ __MODULE__),
    do: GenServer.call(server, :reserve_recovery_context)

  @doc "Subscribes the calling process to receive input events."
  @impl MingaEditor.Frontend.Adapter
  @spec subscribe(GenServer.server()) :: :ok
  def subscribe(server \\ __MODULE__) do
    GenServer.call(server, {:subscribe, self()})
  end

  @doc "Returns the terminal size as `{width, height}`, or nil if not yet ready."
  @impl MingaEditor.Frontend.Adapter
  @spec terminal_size(GenServer.server()) :: {pos_integer(), pos_integer()} | nil
  def terminal_size(server \\ __MODULE__) do
    GenServer.call(server, :terminal_size)
  end

  @doc "Returns whether the renderer has sent its ready signal."
  @impl MingaEditor.Frontend.Adapter
  @spec ready?(GenServer.server()) :: boolean()
  def ready?(server \\ __MODULE__) do
    GenServer.call(server, :ready?)
  end

  @doc "Returns the frontend's reported capabilities."
  @impl MingaEditor.Frontend.Adapter
  @spec capabilities(GenServer.server()) :: MingaEditor.Frontend.Capabilities.t()
  def capabilities(server \\ __MODULE__) do
    GenServer.call(server, :capabilities)
  end

  # ── Server Callbacks ──

  @impl true
  @spec init(keyword()) :: {:ok, state()}
  def init(opts) do
    StartupTimer.mark(:frontend_port_spawn)

    # Trap exits so supervisor shutdown runs terminate/2, which asks the
    # spawned renderer to exit before the VM does.
    Process.flag(:trap_exit, true)

    # Port.Manager sends large binary render commands every frame.
    # Frequent full sweeps reclaim binary refs promptly.
    Process.flag(:fullsweep_after, 20)

    port_mode = Keyword.get(opts, :port_mode, Application.get_env(:minga, :port_mode, :spawn))
    renderer_path = Keyword.fetch!(opts, :renderer_path)
    port_opener = Keyword.get(opts, :port_opener, &Port.open/2)
    tty_path = Keyword.get(opts, :tty_path)

    state = %PortState{
      renderer_path: renderer_path,
      port_mode: port_mode,
      tty_path: tty_path,
      output_pressure: OutputPressure.new(),
      port_commander: Keyword.get(opts, :port_commander, &Port.command/3),
      command_observer: Keyword.get(opts, :command_observer),
      output_retry_ms: Keyword.get(opts, :output_retry_ms, 2),
      output_failure_ms: Keyword.get(opts, :output_failure_ms, 50),
      output_unresponsive_ms: Keyword.get(opts, :output_unresponsive_ms, @output_unresponsive_ms),
      renderer_exit_timeout_ms:
        Keyword.get(opts, :renderer_exit_timeout_ms, @renderer_exit_timeout_ms),
      renderer_env: Keyword.get(opts, :renderer_env, &TerminalOverrides.launch_env/0)
    }

    result = {:ok, start_port(state, port_opener)}

    # macOS posts the "needs you" alert; the terminal frontend rings its bell. The editor decides when to send it.
    if Keyword.get(opts, :backend) in [:gui, :tui] do
      Minga.Events.subscribe(:agent_desktop_notification)
    end

    StartupTimer.mark(:frontend_port_ready)
    result
  end

  @impl true
  @spec handle_call(term(), GenServer.from(), state()) ::
          {:reply, term(), state()} | {:stop, term(), term(), state()}
  def handle_call({:subscribe, pid}, _from, state) do
    Process.monitor(pid)
    subscribers = [pid | state.subscribers] |> Enum.uniq()
    new_state = %{state | subscribers: subscribers}

    # Replay the ready event to late subscribers. In connected mode
    # (GUI frontend), the frontend may send the ready event before any
    # subscriber registers. The event gets broadcast to an empty list
    # and is lost. Replaying it here ensures the Editor always receives
    # the initial dimensions and capabilities regardless of startup
    # ordering.
    #
    # What the frontend said about itself after ready follows it, in the same order. A frontend says these things
    # once (its place when it changes, its terminal report when it settles), so a subscriber that registers late,
    # or an Editor that restarts, would otherwise never learn them.
    case new_state do
      %{ready: true, terminal_size: {width, height}} ->
        send(pid, {:minga_input, {:ready, width, height}})
        replay_connection_reports(pid, new_state)

      _ ->
        :ok
    end

    {:reply, :ok, new_state}
  end

  def handle_call(:terminal_size, _from, state) do
    {:reply, state.terminal_size, state}
  end

  def handle_call(:ready?, _from, state) do
    {:reply, state.ready, state}
  end

  def handle_call(:capabilities, _from, state) do
    {:reply, state.capabilities, state}
  end

  def handle_call(:output_pressure, _from, state) do
    {:reply, OutputPressure.stats(state.output_pressure), state}
  end

  def handle_call(:reserve_recovery_context, _from, state) do
    {context, output_pressure} =
      OutputPressure.reserve_recovery_context(state.output_pressure)

    {:reply, context, %{state | output_pressure: output_pressure}}
  end

  def handle_call({:send_commands, commands}, _from, state) do
    state
    |> OutputHandler.admit_commands(commands)
    |> consume_output_call()
  end

  def handle_call({:send_lifecycle_command, command}, _from, state) do
    {admission, state} = OutputHandler.admit_lifecycle_command(state, command)
    {:reply, admission, state}
  end

  def handle_call({:send_render_commands, commands, sent_at}, _from, state) do
    Telemetry.hop_latency(:send_commands, sent_at)
    if state.command_observer, do: state.command_observer.(commands)

    state
    |> OutputHandler.admit_commands(commands)
    |> consume_output_call()
  end

  @impl true
  @spec handle_info(term(), state()) :: {:noreply, state()} | {:stop, term(), state()}
  def handle_info({port, {:data, data}}, %{port: port} = state) do
    case Protocol.decode_event(data) do
      {:ok, {:ready, width, height, caps, protocol_version}} ->
        handle_ready(state, width, height, caps, protocol_version)

      {:ok, {:capabilities_updated, caps}} ->
        new_state = %{state | capabilities: caps}
        broadcast(new_state.subscribers, {:minga_input, {:capabilities_updated, caps}})
        {:noreply, new_state}

      {:ok, {:frontend_foreground, status}} ->
        new_state = %{state | foreground: status}
        broadcast(new_state.subscribers, {:minga_input, {:frontend_foreground, status}})
        {:noreply, new_state}

      {:ok, {:terminal_report, report}} ->
        new_state = %{state | terminal_report: report}
        broadcast(new_state.subscribers, {:minga_input, {:terminal_report, report}})
        {:noreply, new_state}

      {:ok, {:resize, width, height}} ->
        new_state = %{state | terminal_size: {width, height}}
        broadcast(new_state.subscribers, {:minga_input, {:resize, width, height}})
        {:noreply, new_state}

      {:ok, {:frame_applied, generation, frame_seq} = event} ->
        {:noreply, OutputHandler.frame_applied(state, event, generation, frame_seq)}

      {:ok, {:log_message, level, text}} ->
        subsystem = if state.capabilities.frontend_type == :native_gui, do: :gui, else: :port
        log_renderer_message(level, subsystem, text)
        {:noreply, state}

      {:ok, event} ->
        broadcast(state.subscribers, {:minga_input, event})
        {:noreply, state}

      {:error, reason} ->
        Minga.Log.warning(
          :port,
          "Failed to decode event: #{inspect(reason)}, data: #{inspect(data)}"
        )

        {:noreply, state}
    end
  end

  def handle_info({:minga_event, :agent_desktop_notification, notification}, state) do
    {:noreply,
     MingaEditor.Frontend.Manager.AgentNotifications.send_notification(state, notification)}
  end

  def handle_info(:retry_agent_notification_withdrawals, state) do
    {:noreply, MingaEditor.Frontend.Manager.AgentNotifications.retry_withdrawals(state)}
  end

  def handle_info({:retry_frontend_output, token}, state) do
    state
    |> OutputHandler.retry(token)
    |> consume_output_info()
  end

  def handle_info({port, {:exit_status, 0}}, %{port: port} = state) do
    Minga.Log.info(:port, "Renderer: exited normally")
    maybe_stop_system(0)
    {:noreply, OutputHandler.disconnect(state)}
  end

  def handle_info({port, {:exit_status, status}}, %{port: port} = state) do
    Minga.Log.error(:port, "Renderer: crashed (exit #{status})")
    maybe_stop_system(1)
    {:noreply, OutputHandler.disconnect(state)}
  end

  # In connected mode ({:fd, 0, 1}), stdin EOF means the GUI parent exited.
  # Shut down cleanly, same as a normal exit in spawn mode.
  def handle_info({port, :eof}, %{port: port} = state) do
    Minga.Log.info(:port, "GUI parent disconnected (stdin EOF)")
    maybe_stop_system(0)
    {:noreply, OutputHandler.disconnect(state)}
  end

  # Trapping exits turns the Port's exit signal into a message. A normal close
  # follows `:exit_status` or `:eof`, which own the lifecycle. Any other reason
  # is a Port failure and stops the manager, as the untrapped link did.
  def handle_info({:EXIT, port, :normal}, %{port: port} = state), do: {:noreply, state}

  def handle_info({:EXIT, port, reason}, %{port: port} = state),
    do: {:stop, reason, OutputHandler.disconnect(state)}

  def handle_info({:DOWN, ref, :process, pid, _reason}, state) do
    state = MingaEditor.Frontend.Manager.AgentNotifications.owner_down(state, pid, ref)
    subscribers = Enum.reject(state.subscribers, &(&1 == pid))
    {:noreply, %{state | subscribers: subscribers}}
  end

  def handle_info(_msg, state) do
    {:noreply, state}
  end

  @impl true
  @spec terminate(term(), state()) :: :ok
  def terminate(_reason, state), do: stop_renderer(state)

  # ── Private ──

  # A spawned renderer must restore the terminal before the VM exits. If the VM
  # exits first, the launcher returns while the renderer is still writing the
  # restore sequence: a shell prints its prompt on the alternate screen, and when
  # the launcher is the terminal's session leader the kernel revokes the
  # terminal, so the late restore write is lost. Ask the renderer to exit, wait
  # for it, then close the Port. Connected mode does not own the frontend
  # process, so it has nothing to stop.
  @spec stop_renderer(state()) :: :ok
  defp stop_renderer(%{port_mode: :spawn, port: port} = state) when is_port(port) do
    case OutputHandler.admit_final_command(state, Protocol.encode_renderer_shutdown()) do
      :accepted -> await_renderer_exit(port, state.renderer_exit_timeout_ms)
      :unwritable -> :ok
    end

    close_port(port)
  end

  defp stop_renderer(_state), do: :ok

  @spec await_renderer_exit(port(), non_neg_integer()) :: :ok
  defp await_renderer_exit(port, timeout_ms) do
    receive do
      {^port, {:exit_status, _status}} -> :ok
      {:EXIT, ^port, _reason} -> :ok
    after
      timeout_ms ->
        Minga.Log.warning(
          :port,
          "Renderer did not exit within #{timeout_ms}ms of renderer_shutdown; closing its port"
        )
    end
  end

  # The Port is already closed when the renderer exited first.
  @spec close_port(port()) :: :ok
  defp close_port(port) do
    Port.close(port)
    :ok
  rescue
    ArgumentError -> :ok
  end

  @spec start_port(state(), fun()) :: state()
  defp start_port(%{port_mode: :connected} = state, port_opener) do
    # Connected mode: the GUI parent already set up stdin/stdout pipes.
    # Open fd 0 (stdin) and fd 1 (stdout) as an Erlang Port with the
    # same {:packet, 4} framing used in spawn mode. The entire protocol
    # layer (event decoding, render commands, subscriber broadcasting)
    # works identically over both transports.
    port = port_opener.({:fd, 0, 1}, [:binary, {:packet, 4}, :eof])
    %{state | port: port}
  end

  defp start_port(state, port_opener) do
    # Spawn mode: we're the parent. Launch the GUI binary as a child process.
    if File.exists?(state.renderer_path) do
      # The environment is built at each start, so a restarted renderer gets the current `:terminal_features`.
      # Connected mode has no such moment: something else started the frontend.
      env = tty_env(state.tty_path) ++ state.renderer_env.()

      port =
        port_opener.(
          {:spawn_executable, state.renderer_path},
          [:binary, :exit_status, {:packet, 4}, :use_stdio, {:env, env}]
        )

      %{state | port: port}
    else
      state
    end
  end

  @spec tty_env(String.t() | nil) :: [{charlist(), charlist()}]
  defp tty_env(nil), do: []
  defp tty_env(path) when is_binary(path), do: [{~c"MINGA_TTY", String.to_charlist(path)}]

  @doc """
  Builds a `/dev/` path from the tty name returned by `ps -o tty=`.

  The format varies by OS and version:
  - macOS long form: `"ttys008"` → `"/dev/ttys008"`
  - macOS short form: `"s003"` → `"/dev/ttys003"`
  - Linux: `"pts/3"` → `"/dev/pts/3"`

  Checks if `/dev/{name}` exists first (handles long form and Linux).
  Falls back to `/dev/tty{name}` for short forms.

  Returns `nil` when the process has no controlling terminal. `ps -o tty=`
  reports this as all question marks: `"??"` on macOS, `"?"` on Linux. Without
  this guard we would build a bogus path like `/dev/tty?`, which the Go renderer
  cannot open and crashes on. Returning `nil` lets the renderer fall back to
  `/dev/tty`.
  """
  @spec tty_path_for(String.t()) :: String.t() | nil
  def tty_path_for(tty_name) do
    if no_controlling_tty?(tty_name) do
      nil
    else
      path = "/dev/#{tty_name}"

      if File.exists?(path) do
        path
      else
        "/dev/tty#{tty_name}"
      end
    end
  end

  @spec no_controlling_tty?(String.t()) :: boolean()
  defp no_controlling_tty?(tty_name) do
    trimmed = String.trim(tty_name)
    trimmed == "" or trimmed == String.duplicate("?", String.length(trimmed))
  end

  @spec log_renderer_message(String.t(), Minga.Log.subsystem(), String.t()) :: :ok
  defp log_renderer_message("ERR", subsystem, text), do: Minga.Log.error(subsystem, text)
  defp log_renderer_message("WARN", subsystem, text), do: Minga.Log.warning(subsystem, text)
  defp log_renderer_message("DEBUG", subsystem, text), do: Minga.Log.debug(subsystem, text)
  defp log_renderer_message(_level, subsystem, text), do: Minga.Log.info(subsystem, text)

  # Handle a `ready` handshake that carries the frontend's compiled-in
  # protocol_version. Only an exact match proceeds: a mismatch (including 0, a
  # frontend built before this mechanism) means the frontend was built against a
  # different wire contract, so the BEAM sends an explicit `protocol_error` and
  # does NOT mark it ready. This way the BEAM never streams frames the frontend
  # cannot decode (silent desync); the frontend displays the error and the
  # operator rebuilds it with `mix protocol.gen`.
  @spec handle_ready(
          state(),
          pos_integer(),
          pos_integer(),
          MingaEditor.Frontend.Capabilities.t(),
          non_neg_integer()
        ) :: {:noreply, state()} | {:stop, :frontend_output_transport_failure, state()}
  defp handle_ready(state, width, height, caps, protocol_version) do
    expected = Minga.Protocol.Opcodes.protocol_version()

    case protocol_version do
      ^expected ->
        # A ready starts a connection: what the last one said about its place and its terminal no longer holds.
        new_state = %{
          state
          | ready: true,
            terminal_size: {width, height},
            capabilities: caps,
            foreground: nil,
            terminal_report: nil
        }

        broadcast(new_state.subscribers, {:minga_input, {:ready, width, height}})
        {:noreply, new_state}

      other ->
        reject_protocol_mismatch(state, expected, other)
    end
  end

  @spec replay_connection_reports(pid(), state()) :: :ok
  defp replay_connection_reports(pid, state) do
    if state.foreground, do: send(pid, {:minga_input, {:frontend_foreground, state.foreground}})

    if state.terminal_report,
      do: send(pid, {:minga_input, {:terminal_report, state.terminal_report}})

    :ok
  end

  @spec reject_protocol_mismatch(state(), non_neg_integer(), non_neg_integer()) ::
          {:noreply, state()} | {:stop, :frontend_output_transport_failure, state()}
  defp reject_protocol_mismatch(state, expected, actual) do
    message =
      "Protocol version mismatch: this frontend speaks protocol v#{actual} but the editor " <>
        "speaks v#{expected}. Rebuild the frontend (mix protocol.gen) to match the editor."

    Minga.Log.error(:port, message)

    reject_protocol_mismatch_output(state, Protocol.encode_protocol_error(message))
  end

  @spec reject_protocol_mismatch_output(state(), binary()) ::
          {:noreply, state()} | {:stop, :frontend_output_transport_failure, state()}
  defp reject_protocol_mismatch_output(%{port: nil} = state, _command),
    do: {:noreply, %{state | ready: false}}

  defp reject_protocol_mismatch_output(state, command) do
    output_pressure = OutputPressure.revoke_frames(state.output_pressure)
    state = %{state | ready: false, output_pressure: output_pressure}

    case OutputHandler.write_control(state, command) do
      {:continue, _admission, state} -> {:noreply, state}
      {:transport_failure, state} -> terminate_transport_info(state)
    end
  end

  @spec consume_output_call(OutputHandler.output_result()) ::
          {:reply, frame_admission(), state()} | {:stop, term(), admission(), state()}
  defp consume_output_call({:continue, admission, state}), do: {:reply, admission, state}

  defp consume_output_call({:transport_failure, state}),
    do: terminate_transport_call(state)

  @spec consume_output_info(OutputHandler.retry_result()) ::
          {:noreply, state()} | {:stop, term(), state()}
  defp consume_output_info({:continue, state}), do: {:noreply, state}
  defp consume_output_info({:transport_failure, state}), do: terminate_transport_info(state)

  @spec terminate_transport_call(state()) ::
          {:reply, admission(), state()} | {:stop, term(), admission(), state()}
  defp terminate_transport_call(%{port_mode: :spawn} = state) do
    state = report_transport_failure(state)
    {:stop, @transport_failure_reason, :unwritable, state}
  end

  defp terminate_transport_call(%{port_mode: :connected} = state) do
    state = report_transport_failure(state)
    maybe_stop_system(1)
    {:reply, :unwritable, state}
  end

  @spec terminate_transport_info(state()) :: {:noreply, state()} | {:stop, term(), state()}
  defp terminate_transport_info(%{port_mode: :spawn} = state) do
    state = report_transport_failure(state)
    {:stop, @transport_failure_reason, state}
  end

  defp terminate_transport_info(%{port_mode: :connected} = state) do
    state = report_transport_failure(state)
    maybe_stop_system(1)
    {:noreply, state}
  end

  @spec report_transport_failure(state()) :: state()
  defp report_transport_failure(state) do
    Minga.Log.error(
      :port,
      "Frontend output transport remained unwritable with retained control messages " <>
        "for #{state.output_unresponsive_ms} ms; treating the frontend as unresponsive"
    )

    OutputHandler.disconnect(state)
  end

  @spec broadcast([pid()], term()) :: :ok
  defp broadcast(subscribers, message) do
    Enum.each(subscribers, &send(&1, message))
  end

  @spec maybe_stop_system(non_neg_integer()) :: :ok
  defp maybe_stop_system(code) do
    if Application.get_env(:minga, :start_editor) do
      System.stop(code)
    end

    :ok
  end
end
