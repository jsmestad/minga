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
  alias MingaEditor.UI.Highlight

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

  describe "registering a buffer again" do
    # The editor installs an empty presentation on every registration (#4552), so every registration must be refilled.
    test "with the same configuration, it keeps its identity and is parsed again from a full snapshot",
         ctx do
      server = start_manager(ctx)
      a = register(server, "lib/a.ex")
      parse_round(server, a, 1)
      assert_received {:minga_highlight, {:buffer_event, ^a, first, {:highlight_line_spans, _}}}
      id = Manager.buffer_id(a, server)

      reply = Manager.register_buffer_correlated(a, @elixir, server: server, label: "lib/a.ex")

      assert Manager.buffer_id(a, server) == id
      assert %EventCorrelation{generation: generation, version: 0} = reply
      assert generation == first.generation
      parse_round(server, a, 1)
      assert_received {:minga_highlight, {:buffer_event, ^a, second, {:highlight_line_spans, _}}}
      assert second.version > first.version

      # A presentation correlated with the reply accepts the new parse's results.
      assert Highlight.new()
             |> Highlight.correlate(reply)
             |> Highlight.accepts_correlation?(second)
    end

    test "with another configuration, it gets a new generation and is parsed", ctx do
      server = start_manager(ctx)
      a = register(server, "lib/a.ex")
      parse_round(server, a, 1)
      assert_received {:minga_highlight, {:buffer_event, ^a, first, {:highlight_line_spans, _}}}

      reply =
        Manager.register_buffer_correlated(a, %BufferConfig{language: "json"}, server: server)

      assert reply.generation != first.generation
      {token, :full} = await_snapshot(a)
      send_snapshot(server, a, token, 1)
      # The old generation's tree is closed first; the parse follows it.
      answer_barrier(server)
      complete_parse(server, a)
      assert_received {:minga_highlight, {:buffer_event, ^a, second, {:highlight_line_spans, _}}}
      assert second.generation == reply.generation
    end

    test "while quarantined, it stays quarantined and is told again that it has no syntax", ctx do
      server = start_manager(ctx)
      a = register(server, "lib/a.ex")
      {token, _} = await_snapshot(a)
      send_snapshot(server, a, token, 1)
      die(server, 134)
      restart(server)
      assert_unhighlighted(a)

      reply = Manager.register_buffer_correlated(a, @elixir, server: server, label: "lib/a.ex")

      assert_receive {:minga_highlight, {:syntax_unavailable, ^a, generation}}
      assert generation == reply.generation
      assert quarantined?(server, a)
      :sys.get_state(server)
      refute_received {:snapshot_requested, ^a, _, _}

      # The fresh presentation settles on the signal instead of waiting for a parse that never comes.
      fresh = Highlight.new() |> Highlight.correlate(reply)
      refute Highlight.parse_settled?(fresh)
      assert {:ok, cleared} = Highlight.clear_syntax(fresh, generation)
      assert Highlight.parse_settled?(cleared)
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

      # The parser lives on, so the buffer is cleared and announced at once, not after a restart.
      assert_unhighlighted(a)
      assert_receive {:minga_event, :log_message, %Events.LogMessageEvent{text: text}}
      assert text =~ "parses of lib/a.ex in a row without finishing them"
      assert text =~ "until its next edit"
      refute_received {:minga_highlight, :parser_restarted}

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

      refute_received {:minga_highlight, {:syntax_unavailable, ^a, _generation}}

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

  describe "a parse that runs past its time budget" do
    test "quarantines that buffer without a restart, admits the next one, and is not charged",
         ctx do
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
      assert text =~ "until its next edit; other files keep theirs"

      # B is admitted at once, from the same parser process.
      {token, :full} = await_snapshot(b)
      answer_barrier(server)
      send_snapshot(server, b, token, 1)
      complete_parse(server, b)

      assert %{port: %{handle: ^port, os_pid: ^os_pid}} = :sys.get_state(server)
      refute_received {:minga_highlight, :parser_crashed}
      refute_received {:minga_highlight, :parser_restarted}
      refute_received {:parser_os_process_killed, _}
      assert restart_history(server) == []
      assert quarantined?(server, a)
      refute_received {:snapshot_requested, ^a, _, _}
    end

    test "the buffer is parsed again from a full snapshot on its next edit", ctx do
      server = start_manager(ctx)
      a = register(server, "lib/a.ex")
      {token, :full} = await_snapshot(a)
      send_snapshot(server, a, token, 1)
      exceed_parse_budget(server, a)
      answer_barrier(server)
      assert_unhighlighted(a)

      edit(server, a, 2)
      {token, :full} = await_snapshot(a)
      send_snapshot(server, a, token, 2)
      complete_parse(server, a)
      refute quarantined?(server, a)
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

    test "#{BufferRegistration.max_strikes()} in a row on consecutive edits hold the buffer until :parser-restart",
         ctx do
      server = start_manager(ctx)
      a = register(server, "lib/a.ex")
      strikes = BufferRegistration.max_strikes()

      for sequence <- 1..strikes do
        if sequence > 1, do: edit(server, a, sequence)
        {token, :full} = await_snapshot(a)
        send_snapshot(server, a, token, sequence)
        exceed_parse_budget(server, a)
        answer_barrier(server)
        assert_unhighlighted(a)
        assert_receive {:minga_event, :log_message, %Events.LogMessageEvent{text: text}}

        if sequence == strikes do
          assert text =~ "could not finish lib/a.ex #{strikes} times in a row"
          assert text =~ "longer than 2 seconds"

          # Reopening or restarting the parser does not help a file larger than the budget; raising it does.
          assert text =~ "config :minga, parser_budgets: [parse_budget_ms: 6000]"
          refute text =~ ":parser-restart"
        end
      end

      edit(server, a, 100)
      :sys.get_state(server)
      refute_received {:snapshot_requested, ^a, _, _}
      assert restart_history(server) == []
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
      server = start_manager(ctx, stall_timeout_ms: 100, parse_budget_ms: 1_000)
      a = register(server, "lib/a.ex")
      {token, :full} = await_snapshot(a)
      send_snapshot(server, a, token, 1)

      # Past the plain stall timeout, still inside the parse's budget.
      refute_receive {:parser_os_process_killed, _}, 400
      complete_parse(server, a)
      refute quarantined?(server, a)
      assert restart_history(server) == []
    end

    test "a budget_exceeded followed by its barrier costs one strike, and nothing is killed",
         ctx do
      server = start_manager(ctx, stall_timeout_ms: 300, parse_budget_ms: 20_000)
      a = register(server, "lib/a.ex")
      {token, :full} = await_snapshot(a)
      send_snapshot(server, a, token, 1)

      exceed_parse_budget(server, a)
      assert strikes(server, a) == 1
      answer_barrier(server)

      refute_receive {:parser_os_process_killed, _}, 600
      assert strikes(server, a) == 1
      assert restart_history(server) == []
    end

    test "a parser that stops answering after a budget_exceeded is restarted without a second strike",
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
      assert strikes(server, a) == 1
      assert quarantined?(server, a)
      assert restart_history(server) == []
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

      refute quarantined?(server, a)
      complete_parse(server, a)
      refute_received {:minga_event, :log_message, _}
    end
  end

  describe "a request that runs past its time budget" do
    test "is answered nil at once, and #{BufferRegistration.max_slow_requests()} in a row refuse the buffer's requests",
         ctx do
      server = start_manager(ctx)
      a = register(server, "lib/a.ex")
      parse_round(server, a, 1)
      max = BufferRegistration.max_slow_requests()

      for slow <- 1..max do
        request = Task.async(fn -> Manager.request_indent(a, 0, server, 60_000) end)
        fenced_request_written(server, a, 1)
        exceed_request_budget(server)
        assert Task.await(request, 1_000) == nil
        answer_barrier(server)

        if slow < max, do: refute_received({:minga_event, :log_message, _})
      end

      assert_receive {:minga_event, :log_message, %Events.LogMessageEvent{text: text}}
      assert text =~ "on #{max} requests in a row for lib/a.ex"
      assert text =~ "Its highlighting is kept"
      assert text =~ "config :minga, parser_budgets: [request_budget_ms: 2000]"
      refute_received {:minga_highlight, {:syntax_unavailable, ^a, _}}

      # Refused requests do not reach the parser, and the buffer is still parsed.
      assert Manager.request_indent(a, 0, server) == nil
      refute_received {:snapshot_requested, ^a, _, _}
      refute quarantined?(server, a)
      assert restart_history(server) == []

      edit(server, a, 2)
      parse_round(server, a, 2)
    end

    test "a request the parser answers in between clears the count", ctx do
      server = start_manager(ctx)
      a = register(server, "lib/a.ex")
      parse_round(server, a, 1)
      max = BufferRegistration.max_slow_requests()

      outcomes = List.duplicate(:slow, max - 1) ++ [:answered] ++ List.duplicate(:slow, max - 1)

      for outcome <- outcomes do
        request = Task.async(fn -> Manager.request_indent(a, 0, server, 60_000) end)
        fenced_request_written(server, a, 1)

        case outcome do
          :slow ->
            exceed_request_budget(server)
            assert Task.await(request, 1_000) == nil

          :answered ->
            answer_indent(server, 2)
            assert Task.await(request, 1_000) == 2
        end

        answer_barrier(server)
      end

      refute_received {:minga_event, :log_message, _}
      request = Task.async(fn -> Manager.request_indent(a, 0, server, 60_000) end)
      fenced_request_written(server, a, 1)
      Task.shutdown(request, :brutal_kill)
    end
  end

  describe "a snippet highlight that runs past its time budget" do
    test "answers :unavailable, is not charged, and is not highlighted again", ctx do
      server = start_manager(ctx)
      source = "[[[[[[[[[[[[[[[[[[[["

      snippet =
        Task.async(fn ->
          Manager.highlight_source("json", source, server: server, timeout: 10_000)
        end)

      wait_for_head(server, &match?({:snippet, _key}, &1))
      %{port: %{handle: port}, snippets: snippets} = :sys.get_state(server)
      [buffer_id] = Map.keys(snippets.pending)
      send(server, {port, {:data, <<Opcodes.budget_exceeded(), 0, buffer_id::32, 1::32>>}})

      assert Task.await(snippet, 1_000) == :unavailable
      answer_barrier(server)
      assert restart_history(server) == []
      refute_received {:minga_highlight, :parser_restarted}

      assert Manager.highlight_source("json", source, server: server, timeout: 10_000) ==
               :unavailable
    end

    test "is remembered even when its caller stopped waiting", ctx do
      server = start_manager(ctx)
      source = "[[[[[[[[[[[[[[[[[[[[["

      assert Manager.highlight_source("json", source, server: server, timeout: 1) == :timeout
      %{port: %{handle: port}, snippets: snippets} = :sys.get_state(server)
      buffer_id = snippets.next_buffer_id - 1
      wait_for_head(server, &match?({:snippet, _key}, &1))
      send(server, {port, {:data, <<Opcodes.budget_exceeded(), 0, buffer_id::32, 1::32>>}})
      :sys.get_state(server)

      assert Manager.highlight_source("json", source, server: server, timeout: 10_000) ==
               :unavailable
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

  # Answers the admitted parse the way the parser does: its line spans, its parse_complete, then its barrier.
  defp complete_parse(server, buffer, opts \\ []) do
    %{port: %{handle: port}, work: work} = :sys.get_state(server)
    {_barrier, {:parse, ^buffer, _generation, version, _sequence}} = InFlight.head(work.in_flight)
    id = Manager.buffer_id(buffer, server)
    send(server, {port, {:data, <<Opcodes.highlight_line_spans(), id::32, version::32, 0::32>>}})
    send(server, {port, {:data, <<Opcodes.parse_complete(), id::32, version::32>>}})
    if Keyword.get(opts, :answer_barrier, true), do: answer_barrier(server)
    assert_receive {:minga_highlight, {:buffer_event, ^buffer, _correlation, :parse_complete}}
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
    assert_receive {:minga_highlight, :parser_restarted}
  end

  # The manager tells the editor the buffer has no syntax, for the buffer's registration generation.
  defp assert_unhighlighted(buffer) do
    assert_receive {:minga_highlight, {:syntax_unavailable, ^buffer, generation}}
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

  defp strikes(server, buffer) do
    {:ok, registration} =
      Minga.Parser.BufferRegistry.fetch(:sys.get_state(server).work.buffers, buffer)

    registration.strikes
  end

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
