defmodule Minga.Parser.ManagerTest do
  # Opens native parser and cat Ports; keep these tests serialized with other OS-process tests.
  use ExUnit.Case, async: false

  @moduletag :heavy
  @moduletag timeout: 20_000

  alias Minga.Buffer.SyncSnapshot
  alias Minga.Buffer.Syntax
  alias Minga.Events.BufferSyntaxEvent
  alias Minga.Language.Highlight.InjectionRange
  alias Minga.Language.Highlight.LineSpans
  alias Minga.Parser.BufferConfig
  alias Minga.Parser.EventCorrelation
  alias Minga.Parser.Manager
  alias Minga.Parser.PortLifecycle
  alias Minga.Parser.PortState
  alias Minga.Parser.Protocol
  alias Minga.Protocol.Opcodes

  describe "request_document_symbols/2" do
    test "returns no symbols without waiting when the parser port is unavailable" do
      server = start_parser_manager(parser_path: "/missing/minga-parser")

      buffer = start_supervised!({Minga.Buffer, content: "", filetype: :elixir})
      assert Manager.request_document_symbols(buffer, server) == []
    end

    test "answers the definitions of the built-in tags query, and the edited ones right after an edit" do
      server = start_parser_manager()

      buffer =
        setup_buffer_ready(
          server,
          "elixir",
          "defmodule Foo do\n  def foo do\n    :ok\n  end\nend\n"
        )

      symbols = kinds_and_names(Manager.request_document_symbols(buffer, server))
      assert {:module, "Foo"} in symbols
      assert {:function, "foo"} in symbols

      :ok = Minga.Buffer.apply_edit(buffer, 1, 6, 1, 8, "bar")

      edited = kinds_and_names(Manager.request_document_symbols(buffer, server))
      assert {:function, "bar"} in edited
      refute {:function, "foo"} in edited
    end
  end

  describe "request_textobject_target/7" do
    @targets "defmodule Foo do\n  def a, do: 1\n\n  def b, do: 2\n\n  def c, do: 3\nend\n"

    test "returns nil without waiting when the parser port is unavailable" do
      server = start_parser_manager(parser_path: "/missing/minga-parser")

      buffer = start_supervised!({Minga.Buffer, content: "", filetype: :elixir})
      assert Manager.request_textobject_target(buffer, 0, 0, :function, :next, 1, server) == nil
    end

    test "returns the counted next or previous target and nil past the last one" do
      server = start_parser_manager()
      buffer = setup_buffer_ready(server, "elixir", @targets)

      assert Manager.request_textobject_target(buffer, 0, 0, :function, :next, 1, server) ==
               {1, 2}

      assert Manager.request_textobject_target(buffer, 0, 0, :function, :next, 2, server) ==
               {3, 2}

      assert Manager.request_textobject_target(buffer, 5, 2, :function, :next, 1, server) == nil

      assert Manager.request_textobject_target(buffer, 5, 2, :function, :prev, 1, server) ==
               {3, 2}

      assert Manager.request_textobject_target(buffer, 3, 2, :class, :prev, 1, server) == {0, 0}
    end

    test "a request made right after an edit answers from the edited tree" do
      server = start_parser_manager()
      buffer = setup_buffer_ready(server, "elixir", @targets)

      # The new definition sits between `a` and `b`; only a tree that has the edit names it.
      :ok = Minga.Buffer.apply_edit(buffer, 2, 0, 2, 0, "  def new, do: 0")

      assert Manager.request_textobject_target(buffer, 1, 2, :function, :next, 1, server) ==
               {2, 2}
    end
  end

  # The buffer takes a parse's highlights, and subscribers its fold ranges; parse_complete is the last message of every
  # parse, so the editor has the parse's fold ranges and conceals when it learns the parse is done (#4314).
  describe "parse completion" do
    test "a full parse gives the buffer its line spans and subscribers its fold ranges, and parse_complete comes last" do
      server = start_parser_manager()
      :ok = Manager.subscribe(server)
      buffer = setup_buffer(server, "defmodule Foo do\n  def bar do\n    :ok\n  end\nend\n")

      kinds = parse_results(buffer)
      assert :fold_ranges in kinds
      refute :highlight_line_spans in kinds
      refute :highlight_names in kinds

      # One highlight result per parse (#4475), which the buffer publishes as it takes it.
      syntax = await_syntax(buffer, &Syntax.parse_settled?/1)
      assert syntax.result == 1
      assert Syntax.has_records?(syntax)
    end

    test "an edit's parse ends with parse_complete after its fold ranges" do
      server = start_parser_manager()
      :ok = Manager.subscribe(server)
      buffer = setup_buffer(server, "defmodule Foo do\n  def foo do\n    :ok\n  end\nend\n")
      _first = parse_results(buffer)

      :ok = Minga.Buffer.apply_edit(buffer, 1, 6, 1, 8, "bar")

      kinds = parse_results(buffer)
      assert :fold_ranges in kinds
    end

    test "a parse's line spans reach the buffer with the parse's correlation, one per line of its text" do
      server = start_parser_manager()
      content = "defmodule Foo do\n  @doc \"\"\"\n  Docs\n  \"\"\"\n  def bar, do: :ok\nend\n"
      buffer = setup_buffer(server, content)

      syntax = await_lines(buffer)
      assert {_generation, 1, _sequence} = Syntax.parse(syntax)
      lines = LineSpans.lines(Syntax.line_store(syntax))
      assert tuple_size(lines) == 7
      assert {:ok, spans} = Minga.Language.Highlight.LineSpans.expand(lines, content)
      assert Enum.any?(spans, &(&1.start_byte == 0 and &1.end_byte == byte_size("defmodule")))
    end
  end

  describe "request_indent/3" do
    test "returns nil without waiting when the parser port is unavailable" do
      server = start_parser_manager(parser_path: "/missing/minga-parser")

      buffer = start_supervised!({Minga.Buffer, content: "", filetype: :elixir})
      assert Manager.request_indent(buffer, 0, server) == nil
    end

    test "returns tree-sitter indent levels from the parser" do
      server = start_parser_manager()
      content = "def foo do\nif bar do\nbaz\nend\nend"
      buffer = setup_buffer_ready(server, "elixir", content)

      assert Manager.request_indent(buffer, 2, server) == 2
      assert Manager.request_indent(buffer, 3, server) == 1
    end

    test "returns first-enter indentation after the newline is present in a complete block" do
      server = start_parser_manager()
      content = "def foo do\n\nend"
      buffer = setup_buffer_ready(server, "elixir", content)

      assert Manager.request_indent(buffer, 1, server) == 1
    end
  end

  describe "sequence-fenced requests" do
    test "an immediate query observes the buffer edit that completed before the call" do
      server = start_parser_manager()
      buffer = setup_buffer_ready(server, "elixir", "def foo do\nvalue\nend\n")

      :ok = Minga.Buffer.apply_edit(buffer, 1, 0, 1, 0, "if true do\n")

      assert Manager.request_indent(buffer, 2, server) == 2
    end
  end

  describe "request_structural_nav/5" do
    test "returns nil without waiting when the parser port is unavailable" do
      server = start_parser_manager(parser_path: "/missing/minga-parser")

      buffer = start_supervised!({Minga.Buffer, content: "", filetype: :elixir})
      assert Manager.request_structural_nav(buffer, 0, 0, 0, server) == nil
    end

    test "returns target node ranges and type names from the parser" do
      server = start_parser_manager()
      content = "function add(a, b) {\n  return a + b;\n}\n"
      buffer = setup_buffer_ready(server, "javascript", content)

      parent = Manager.request_structural_nav(buffer, 0, 20, 0, server)
      first_child = Manager.request_structural_nav(buffer, 0, 0, 1, server)
      next_sibling = Manager.request_structural_nav(buffer, 0, 13, 2, server)
      prev_sibling = Manager.request_structural_nav(buffer, 0, 16, 3, server)

      assert parent.start_row == 0
      assert parent.start_col == 0
      assert parent.type_name == "function_declaration"
      assert first_child.start_col == 9
      assert first_child.type_name == "identifier"
      assert next_sibling.start_col == 16
      assert next_sibling.type_name == "identifier"
      assert prev_sibling.start_col == 13
      assert prev_sibling.type_name == "identifier"
    end
  end

  describe "editor buffer recovery" do
    test "only one buffer is admitted while waiting for a snapshot or parse completion" do
      # cat accepts writes without completing a parse, so the test advances each phase.
      server = start_parser_manager(parser_path: System.find_executable("cat"))
      :ok = Manager.subscribe(server)
      first = start_snapshot_provider()
      second = self()
      config = %BufferConfig{language: "elixir"}

      %EventCorrelation{generation: generation} =
        Manager.register_buffer_correlated(first, config, server: server)

      first_id = Manager.buffer_id(first, server)
      assert_receive {:snapshot_requested, ^first, :full, manager, first_token}, 2_000

      second_id = Manager.register_buffer(second, config, server: server)
      refute_received {:request_sync_snapshot, _, ^manager, _}

      send_snapshot(manager, first, first_token, "defmodule First do\nend\n")
      %{port: %{handle: port}, work: %{scheduler: scheduler}} = :sys.get_state(server)
      assert scheduler.active == first
      refute_received {:request_sync_snapshot, _, ^manager, _}

      send_parse_line_spans(manager, port, first_id, 1)

      # The line spans reach the buffer while the parse is still in flight; only parse_complete admits the next buffer.
      assert_receive {:syntax_delivered, ^first,
                      {:result, {^generation, 1, _sequence}, {:line_spans, {}}}},
                     2_000

      :sys.get_state(server)
      refute_received {:request_sync_snapshot, _, ^manager, _}

      send_parse_complete(manager, port, first_id, 1)

      # Both messages come from Manager to this test; match either to check their actual order.
      assert_receive message when elem(message, 0) in [:request_sync_snapshot, :minga_highlight],
                     2_000

      assert {:request_sync_snapshot, :full, ^manager, second_token} = message

      assert_receive {:minga_highlight,
                      {:buffer_event, ^first,
                       %EventCorrelation{generation: ^generation, version: 1}, :parse_complete}},
                     2_000

      send_snapshot(manager, second, second_token, "defmodule Second do\nend\n")
      send_parse_completion(manager, port, second_id, 2)

      assert_receive {:deliver_syntax, {:result, {_generation, 2, _sequence}, {:line_spans, {}}}},
                     2_000
    end

    test "a parse's injection ranges and conceals reach the buffer with its correlation, before its completion" do
      # cat accepts writes without completing a parse, so the test sends each parser event.
      server = start_parser_manager(parser_path: System.find_executable("cat"))
      :ok = Manager.subscribe(server)
      buffer = start_snapshot_provider()

      %EventCorrelation{generation: generation} =
        Manager.register_buffer_correlated(buffer, %BufferConfig{language: "elixir"},
          server: server
        )

      id = Manager.buffer_id(buffer, server)
      assert_receive {:snapshot_requested, ^buffer, :full, manager, token}, 2_000
      send_snapshot(manager, buffer, token, "x = ~H\"<p/>\"\n")
      %{port: %{handle: port}} = :sys.get_state(server)

      send_parse_line_spans(manager, port, id, 1)

      send(
        manager,
        {port,
         {:data, <<Opcodes.injection_ranges(), id::32, 1::32, 5::32, 11::32, 4::16, "heex">>}}
      )

      send(
        manager,
        {port,
         {:data, <<Opcodes.conceal_spans(), id::32, 1::32, 1::32, 0::32, 1::32, 1::16, "y">>}}
      )

      send_parse_complete(manager, port, id, 1)

      parse = {generation, 1, 1}
      assert_receive {:syntax_delivered, ^buffer, {:result, ^parse, {:line_spans, {}}}}, 2_000

      assert_receive {:syntax_delivered, ^buffer,
                      {:result, ^parse,
                       {:injections,
                        [%InjectionRange{start_byte: 5, end_byte: 11, language: "heex"}]}}},
                     2_000

      assert_receive {:syntax_delivered, ^buffer,
                      {:result, ^parse,
                       {:conceals, [%{start_byte: 0, end_byte: 1, replacement: "y"}]}}},
                     2_000

      assert_receive {:syntax_delivered, ^buffer, {:result, ^parse, :parse_complete}}, 2_000

      assert_receive {:minga_highlight, {:buffer_event, ^buffer, _correlation, :parse_complete}},
                     2_000

      refute_received {:minga_highlight,
                       {:buffer_event, ^buffer, _correlation, {:injection_ranges, _}}}

      refute_received {:minga_highlight,
                       {:buffer_event, ^buffer, _correlation, {:conceal_spans, _}}}
    end

    test "parser-side parse failure emits completion and leaves the registration pumpable" do
      server = start_parser_manager()
      :ok = Manager.subscribe(server)
      buffer = start_buffer("content")

      _id =
        Manager.register_buffer(buffer, %BufferConfig{language: "missing-language"},
          server: server
        )

      # A language the parser lacks gives one line with no records.
      assert LineSpans.lines(Syntax.line_store(await_lines(buffer))) == {""}

      assert_receive {:minga_highlight, {:buffer_event, ^buffer, _correlation, :parse_complete}},
                     2_000

      assert :ok = Manager.request_parse(buffer, server)

      assert LineSpans.lines(Syntax.line_store(await_lines(buffer))) == {""}

      assert_receive {:minga_highlight, {:buffer_event, ^buffer, _correlation, :parse_complete}},
                     2_000
    end

    test "parser-requested recovery autonomously forces a fresh full parse" do
      server = start_parser_manager()
      content = "defmodule Recovery do\nend\n"
      :ok = Manager.subscribe(server)
      buffer = setup_buffer(server, content)
      buffer_id = Manager.buffer_id(buffer, server)
      _initial = await_lines(buffer)

      invalid_edit = %{
        start_byte: 10_000,
        old_end_byte: 10_001,
        new_end_byte: 10_001,
        start_position: {999, 0},
        old_end_position: {999, 1},
        new_end_position: {999, 1},
        inserted_text: "x"
      }

      Manager.send_commands(server, [
        Protocol.encode_edit_buffer(buffer_id, 2, [invalid_edit])
      ])

      _recovered = await_lines(buffer)

      refute_receive {:minga_highlight, {:request_reparse, ^buffer}}, 100
    end

    test "a failed snapshot write replies to pending callers and automatically resyncs" do
      server = start_parser_manager()
      :ok = Manager.subscribe(server)
      buffer = self()
      config = %BufferConfig{language: "elixir"}
      content = "defmodule RecoveredAfterWriteFailure do\nend\n"

      %EventCorrelation{generation: generation} =
        Manager.register_buffer_correlated(buffer, config, server: server)

      buffer_id = Manager.buffer_id(buffer, server)
      assert_receive {:request_sync_snapshot, :full, manager, snapshot_token}, 2_000

      request = :gen_server.send_request(server, {:request_indent, buffer, 1, 10_000})
      assert_receive {:request_sync_snapshot, 0, ^manager, _request_token}, 2_000

      port = replace_port_with_closed_handle(server)
      send_snapshot(manager, buffer, snapshot_token, content)

      # The write finds the Port closed and waits for its exit, which a real Port sends after its last answer.
      :sys.get_state(server)
      refute_received {:minga_highlight, {:parser_restarted, _index, _buffers}}
      send(manager, {port, {:exit_status, 0}})

      assert :gen_server.wait_response(request, 2_000) == {:reply, nil}
      assert_receive {:minga_highlight, {:parser_restarted, 0, _buffers}}, 2_000
      assert_receive {:request_sync_snapshot, :full, ^manager, retry_token}
      refute retry_token == snapshot_token
      refute_received {:minga_highlight, {:parser_crashed, _index, _buffers}}

      assert Manager.buffer_id(buffer, server) == buffer_id
      assert Minga.Parser.Worker.resolve_buffer(buffer_id, server) == buffer
      send_snapshot(manager, buffer, retry_token, content)

      assert_receive {:deliver_syntax,
                      {:result, {^generation, 1, _sequence}, {:line_spans, _spans}}},
                     2_000
    end

    test "a parser killed after a parse's line spans turns that buffer's syntax off and restarts" do
      # cat accepts the parse without ever completing it, so the parse is still in flight when the process dies.
      server = start_parser_manager(parser_path: System.find_executable("cat"))
      :ok = Manager.subscribe(server)
      buffer = start_snapshot_provider()

      id = Manager.register_buffer(buffer, %BufferConfig{language: "elixir"}, server: server)
      assert_receive {:snapshot_requested, ^buffer, :full, manager, token}, 2_000
      send_snapshot(manager, buffer, token, "defmodule Killed do\nend\n")

      %{port: %{handle: port}, work: %{scheduler: scheduler}} = :sys.get_state(server)
      assert scheduler.active == buffer

      # The parse's line spans arrive, and the parser dies before its parse_complete.
      send_parse_line_spans(manager, port, id, 1)

      assert_receive {:syntax_delivered, ^buffer, {:result, _parse, {:line_spans, {}}}}, 2_000

      {:os_pid, os_pid} = Port.info(port, :os_pid)
      {_, 0} = System.cmd("kill", ["-9", Integer.to_string(os_pid)])

      assert_receive {:minga_highlight, {:parser_crashed, 0, _buffers}}, 2_000
      send(server, :restart_parser)
      assert_receive {:minga_highlight, {:parser_restarted, 0, _buffers}}, 2_000

      # The buffer is told it has no highlights, and it is not parsed again until it is registered again.
      assert_receive {:syntax_delivered, ^buffer, {:unavailable, generation}}
      assert_receive {:minga_highlight, {:syntax_unavailable, ^buffer, ^generation}}

      :sys.get_state(server)
      refute_received {:snapshot_requested, ^buffer, _, _, _}
    end

    test "restart preserves parser identity and rebuilds registered buffers" do
      server = start_parser_manager()
      content = "defmodule Recovered do\nend\n"
      buffer = start_buffer(content)
      :ok = Manager.subscribe(server)

      buffer_id =
        Manager.register_buffer(buffer, %BufferConfig{language: "elixir"}, server: server)

      # The first program's parse settles, and nothing it published is left to mistake for the restart's.
      before = await_syntax(buffer, &(Syntax.parse_settled?(&1) and Syntax.line_store(&1) != nil))
      flush_syntax(buffer)
      %{port: %{os_pid: first_os_pid}} = :sys.get_state(server)

      assert :ok = Manager.restart(server)
      assert Manager.buffer_id(buffer, server) == buffer_id
      assert Minga.Parser.Worker.resolve_buffer(buffer_id, server) == buffer
      assert_receive {:minga_highlight, {:parser_restarted, 0, _buffers}}, 2_000
      refute :sys.get_state(server).port.os_pid == first_os_pid

      # The buffer first counts versions from 0 again, keeping its records, then takes the new program's result.
      reset = await_syntax(buffer, fn _syntax -> true end)
      assert {reset.version, Syntax.completed(reset), reset.result} == {0, nil, before.result}

      syntax = await_syntax(buffer, &(&1.result > before.result and Syntax.parse_settled?(&1)))
      assert tuple_size(Syntax.capture_names(syntax)) > 0
      assert Syntax.has_records?(syntax)
    end
  end

  describe "frame and admission isolation" do
    test "a source snapshot above 64 KiB parses and leaves another buffer usable" do
      server = start_parser_manager()
      :ok = Manager.subscribe(server)

      # Exercise Port framing rather than highlighter throughput: one JSON string
      # crosses 64 KiB while producing a single syntax node and capture span.
      large_source = "\"" <> String.duplicate("x", 70_000) <> "\""

      large = setup_buffer(server, "json", large_source)
      healthy = setup_buffer(server, "defmodule Healthy do\nend\n")

      assert byte_size(large_source) > 65_536

      _large = await_lines(large, 4_000)
      _healthy = await_lines(healthy)

      assert is_integer(Manager.request_indent(healthy, 1, server))
    end

    test "a stalled snapshot drops only that buffer and continues queued work" do
      server = start_parser_manager()
      :ok = Manager.subscribe(server)

      stalled =
        start_supervised!(
          {Task, fn -> stalled_snapshot_provider() end},
          id: {:stalled_snapshot, System.unique_integer([:positive])}
        )

      _stalled_id =
        Manager.register_buffer(stalled, %BufferConfig{language: "elixir"}, server: server)

      healthy = setup_buffer(server, "defmodule HealthyAfterTimeout do\nend\n")
      scheduler = :sys.get_state(server).work.scheduler
      token = scheduler.timeout_token
      send(server, {:parse_admission_timeout, stalled, token})

      _healthy = await_lines(healthy)

      assert Manager.buffer_id(stalled, server) == nil
      assert Manager.available?(server)
      refute_received {:minga_highlight, {:parser_crashed, _index, _buffers}}
    end
  end

  describe "highlight_source/3 grammar aliasing" do
    # Generous timeout: the parser lazily loads each grammar on first use, so a
    # cold-start request can exceed the 50ms default. These tests verify alias
    # resolution, not latency.
    @highlight_timeout 10_000

    test "a short alias label like \"js\" highlights via the real parser" do
      server = start_parser_manager()
      source = "const answer = 42;\n"

      # "js" is not a registered grammar name; it must resolve to "javascript".
      assert {:ok, names, lines} =
               Manager.highlight_source("js", source, server: server, timeout: @highlight_timeout)

      assert is_list(names)
      assert records?(lines)
    end

    test ~S("sh" and "c++" aliases highlight via the real parser) do
      server = start_parser_manager()

      assert {:ok, _names, sh_lines} =
               Manager.highlight_source("sh", "echo hello\n",
                 server: server,
                 timeout: @highlight_timeout
               )

      assert records?(sh_lines)

      assert {:ok, _names, cpp_lines} =
               Manager.highlight_source("c++", "int x = 42;\n",
                 server: server,
                 timeout: @highlight_timeout
               )

      assert records?(cpp_lines)
    end

    test "canonical labels still highlight" do
      server = start_parser_manager()

      assert {:ok, _names, lines} =
               Manager.highlight_source("javascript", "const x = 1;\n",
                 server: server,
                 timeout: @highlight_timeout
               )

      assert records?(lines)
    end
  end

  describe "config-document key highlighting" do
    test "captures YAML mapping keys as @property" do
      server = start_parser_manager()
      # A mapping key, a quoted value, and a comment.
      content = "name: \"minga\" # editor\n"

      :ok = Manager.subscribe(server)
      buffer = setup_buffer(server, "yaml", content)

      captures = receive_captures(server, buffer, content)

      # The mapping key resolves to the standard @property capture, matching
      # nvim-treesitter's convention for config/document keys.
      assert {"property", "name"} in captures
      refute Enum.any?(captures, &match?({"property.yaml", _}, &1))

      # And the quoted value still resolves through the string face.
      assert {"string", "\"minga\""} in captures
    end

    test "captures Rust struct field access as @variable.member, not @property" do
      server = start_parser_manager()
      # `cfg.name` is code field access; it should not collide with config keys.
      content = "fn f(cfg: Config) { let _ = cfg.name; }\n"

      :ok = Manager.subscribe(server)
      buffer = setup_buffer(server, "rust", content)

      captures = receive_captures(server, buffer, content)

      # Code field access uses @variable.member (matches nvim-treesitter), so it
      # stays distinct from config-document keys that now own @property.
      assert {"variable.member", "name"} in captures
      refute {"property", "name"} in captures
    end
  end

  # Waits for the buffer to publish its highlights and returns a list of
  # `{capture_name, captured_text}` tuples for the parsed `content`.
  defp receive_captures(_server, buffer, content) do
    syntax = await_lines(buffer)
    lines = LineSpans.lines(Syntax.line_store(syntax))
    {:ok, spans} = LineSpans.expand(lines, content)
    names = Syntax.capture_names(syntax)

    Enum.map(spans, fn span ->
      name = elem(names, span.capture_id)
      text = binary_part(content, span.start_byte, span.end_byte - span.start_byte)
      {name, text}
    end)
  end

  defp kinds_and_names(symbols), do: Enum.map(symbols, &{&1.kind, &1.name})

  # A snippet result's line records hold at least one span.
  defp records?(lines), do: lines |> Tuple.to_list() |> Enum.any?(&(&1 != <<>>))

  defp setup_buffer(server, content) do
    setup_buffer(server, "elixir", content)
  end

  defp setup_buffer_ready(server, language, content) do
    buffer = setup_buffer(server, language, content)
    _syntax = await_lines(buffer)
    buffer
  end

  defp setup_buffer(server, language, content) do
    filetype = if language == "markdown", do: :markdown, else: :elixir
    buffer = start_buffer(content, filetype)

    _buffer_id =
      Manager.register_buffer(buffer, %BufferConfig{language: language}, server: server)

    buffer
  end

  # A buffer on this test's private events registry, which the parser hears edits on; the test hears its syntax.
  defp start_buffer(content, filetype \\ :elixir) do
    registry = events_registry()
    :ok = Minga.Events.subscribe(:buffer_syntax_changed, registry: registry)

    start_supervised!(
      {Minga.Buffer, content: content, filetype: filetype, events_registry: registry},
      id: {:parser_test_buffer, System.unique_integer([:positive])}
    )
  end

  defp events_registry do
    case Process.get(:parser_test_events) do
      nil ->
        registry = :"parser_test_events_#{System.unique_integer([:positive])}"
        start_supervised!({Registry, keys: :duplicate, name: registry}, id: registry)
        Process.put(:parser_test_events, registry)
        registry

      registry ->
        registry
    end
  end

  # Drops every publication the buffer made so far; the call returns after the buffer sent them.
  defp flush_syntax(buffer) do
    _ = Minga.Buffer.syntax(buffer)

    receive do
      {:minga_event, :buffer_syntax_changed, %BufferSyntaxEvent{buffer: ^buffer}} ->
        flush_syntax(buffer)
    after
      0 -> :ok
    end
  end

  # The buffer's next publication that has a line store, the result of a parse.
  defp await_lines(buffer, timeout \\ 2_000),
    do: await_syntax(buffer, &(Syntax.line_store(&1) != nil), timeout)

  defp await_syntax(buffer, published?, timeout \\ 2_000) do
    receive do
      {:minga_event, :buffer_syntax_changed, %BufferSyntaxEvent{buffer: ^buffer, syntax: syntax}} ->
        if published?.(syntax), do: syntax, else: await_syntax(buffer, published?, timeout)
    after
      timeout -> flunk("the buffer published no matching syntax within #{timeout} ms")
    end
  end

  defp start_snapshot_provider do
    test = self()

    start_supervised!({Task, fn -> relay_snapshot_requests(test) end})
  end

  defp relay_snapshot_requests(test) do
    receive do
      {:request_sync_snapshot, cursor, manager, token} ->
        send(test, {:snapshot_requested, self(), cursor, manager, token})
        relay_snapshot_requests(test)

      {:deliver_syntax, delivery} ->
        send(test, {:syntax_delivered, self(), delivery})
        relay_snapshot_requests(test)
    end
  end

  defp send_snapshot(manager, buffer, token, content) do
    send(
      manager,
      {:buffer_sync_snapshot,
       %SyncSnapshot{
         buffer: buffer,
         token: token,
         version: 1,
         sequence: 1,
         changes: {:full, content}
       }}
    )
  end

  defp send_parse_completion(manager, port, buffer_id, version) do
    send_parse_line_spans(manager, port, buffer_id, version)
    send_parse_complete(manager, port, buffer_id, version)
  end

  # A highlight result with no lines, which the Manager forwards like any other.
  defp send_parse_line_spans(manager, port, buffer_id, version) do
    send(
      manager,
      {port, {:data, <<Opcodes.highlight_line_spans(), buffer_id::32, version::32, 0::32>>}}
    )
  end

  defp send_parse_complete(manager, port, buffer_id, version) do
    send(manager, {port, {:data, <<Opcodes.parse_complete(), buffer_id::32, version::32>>}})
  end

  defp replace_port_with_closed_handle(server) do
    # The dead handle was owned by the test, so it cannot notify Manager of an exit.
    # Any message from the former live Port no longer matches Manager's current handle.
    port = Port.open({:spawn_executable, System.find_executable("cat")}, [:binary])
    Port.close(port)

    :sys.replace_state(server, fn state ->
      :ok = PortLifecycle.close(state.port.handle)
      %{state | port: PortState.opened(state.port, port)}
    end)

    port
  end

  defp stalled_snapshot_provider do
    receive do
      _message -> stalled_snapshot_provider()
    end
  end

  defp start_parser_manager(opts \\ []) do
    parser_path = Keyword.get(opts, :parser_path, parser_path())
    name = Module.concat(__MODULE__, "Server#{System.unique_integer([:positive])}")

    start_supervised!(
      {Minga.Parser.Worker,
       name: name, parser_path: parser_path, events_registry: events_registry()}
    )

    name
  end

  defp parser_path do
    Path.expand("../../../zig/zig-out/bin/minga-parser", __DIR__)
  end

  # The kinds of this buffer's parser events, in arrival order, through the parse_complete that ends one parse.
  defp parse_results(buffer, kinds \\ []) do
    receive do
      {:minga_highlight, {:buffer_event, ^buffer, _correlation, :parse_complete}} ->
        Enum.reverse(kinds)

      {:minga_highlight, {:buffer_event, ^buffer, _correlation, {kind, _payload}}} ->
        parse_results(buffer, [kind | kinds])
    after
      2_000 ->
        flunk(
          "no parse_complete ended the parse; results so far: #{inspect(Enum.reverse(kinds))}"
        )
    end
  end
end
