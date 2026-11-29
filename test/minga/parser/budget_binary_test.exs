defmodule Minga.Parser.BudgetBinaryTest do
  @moduledoc """
  Time budgets end to end against the real `minga-parser` binary (#4476).

  The bad buffer holds 500,000 unclosed JSON arrays, the fault corpus input whose highlight query ran for minutes. With a small parse budget the parser stops that work and answers `budget_exceeded`, and the same process goes on to parse the other buffer.
  """

  # async: false: every test spawns the real minga-parser OS process through Port.open/2.
  use ExUnit.Case, async: false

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
    %{events: events}
  end

  test "a buffer over its parse budget loses its highlighting alone, with no restart, until an edit fixes it",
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
    assert_receive {:minga_highlight, {:syntax_unavailable, ^bad, _generation}}

    # The good buffer is parsed next, from its edit, by the same process: nothing restarted.
    assert_highlighted(good)
    assert %{port: %{os_pid: ^os_pid}} = :sys.get_state(server)
    refute_received {:minga_highlight, :parser_crashed}
    refute_received {:minga_highlight, :parser_restarted}
    assert :sys.get_state(server).port.restart_timestamps == []
    assert quarantined?(server, bad)

    # Editing the file down to something small parses it again, with no command.
    :ok = Minga.Buffer.apply_edit(bad, 0, 0, 0, byte_size(@deep_json), "[1, 2]\n")
    assert_highlighted(bad)
    refute quarantined?(server, bad)
    assert %{port: %{os_pid: ^os_pid}} = :sys.get_state(server)
  end

  test "requests and snippets over their budgets are answered at once, and the parser keeps going",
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

    # Each request walks the whole file, far past a 1 ms budget, and is answered nil; the third in a row refuses them.
    for _slow <- 1..BufferRegistration.max_slow_requests() do
      assert Manager.request_textobject_target(big, 0, 0, :function, :next, 1, server) == nil
    end

    assert_receive {:minga_event, :log_message, %Events.LogMessageEvent{text: text}}, 30_000
    assert text =~ "on #{BufferRegistration.max_slow_requests()} requests in a row for big.ex"

    snippet = String.duplicate(@healthy_json, 20_000)

    assert Manager.highlight_source("json", snippet, server: server, timeout: 30_000) ==
             :unavailable

    assert Manager.highlight_source("json", snippet, server: server, timeout: 30_000) ==
             :unavailable

    # The parser that stopped all of that is the one that parses the next edit.
    :ok = Minga.Buffer.apply_edit(big, 0, 0, 0, 0, "# edited\n")
    assert_highlighted(big)
    assert %{port: %{os_pid: ^os_pid}} = :sys.get_state(server)
    refute_received {:minga_highlight, :parser_crashed}
    refute quarantined?(server, big)
  end

  defp big_elixir(definitions) do
    body = for i <- 1..definitions, do: "  def f#{i}(x) do\n    x + #{i}\n  end\n\n"
    IO.iodata_to_binary(["defmodule Big do\n", body, "end\n"])
  end

  defp start_manager(events, opts) do
    name = Module.concat(__MODULE__, "Server#{System.unique_integer([:positive])}")

    start_supervised!(
      {Manager,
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

  # Highlight records for the buffer, then the parse_complete that says the parse delivered all of its results.
  defp assert_highlighted(buffer) do
    assert_receive {:minga_highlight,
                    {:buffer_event, ^buffer, correlation, {:highlight_line_spans, lines}}},
                   30_000

    assert lines |> Tuple.to_list() |> Enum.any?(&(&1 != <<>>))

    assert_receive {:minga_highlight, {:buffer_event, ^buffer, ^correlation, :parse_complete}},
                   30_000
  end

  defp quarantined?(server, buffer) do
    {:ok, registration} = BufferRegistry.fetch(:sys.get_state(server).work.buffers, buffer)
    BufferRegistration.quarantined?(registration)
  end
end
