defmodule Minga.Parser.ManagerSyntaxOffTest do
  @moduledoc """
  How `Minga.Parser.Manager` handles a parser that fails (#4553), with `cat` as a scripted fake parser.

  A file the parser cannot handle loses only its own syntax colors, and the parser is restarted without a limit. `cat` accepts every write and answers nothing the manager understands, so each test plays the parser: it sends the manager parse results, barrier answers and exit statuses on the Port's behalf. Kills go to `Minga.Test.ParserOsProcessStub`, which reports them to the test, and user-visible messages go to an isolated events registry.
  """

  # async: false: every test opens a cat Port, an OS process.
  use ExUnit.Case, async: false

  @moduletag timeout: 30_000

  alias Minga.Buffer.SyncSnapshot
  alias Minga.Buffer.Syntax
  alias Minga.Events
  alias Minga.Parser.BufferConfig
  alias Minga.Parser.BufferRegistration
  alias Minga.Parser.EventCorrelation
  alias Minga.Parser.InFlight
  alias Minga.Parser.Manager
  alias Minga.Protocol.Opcodes

  @elixir %BufferConfig{language: "elixir"}

  setup do
    events = :"parser_syntax_off_events_#{System.unique_integer([:positive])}"
    start_supervised!({Events, name: events})
    :ok = Events.subscribe(:log_message, events)
    %{events: events}
  end

  describe "a parser that dies on one buffer's parse" do
    test "turns that buffer's syntax off, says so once, and parses the other buffers again",
         ctx do
      server = start_manager(ctx)
      [a, b, c] = for name <- ~w(a b c), do: register(server, "lib/#{name}.ex")

      {a_token, _} = await_snapshot(a)
      send_snapshot(server, a, a_token, 1)

      die(server, 134)

      assert_receive {:minga_event, :log_message, %Events.LogMessageEvent{text: text}}
      assert text =~ "Parser crashed while parsing lib/a.ex"
      assert text =~ "until it is reopened or :reload-highlights runs"
      assert_receive {:minga_highlight, {:parser_crashed, 0, _buffers}}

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
      refute_received {:minga_event, :log_message, _}
      assert syntax_off?(server, a)
    end

    test "an edit does not parse the buffer again, so its text causes exactly one restart", ctx do
      server = start_manager(ctx)
      a = register(server, "lib/a.ex")
      {token, _} = await_snapshot(a)
      send_snapshot(server, a, token, 1)
      die(server, 134)
      assert_receive {:minga_highlight, {:parser_crashed, 0, _buffers}}
      restart(server)
      assert_unhighlighted(a)

      for sequence <- 2..5, do: edit(server, a, sequence)
      :sys.get_state(server)

      refute_received {:snapshot_requested, ^a, _, _}
      refute InFlight.busy?(in_flight(server))
      refute_received {:minga_highlight, {:parser_crashed, _index, _buffers}}
      assert syntax_off?(server, a)
    end

    test ":parser-restart turns syntax back on and parses the buffer again", ctx do
      server = start_manager(ctx)
      a = register(server, "lib/a.ex")
      {token, _} = await_snapshot(a)
      send_snapshot(server, a, token, 1)
      die(server, 134)
      restart(server)
      assert syntax_off?(server, a)

      assert :ok = Manager.restart(server)
      {token, :full} = await_snapshot(a)
      send_snapshot(server, a, token, 1)
      complete_parse(server, a)
      refute syntax_off?(server, a)
    end

    test "a buffer closed with syntax off is forgotten", ctx do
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
      refute syntax_off?(server, a)
    end

    test "registering the buffer with another language turns syntax back on", ctx do
      server = start_manager(ctx)
      a = register(server, "lib/a.ex")
      {token, _} = await_snapshot(a)
      send_snapshot(server, a, token, 1)
      die(server, 134)
      restart(server)
      assert syntax_off?(server, a)

      _id = Manager.register_buffer(a, %BufferConfig{language: "json"}, server: server)
      assert {_token, :full} = await_snapshot(a)
      refute syntax_off?(server, a)
    end

    test "a request for a buffer with syntax off is answered at once", ctx do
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

  describe "registering a buffer again" do
    # The editor installs an empty presentation on every registration (#4552), so every registration must be refilled.
    test "with the same configuration, it keeps its identity and is parsed again from a full snapshot",
         ctx do
      server = start_manager(ctx)
      a = register(server, "lib/a.ex")
      parse_round(server, a, 1)
      {first_generation, first_version, _} = await_line_spans(a)
      id = Manager.buffer_id(a, server)

      reply = Manager.register_buffer_correlated(a, @elixir, server: server, label: "lib/a.ex")

      assert Manager.buffer_id(a, server) == id
      assert %EventCorrelation{generation: generation, version: 0} = reply
      assert generation == first_generation
      assert_receive {:syntax_delivered, ^a, {:registered, ^generation}}
      parse_round(server, a, 1)
      {^generation, second_version, _} = second = await_line_spans(a)
      assert second_version > first_version

      # The buffer's syntax, started over by the registration, accepts the new parse's results.
      assert {:accepted, _syntax} =
               generation |> Syntax.for_registration() |> Syntax.accept_result(second, {}, 1)
    end

    test "with another configuration, it gets a new generation and is parsed", ctx do
      server = start_manager(ctx)
      a = register(server, "lib/a.ex")
      parse_round(server, a, 1)
      {first_generation, _version, _sequence} = await_line_spans(a)

      reply =
        Manager.register_buffer_correlated(a, %BufferConfig{language: "json"}, server: server)

      assert reply.generation != first_generation
      generation = reply.generation
      assert_receive {:syntax_delivered, ^a, {:registered, ^generation}}
      {token, :full} = await_snapshot(a)
      send_snapshot(server, a, token, 1)
      # The old generation's tree is closed first; the parse follows it.
      answer_barrier(server)
      complete_parse(server, a)
      assert {generation, _version, _sequence} = await_line_spans(a)
      assert generation == reply.generation
    end

    # Reopening the file, :reload-highlights, a file type change and a new path all register the buffer again.
    test "with syntax off and the same configuration, it turns syntax back on and is parsed",
         ctx do
      server = start_manager(ctx)
      a = register(server, "lib/a.ex")
      {token, _} = await_snapshot(a)
      send_snapshot(server, a, token, 1)
      die(server, 134)
      restart(server)
      assert_unhighlighted(a)

      reply = Manager.register_buffer_correlated(a, @elixir, server: server, label: "lib/a.ex")

      refute syntax_off?(server, a)
      refute_received {:syntax_delivered, ^a, {:unavailable, _generation}}
      {token, :full} = await_snapshot(a)
      send_snapshot(server, a, token, 1)
      complete_parse(server, a)
      parsed = await_line_spans(a)

      # The buffer's syntax, started over by the registration, takes the parse the registration scheduled.
      generation = reply.generation
      assert_receive {:syntax_delivered, ^a, {:registered, ^generation}}

      assert {:accepted, _syntax} =
               generation |> Syntax.for_registration() |> Syntax.accept_result(parsed, {}, 1)
    end
  end

  describe "a parser that dies with no buffer's work in flight" do
    test "is restarted and parses every buffer again", ctx do
      server = start_manager(ctx)
      a = register(server, "lib/a.ex")
      parse_round(server, a, 1)

      die(server, 1)
      refute_received {:minga_event, :log_message, _}

      restart(server)
      assert {_token, :full} = await_snapshot(a)
      refute syntax_off?(server, a)
    end

    test "is restarted without a limit, backing off up to 5 seconds until a parse succeeds",
         ctx do
      server = start_manager(ctx)
      a = register(server, "lib/a.ex")
      parse_round(server, a, 1)
      assert backoff(server) == 100

      # Each restart succeeds, but no parse completes in between, so the failures count as in a row.
      {backoffs, token} =
        Enum.map_reduce(1..8, nil, fn _death, _token ->
          die(server, 1)
          restart(server)
          {token, :full} = await_snapshot(a)
          assert Manager.available?(server)
          {backoff(server), token}
        end)

      assert backoffs == [200, 400, 800, 1_600, 3_200, 5_000, 5_000, 5_000]
      refute_received {:minga_highlight, {:parser_unavailable, _index}}
      refute_received {:minga_event, :log_message, _}

      # A successful parse resets the backoff, so the next failure restarts after 100 ms again. The token is the
      # snapshot request of the last restart.
      send_snapshot(server, a, token, 1)
      complete_parse(server, a)
      assert backoff(server) == 100

      die(server, 1)
      assert backoff(server) == 200
    end

    test "a grammar load that kills the parser is not sent again", ctx do
      server = start_manager(ctx)
      Manager.load_grammar("hostile", "/tmp/libhostile.so", server)
      :sys.get_state(server)

      die(server, 134)
      assert_receive {:minga_event, :log_message, %Events.LogMessageEvent{text: text}}
      assert text =~ "while loading the grammar hostile"

      restart(server)
      assert InFlight.head(in_flight(server)) == :idle
    end

    test "an exit that the parser's answers prove came with nothing in flight turns no syntax off, even after a failed write",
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

      refute syntax_off?(server, a)
      refute_received {:minga_event, :log_message, _}
    end
  end

  describe "a parser binary that is missing" do
    @describetag :tmp_dir

    test "is reported to every subscriber once and not retried until :parser-restart", ctx do
      path = Path.join(ctx.tmp_dir, "minga-parser")
      server = start_manager(ctx, parser_path: path)

      assert_receive {:minga_highlight, {:parser_unavailable, 0}}
      refute Manager.available?(server)

      # A later subscriber, such as the editor at startup, is told too.
      late = Task.async(fn -> Manager.subscribe(server) && receive(do: (message -> message)) end)
      assert Task.await(late) == {:minga_highlight, {:parser_unavailable, 0}}

      File.cp!(System.find_executable("cat"), path)
      assert_waits_for_manual_restart(server)

      assert :ok = Manager.restart(server)
      assert_receive {:minga_highlight, {:parser_restarted, 0, _buffers}}
      assert Manager.available?(server)
      refute_received {:minga_highlight, {:parser_unavailable, _index}}

      # A manual restart that finds it gone again says so, and schedules nothing either.
      File.rm!(path)
      assert Manager.restart(server) == {:error, :binary_not_found}
      assert_receive {:minga_highlight, {:parser_unavailable, 0}}
      File.cp!(System.find_executable("cat"), path)
      assert_waits_for_manual_restart(server)
    end

    test "a restart that finds it gone does not retry after the executable comes back", ctx do
      path = Path.join(ctx.tmp_dir, "minga-parser")
      File.cp!(System.find_executable("cat"), path)
      server = start_manager(ctx, parser_path: path)
      a = register(server, "lib/a.ex")
      parse_round(server, a, 1)

      File.rm!(path)
      die(server, 1)
      assert_receive {:minga_highlight, {:parser_crashed, 0, _buffers}}
      assert_receive {:minga_highlight, {:parser_unavailable, 0}}, 2_000
      refute Manager.available?(server)

      File.cp!(System.find_executable("cat"), path)
      assert_waits_for_manual_restart(server)

      assert :ok = Manager.restart(server)
      assert_receive {:minga_highlight, {:parser_restarted, 0, _buffers}}
      assert {_token, :full} = await_snapshot(a)
    end
  end

  defp assert_waits_for_manual_restart(server) do
    # Deliver the automatic backoff tick after restoring the executable.
    # Whether it was missing at startup or on restart, only a manual restart can revive it.
    send(server, :restart_parser)
    refute Manager.available?(server)
    refute_received {:minga_highlight, {:parser_restarted, _index, _buffers}}
    refute_received {:minga_highlight, {:parser_unavailable, _index}}
  end

  describe "a parser that stops answering" do
    test "has its OS process killed and turns syntax off for the buffer it was parsing", ctx do
      server = start_manager(ctx)
      a = register(server, "lib/a.ex")
      b = register(server, "lib/b.ex")
      %{port: %{os_pid: os_pid}} = :sys.get_state(server)

      {token, _} = await_snapshot(a)
      send_snapshot(server, a, token, 1)
      {barrier, _timer} = InFlight.watchdog(in_flight(server))
      send(server, {:parser_stalled, barrier})

      assert_receive {:parser_os_process_killed, ^os_pid}
      assert_receive {:minga_event, :log_message, %Events.LogMessageEvent{text: text}}
      assert text =~ "Parser stopped answering while parsing lib/a.ex"
      assert_receive {:minga_highlight, {:parser_crashed, 0, _buffers}}

      restart(server)
      assert_unhighlighted(a)
      assert {_token, :full} = await_snapshot(b)
      assert syntax_off?(server, a)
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

      assert_receive {:minga_highlight, {:parser_crashed, 0, _buffers}}
      assert_receive {:minga_event, :log_message, %Events.LogMessageEvent{text: text}}
      assert text =~ "Parser crashed while parsing lib/a.ex"
      assert Process.whereis(server) == manager

      restart(server)
      assert_unhighlighted(a)
      assert syntax_off?(server, a)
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
      refute syntax_off?(server, a)
    end

    test "turns syntax off after #{BufferRegistration.max_abandons()} in a row, so the re-parse cannot loop",
         ctx do
      server = start_manager(ctx)
      a = register(server, "lib/a.ex")

      for _abandon <- 1..BufferRegistration.max_abandons() do
        {token, :full} = await_snapshot(a)
        send_snapshot(server, a, token, 1)
        answer_barrier(server)
      end

      refute_received {:snapshot_requested, ^a, _, _}
      assert syntax_off?(server, a)

      # The parser lives on, so the buffer is cleared and announced at once, not after a restart.
      assert_unhighlighted(a)
      assert_receive {:minga_event, :log_message, %Events.LogMessageEvent{text: text}}
      assert text =~ "parses of lib/a.ex in a row without finishing them"
      assert text =~ "until it is reopened or :reload-highlights runs"
      refute_received {:minga_highlight, {:parser_restarted, _index, _buffers}}

      edit(server, a, 2)
      :sys.get_state(server)
      refute_received {:snapshot_requested, ^a, _, _}
    end
  end

  describe "a parser that dies on a request" do
    test "answers the request nil, restarts, keeps the buffer's colors, and tries the next request",
         ctx do
      server = start_manager(ctx)
      a = register(server, "lib/a.ex")
      parse_round(server, a, 1)

      request = Task.async(fn -> Manager.request_indent(a, 0, server) end)
      fenced_request_written(server, a, 1)

      die(server, 139)
      assert Task.await(request) == nil
      assert_receive {:minga_highlight, {:parser_crashed, 0, _buffers}}
      refute_received {:minga_event, :log_message, _}

      restart(server)
      refute_received {:syntax_delivered, ^a, {:unavailable, _generation}}
      parse_round(server, a, 1)
      refute syntax_off?(server, a)

      request = Task.async(fn -> Manager.request_indent(a, 0, server, 60_000) end)
      fenced_request_written(server, a, 1)
      answer_indent(server, 2)
      assert Task.await(request, 1_000) == 2
    end
  end

  describe "a parser that dies on a snippet highlight" do
    test "answers :unavailable, keeps every buffer's colors, and tries the same snippet again",
         ctx do
      server = start_manager(ctx)
      a = register(server, "lib/a.ex")
      parse_round(server, a, 1)
      source = "{\"deadly\": true}"

      snippet = snippet_written(server, source)
      die(server, 134)
      assert Task.await(snippet) == :unavailable
      refute_received {:minga_event, :log_message, _}

      restart(server)
      assert {_token, :full} = await_snapshot(a)
      refute syntax_off?(server, a)

      again = snippet_written(server, source)
      Task.shutdown(again, :brutal_kill)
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

      assert [{:replay, {:grammar, "mine"}}, {:replay, :dynamic_grammar}] = unit_owners(server)
      assert {_token, :full} = await_snapshot(a)
    end

    test "a grammar loaded again after a restart is not announced again; a first load and a failed replay are",
         ctx do
      server = start_manager(ctx)
      Manager.load_grammar("mine", "/tmp/libmine.so", server)
      wait_for_head(server, &match?({:setup, {:grammar, "mine"}}, &1))
      grammar_loaded(server, true, "mine")
      assert_receive {:minga_highlight, {:grammar_loaded, true, "mine"}}
      answer_barrier(server)

      die(server, 1)
      restart(server)
      wait_for_head(server, &match?({:replay, {:grammar, "mine"}}, &1))
      grammar_loaded(server, true, "mine")
      refute_received {:minga_highlight, {:grammar_loaded, true, "mine"}}

      grammar_loaded(server, false, "mine")
      assert_receive {:minga_highlight, {:grammar_loaded, false, "mine"}}
    end

    test "a worker other than worker 0 loads a grammar without announcing it, loaded or failed",
         ctx do
      server = start_manager(ctx, index: 1)
      Manager.load_grammar("mine", "/tmp/libmine.so", server)
      wait_for_head(server, &match?({:mirror, {:grammar, "mine"}}, &1))
      grammar_loaded(server, true, "mine")
      grammar_loaded(server, false, "mine")
      :sys.get_state(server)
      refute_received {:minga_highlight, {:grammar_loaded, _loaded?, "mine"}}
    end

    test "a replayed grammar load that kills the parser is forgotten like a first one", ctx do
      server = start_manager(ctx)
      Manager.load_grammar("mine", "/tmp/libmine.so", server)
      answer_barrier(server)

      die(server, 1)
      restart(server)
      wait_for_head(server, &match?({:replay, {:grammar, "mine"}}, &1))
      die(server, 134)

      assert_receive {:minga_event, :log_message, %Events.LogMessageEvent{text: text}}
      assert text =~ "while loading the grammar mine"
      restart(server)
      assert InFlight.head(in_flight(server)) == :idle
    end
  end

  # The parser pool's visible-first admission (#4560), on one worker.
  describe "buffers some window shows" do
    test "are parsed before buffers queued earlier that no window shows", ctx do
      server = start_manager(ctx)
      first = register(server, "lib/first.ex")
      hidden = register(server, "lib/hidden.ex")
      shown = register(server, "lib/shown.ex")

      # The first buffer was admitted at once; the others wait behind it in arrival order until the windows are known.
      :ok = Manager.set_visible([shown], server)
      parse_round(server, first, 1)
      parse_round(server, shown, 1)
      parse_round(server, hidden, 1)
    end
  end

  describe "a parse that runs past its time budget" do
    test "turns that buffer's syntax off without a restart and admits the next one", ctx do
      server = start_manager(ctx)
      a = register(server, "lib/a.ex")
      b = register(server, "lib/b.ex")
      %{port: %{handle: port, os_pid: os_pid}} = :sys.get_state(server)

      {token, :full} = await_snapshot(a)
      send_snapshot(server, a, token, 1)
      exceed_parse_budget(server, a)

      assert_unhighlighted(a)
      assert_receive {:minga_event, :log_message, %Events.LogMessageEvent{text: text}}
      assert text =~ "Parser took longer than 2 seconds to parse lib/a.ex and stopped"
      assert text =~ "until it is reopened or :reload-highlights runs; other files keep theirs"
      assert text =~ "config :minga, parser_budgets: [parse_budget_ms: 6000]"

      # B is admitted at once, from the same parser process.
      {token, :full} = await_snapshot(b)
      answer_barrier(server)
      send_snapshot(server, b, token, 1)
      complete_parse(server, b)

      assert %{port: %{handle: ^port, os_pid: ^os_pid}} = :sys.get_state(server)
      refute_received {:minga_highlight, {:parser_crashed, _index, _buffers}}
      refute_received {:minga_highlight, {:parser_restarted, _index, _buffers}}
      refute_received {:parser_os_process_killed, _}
      assert syntax_off?(server, a)
      refute_received {:snapshot_requested, ^a, _, _}
      refute_received {:minga_event, :log_message, _}
    end

    test "an edit does not parse the buffer again; registering it again and :parser-restart do",
         ctx do
      server = start_manager(ctx)
      a = register(server, "lib/a.ex")
      {token, :full} = await_snapshot(a)
      send_snapshot(server, a, token, 1)
      exceed_parse_budget(server, a)
      answer_barrier(server)
      assert_unhighlighted(a)

      edit(server, a, 2)
      :sys.get_state(server)
      refute_received {:snapshot_requested, ^a, _, _}

      _ = Manager.register_buffer_correlated(a, @elixir, server: server, label: "lib/a.ex")
      {token, :full} = await_snapshot(a)
      send_snapshot(server, a, token, 2)
      exceed_parse_budget(server, a)
      answer_barrier(server)
      assert_unhighlighted(a)

      assert :ok = Manager.restart(server)
      {token, :full} = await_snapshot(a)
      send_snapshot(server, a, token, 2)
      complete_parse(server, a)
      refute syntax_off?(server, a)
    end

    test "a waiting request for the buffer is answered nil at once", ctx do
      server = start_manager(ctx)
      a = register(server, "lib/a.ex")
      parse_round(server, a, 1)

      edit(server, a, 2)
      {token, _cursor} = await_snapshot(a)
      send_snapshot(server, a, token, 2)
      request = Task.async(fn -> Manager.request_indent(a, 0, server, 60_000) end)
      # The request waits for the parse in flight, which reads the buffer through sequence 2.
      {fence, 1} = await_snapshot(a)
      send(server, {:buffer_sync_snapshot, snapshot(a, fence, 2, :unchanged)})
      :sys.get_state(server)

      exceed_parse_budget(server, a)
      assert Task.await(request, 1_000) == nil
    end

    test "uses the budget the manager was started with in its message", ctx do
      server = start_manager(ctx, parse_budget_ms: 1_500)
      a = register(server, "lib/a.ex")
      {token, :full} = await_snapshot(a)
      send_snapshot(server, a, token, 1)
      exceed_parse_budget(server, a)

      assert_receive {:minga_event, :log_message, %Events.LogMessageEvent{text: text}}
      assert text =~ "longer than 1.5 seconds"
    end

    test "a parse inside a budget longer than the stall timeout is not killed as a stall", ctx do
      server = start_manager(ctx, stall_timeout_ms: 100, parse_budget_ms: 60_000)
      a = register(server, "lib/a.ex")
      {token, :full} = await_snapshot(a)
      send_snapshot(server, a, token, 1)

      {_barrier, timer} = server |> in_flight() |> InFlight.watchdog()
      remaining = Process.read_timer(timer)
      assert is_integer(remaining) and remaining > 100
      refute_received {:parser_os_process_killed, _}
      complete_parse(server, a)
      refute syntax_off?(server, a)
    end

    test "a parser that stops answering after a budget_exceeded is restarted, and the buffer is announced once",
         ctx do
      server = start_manager(ctx, stall_timeout_ms: 300, parse_budget_ms: 20_000)
      a = register(server, "lib/a.ex")
      %{port: %{os_pid: os_pid}} = :sys.get_state(server)
      {token, :full} = await_snapshot(a)
      send_snapshot(server, a, token, 1)

      exceed_parse_budget(server, a)
      assert_receive {:minga_event, :log_message, %Events.LogMessageEvent{}}

      # The barrier never comes: the stall timer, back to its plain timeout, kills the parser.
      assert_receive {:parser_os_process_killed, ^os_pid}, 2_000
      restart(server)
      assert syntax_off?(server, a)
      refute_received {:minga_event, :log_message, _}
    end

    test "a budget_exceeded for work the parser is not doing changes nothing", ctx do
      server = start_manager(ctx)
      a = register(server, "lib/a.ex")
      {token, :full} = await_snapshot(a)
      send_snapshot(server, a, token, 1)

      %{port: %{handle: port}} = :sys.get_state(server)
      id = Manager.buffer_id(a, server)
      send(server, {port, {:data, <<Opcodes.budget_exceeded(), 0, id::32, 999::32>>}})
      send(server, {port, {:data, <<Opcodes.budget_exceeded(), 1, id::32, 999::32>>}})
      :sys.get_state(server)

      refute syntax_off?(server, a)
      complete_parse(server, a)
      refute_received {:minga_event, :log_message, _}
    end
  end

  describe "a request that runs past its time budget" do
    test "is answered nil at once, the buffer's requests are never refused, and the next one reaches the parser",
         ctx do
      server = start_manager(ctx)
      a = register(server, "lib/a.ex")
      parse_round(server, a, 1)

      for _slow <- 1..5 do
        request = Task.async(fn -> Manager.request_indent(a, 0, server, 60_000) end)
        fenced_request_written(server, a, 1)
        exceed_request_budget(server)
        assert Task.await(request, 1_000) == nil
        answer_barrier(server)
      end

      refute_received {:minga_event, :log_message, _}
      refute_received {:syntax_delivered, ^a, {:unavailable, _generation}}
      refute syntax_off?(server, a)

      request = Task.async(fn -> Manager.request_indent(a, 0, server, 60_000) end)
      fenced_request_written(server, a, 1)
      answer_indent(server, 2)
      assert Task.await(request, 1_000) == 2
    end
  end

  describe "a snippet highlight that runs past its time budget" do
    test "answers :unavailable without a restart, and the same snippet is tried again", ctx do
      server = start_manager(ctx)
      source = "[[[[[[[[[[[[[[[[[[[["

      snippet = snippet_written(server, source)
      %{port: %{handle: port}, snippets: snippets} = :sys.get_state(server)
      [buffer_id] = Map.keys(snippets.pending)
      send(server, {port, {:data, <<Opcodes.budget_exceeded(), 0, buffer_id::32, 1::32>>}})

      assert Task.await(snippet, 1_000) == :unavailable
      # The stopped snippet's barrier, then the barrier of the command that closes its buffer.
      answer_barrier(server)
      answer_barrier(server)
      refute_received {:minga_highlight, {:parser_restarted, _index, _buffers}}

      again = snippet_written(server, source)
      Task.shutdown(again, :brutal_kill)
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
        refute_received {:minga_highlight, {:parser_crashed, _index, _buffers}}
        assert backoff(server) == 100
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

    start_supervised!({Minga.Parser.Worker, opts}, id: name)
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

      {:deliver_syntax, delivery} ->
        send(test, {:syntax_delivered, self(), delivery})
        relay(test)
    end
  end

  # The parse of the next line spans the parser delivered to the buffer.
  defp await_line_spans(buffer) do
    assert_receive {:syntax_delivered, ^buffer, {:result, parse, {:line_spans, _lines}}}
    parse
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

  # Answers the admitted parse the way the parser does: its line spans, its parse_complete, then its barrier.
  defp complete_parse(server, buffer, opts \\ []) do
    %{port: %{handle: port}, work: work} = :sys.get_state(server)
    {_barrier, {:parse, ^buffer, _generation, version, _sequence}} = InFlight.head(work.in_flight)
    id = Manager.buffer_id(buffer, server)
    send(server, {port, {:data, <<Opcodes.highlight_line_spans(), id::32, version::32, 0::32>>}})
    send(server, {port, {:data, <<Opcodes.parse_complete(), id::32, version::32>>}})
    if Keyword.get(opts, :answer_barrier, true), do: answer_barrier(server)
    assert_receive {:syntax_delivered, ^buffer, {:result, _parse, :parse_complete}}
  end

  # Plays a parser that stopped the head unit, a parse of `buffer`, for running past its budget.
  defp exceed_parse_budget(server, buffer) do
    %{port: %{handle: port}, work: work} = :sys.get_state(server)
    {_barrier, {:parse, ^buffer, _generation, version, _sequence}} = InFlight.head(work.in_flight)
    id = Manager.buffer_id(buffer, server)
    send(server, {port, {:data, <<Opcodes.budget_exceeded(), 0, id::32, version::32>>}})
    :sys.get_state(server)
  end

  # Plays a parser that stopped the head unit, a request, for running past its budget.
  defp exceed_request_budget(server) do
    %{port: %{handle: port}, work: work} = :sys.get_state(server)
    {_barrier, {:request, buffer, _generation, _sequence}} = InFlight.head(work.in_flight)
    [request_id] = Map.keys(work.requests.in_flight)
    id = Manager.buffer_id(buffer, server)
    send(server, {port, {:data, <<Opcodes.budget_exceeded(), 1, id::32, request_id::32>>}})
    :sys.get_state(server)
  end

  defp answer_indent(server, level) do
    %{port: %{handle: port}, work: work} = :sys.get_state(server)
    [request_id] = Map.keys(work.requests.in_flight)
    send(server, {port, {:data, <<Opcodes.indent_result(), request_id::32, 0::32, level::32>>}})
    :sys.get_state(server)
  end

  defp grammar_loaded(server, success?, name) do
    %{port: %{handle: port}} = :sys.get_state(server)
    flag = if success?, do: 1, else: 0

    send(
      server,
      {port, {:data, <<Opcodes.grammar_loaded(), flag, byte_size(name)::16, name::binary>>}}
    )

    :sys.get_state(server)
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
    assert_receive {:minga_highlight, {:parser_restarted, 0, _buffers}}
  end

  # The manager tells the buffer it has no syntax, for the buffer's registration generation.
  defp assert_unhighlighted(buffer) do
    assert_receive {:syntax_delivered, ^buffer, {:unavailable, generation}}
    assert is_reference(generation)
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

  defp backoff(server), do: :sys.get_state(server).port.backoff_ms

  defp syntax_off?(server, buffer) do
    {:ok, registration} =
      Minga.Parser.BufferRegistry.fetch(:sys.get_state(server).work.buffers, buffer)

    BufferRegistration.syntax_off?(registration)
  end

  # Waits for the manager to write a snippet highlight, then lets the caller go.
  defp snippet_written(server, source) do
    snippet =
      Task.async(fn ->
        Manager.highlight_source("json", source, server: server, timeout: 10_000)
      end)

    wait_for_head(server, &match?({:snippet, _key}, &1))
    snippet
  end

  # A log_message event frame, 60 KB long, which the manager forwards when cat echoes it back.
  defp log_frame(n) do
    text = String.pad_trailing("burst #{n} ", 60_000, "x")
    <<Opcodes.log_message(), 1, byte_size(text)::16, text::binary>>
  end
end
