defmodule Minga.Parser.BudgetBinaryTest do
  @moduledoc """
  Time budgets end to end against the real `minga-parser` binary (#4476).

  The bad buffer holds 500,000 unclosed JSON arrays, the fault corpus input whose highlight query ran for minutes. With a small parse budget the parser stops that work and answers `budget_exceeded`, and the same process goes on to parse the other buffer.
  """

  # async: false: every test spawns the real minga-parser OS process through Port.open/2.
  use ExUnit.Case, async: false

  alias Minga.Buffer.Syntax
  alias Minga.Events
  alias Minga.Parser.BufferConfig
  alias Minga.Parser.BufferRegistration
  alias Minga.Parser.BufferRegistry
  alias Minga.Parser.Manager

  @moduletag :parser_binary
  @moduletag timeout: 120_000

  @parser_path Path.join(:code.priv_dir(:minga), "minga-parser")
  @deep_json String.duplicate("[", 500_000)
  @healthy_json ~s({"a": [1, 2, {"b": null}], "c": "text"}\n)
  @budget_ms 300

  setup_all do
    unless File.exists?(@parser_path) do
      flunk("Parser binary not found at #{@parser_path}. Run: mix native.build.support")
    end

    :ok
  end

  setup do
    events = :"budget_binary_events_#{System.unique_integer([:positive])}"
    start_supervised!({Events, name: events})
    :ok = Events.subscribe(:log_message, events)
    :ok = Events.subscribe(:buffer_syntax_changed, events)
    %{events: events}
  end

  test "a buffer over its parse budget loses its colors alone, with no restart, and an edit does not retry it",
       %{events: events} do
    server = start_manager(events, parse_budget_ms: @budget_ms)
    %{port: %{os_pid: os_pid}} = :sys.get_state(server)
    json = %BufferConfig{language: "json"}

    good = start_buffer(events, @healthy_json)
    _ = Manager.register_buffer(good, json, server: server, label: "good.json")
    assert_highlighted(good)

    # The bad buffer is admitted first; the good buffer's edit waits behind it.
    bad = start_buffer(events, @deep_json)
    _ = Manager.register_buffer(bad, json, server: server, label: "deep.json")
    :ok = Minga.Buffer.apply_edit(good, 0, 0, 0, 0, " ")

    assert_receive {:minga_event, :log_message, %Events.LogMessageEvent{text: text}}, 30_000
    assert text =~ "Parser took longer than 0.3 seconds to parse deep.json and stopped"
    withdrawn = await_settled(bad)
    refute Syntax.has_records?(withdrawn)

    # The good buffer is parsed next, from its edit, by the same process: nothing restarted.
    assert_highlighted(good)
    assert %{port: %{os_pid: ^os_pid}} = :sys.get_state(server)
    refute_received {:minga_highlight, {:parser_crashed, _index, _buffers}}
    refute_received {:minga_highlight, {:parser_restarted, _index, _buffers}}
    assert syntax_off?(server, bad)

    # An edit does not hold the parser for another full budget: the buffer is not parsed again.
    flush_syntax(bad)
    written_before = units_written(server)
    :ok = Events.subscribe(:buffer_changed, events)
    :ok = Minga.Buffer.apply_edit(bad, 0, 0, 0, byte_size(@deep_json), "[1, 2]\n")

    # Wait for the broadcast to reach all subscribers, then drain any snapshot round trip through the parser.
    assert_receive {:minga_event, :buffer_changed, %Events.BufferChangedEvent{buffer: ^bad}}
    _ = Minga.Buffer.syntax(bad)
    _ = :sys.get_state(server)
    _ = Minga.Buffer.syntax(bad)
    assert units_written(server) == written_before
    assert syntax_off?(server, bad)

    refute_received {:minga_event, :buffer_syntax_changed,
                     %Events.BufferSyntaxEvent{buffer: ^bad}}

    # Registering it again, as reopening it or :reload-highlights does, parses the edited text.
    _ = Manager.register_buffer(bad, json, server: server, label: "deep.json")
    assert_highlighted(bad)
    refute syntax_off?(server, bad)
    assert %{port: %{os_pid: ^os_pid}} = :sys.get_state(server)
  end

  test "requests and snippets over their budgets are answered at once, never refused, and the parser keeps going",
       %{events: events} do
    server = start_manager(events, request_budget_ms: 1, snippet_budget_ms: 1)
    %{port: %{os_pid: os_pid}} = :sys.get_state(server)

    big = start_buffer(events, big_elixir(2_000))

    _ =
      Manager.register_buffer(big, %BufferConfig{language: "elixir"},
        server: server,
        label: "big.ex"
      )

    assert_highlighted(big)

    # Each request walks the whole file, far past a 1 ms budget, and is answered nil. Every one reaches the parser.
    written_before = units_written(server)

    for _slow <- 1..5 do
      assert Manager.request_textobject_target(big, 0, 0, :function, :next, 1, server) == nil
    end

    assert units_written(server) == written_before + 5
    refute_received {:minga_event, :log_message, _}

    snippet = String.duplicate(@healthy_json, 20_000)

    assert Manager.highlight_source("json", snippet, server: server, timeout: 30_000) ==
             :unavailable

    assert Manager.highlight_source("json", snippet, server: server, timeout: 30_000) ==
             :unavailable

    # The parser that stopped all of that is the one that parses the next edit.
    :ok = Minga.Buffer.apply_edit(big, 0, 0, 0, 0, "# edited\n")
    assert_highlighted(big)
    assert %{port: %{os_pid: ^os_pid}} = :sys.get_state(server)
    refute_received {:minga_highlight, {:parser_crashed, _index, _buffers}}
    refute syntax_off?(server, big)
  end

  defp big_elixir(definitions) do
    body = for i <- 1..definitions, do: "  def f#{i}(x) do\n    x + #{i}\n  end\n\n"
    IO.iodata_to_binary(["defmodule Big do\n", body, "end\n"])
  end

  defp start_manager(events, opts) do
    name = Module.concat(__MODULE__, "Server#{System.unique_integer([:positive])}")

    start_supervised!(
      {Minga.Parser.Worker,
       [
         name: name,
         parser_path: @parser_path,
         events_registry: events,
         os_process: {Minga.Parser.OsProcess.System, nil}
       ] ++ opts},
      id: name
    )

    :ok = Manager.subscribe(name)
    name
  end

  defp start_buffer(events, content) do
    start_supervised!(
      {Minga.Buffer, content: content, filetype: :text, events_registry: events},
      id: {:buffer, make_ref()}
    )
  end

  # The buffer's syntax settled on a parse that delivered all of its results, with highlight records.
  defp assert_highlighted(buffer) do
    syntax = await_settled(buffer)
    assert Syntax.has_records?(syntax)
  end

  defp await_settled(buffer) do
    assert_receive {:minga_event, :buffer_syntax_changed,
                    %Events.BufferSyntaxEvent{buffer: ^buffer, syntax: syntax}},
                   30_000

    if Syntax.parse_settled?(syntax), do: syntax, else: await_settled(buffer)
  end

  # Every publication the buffer has made so far; the call returns after the buffer sent them.
  defp flush_syntax(buffer) do
    _ = Minga.Buffer.syntax(buffer)

    receive do
      {:minga_event, :buffer_syntax_changed, %Events.BufferSyntaxEvent{buffer: ^buffer}} ->
        flush_syntax(buffer)
    after
      0 -> :ok
    end
  end

  # Every unit of work written to the parser takes the next barrier ID.
  defp units_written(server),
    do: Minga.Parser.InFlight.next_id(:sys.get_state(server).work.in_flight)

  defp syntax_off?(server, buffer) do
    {:ok, registration} = BufferRegistry.fetch(:sys.get_state(server).work.buffers, buffer)
    BufferRegistration.syntax_off?(registration)
  end
end
