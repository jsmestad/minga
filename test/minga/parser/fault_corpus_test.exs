defmodule Minga.Parser.FaultCorpusTest do
  @moduledoc """
  Replays malformed and hostile input against the real `minga-parser` binary (#4471).

  Each scenario starts a fresh parser process, proves that it answers, injects one fault, and then checks that the
  process is still alive, still answers, and still highlights a known document the way a fresh process does. A
  scenario that should produce a specific answer, such as a reparse request after a stale edit or a refused grammar,
  asserts that answer too.

  The process may die or stop answering only in a scenario listed in `@known_grammar_defects`, where the fault is in
  grammar code that the parser loads and calls. The Port restart in `Minga.Parser.Manager` covers those.

  Deep nesting that makes tree-sitter's work superlinear is not a defect any more (#4476): the scenarios send the
  parse with a time budget, as the manager does, and the parser stops it, answers `budget_exceeded`, and stays
  healthy. Before budgets, 500k unclosed JSON arrays and 200k nested Elixir parentheses gave no answer within the
  defect budget and were listed as known defects.

  The corpus started as the throwaway replay that found the defects fixed in #4451. Before that fix the decoder
  overflowed on a `parse_buffer` length of `0xFFFFFFFF`, requests at row or column `0xFFFFFFFF` overflowed, a dynamic
  grammar loaded in one frame could not be activated in a later frame, and an ABI version 0 grammar was reported as
  loaded.
  """

  # async: false: every scenario spawns the real minga-parser OS process through Port.open/2.
  use ExUnit.Case, async: false

  alias Minga.Language.Highlight.LineSpans
  alias Minga.Parser.Protocol
  alias Minga.Protocol.Opcodes

  @moduletag :parser_binary
  @moduletag timeout: 120_000

  @parser_path Path.join(:code.priv_dir(:minga), "minga-parser")

  # A deadline that only detects a parser that does not answer. A passing scenario returns as soon as it answers.
  @answer_timeout 30_000
  # Only the never-returning fixture writes this packet, from inside its native initializer.
  @initializer_entered <<0xFF, "hang">>
  # The barrier asks for the language at a buffer that no scenario registers, so the answer carries no other state.
  @barrier_buffer 0xFFFFFFF0
  @check_request 4242

  @elixir_source "defmodule A do\n  def f(x), do: x + 1\nend\n"
  @health_document ~s({"a": [1, 2, {"b": null}], "c": "text"}\n)
  @max32 0xFFFFFFFF

  @op_parse_buffer Opcodes.parse_buffer()
  @op_edit_buffer Opcodes.edit_buffer()
  @op_set_highlight_query Opcodes.set_highlight_query()
  @op_request_structural_nav Opcodes.request_structural_nav()

  # Opens buffer 1 as Elixir with a small module, as the editor does before it sends edits.
  @open_elixir [[{:set_language, 1, "elixir"}], [{:parse, 1, 1, @elixir_source}]]

  @known_grammar_defects %{
    "load_grammar: initializer calls abort()" =>
      "the grammar's own initializer runs inside the parser process and aborts it",
    "load_grammar: initializer dereferences NULL" =>
      "the grammar's own initializer runs inside the parser process and crashes it",
    "load_grammar: initializer never returns" =>
      "the grammar's own initializer never returns, so the parser never answers again"
  }

  # The parse budget the deep-nesting scenarios send, as Minga.Parser.Manager sends one with every parse.
  @parse_budget 1_000

  # Each step is a list of frames, and each frame a list of commands sent as one packet. After every step the
  # scenario waits for the barrier. `expect` lists answers that must appear among the events of all steps.
  @scenarios [
    %{
      name: "unknown opcode",
      steps: [[[{:raw, <<0xEE, 1, 2, 3>>}]]],
      expect: [{:log, "decode failed"}]
    },
    %{name: "zero-length frame", steps: [[[{:raw, <<>>}]]]},
    %{
      name: "truncated parse_buffer (length field larger than frame)",
      steps: [[[{:raw, <<@op_parse_buffer, 1::32, 1::32, 5000::32, "abc">>}]]],
      expect: [{:log, "decode failed"}]
    },
    %{
      name: "parse_buffer length 0xFFFFFFFF in a tiny frame",
      steps: [[[{:raw, <<@op_parse_buffer, 1::32, 1::32, @max32::32, "abc">>}]]],
      expect: [{:log, "decode failed"}]
    },
    %{
      name: "truncated edit_buffer",
      steps: [@open_elixir, [[{:raw, <<@op_edit_buffer, 1::32, 2::32, 1::16, 0, 0, 0>>}]]]
    },
    %{
      name: "edit_buffer claims 65535 deltas, carries none",
      steps: [@open_elixir, [[{:raw, <<@op_edit_buffer, 1::32, 2::32, 65_535::16>>}]]]
    },
    %{
      name: "edit text length 0xFFFFFFFF",
      steps: [
        @open_elixir,
        [
          [
            {:raw,
             <<@op_edit_buffer, 1::32, 2::32, 1::16, 0::32, 0::32, 1::32, 0::32, 0::32, 0::32,
               0::32, 0::32, 1::32, @max32::32, "x">>}
          ]
        ]
      ]
    },
    %{
      name: "stale edit past end of source",
      steps: [
        @open_elixir,
        [[{:edit, 1, 2, [{9000, 9001, 9001, {50, 0}, {50, 1}, {50, 1}, "x"}]}]]
      ],
      expect: [{:event, {:request_reparse, 1}}]
    },
    %{
      name: "edit with inverted range",
      steps: [@open_elixir, [[{:edit, 1, 2, [{10, 5, 11, {0, 10}, {0, 5}, {0, 11}, "x"}]}]]],
      expect: [{:event, {:request_reparse, 1}}]
    },
    %{
      name: "edit with correct bytes but absurd points",
      steps: [
        @open_elixir,
        [[{:edit, 1, 2, [{3, 3, 4, {4_000_000, 70_000}, {1, 0}, {@max32, @max32}, "x"}]}]]
      ],
      expect: [{:spans, 1, 2}]
    },
    %{
      name: "edit with wrong new_end_byte",
      steps: [@open_elixir, [[{:edit, 1, 2, [{3, 3, 900, {0, 3}, {0, 3}, {0, 4}, "x"}]}]]],
      expect: [{:spans, 1, 2}]
    },
    %{
      name: "edit splitting a multibyte character",
      steps: [
        [[{:set_language, 1, "elixir"}], [{:parse, 1, 1, "x = \"héllo\"\n"}]],
        [[{:edit, 1, 2, [{7, 7, 8, {0, 7}, {0, 7}, {0, 8}, <<0xFF>>}]}]]
      ],
      expect: [{:spans, 1, 2}]
    },
    %{
      name: "edit on a buffer that never existed",
      steps: [[[{:edit, 4242, 1, [{0, 0, 1, {0, 0}, {0, 0}, {0, 1}, "x"}]}]]],
      expect: [{:log, "activation failed for buffer 4242"}]
    },
    %{
      name: "invalid UTF-8 source",
      steps: [
        [
          [{:set_language, 1, "elixir"}],
          [
            {:parse, 1, 1,
             <<0xFF, 0xFE, 0x80, " def ", 0xC3, 0x28, " ", 0, 0, " end ", 0xF0, 0x28, 0x8C, 0x28>>}
          ]
        ]
      ],
      expect: [{:spans, 1, 1}]
    },
    %{
      name: "NUL-only source, 1 MB",
      steps: [[[{:set_language, 1, "json"}], [{:parse, 1, 1, {:repeat, <<0>>, 1_048_576}}]]],
      expect: [{:spans, 1, 1}]
    },
    %{
      name: "parse without set_language",
      steps: [[[{:parse, 9, 1, @elixir_source}]]],
      expect: [{:log, "activation failed for buffer 9"}]
    },
    %{
      name: "unknown language",
      steps: [[[{:set_language, 1, "klingon"}], [{:parse, 1, 1, @elixir_source}]]],
      expect: [{:log, "activation failed for buffer 1"}]
    },
    %{
      name: "language name of 60000 bytes",
      steps: [[[{:set_language, 1, {:repeat, "q", 60_000}}], [{:parse, 1, 1, @elixir_source}]]],
      expect: [{:log, "activation failed for buffer 1"}]
    },
    %{
      name: "garbage highlight query",
      steps: [
        @open_elixir,
        [[{:raw, <<@op_set_highlight_query, 1::32, 12::32, "((((((@@@ ", 0xFF>>}]]
      ],
      expect: [{:log, "decode failed"}]
    },
    %{
      name: "query with unknown node type",
      steps: [@open_elixir, [[{:set_highlight_query, 1, "(nonexistent_node) @thing"}]]]
    },
    %{
      name: "requests at out-of-range positions",
      steps: [
        @open_elixir,
        [
          [{:request_indent, 1, 5, @max32}],
          [{:request_textobject, 1, 6, @max32, @max32, "function.outer"}],
          [{:request_match_item, 1, 7, @max32, @max32}],
          [{:request_structural_nav, 1, 8, @max32, 0, 255}]
        ]
      ],
      expect: [
        {:event, {:indent_result, 5, @max32, 0}},
        {:event, {:textobject_result, 6, nil}},
        {:event, {:match_item_result, 7, nil}},
        {:event, {:node_info, 8, nil}}
      ]
    },
    %{
      name: "requests against a missing buffer",
      steps: [
        [
          [{:request_indent, 555, 5, 3}],
          [{:request_match_item, 555, 7, 1, 1}],
          [{:request_structural_nav, 555, 8, 0, 0, 0}]
        ]
      ],
      expect: [{:event, {:match_item_result, 7, nil}}, {:event, {:node_info, 8, nil}}]
    },
    %{
      name: "structural nav with undefined action 9",
      steps: [
        @open_elixir,
        [[{:raw, <<@op_request_structural_nav, 1::32, 8::32, 1::32, 2::32, 9>>}]]
      ],
      expect: [{:log, "decode failed"}]
    },
    %{
      name: "close then edit the closed buffer",
      steps: [
        @open_elixir,
        [[{:close, 1}], [{:edit, 1, 2, [{0, 0, 1, {0, 0}, {0, 0}, {0, 1}, "x"}]}]]
      ],
      expect: [{:log, "activation failed for buffer 1"}]
    },
    %{
      name: "500k nested JSON arrays",
      steps: [
        [
          [{:set_language, 1, "json"}],
          [{:set_budget, @parse_budget}, {:parse, 1, 1, {:repeat, "[", 500_000}}]
        ]
      ],
      expect: [{:event, {:budget_exceeded, :parse, 1, 1}}, {:no_spans, 1}]
    },
    %{
      name: "200k nested Elixir parens",
      steps: [
        [
          [{:set_language, 1, "elixir"}],
          [
            {:set_budget, @parse_budget},
            {:parse, 1, 1, [{:repeat, "(", 200_000}, "1", {:repeat, ")", 200_000}]}
          ]
        ]
      ],
      expect: [{:event, {:budget_exceeded, :parse, 1, 1}}, {:no_spans, 1}]
    },
    # A budget lasts until the end of its frame: the next frame's parse runs without one and finishes.
    %{
      name: "a budget does not outlive its frame",
      steps: [
        [
          [{:set_language, 1, "json"}],
          [{:set_budget, 1}],
          [{:parse, 1, 1, {:repeat, @health_document, 20_000}}]
        ]
      ],
      expect: [{:event, {:parse_complete, 1, 1}}]
    },
    %{
      name: "40k nested markdown block quotes",
      steps: [
        [[{:set_language, 1, "markdown"}], [{:parse, 1, 1, [{:repeat, "> ", 40_000}, "x\n"]}]]
      ]
    },
    %{
      name: "300 buffers opened and closed",
      steps: [[{:open_json_buffers, 100..399}], [{:close_buffers, 100..399}]],
      expect: [{:span_events, 300}]
    },
    %{
      name: "load_grammar: missing file",
      steps: [[[{:load_grammar, "nope", "/nonexistent/libnope.so"}]]],
      expect: [{:event, {:grammar_loaded, false, "nope"}}]
    },
    %{
      name: "load_grammar: name too long for its symbol (244 bytes)",
      steps: [[[{:load_grammar, {:repeat, "n", 244}, "/nonexistent/libn.so"}]]],
      expect: [{:event, {:grammar_loaded, false, String.duplicate("n", 244)}}]
    },
    %{
      name: "load_grammar: library without the symbol",
      cc: true,
      steps: [[[{:load_grammar, "wrongname", {:lib, "jsondyn"}}]]],
      expect: [{:event, {:grammar_loaded, false, "wrongname"}}]
    },
    %{
      name: "load_grammar: not a library",
      steps: [[[{:load_grammar, "junk", {:lib, "junk"}}]]],
      expect: [{:event, {:grammar_loaded, false, "junk"}}]
    },
    %{
      name: "load_grammar: initializer returns NULL",
      cc: true,
      steps: [[[{:load_grammar, "nulllang", {:lib, "null"}}]]],
      expect: [{:event, {:grammar_loaded, false, "nulllang"}}]
    },
    %{
      name: "load_grammar: ABI version 0 grammar, then parse with it",
      cc: true,
      steps: [
        [[{:load_grammar, "badabi", {:lib, "badabi"}}]],
        [[{:set_language, 1, "badabi"}], [{:parse, 1, 1, @health_document}]]
      ],
      expect: [
        {:event, {:grammar_loaded, false, "badabi"}},
        {:log, "activation failed for buffer 1"}
      ]
    },
    %{
      name: "dynamic grammar: load and use in the same frame",
      cc: true,
      steps: [
        [
          [
            {:load_grammar, "jsondyn", {:lib, "jsondyn"}},
            {:set_language, 1, "jsondyn"},
            {:parse, 1, 1, @health_document}
          ],
          [{:language_at, 1, @check_request}]
        ]
      ],
      expect: [
        {:event, {:grammar_loaded, true, "jsondyn"}},
        {:event, {:language_at_response, @check_request, "jsondyn"}},
        {:no_log, "activation failed"}
      ]
    },
    # Production shape: the manager sends load_grammar in its own frame, then other traffic, then set_language.
    %{
      name: "dynamic grammar: load, other traffic, then use in a later frame",
      cc: true,
      steps: [
        [[{:load_grammar, "jsondyn", {:lib, "jsondyn"}}]],
        [
          [{:set_language, 2, "elixir"}],
          [{:parse, 2, 1, {:repeat, @elixir_source, 50}}]
        ],
        [
          [{:set_language, 1, "jsondyn"}],
          [{:parse, 1, 1, @health_document}],
          [{:language_at, 1, @check_request}]
        ]
      ],
      expect: [
        {:event, {:grammar_loaded, true, "jsondyn"}},
        {:event, {:language_at_response, @check_request, "jsondyn"}},
        {:no_log, "activation failed"}
      ]
    },
    %{
      name: "load_grammar: initializer calls abort()",
      cc: true,
      steps: [[[{:load_grammar, "aborts", {:lib, "aborts"}}]]]
    },
    %{
      name: "load_grammar: initializer dereferences NULL",
      cc: true,
      steps: [[[{:load_grammar, "segv", {:lib, "segv"}}]]]
    },
    %{
      name: "load_grammar: initializer never returns",
      cc: true,
      initializer_hangs: true,
      steps: [[[{:load_grammar, "hangs", {:lib, "hangs"}}]]]
    },
    # A Port frames every packet itself, so these three write raw bytes to the parser's stdin from a file and end it.
    # The parser refuses the frame, logs the limit and the error, and stops with status 1.
    %{
      name: "oversized frame header (2 GiB)",
      stdin: <<0x7FFFFFFF::32>>,
      exits: {[1], ["exceeds", "FrameTooLarge"]}
    },
    %{name: "truncated header then EOF", stdin: <<0, 0>>, exits: {[0], []}},
    %{name: "truncated payload then EOF", stdin: <<0, 0, 0, 0x10, "abc">>, exits: {[0], []}}
  ]

  setup_all do
    unless File.exists?(@parser_path) do
      flunk("Parser binary not found at #{@parser_path}. Run: mix native.build.support")
    end

    dir =
      Path.join(System.tmp_dir!(), "minga-parser-faults-#{System.unique_integer([:positive])}")

    File.mkdir_p!(dir)
    on_exit(fn -> File.rm_rf!(dir) end)

    File.write!(library_path(dir, "junk"), String.duplicate("not a shared library\n", 200))
    if System.find_executable("cc"), do: build_hostile_grammars(dir)

    %{libdir: dir, healthy_span_count: healthy_span_count()}
  end

  test "a fresh parser highlights the health document", %{healthy_span_count: count} do
    assert count > 0
  end

  for scenario <- @scenarios do
    if scenario[:cc], do: @tag(:c_compiler)
    @tag scenario: scenario
    test scenario.name, %{scenario: scenario} = context do
      run_scenario(scenario, Map.get(@known_grammar_defects, scenario.name), context)
    end
  end

  # ── Running a scenario ──

  defp run_scenario(%{stdin: bytes, exits: {statuses, logs}} = scenario, nil, %{libdir: dir}) do
    input = Path.join(dir, "stdin-#{System.unique_integer([:positive])}")
    File.write!(input, bytes)

    port =
      Port.open({:spawn_executable, "/bin/sh"}, [
        :binary,
        :exit_status,
        {:packet, 4},
        args: ["-c", ~s(exec "$0" < "$1"), @parser_path, input]
      ])

    kill_on_exit(port)
    {exit_status, events} = await_exit(port, [])

    assert exit_status in statuses,
           "#{scenario.name}: exit status #{exit_status}, events #{inspect(events)}"

    Enum.each(logs, &assert_log(events, &1, scenario.name))
    :ok
  end

  defp run_scenario(scenario, known_defect, context) do
    # A write that reaches a process that has just died closes the Port with an exit signal. Trapping it lets the
    # barrier report the death instead of the signal killing the test.
    Process.flag(:trap_exit, true)
    port = open_parser()
    kill_on_exit(port)

    try do
      assert {:ok, _} = barrier(port, @answer_timeout),
             "#{scenario.name}: the parser did not answer at startup"

      outcome = run_steps(port, scenario.steps, context, [])
      check_outcome(port, scenario, known_defect, outcome, context)
    after
      stop(port)
    end
  end

  defp run_steps(_port, [], _context, events), do: {:answered, events}

  defp run_steps(port, [step | rest], context, events) do
    step |> Enum.flat_map(&frames/1) |> Enum.each(&send_frame(port, &1, context))

    case barrier(port, @answer_timeout) do
      {:ok, step_events} -> run_steps(port, rest, context, events ++ step_events)
      {:exited, status, step_events} -> {:exited, status, events ++ step_events}
      {:timeout, step_events} -> {:timeout, events ++ step_events}
      :initializer_entered -> :initializer_entered
    end
  end

  defp check_outcome(port, scenario, nil, {:answered, events}, context) do
    assert health(port) == {:ok, context.healthy_span_count},
           "#{scenario.name}: the parser no longer highlights the health document like a fresh process"

    Enum.each(Map.get(scenario, :expect, []), &assert_expected(&1, events, scenario.name))
  end

  defp check_outcome(_port, scenario, nil, outcome, _context) do
    flunk("#{scenario.name}: the parser stopped answering: #{inspect(outcome, limit: 20)}")
  end

  # The fixture cannot return from this initializer. Its packet proves the native parser reached the
  # fault; run_scenario's cleanup kills and reaps it rather than waiting for an impossible reply.
  defp check_outcome(_port, %{initializer_hangs: true}, _reason, :initializer_entered, _context),
    do: :ok

  defp check_outcome(_port, %{initializer_hangs: true} = scenario, _reason, outcome, _context) do
    flunk("#{scenario.name}: never entered the initializer: #{inspect(outcome, limit: 20)}")
  end

  # Other known grammar defects may kill the process. If the parser answers anyway, it must be healthy.
  defp check_outcome(port, scenario, _reason, {:answered, _events}, context) do
    assert health(port) == {:ok, context.healthy_span_count},
           "#{scenario.name}: the parser survived but no longer highlights the health document"
  end

  defp check_outcome(_port, _scenario, _reason, {:exited, _status, _events}, _context), do: :ok

  defp check_outcome(_port, scenario, _reason, outcome, _context) do
    flunk("#{scenario.name}: the parser stopped answering: #{inspect(outcome, limit: 20)}")
  end

  # ── Port traffic ──

  defp open_parser do
    Port.open({:spawn_executable, @parser_path}, [:binary, :exit_status, {:packet, 4}])
  end

  # A process stuck in grammar code never notices its closed stdin, so it is killed by OS pid.
  defp kill_on_exit(port) do
    {:os_pid, os_pid} = Port.info(port, :os_pid)

    on_exit(fn ->
      System.cmd("kill", ["-9", Integer.to_string(os_pid)], stderr_to_stdout: true)
    end)
  end

  # Kills the process if it still runs and waits for its exit status, so no parser outlives its scenario.
  defp stop(port) do
    case Port.info(port, :os_pid) do
      {:os_pid, os_pid} ->
        System.cmd("kill", ["-9", Integer.to_string(os_pid)], stderr_to_stdout: true)
        await_exit(port, [])

      nil ->
        :ok
    end
  end

  # A step lists frames. These two expand to one frame per command, like the editor opening and closing many files.
  defp frames({:open_json_buffers, ids}),
    do: Enum.flat_map(ids, &[[{:set_language, &1, "json"}], [{:parse, &1, 1, @health_document}]])

  defp frames({:close_buffers, ids}), do: Enum.map(ids, &[{:close, &1}])
  defp frames(commands) when is_list(commands), do: [commands]

  defp send_frame(port, commands, context) do
    Port.command(port, Enum.map(commands, &encode(&1, context)))
  rescue
    # The process has exited and the Port is closed; the barrier reports the exit status.
    ArgumentError -> :closed
  end

  defp barrier(port, timeout) do
    # Above every request id a scenario uses, so a scenario's own language query never ends the wait.
    request_id = 1_000_000 + rem(System.unique_integer([:positive]), 1_000_000_000)

    case send_frame(port, [{:language_at, @barrier_buffer, request_id}], %{}) do
      :closed -> await_barrier(port, request_id, deadline(timeout), [])
      true -> await_barrier(port, request_id, deadline(timeout), [])
    end
  end

  defp await_barrier(port, request_id, deadline, events) do
    receive do
      {^port, {:data, @initializer_entered}} ->
        :initializer_entered

      {^port, {:data, data}} ->
        case Protocol.decode_event(data) do
          {:ok, {:language_at_response, ^request_id, _}} -> {:ok, Enum.reverse(events)}
          {:ok, event} -> await_barrier(port, request_id, deadline, [event | events])
          other -> await_barrier(port, request_id, deadline, [{:undecoded, other} | events])
        end

      {^port, {:exit_status, status}} ->
        {:exited, status, Enum.reverse(events)}

      {:EXIT, ^port, reason} ->
        {:exited, {:port_closed, reason}, Enum.reverse(events)}
    after
      remaining(deadline) -> {:timeout, Enum.reverse(events)}
    end
  end

  defp await_exit(port, events) do
    receive do
      {^port, {:data, data}} ->
        case Protocol.decode_event(data) do
          {:ok, event} -> await_exit(port, [event | events])
          other -> await_exit(port, [{:undecoded, other} | events])
        end

      {^port, {:exit_status, status}} ->
        {status, Enum.reverse(events)}

      {:EXIT, ^port, reason} ->
        {{:port_closed, reason}, Enum.reverse(events)}
    after
      @answer_timeout -> flunk("the parser process did not exit")
    end
  end

  defp deadline(timeout), do: System.monotonic_time(:millisecond) + timeout
  defp remaining(deadline), do: max(deadline - System.monotonic_time(:millisecond), 0)

  # A fresh buffer and a known document: the record count must match a fresh process.
  defp health(port) do
    send_frame(port, [{:set_language, 77, "json"}], %{})
    send_frame(port, [{:parse, 77, 1, @health_document}], %{})

    case barrier(port, @answer_timeout) do
      {:ok, events} ->
        Enum.find_value(events, :no_spans, fn
          {:highlight_line_spans, 77, 1, lines} -> {:ok, record_count(lines)}
          _ -> nil
        end)

      other ->
        other
    end
  end

  defp healthy_span_count do
    port = open_parser()

    try do
      {:ok, count} = health(port)
      count
    after
      stop(port)
    end
  end

  # ── Commands ──

  defp encode({:raw, bytes}, _context), do: bytes

  defp encode({:set_language, buffer, name}, _context),
    do: Protocol.encode_set_language(buffer, payload(name))

  defp encode({:parse, buffer, version, source}, _context),
    do: Protocol.encode_parse_buffer(buffer, version, payload(source))

  defp encode({:edit, buffer, version, deltas}, _context),
    do: Protocol.encode_edit_buffer(buffer, version, Enum.map(deltas, &delta/1))

  defp encode({:set_highlight_query, buffer, query}, _context),
    do: Protocol.encode_set_highlight_query(buffer, query)

  defp encode({:request_indent, buffer, request, line}, _context),
    do: Protocol.encode_request_indent(buffer, request, line)

  defp encode({:request_textobject, buffer, request, row, col, capture}, _context),
    do: Protocol.encode_request_textobject(buffer, request, row, col, capture)

  defp encode({:request_match_item, buffer, request, row, col}, _context),
    do: Protocol.encode_request_match_item(buffer, request, row, col)

  defp encode({:request_structural_nav, buffer, request, row, col, action}, _context),
    do: Protocol.encode_request_structural_nav(buffer, request, row, col, action)

  defp encode({:close, buffer}, _context), do: Protocol.encode_close_buffer(buffer)

  defp encode({:set_budget, milliseconds}, _context), do: Protocol.encode_set_budget(milliseconds)

  defp encode({:language_at, buffer, request}, _context),
    do: Protocol.encode_query_language_at(buffer, request, 0)

  defp encode({:load_grammar, name, {:lib, lib}}, %{libdir: dir}),
    do: Protocol.encode_load_grammar(payload(name), library_path(dir, lib))

  defp encode({:load_grammar, name, path}, _context),
    do: Protocol.encode_load_grammar(payload(name), path)

  defp delta({start_byte, old_end_byte, new_end_byte, start, old_end, new_end, text}) do
    %{
      start_byte: start_byte,
      old_end_byte: old_end_byte,
      new_end_byte: new_end_byte,
      start_position: start,
      old_end_position: old_end,
      new_end_position: new_end,
      inserted_text: text
    }
  end

  defp payload(binary) when is_binary(binary), do: binary
  defp payload({:repeat, unit, count}), do: String.duplicate(unit, count)
  defp payload(parts) when is_list(parts), do: Enum.map_join(parts, &payload/1)

  # ── Expectations ──

  defp assert_expected({:log, text}, events, name) do
    assert Enum.any?(log_messages(events), &String.contains?(&1, text)),
           "#{name}: no log message contains #{inspect(text)}: #{inspect(log_messages(events))}"
  end

  defp assert_expected({:no_log, text}, events, name) do
    refute Enum.any?(log_messages(events), &String.contains?(&1, text)),
           "#{name}: a log message contains #{inspect(text)}: #{inspect(log_messages(events))}"
  end

  defp assert_expected({:event, event}, events, name) do
    assert event in events, "#{name}: no #{inspect(event)} among #{inspect(events, limit: 30)}"
  end

  defp assert_expected({:spans, buffer, version}, events, name) do
    assert Enum.any?(events, &match?({:highlight_line_spans, ^buffer, ^version, _}, &1)),
           "#{name}: no highlight line spans for buffer #{buffer} version #{version}"
  end

  defp assert_expected({:no_spans, buffer}, events, name) do
    refute Enum.any?(events, &match?({:highlight_line_spans, ^buffer, _, _}, &1)),
           "#{name}: highlight line spans were sent for buffer #{buffer}"

    refute Enum.any?(events, &match?({:parse_complete, ^buffer, _}, &1)),
           "#{name}: parse_complete was sent for buffer #{buffer}"
  end

  defp assert_expected({:span_events, count}, events, name) do
    assert Enum.count(events, &match?({:highlight_line_spans, _, _, _}, &1)) == count,
           "#{name}: expected highlight line spans for #{count} buffers"
  end

  defp record_count(lines),
    do: lines |> Tuple.to_list() |> Enum.sum_by(&div(byte_size(&1), LineSpans.record_size()))

  defp assert_log(events, text, name), do: assert_expected({:log, text}, events, name)

  defp log_messages(events), do: for({:log_message, _level, message} <- events, do: message)

  # ── Hostile grammar libraries ──

  defp library_path(dir, name) do
    extension = if match?({:unix, :darwin}, :os.type()), do: "dylib", else: "so"
    Path.join(dir, "lib#{name}.#{extension}")
  end

  defp build_hostile_grammars(dir) do
    sources = Path.expand("../../support/fixtures/parser_fault_grammars", __DIR__)

    for name <- ~w(aborts segv hangs null badabi) do
      compile_library!(dir, name, [Path.join(sources, "#{name}.c")])
    end

    # A real grammar under a name the parser has not compiled in, loaded the way a user-installed grammar is.
    json = Path.expand("../../../zig/vendor/grammars/json/src", __DIR__)

    compile_library!(dir, "jsondyn", [
      "-Dtree_sitter_json=tree_sitter_jsondyn",
      "-I",
      json,
      Path.join(json, "parser.c")
    ])
  end

  defp compile_library!(dir, name, args) do
    output = library_path(dir, name)

    case System.cmd("cc", ["-shared", "-fPIC", "-O1", "-o", output | args],
           stderr_to_stdout: true
         ) do
      {_, 0} -> output
      {log, status} -> flunk("cc failed to build #{name} (exit #{status}):\n#{log}")
    end
  end
end
