defmodule Minga.Parser.SyntaxOffBinaryTest do
  @moduledoc """
  Syntax off end to end against the real `minga-parser` binary (#4476, #4553).

  The buffer at fault uses a TOML grammar built with a hostile external scanner (`hostile_scanner.c`), loaded the way a user-installed grammar is. Its scanner aborts the parser, or never returns, on text that contains `!`, so one buffer's content kills the process while another buffer is waiting to be parsed.
  """

  # async: false: every test spawns the real minga-parser, compiles grammars with cc, and kills processes by pid.
  use ExUnit.Case, async: false

  alias Minga.Buffer.Syntax
  alias Minga.Events
  alias Minga.Parser.BufferConfig
  alias Minga.Parser.BufferRegistration
  alias Minga.Parser.BufferRegistry
  alias Minga.Parser.InFlight
  alias Minga.Parser.Manager

  @moduletag :parser_binary
  @moduletag :c_compiler
  @moduletag timeout: 120_000

  @parser_path Path.join(:code.priv_dir(:minga), "minga-parser")
  @fatal_toml "a = 1\n!\n"
  @healthy_json ~s({"a": [1, 2, {"b": null}], "c": "text"}\n)
  @healthy_toml "b = 2\n"

  setup_all do
    unless File.exists?(@parser_path) do
      flunk("Parser binary not found at #{@parser_path}. Run: mix native.build.support")
    end

    dir = Path.join(System.tmp_dir!(), "minga-syntax-off-#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)
    on_exit(fn -> File.rm_rf!(dir) end)
    marker = Path.join(dir, "scanner-entered")

    %{
      aborts: build_hostile_toml(dir, "tomlabort", []),
      hangs: build_hostile_toml(dir, "tomlhang", [~s(-DHOSTILE_HANG_MARKER="#{marker}")]),
      hang_marker: marker
    }
  end

  setup do
    events = :"syntax_off_binary_events_#{System.unique_integer([:positive])}"
    start_supervised!({Events, name: events})
    :ok = Events.subscribe(:log_message, events)
    :ok = Events.subscribe(:buffer_syntax_changed, events)
    %{events: events}
  end

  test "a buffer whose text kills the parser loses its colors alone, after exactly one restart",
       %{aborts: library, events: events} do
    server = start_manager(events)
    load_grammar(server, "tomlabort", library)
    {:ok, toml_query} = Minga.Language.Grammar.read_query("toml")

    bad = start_buffer(events, @fatal_toml)
    good_json = start_buffer(events, @healthy_json)
    good_toml = start_buffer(events, @healthy_toml)
    hostile = %BufferConfig{language: "tomlabort", highlight_query: toml_query}

    # The bad buffer is admitted first; both healthy buffers wait behind its fatal parse.
    _ = Manager.register_buffer(bad, hostile, server: server, label: "bad.toml")
    _ = Manager.register_buffer(good_json, %BufferConfig{language: "json"}, server: server)
    _ = Manager.register_buffer(good_toml, hostile, server: server, label: "good.toml")

    assert_receive {:minga_highlight, {:parser_crashed, 0, _buffers}}
    assert_receive {:minga_event, :log_message, %Events.LogMessageEvent{text: text}}
    assert text =~ "Parser crashed while parsing bad.toml"
    assert text =~ "until it is reopened or :reload-highlights runs"
    assert_receive {:minga_highlight, {:parser_restarted, 0, _buffers}}

    await_withdrawn(bad)

    # The restarted parser was sent the grammar load again, so the healthy buffer on that grammar highlights too.
    for good <- [good_json, good_toml], do: await_records(good)

    assert syntax_off?(server, bad)
    refute Syntax.has_records?(Minga.Buffer.syntax(bad))

    # An edit that keeps the fatal text is not parsed, so the parser does not die on it again.
    flush_syntax(bad)
    :ok = Minga.Buffer.apply_edit(bad, 0, 0, 0, 0, "# still bad\n")

    # Process the bad edit before round-tripping a fresh edit through the same parser.
    :sys.get_state(bad)
    :ok = Minga.Buffer.apply_edit(good_json, 0, 0, 0, 0, " ")
    {_buffer_version, sequence} = Minga.Buffer.sync_revision(good_json)

    assert {_generation, _version, ^sequence} =
             Syntax.parse(await_records(good_json, sequence - 1))

    refute_received {:minga_highlight, {:parser_crashed, _index, _buffers}}

    refute_received {:minga_event, :buffer_syntax_changed,
                     %Events.BufferSyntaxEvent{buffer: ^bad}}

    refute_received {:minga_event, :log_message, _}
    assert syntax_off?(server, bad)

    # With the '!' removed, registering the buffer again, as reopening it or :reload-highlights does, colors it.
    :ok = Minga.Buffer.apply_edit(bad, 2, 0, 3, 0, "")
    _ = Manager.register_buffer(bad, hostile, server: server, label: "bad.toml")

    assert {_generation, version, _sequence} = Syntax.parse(await_records(bad))
    assert version > 0
    refute syntax_off?(server, bad)
    refute_received {:minga_highlight, {:parser_crashed, _index, _buffers}}
  end

  test "a scanner that never returns has its OS process killed, the bad buffer loses its colors, and the others are colored again",
       %{hangs: library, hang_marker: marker, events: events} do
    server = start_manager(events)
    load_grammar(server, "tomlhang", library)
    %{port: %{handle: port, os_pid: os_pid}} = :sys.get_state(server)
    port_ref = :erlang.monitor(:port, port)

    bad = start_buffer(events, @fatal_toml)
    good = start_buffer(events, @healthy_json)

    _ =
      Manager.register_buffer(bad, %BufferConfig{language: "tomlhang"},
        server: server,
        label: "hang.toml"
      )

    _ = Manager.register_buffer(good, %BufferConfig{language: "json"}, server: server)

    barrier = await_stalled_parse(server, bad, marker)
    send(server, {:parser_stalled, barrier})

    assert_receive {:DOWN, ^port_ref, :port, ^port, _reason}
    assert_receive {:minga_event, :log_message, %Events.LogMessageEvent{text: text}}
    assert text =~ "Parser stopped answering while parsing hang.toml"
    assert_gone(os_pid)

    assert_receive {:minga_highlight, {:parser_restarted, 0, _buffers}}
    await_withdrawn(bad)

    await_records(good)
    assert syntax_off?(server, bad)
    assert %{port: %{os_pid: new_os_pid}} = :sys.get_state(server)
    refute new_os_pid == os_pid
    assert Manager.available?(server)
  end

  defp start_manager(events, opts \\ []) do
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

  defp load_grammar(server, name, library) do
    :ok = Manager.load_grammar(name, library, server)
    assert_receive {:minga_highlight, {:grammar_loaded, true, ^name}}
  end

  defp start_buffer(events, content) do
    start_supervised!(
      {Minga.Buffer, content: content, filetype: :text, events_registry: events},
      id: {:buffer, make_ref()}
    )
  end

  # The buffer's next publication with highlight records.
  defp await_records(buffer, after_sequence \\ -1) do
    assert_receive {:minga_event, :buffer_syntax_changed,
                    %Events.BufferSyntaxEvent{buffer: ^buffer, syntax: syntax}},
                   5_000

    if Syntax.has_records?(syntax) and elem(Syntax.parse(syntax), 2) > after_sequence,
      do: syntax,
      else: await_records(buffer, after_sequence)
  end

  # The buffer's publication of the syntax the parser turned off: settled, with no records.
  defp await_withdrawn(buffer) do
    assert_receive {:minga_event, :buffer_syntax_changed,
                    %Events.BufferSyntaxEvent{buffer: ^buffer, syntax: syntax}},
                   5_000

    unless Syntax.parse_settled?(syntax) and not Syntax.has_records?(syntax),
      do: await_withdrawn(buffer)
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

  defp syntax_off?(server, buffer) do
    {:ok, registration} = BufferRegistry.fetch(:sys.get_state(server).work.buffers, buffer)
    BufferRegistration.syntax_off?(registration)
  end

  defp await_stalled_parse(server, buffer, marker, attempts \\ 500)

  defp await_stalled_parse(_server, _buffer, _marker, 0),
    do: flunk("the hung parse never became the parser's active work")

  defp await_stalled_parse(server, buffer, marker, attempts) do
    in_flight = :sys.get_state(server).work.in_flight

    with {barrier, {:parse, ^buffer, _, _, _}} <- InFlight.head(in_flight),
         {^barrier, _timer} <- InFlight.watchdog(in_flight),
         {:ok, _stat} <- File.stat(marker) do
      barrier
    else
      _ ->
        receive do
        after
          10 -> await_stalled_parse(server, buffer, marker, attempts - 1)
        end
    end
  end

  # A killed process is a zombie until its parent reaps it, and `kill -0` still finds a zombie.
  # No event reports the reaping, so this waits a bounded time for the pid to disappear.
  defp assert_gone(os_pid, attempts \\ 100) do
    case System.cmd("kill", ["-0", Integer.to_string(os_pid)], stderr_to_stdout: true) do
      {_output, 0} when attempts > 0 ->
        receive do
        after
          50 -> assert_gone(os_pid, attempts - 1)
        end

      {_output, 0} ->
        flunk("parser process #{os_pid} is still running")

      {_output, _status} ->
        :ok
    end
  end

  defp build_hostile_toml(dir, name, flags) do
    toml = Path.expand("../../../zig/vendor/grammars/toml/src", __DIR__)

    scanner =
      Path.expand("../../support/fixtures/parser_fault_grammars/hostile_scanner.c", __DIR__)

    extension = if match?({:unix, :darwin}, :os.type()), do: "dylib", else: "so"
    output = Path.join(dir, "lib#{name}.#{extension}")

    renames =
      for function <- ~w(create destroy serialize deserialize scan),
          do: "-Dtree_sitter_toml_external_scanner_#{function}=#{name}_scanner_#{function}"

    args =
      [
        "-shared",
        "-fPIC",
        "-O1",
        "-o",
        output,
        "-I",
        toml,
        "-Dtree_sitter_toml=tree_sitter_#{name}"
      ] ++
        renames ++ flags ++ [Path.join(toml, "parser.c"), scanner]

    case System.cmd("cc", args, stderr_to_stdout: true) do
      {_, 0} -> output
      {log, status} -> flunk("cc failed to build #{name} (exit #{status}):\n#{log}")
    end
  end
end
