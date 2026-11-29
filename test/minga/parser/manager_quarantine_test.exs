defmodule Minga.Parser.ManagerQuarantineTest do
  @moduledoc """
  The failure matrix of #4476 through `Minga.Parser.Manager`, with `cat` as a scripted fake parser.

  `cat` accepts every write and answers nothing the manager understands, so each test plays the parser: it sends the manager parse results, barrier answers and exit statuses on the Port's behalf. Kills go to `Minga.Test.ParserOsProcessStub`, which reports them to the test, and user-visible messages go to an isolated events registry.
  """

  # async: false: every test opens a cat Port, an OS process.
  use ExUnit.Case, async: false

  @moduletag timeout: 30_000

  alias Minga.Buffer.SyncSnapshot
  alias Minga.Events
  alias Minga.Parser.BufferConfig
  alias Minga.Parser.BufferRegistration
  alias Minga.Parser.EventCorrelation
  alias Minga.Parser.InFlight
  alias Minga.Parser.Manager
  alias Minga.Protocol.Opcodes

  @elixir %BufferConfig{language: "elixir"}

  setup do
    events = :"parser_quarantine_events_#{System.unique_integer([:positive])}"
    start_supervised!({Events, name: events})
    :ok = Events.subscribe(:log_message, events)
    %{events: events}
  end

  describe "a parser that dies on one buffer's parse" do
    test "quarantines that buffer, parses the others again, and does not count toward the limit",
         ctx do
      server = start_manager(ctx)
      [a, b, c] = for name <- ~w(a b c), do: register(server, "lib/#{name}.ex")

      {a_token, _} = await_snapshot(a)
      send_snapshot(server, a, a_token, 1)

      die(server, 134)

      assert_receive {:minga_event, :log_message, %Events.LogMessageEvent{text: text}}
      assert text =~ "Parser crashed while parsing lib/a.ex"
      assert text =~ "until its next edit"
      assert_receive {:minga_highlight, :parser_crashed}

      restart(server)
      assert_unhighlighted(a)

      # B and C are admitted one at a time from full snapshots; A is not.
      for buffer <- [b, c] do
        {token, :full} = await_snapshot(buffer)
        send_snapshot(server, buffer, token, 1)
        complete_parse(server, buffer)
      end

      :sys.get_state(server)
      refute_received {:snapshot_requested, ^a, _, _}
      assert restart_history(server) == []
      assert quarantined?(server, a)
    end

    test "parses the buffer again on its next edit, and a second death quarantines it again",
         ctx do
      server = start_manager(ctx)
      a = register(server, "lib/a.ex")
      {token, _} = await_snapshot(a)
      send_snapshot(server, a, token, 1)
      die(server, 134)
      restart(server)
      assert_unhighlighted(a)

      # The edit that fixes the content is parsed with no command.
      edit(server, a, 2)
      {token, :full} = await_snapshot(a)
      send_snapshot(server, a, token, 2)
      die(server, 134)

      assert_receive {:minga_event, :log_message, %Events.LogMessageEvent{text: text}}
      assert text =~ "until its next edit"
      restart(server)
      assert_unhighlighted(a)
      assert restart_history(server) == []

      # The same text is not sent again: only a newer edit releases it.
      :sys.get_state(server)
      refute_received {:snapshot_requested, ^a, _, _}
    end

    test "holds a buffer after #{BufferRegistration.max_strikes()} deaths in a row until :parser-restart, without a restart storm",
         ctx do
      server = start_manager(ctx)
      a = register(server, "lib/a.ex")

      for sequence <- 1..BufferRegistration.max_strikes() do
        if sequence > 1, do: edit(server, a, sequence)
        {token, :full} = await_snapshot(a)
        send_snapshot(server, a, token, sequence)
        die(server, 134)
        assert_receive {:minga_event, :log_message, %Events.LogMessageEvent{}}
        restart(server)
        assert_unhighlighted(a)
      end

      refute_received {:minga_event, :log_message, _}
      assert restart_history(server) == []

      edit(server, a, 100)
      edit(server, a, 101)
      :sys.get_state(server)
      refute_received {:snapshot_requested, ^a, _, _}

      assert :ok = Manager.restart(server)
      {token, :full} = await_snapshot(a)
      send_snapshot(server, a, token, 101)
      complete_parse(server, a)
      refute quarantined?(server, a)
    end

    test "says the buffer is held, with how to retry, on the death that holds it", ctx do
      server = start_manager(ctx)
      a = register(server, "lib/a.ex")
      strikes = BufferRegistration.max_strikes()

      for sequence <- 1..strikes do
        if sequence > 1, do: edit(server, a, sequence)
        {token, :full} = await_snapshot(a)
        send_snapshot(server, a, token, sequence)
        die(server, 134)
        assert_receive {:minga_event, :log_message, %Events.LogMessageEvent{text: text}}
        if sequence == strikes, do: assert(text =~ "#{strikes} times in a row on lib/a.ex")
        if sequence == strikes, do: assert(text =~ ":parser-restart")
        restart(server)
      end
    end

    test "an edit made while the fatal parse ran does not release the quarantine", ctx do
      server = start_manager(ctx)
      a = register(server, "lib/a.ex")
      {token, _} = await_snapshot(a)
      send_snapshot(server, a, token, 1)
      edit(server, a, 2)
      die(server, 134)
      restart(server)
      assert_unhighlighted(a)

      :sys.get_state(server)
      refute_received {:snapshot_requested, ^a, _, _}

      edit(server, a, 3)
      assert {_token, :full} = await_snapshot(a)
    end

    test "a buffer closed while quarantined is forgotten", ctx do
      server = start_manager(ctx)
      a = register(server, "lib/a.ex")
      {token, _} = await_snapshot(a)
      send_snapshot(server, a, token, 1)
      die(server, 134)
      restart(server)

      assert :ok = Manager.unregister_buffer(a, server)
      assert Manager.buffer_id(a, server) == nil

      _id = Manager.register_buffer(a, @elixir, server: server, label: "lib/a.ex")
      assert {_token, :full} = await_snapshot(a)
      refute quarantined?(server, a)
    end

    test "registering the buffer with another language clears the quarantine", ctx do
      server = start_manager(ctx)
      a = register(server, "lib/a.ex")
      {token, _} = await_snapshot(a)
      send_snapshot(server, a, token, 1)
      die(server, 134)
      restart(server)
      assert quarantined?(server, a)

      _id = Manager.register_buffer(a, %BufferConfig{language: "json"}, server: server)
      assert {_token, :full} = await_snapshot(a)
      refute quarantined?(server, a)
    end

    test "a buffer that a request finds quarantined is answered at once", ctx do
      server = start_manager(ctx)
      a = register(server, "lib/a.ex")
      {token, _} = await_snapshot(a)
      send_snapshot(server, a, token, 1)
      die(server, 134)
      restart(server)

      assert Manager.request_textobject(a, 0, 0, "function.outer", server) == nil
      refute_received {:snapshot_requested, ^a, _, _}
    end
  end

  describe "a parser that dies with no buffer's work in flight" do
    test "counts toward the restart limit and parses every buffer again", ctx do
      server = start_manager(ctx)
      a = register(server, "lib/a.ex")
      {token, _} = await_snapshot(a)
      send_snapshot(server, a, token, 1)
      complete_parse(server, a)

      die(server, 1)
      refute_received {:minga_event, :log_message, _}
      assert [_charged] = restart_history(server)

      restart(server)
      assert {_token, :full} = await_snapshot(a)
      refute quarantined?(server, a)
    end

    test "five within 30 seconds disable highlighting and say how to retry", ctx do
      server = start_manager(ctx)

      for _death <- 1..4 do
        die(server, 1)
        restart(server)
      end

      die(server, 1)
      assert_receive {:minga_highlight, :parser_gave_up}
      assert_receive {:minga_event, :log_message, %Events.LogMessageEvent{text: text}}
      assert text =~ "syntax highlighting disabled"
      assert text =~ ":parser-restart"
      refute Manager.available?(server)

      assert :ok = Manager.restart(server)
      assert Manager.available?(server)
    end

    test "a grammar load that kills the parser is charged and not sent again", ctx do
      server = start_manager(ctx)
      Manager.load_grammar("hostile", "/tmp/libhostile.so", server)
      :sys.get_state(server)

      die(server, 134)
      assert [_charged] = restart_history(server)
      assert_receive {:minga_event, :log_message, %Events.LogMessageEvent{text: text}}
      assert text =~ "while loading the grammar hostile"

      restart(server)
      assert InFlight.head(in_flight(server)) == :idle
    end

    test "an exit that the parser's answers prove came with nothing in flight is charged, even after a failed write",
         ctx do
      server = start_manager(ctx)
      a = register(server, "lib/a.ex")
      {token, _} = await_snapshot(a)
      send_snapshot(server, a, token, 1)
      complete_parse(server, a, answer_barrier: false)

      # The Port died after answering A's barrier. A command written in between finds it closed; the answer and the
      # exit are still behind it in the mailbox, in the order the Port delivered them.
      port = replace_port_with_closed_handle(server)
      %{work: work} = :sys.get_state(server)
      {barrier, {:parse, ^a, _, _, _}} = InFlight.head(work.in_flight)
      Manager.send_commands(server, [<<0>>])
      send(server, {port, {:data, <<Opcodes.language_at_response(), barrier::32, 0::16>>}})
      send(server, {port, {:exit_status, 1}})
      :sys.get_state(server)

      assert [_charged] = restart_history(server)
      refute quarantined?(server, a)
      refute_received {:minga_event, :log_message, _}
    end
  end

  describe "a parser that stops answering" do
    test "has its OS process killed and quarantines the buffer it was parsing", ctx do
      server = start_manager(ctx, stall_timeout_ms: 100)
      a = register(server, "lib/a.ex")
      b = register(server, "lib/b.ex")
      %{port: %{os_pid: os_pid}} = :sys.get_state(server)

      {token, _} = await_snapshot(a)
      send_snapshot(server, a, token, 1)

      assert_receive {:parser_os_process_killed, ^os_pid}
      assert_receive {:minga_event, :log_message, %Events.LogMessageEvent{text: text}}
      assert text =~ "Parser stopped answering while parsing lib/a.ex"
      assert_receive {:minga_highlight, :parser_crashed}

      restart(server)
      assert_unhighlighted(a)
      assert {_token, :full} = await_snapshot(b)
      assert restart_history(server) == []
    end

    test "a parse that answers in time is not killed", ctx do
      server = start_manager(ctx, stall_timeout_ms: 5_000)
      a = register(server, "lib/a.ex")
      {token, _} = await_snapshot(a)
      send_snapshot(server, a, token, 1)
      complete_parse(server, a)

      stale = {:parser_stalled, InFlight.next_id(in_flight(server)) - 1}
      send(server, stale)
      :sys.get_state(server)
      refute_received {:parser_os_process_killed, _}
      assert Manager.available?(server)
    end

    test "kills a parser that still has work in flight when the manager stops", ctx do
      server = start_manager(ctx)
      a = register(server, "lib/a.ex")
      %{port: %{os_pid: os_pid}} = :sys.get_state(server)
      {token, _} = await_snapshot(a)
      send_snapshot(server, a, token, 1)

      :ok = stop_supervised(server)
      assert_receive {:parser_os_process_killed, ^os_pid}
    end
  end

  describe "a Port that fails with an exit signal" do
    test "is a parser failure, attributed like an exit, and does not take the manager down",
         ctx do
      server = start_manager(ctx)
      manager = Process.whereis(server)
      a = register(server, "lib/a.ex")
      %{port: %{os_pid: os_pid}} = :sys.get_state(server)
      {token, _} = await_snapshot(a)
      send_snapshot(server, a, token, 1)

      # Frames still queued when the process dies make the Port fail with :epipe and send no exit status.
      {_, 0} = System.cmd("kill", ["-STOP", Integer.to_string(os_pid)])
      for n <- 1..4, do: Manager.send_commands(server, [log_frame(n)])
      :sys.get_state(server)
      {_, 0} = System.cmd("kill", ["-KILL", Integer.to_string(os_pid)])

      assert_receive {:minga_highlight, :parser_crashed}
      assert_receive {:minga_event, :log_message, %Events.LogMessageEvent{text: text}}
      assert text =~ "Parser crashed while parsing lib/a.ex"
      assert Process.whereis(server) == manager

      restart(server)
      assert_unhighlighted(a)
      assert restart_history(server) == []
    end
  end

  describe "a parse the parser ends without parse_complete" do
    test "is parsed again from a full snapshot once its barrier is answered", ctx do
      server = start_manager(ctx)
      a = register(server, "lib/a.ex")
      {token, _} = await_snapshot(a)
      send_snapshot(server, a, token, 1)

      answer_barrier(server)
      assert {_token, :full} = await_snapshot(a)
      refute quarantined?(server, a)
    end

    test "quarantines the buffer after #{BufferRegistration.max_abandons()} in a row, so the re-parse cannot loop",
         ctx do
      server = start_manager(ctx)
      a = register(server, "lib/a.ex")

      for _abandon <- 1..BufferRegistration.max_abandons() do
        {token, :full} = await_snapshot(a)
        send_snapshot(server, a, token, 1)
        answer_barrier(server)
      end

      refute_received {:snapshot_requested, ^a, _, _}
      assert quarantined?(server, a)
      assert restart_history(server) == []

      edit(server, a, 2)
      assert {_token, :full} = await_snapshot(a)
    end
  end

  describe "a parser that dies on a request" do
    test "keeps the buffer's highlighting, refuses its requests, and answers the request nil",
         ctx do
      server = start_manager(ctx)
      a = register(server, "lib/a.ex")
      parse_round(server, a, 1)

      request = Task.async(fn -> Manager.request_indent(a, 0, server) end)
      fenced_request_written(server, a, 1)

      die(server, 139)
      assert Task.await(request) == nil
      assert_receive {:minga_event, :log_message, %Events.LogMessageEvent{text: text}}
      assert text =~ "Parser crashed while answering a request for lib/a.ex"
      assert text =~ "Its highlighting is kept"
      assert restart_history(server) == []

      restart(server)

      refute_received {:minga_highlight,
                       {:buffer_event, ^a, %EventCorrelation{version: 0}, {:highlight_spans, []}}}

      parse_round(server, a, 1)
      refute quarantined?(server, a)
    end

    # Every request waits for the parse that synchronizes it, and a completed parse clears parse strikes, so strikes
    # cannot bound request deaths. The first request death refuses every later request instead.
    test "repeated requests on the buffer cost one restart, not one per request", ctx do
      server = start_manager(ctx)
      a = register(server, "lib/a.ex")
      parse_round(server, a, 1)

      request = Task.async(fn -> Manager.request_indent(a, 0, server) end)
      fenced_request_written(server, a, 1)
      die(server, 139)
      assert Task.await(request) == nil
      assert_receive {:minga_event, :log_message, %Events.LogMessageEvent{}}
      restart(server)
      parse_round(server, a, 1)

      for sequence <- 2..5 do
        edit(server, a, sequence)
        parse_round(server, a, sequence)
        assert Manager.request_indent(a, 0, server) == nil
        refute InFlight.busy?(in_flight(server))
      end

      refute_received {:snapshot_requested, ^a, _, _}
      refute_received {:minga_event, :log_message, _}

      assert :ok = Manager.restart(server)
      parse_round(server, a, 5)
      request = Task.async(fn -> Manager.request_indent(a, 0, server) end)
      fenced_request_written(server, a, 5)
      Task.shutdown(request, :brutal_kill)
    end
  end

  describe "a parser that dies on a snippet highlight" do
    test "keeps every buffer's highlighting, is not charged, and does not highlight that snippet again",
         ctx do
      server = start_manager(ctx)
      a = register(server, "lib/a.ex")
      {token, _} = await_snapshot(a)
      send_snapshot(server, a, token, 1)
      complete_parse(server, a)

      source = "{\"deadly\": true}"

      snippet =
        Task.async(fn ->
          Manager.highlight_source("json", source, server: server, timeout: 10_000)
        end)

      wait_for_head(server, &match?({:snippet, _key}, &1))

      die(server, 134)
      assert Task.await(snippet) == :unavailable
      refute_received {:minga_event, :log_message, _}
      assert restart_history(server) == []

      restart(server)
      assert {_token, :full} = await_snapshot(a)
      refute quarantined?(server, a)

      assert Manager.highlight_source("json", source, server: server, timeout: 10_000) ==
               :unavailable

      refute InFlight.busy?(in_flight(server))
    end
  end

  describe "grammar setup" do
    test "is sent again to a restarted parser before any buffer is parsed", ctx do
      server = start_manager(ctx)
      Manager.load_grammar("mine", "/tmp/libmine.so", server)
      Manager.configure_dynamic_grammar("mine", "(x) @y", nil, server)
      a = register(server, "lib/a.ex")
      answer_barrier(server)
      answer_barrier(server)
      {token, _} = await_snapshot(a)
      send_snapshot(server, a, token, 1)
      complete_parse(server, a)

      die(server, 1)
      restart(server)

      assert [{:setup, {:grammar, "mine"}}, {:setup, :dynamic_grammar}] = unit_owners(server)
      assert {_token, :full} = await_snapshot(a)
    end
  end

  describe "a linked process that exits" do
    test "stops the manager with its reason instead of being swallowed by the exit trap", ctx do
      server = start_manager(ctx)
      manager = Process.whereis(server)
      ref = Process.monitor(manager)
      test = self()

      :sys.replace_state(server, fn state ->
        send(test, {:linked, spawn_link(fn -> receive do: (:never -> :ok) end)})
        state
      end)

      assert_receive {:linked, linked}
      Process.exit(linked, :registry_gone)
      assert_receive {:DOWN, ^ref, :process, ^manager, :registry_gone}
    end
  end

  describe "a burst of commands while the parser is busy" do
    test "is not treated as a dead parser, and every command is delivered in order once it drains",
         ctx do
      server = start_manager(ctx)
      %{port: %{os_pid: os_pid}} = :sys.get_state(server)

      # A stopped cat reads nothing, so the frames queue in the Port far past its default busy limit.
      {_, 0} = System.cmd("kill", ["-STOP", Integer.to_string(os_pid)])

      try do
        for n <- 1..40, do: Manager.send_commands(server, [log_frame(n)])
        :sys.get_state(server)

        assert Manager.available?(server)
        refute_received {:minga_highlight, :parser_crashed}
        assert restart_history(server) == []
      after
        System.cmd("kill", ["-CONT", Integer.to_string(os_pid)])
      end

      # cat echoes each frame; the manager decodes the echoed log frames and forwards them in order.
      for n <- 1..40 do
        prefix = "burst #{n} "
        assert_receive {:minga_highlight, {:log_message, _level, ^prefix <> _padding}}
      end
    end
  end

  # ── Playing the parser ──

  defp start_manager(ctx, opts \\ []) do
    name = Module.concat(__MODULE__, "Server#{System.unique_integer([:positive])}")

    opts =
      Keyword.merge(
        [
          name: name,
          parser_path: System.find_executable("cat"),
          events_registry: ctx.events,
          os_process: {Minga.Test.ParserOsProcessStub, self()}
        ],
        opts
      )

    start_supervised!({Manager, opts}, id: name)
    :ok = Manager.subscribe(name)
    name
  end

  # A snapshot provider stands in for the buffer process and forwards the manager's snapshot requests.
  defp register(server, label) do
    test = self()
    buffer = start_supervised!({Task, fn -> relay(test) end}, id: {:buffer, label, make_ref()})
    _id = Manager.register_buffer(buffer, @elixir, server: server, label: label)
    buffer
  end

  defp relay(test) do
    receive do
      {:request_sync_snapshot, cursor, _manager, token} ->
        send(test, {:snapshot_requested, self(), cursor, token})
        relay(test)
    end
  end

  defp await_snapshot(buffer) do
    assert_receive {:snapshot_requested, ^buffer, cursor, token}
    {token, cursor}
  end

  defp send_snapshot(server, buffer, token, sequence),
    do:
      send(server, {:buffer_sync_snapshot, snapshot(buffer, token, sequence, {:full, "x = 1\n"})})

  defp snapshot(buffer, token, sequence, changes),
    do: %SyncSnapshot{
      buffer: buffer,
      token: token,
      version: sequence,
      sequence: sequence,
      changes: changes
    }

  defp edit(server, buffer, sequence) do
    event = %Events.BufferChangedEvent{buffer: buffer, source: :user, sequence: sequence}
    send(server, {:minga_event, :buffer_changed, event})
  end

  defp parse_round(server, buffer, sequence) do
    {token, _cursor} = await_snapshot(buffer)
    send_snapshot(server, buffer, token, sequence)
    complete_parse(server, buffer)
  end

  # The request's fence snapshot arrives and its command is the unit the parser is working on.
  defp fenced_request_written(server, buffer, sequence) do
    {fence, ^sequence} = await_snapshot(buffer)
    send(server, {:buffer_sync_snapshot, snapshot(buffer, fence, sequence, :unchanged)})
    wait_for_head(server, &match?({:request, ^buffer, _, ^sequence}, &1))
  end

  defp unit_owners(server) do
    %{work: %{in_flight: in_flight}} = :sys.get_state(server)
    in_flight.units |> :queue.to_list() |> Enum.map(&elem(&1, 1))
  end

  # The dead handle belongs to the test, so only the messages the test sends on its behalf reach the manager.
  defp replace_port_with_closed_handle(server) do
    port = Port.open({:spawn_executable, System.find_executable("cat")}, [:binary])
    Port.close(port)

    :sys.replace_state(server, fn state ->
      :ok = Minga.Parser.PortLifecycle.close(state.port.handle)
      %{state | port: Minga.Parser.PortState.opened(state.port, port)}
    end)

    port
  end

  # Answers the admitted parse the way the parser does: its spans, its parse_complete, then its barrier.
  defp complete_parse(server, buffer, opts \\ []) do
    %{port: %{handle: port}, work: work} = :sys.get_state(server)
    {_barrier, {:parse, ^buffer, _generation, version, _sequence}} = InFlight.head(work.in_flight)
    id = Manager.buffer_id(buffer, server)
    send(server, {port, {:data, <<Opcodes.highlight_spans(), id::32, version::32, 0::32>>}})
    send(server, {port, {:data, <<Opcodes.parse_complete(), id::32, version::32>>}})
    if Keyword.get(opts, :answer_barrier, true), do: answer_barrier(server)
    assert_receive {:minga_highlight, {:buffer_event, ^buffer, _correlation, :parse_complete}}
  end

  defp answer_barrier(server) do
    %{port: %{handle: port}, work: work} = :sys.get_state(server)
    {barrier, _owner} = InFlight.head(work.in_flight)
    send(server, {port, {:data, <<Opcodes.language_at_response(), barrier::32, 0::16>>}})
    :sys.get_state(server)
  end

  defp die(server, status) do
    %{port: %{handle: port}} = :sys.get_state(server)
    send(server, {port, {:exit_status, status}})
    :sys.get_state(server)
  end

  defp restart(server) do
    send(server, :restart_parser)
    assert_receive {:minga_highlight, :parser_restarted}
  end

  # The empty result the parser sends for a buffer it cannot highlight, at a version a restarted presentation takes.
  defp assert_unhighlighted(buffer) do
    assert_receive {:minga_highlight,
                    {:buffer_event, ^buffer, %EventCorrelation{version: 0},
                     {:highlight_spans, []}}}

    assert_receive {:minga_highlight,
                    {:buffer_event, ^buffer, %EventCorrelation{version: 0},
                     {:highlight_line_spans, {}}}}

    assert_receive {:minga_highlight,
                    {:buffer_event, ^buffer, %EventCorrelation{version: 0}, :parse_complete}}
  end

  defp wait_for_head(server, matches?, attempts \\ 200) do
    case InFlight.head(in_flight(server)) do
      {_barrier, owner} ->
        if matches?.(owner), do: :ok, else: retry_head(server, matches?, attempts)

      :idle ->
        retry_head(server, matches?, attempts)
    end
  end

  defp retry_head(_server, _matches?, 0), do: flunk("the expected unit never reached the parser")

  defp retry_head(server, matches?, attempts) do
    receive do
    after
      10 -> wait_for_head(server, matches?, attempts - 1)
    end
  end

  defp in_flight(server), do: :sys.get_state(server).work.in_flight
  defp restart_history(server), do: :sys.get_state(server).port.restart_timestamps

  defp quarantined?(server, buffer) do
    {:ok, registration} =
      Minga.Parser.BufferRegistry.fetch(:sys.get_state(server).work.buffers, buffer)

    BufferRegistration.quarantined?(registration)
  end

  # A log_message event frame, 60 KB long, which the manager forwards when cat echoes it back.
  defp log_frame(n) do
    text = String.pad_trailing("burst #{n} ", 60_000, "x")
    <<Opcodes.log_message(), 1, byte_size(text)::16, text::binary>>
  end
end
