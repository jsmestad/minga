# Zig builds share the project-wide local cache owned by the Mix Zig compiler.
Code.require_file("../mix/compilers/minga_zig.ex", __DIR__)
Code.require_file("fixtures/highlight_fixtures.exs", __DIR__)

defmodule Minga.Bench.OpenFilePipeline do
  @moduledoc """
  Measures opening a file in a running editor, from the open to the frame that paints its syntax colors, across every
  process the work crosses.

  The highlight benchmark (`bench/highlight_pipeline.exs`) measures edits to a file that already has its colors, and
  waits out the first parse as setup. This benchmark measures that first parse and everything around it.

  Each scenario starts a real Editor on a plain text file, with a real `Minga.Parser.Pool` on a `ReleaseSafe` parser and
  a headless frontend that advertises either the native GUI or the Go TUI capabilities. It then opens each fixture with
  `MingaEditor.open_file/2`: first the fixture itself (`cold`, the first file of its language in the pool), then a copy
  (`warm`). One open is settled when the buffer has published its completed parse and the Editor has rendered what that
  caused.

  For every open it records:

    * a timeline: the parser port writes and reads (bytes, opcode), the decode of each parser message, the buffer
      accepting syntax and building its parse snapshot, the Editor handling each syntax publication, and every render
      with its stage times, its resident-store work and the bytes written to the frontend. Parser and buffer stages are
      traced with BEAM call tracing of named functions, so production code carries no benchmark hooks;
    * deterministic counts: renders, full hydrations by reason, resident rows emitted by operation, syntax
      publications, frontend packets and bytes;
    * the frontend packets of the open, as `<<byte_size::32-big, payload::binary>>` with a manifest whose
      `measure_from_packet` is the first packet of the open. The macOS replays (`--frame-staging-replay`,
      `--protocol-decode-replay` of the `NativeRenderPerformance` target) and the Go TUI replay
      (`go test ./internal/ui -run TestOpenFileReplay`) read them.

  ## Running

      MIX_ENV=test mix run bench/open_file_pipeline.exs -- --output /tmp/open_file
      MIX_ENV=test mix run bench/open_file_pipeline.exs -- --only elixir_7000 --frontends gui --reps 3

  Options:

    * `--output DIR`: where the JSON result, packets and manifests go. Default `_build/open_file_pipeline/`.
    * `--parser PATH`: the parser binary. Default: a `ReleaseSafe` build in `_build/highlight_bench/ReleaseSafe/`,
      built with `zig build install` when missing.
    * `--only NAME,...`: fixtures, such as `elixir_7000`. Default `elixir_800,elixir_7000,go_7000,markdown_7000`.
    * `--frontends gui,tui`: capability sets to capture. Default both.
    * `--reps N`: scenarios per fixture and frontend, each with a fresh editor and parser pool. Default 3.
    * `--pool-size N`: parser programs in the pool. Default `Minga.Parser.Pool.default_size/0`, as production.
    * `--typing N`: after the opens, type N characters on a new line in the middle of the warm buffer, one frame at a
      time, and capture those frames as the `typing` workload, so the frontend replays measure the cost of a keystroke
      in a colored buffer. Default 0.

  Times vary with machine load; read their minimums and medians, and compare them only within one run. Counts are
  deterministic for a given commit.
  """

  alias Minga.Bench.HighlightFixtures

  @root Path.expand("..", __DIR__)
  @default_fixtures ~w(elixir_800 elixir_7000 go_7000 markdown_7000)

  @doc "Parses arguments, runs every scenario and writes the result."
  @spec main([String.t()]) :: :ok
  def main(argv) do
    {parsed, _rest, invalid} =
      OptionParser.parse(argv,
        strict: [
          output: :string,
          parser: :string,
          only: :string,
          frontends: :string,
          reps: :integer,
          pool_size: :integer,
          typing: :integer
        ]
      )

    if invalid != [], do: raise("unknown options: #{inspect(invalid)}")

    options = %{
      output: Path.expand(parsed[:output] || Path.join([@root, "_build", "open_file_pipeline"])),
      parser: parsed[:parser] && Path.expand(parsed[:parser]),
      only: split(parsed[:only]) || @default_fixtures,
      frontends:
        (split(parsed[:frontends]) || ~w(gui tui)) |> Enum.map(&String.to_existing_atom/1),
      reps: parsed[:reps] || 3,
      pool_size: parsed[:pool_size] || Minga.Parser.Pool.default_size(),
      typing: parsed[:typing] || 0
    }

    File.mkdir_p!(options.output)
    parser = options.parser || build_parser()
    fixture_dir = Path.join(options.output, "fixtures")

    fixtures =
      fixture_dir
      |> HighlightFixtures.write!()
      |> Enum.filter(&(&1.name in options.only))

    if fixtures == [], do: raise("no fixtures match #{inspect(options.only)}")

    results = __MODULE__.Editor.run(fixtures, parser, options)
    result = %{"revision" => git_head(), "pool_size" => options.pool_size, "scenarios" => results}
    path = Path.join(options.output, "open_file_pipeline.json")
    File.write!(path, JSON.encode!(result) <> "\n")
    print_summary(results)
    IO.puts("\nWrote #{path}")
  end

  defp split(nil), do: nil
  defp split(value), do: String.split(value, ",", trim: true)

  defp build_parser do
    prefix = Path.join([@root, "_build", "highlight_bench", "ReleaseSafe"])
    binary = Path.join([prefix, "bin", "minga-parser"])

    unless File.exists?(binary) do
      args =
        ["build", "install", "-Doptimize=ReleaseSafe", "--prefix", prefix] ++ zig_target_args()

      IO.puts("Building ReleaseSafe parser: zig #{Enum.join(args, " ")}")

      case System.cmd("zig", args,
             cd: Path.join(@root, "zig"),
             env: Mix.Tasks.Compile.MingaZig.zig_env(),
             stderr_to_stdout: true
           ) do
        {_output, 0} -> :ok
        {output, status} -> raise "zig build failed (#{status}):\n#{output}"
      end
    end

    binary
  end

  # The same target pin as the Mix Zig compiler.
  defp zig_target_args do
    case {:os.type(), :erlang.system_info(:system_architecture) |> to_string()} do
      {{:unix, :darwin}, "aarch64" <> _rest} -> ["-Dtarget=aarch64-macos.15.0"]
      {{:unix, :darwin}, "x86_64" <> _rest} -> ["-Dtarget=x86_64-macos.15.0"]
      _other -> []
    end
  end

  defp git_head do
    case System.cmd("git", ["rev-parse", "--short", "HEAD"], cd: @root, stderr_to_stdout: true) do
      {sha, 0} -> String.trim(sha)
      _ -> "unknown"
    end
  end

  # ── Summary ──────────────────────────────────────────────────────────────────

  defp print_summary(results) do
    IO.puts(
      "\nOpen to colors (ms, min/median over reps). published: the buffer published its completed parse;"
    )

    IO.puts(
      "colored: the render that brought the rows up to that highlight ended; settled: every render it caused ended."
    )

    results
    |> Enum.group_by(&{&1["frontend"], &1["fixture"], &1["kind"]})
    |> Enum.sort()
    |> Enum.each(fn {{frontend, fixture, kind}, runs} ->
      t = fn key -> stat(Enum.map(runs, &get_in(&1, ["times_ms", key]))) end
      c = hd(runs)["counts"]

      IO.puts(
        "  #{pad(frontend, 4)} #{pad(fixture, 14)} #{pad(kind, 5)} " <>
          "parser_out #{t.("first_parser_write")} parser_in #{t.("last_parser_read")} " <>
          "published #{t.("published")} colored #{t.("colored")} settled #{t.("settled")} | " <>
          "renders #{c["renders"]} hydrations #{inspect(c["hydrations"])} rows #{inspect(c["rows_emitted"])} " <>
          "packets #{c["packets"]} bytes #{c["frontend_bytes"]}"
      )
    end)
  end

  defp stat(values) do
    values = Enum.reject(values, &is_nil/1)

    case values do
      [] -> "-"
      _ -> "#{Enum.min(values)}/#{Enum.at(Enum.sort(values), div(length(values), 2))}"
    end
  end

  defp pad(value, width), do: String.pad_trailing(to_string(value), width)
end

defmodule Minga.Bench.OpenFilePipeline.Editor do
  @moduledoc """
  The editor scenarios of `Minga.Bench.OpenFilePipeline`.

  `Minga.Test.EditorCase.start_editor/2` supervises the editor under the calling ExUnit test, so each scenario runs as
  one test of a generated ExUnit module, which stops the editor, the parser pool and the parser OS processes after it.
  """

  alias Minga.Buffer.Syntax
  alias Minga.Events.BufferSyntaxEvent
  alias Minga.Test.EditorCase
  alias Minga.Test.HeadlessPort
  alias Minga.Test.Storyboard.ParserRelay
  alias MingaEditor.Frontend.Capabilities

  @width 220
  @height 60
  @settle_timeout_ms 60_000

  @capabilities %{
    gui: %Capabilities{
      frontend_type: :native_gui,
      float_support: :native,
      image_support: :native,
      semantic_ui: true
    },
    tui: %Capabilities{frontend_type: :tui, semantic_ui: true}
  }

  @telemetry_events [
    [:minga, :render, :pipeline, :stop],
    [:minga, :render, :stage, :stop],
    [:minga, :render, :full_hydration],
    [:minga, :render, :resident_work],
    [:minga, :port, :emit, :stop]
  ]

  # Traced with call timestamps; `:return` also traces the return, which gives the call's duration.
  @traced [
    {Minga.Parser.PortLifecycle, :write, 2, :call},
    {Minga.Parser.Worker, :handle_info, 2, :return},
    {Minga.Parser.Protocol, :decode_event, 1, :return},
    {Minga.Buffer.Process, :handle_info, 2, :return},
    {MingaEditor, :handle_info, 2, :return}
  ]

  @doc "Runs every scenario and returns one result map per open."
  @spec run([map()], Path.t(), map()) :: [map()]
  def run(fixtures, parser, options) do
    Minga.Git.Stub.ensure_table()
    Minga.Test.ProjectSearchStub.ensure_table()
    Minga.Tool.Installer.Stub.ensure_table()
    {:ok, collector} = Agent.start_link(fn -> [] end)

    scenarios =
      for frontend <- options.frontends, fixture <- fixtures, rep <- 1..options.reps do
        %{frontend: frontend, fixture: fixture, rep: rep}
      end

    :persistent_term.put({__MODULE__, :scenarios}, scenarios)

    :persistent_term.put(
      {__MODULE__, :context},
      %{
        collector: collector,
        parser: parser,
        output: options.output,
        pool_size: options.pool_size,
        typing: options.typing
      }
    )

    ExUnit.start(autorun: false, capture_log: true, timeout: :infinity, exclude: [], seed: 0)
    Code.compile_quoted(test_module())
    %{failures: failures} = ExUnit.run()
    if failures > 0, do: raise("#{failures} open scenario(s) failed")

    results = collector |> Agent.get(& &1) |> Enum.reverse() |> List.flatten()
    Agent.stop(collector)
    results
  end

  defp test_module do
    quote do
      defmodule Minga.Bench.OpenFilePipeline.EditorTest do
        @moduledoc false
        # Spawns parser OS processes, traces calls and attaches global telemetry handlers.
        use ExUnit.Case, async: false

        for {scenario, index} <-
              Enum.with_index(
                :persistent_term.get({Minga.Bench.OpenFilePipeline.Editor, :scenarios})
              ) do
          @tag scenario: index
          test "#{scenario.frontend} #{scenario.fixture.name} rep #{scenario.rep}", %{
            scenario: index
          } do
            Minga.Bench.OpenFilePipeline.Editor.run_scenario(index)
          end
        end
      end
    end
  end

  @doc "Runs one scenario inside its ExUnit test and stores its results."
  @spec run_scenario(non_neg_integer()) :: :ok
  def run_scenario(index) do
    scenario = Enum.at(:persistent_term.get({__MODULE__, :scenarios}), index)
    context = :persistent_term.get({__MODULE__, :context})
    IO.puts("Open: #{scenario.frontend} #{scenario.fixture.name} rep #{scenario.rep}")

    handler_id = "open-file-pipeline-#{System.unique_integer([:positive])}"

    :ok =
      :telemetry.attach_many(
        handler_id,
        @telemetry_events,
        &__MODULE__.handle_telemetry/4,
        self()
      )

    try do
      env = start(scenario, context)

      results =
        for kind <- [:cold, :warm] do
          path = target_path(scenario.fixture, kind, env.dir)
          result = measure(env, path, kind)
          write_capture(result, env, scenario, kind, context.output)
          Map.drop(result, [:packets, :measure_from_packet])
        end

      results =
        if context.typing > 0 do
          result = measure_typing(env, context.typing)
          write_capture(result, env, scenario, :typing, context.output)
          results ++ [Map.drop(result, [:packets, :measure_from_packet])]
        else
          results
        end

      Agent.update(context.collector, &[results | &1])
    after
      :telemetry.detach(handler_id)
    end

    :ok
  end

  @doc false
  @spec handle_telemetry([atom()], map(), map(), pid()) :: :ok
  def handle_telemetry(event, measurements, metadata, pid) do
    send(pid, {:bench_telemetry, event, System.monotonic_time(), measurements, metadata})
    :ok
  end

  # ── Setup ────────────────────────────────────────────────────────────────────

  defp start(scenario, context) do
    dir = Path.join(System.tmp_dir!(), "open_file_pipeline_#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)
    start_path = Path.join(dir, "start.txt")
    File.write!(start_path, "start\n")

    name = :"open_file_pipeline_parser_#{System.unique_integer([:positive])}"

    manager =
      ExUnit.Callbacks.start_supervised!(
        {Minga.Parser.Pool, name: name, parser_path: context.parser, size: context.pool_size}
      )

    ctx =
      EditorCase.start_editor("start\n",
        file_path: start_path,
        parser_manager: manager,
        width: @width,
        height: @height,
        capabilities: Map.fetch!(@capabilities, scenario.frontend),
        # The port records every packet from the editor's first frame, so a replay starts with the theme.
        record_packets: true,
        # A real frontend's port admits a frame and writes it out; it does not decode it on the editor's call.
        record_only: true
      )

    # The manager subscribed to the default events registry; each test editor has its own, so the relay forwards
    # this editor's buffer changes to the parser, as the storyboard harness does.
    ExUnit.Callbacks.start_supervised!(
      {ParserRelay, registry: ctx.events_registry, parser: manager}
    )

    start_syntax_relay(ctx.events_registry)

    sync(ctx.editor)
    drain()

    %{
      ctx: ctx,
      dir: dir,
      manager: manager,
      frontend: scenario.frontend
    }
  end

  # Every open uses its own path: a buffer opened by path outlives its scenario's editor, so a second open of the same
  # path would find that buffer instead of loading the file.
  defp target_path(fixture, kind, dir) do
    copy = Path.join(dir, "#{kind}_" <> Path.basename(fixture.path))
    File.cp!(fixture.path, copy)
    copy
  end

  # ── One open ─────────────────────────────────────────────────────────────────

  defp measure(env, path, kind) do
    %{ctx: ctx} = env
    sync(ctx.editor)
    measure_from = length(HeadlessPort.packets(ctx.port))
    drain()

    tracer = start_tracer()
    started = System.monotonic_time()
    :ok = open(ctx.editor, path)
    opened = System.monotonic_time()
    buffer = EditorCase.editor_state(ctx).workspace.buffers.active
    {events, published} = await_completed_parse(buffer, [], deadline())

    # The buffer answers a call only after it finished publishing, so the Editor's copy of the publication is queued by
    # then. The Editor answers the next call only after handling it and rendering what it caused.
    _ = Minga.Buffer.Process.sync_revision(buffer)
    sync(ctx.editor)
    _ = :sys.get_state(ctx.port)
    settled = System.monotonic_time()
    traces = stop_tracer(tracer)
    events = Enum.reverse(collect(events)) ++ traces
    events = Enum.sort_by(events, &elem(&1, 1))

    open_packets = ctx.port |> HeadlessPort.packets() |> Enum.drop(measure_from)

    timeline = timeline(events, started)
    renders = Enum.filter(timeline, &(&1["event"] == "render"))
    published_ms = ms(published - started)

    colored =
      Enum.find(renders, fn render ->
        render["ended_ms"] >= published_ms and Map.has_key?(render, "resident_work")
      end) || Enum.find(renders, &(&1["ended_ms"] >= published_ms))

    parser_writes = Enum.filter(timeline, &(&1["event"] == "parser_write"))
    parser_reads = Enum.filter(timeline, &(&1["event"] == "parser_read"))

    worker = Minga.Parser.Manager.worker_for(buffer, env.manager)

    %{
      "frontend" => Atom.to_string(env.frontend),
      "parser_worker" => inspect(worker),
      "fixture" =>
        path |> Path.basename() |> String.replace(~r/^(cold|warm)_/, "") |> Path.rootname(),
      "kind" => Atom.to_string(kind),
      "lines" => path |> File.read!() |> :binary.matches("\n") |> length(),
      "times_ms" => %{
        "open_returned" => ms(opened - started),
        "first_parser_write" => first_at(parser_writes),
        "last_parser_read" => last_at(parser_reads),
        "published" => published_ms,
        "colored" => colored && colored["ended_ms"],
        "settled" => ms(settled - started)
      },
      "counts" => counts(timeline, open_packets),
      "timeline" => timeline,
      packets: open_packets,
      measure_from_packet: 0
    }
  end

  # Types `count` characters on a new line in the middle of the active buffer, waiting for each key's frame, as a
  # person typing slower than the editor renders would. The frames that follow, including the parser's restyles, are
  # the captured typing workload.
  defp measure_typing(env, count) do
    %{ctx: ctx} = env
    lines = Minga.Buffer.Process.line_count(EditorCase.editor_state(ctx).workspace.buffers.active)
    keys(ctx, "#{div(lines, 2)}Go")
    settle_frames(ctx)
    measure_from = length(HeadlessPort.packets(ctx.port))

    samples =
      for index <- 0..(count - 1) do
        char = Enum.at(~c"defmodule typing do", rem(index, 19))
        ref = HeadlessPort.prepare_await(ctx.port)
        started = System.monotonic_time()
        send(ctx.editor, {:minga_input, {:key_press, char, 0}})
        {:ok, _snapshot} = HeadlessPort.collect_frame(ref, 15_000)
        ms(System.monotonic_time() - started)
      end

    keys(ctx, "<Esc>")
    settle_frames(ctx)
    packets = ctx.port |> HeadlessPort.packets() |> Enum.drop(measure_from)
    sorted = Enum.sort(samples)

    %{
      "frontend" => Atom.to_string(env.frontend),
      "fixture" => "typing",
      "kind" => "typing",
      "times_ms" => %{
        "key_to_frame_p50" => Enum.at(sorted, div(length(sorted), 2)),
        "key_to_frame_p99" =>
          Enum.at(sorted, min(length(sorted) - 1, div(length(sorted) * 99, 100))),
        "key_to_frame_max" => List.last(sorted)
      },
      "counts" => %{
        "keys" => count,
        "packets" => length(packets),
        "frontend_bytes" => packets |> Enum.map(&byte_size/1) |> Enum.sum()
      },
      "timeline" => [],
      packets: packets,
      measure_from_packet: 0
    }
  end

  defp keys(ctx, sequence), do: EditorCase.send_keys_sync(ctx, sequence)

  # Waits until the parser's results for the latest edit have been rendered: the buffer answers a call only after it
  # has published, and the Editor answers only after rendering what that caused.
  defp settle_frames(ctx) do
    buffer = EditorCase.editor_state(ctx).workspace.buffers.active
    _ = Minga.Buffer.Process.sync_revision(buffer)
    sync(ctx.editor)
    _ = :sys.get_state(ctx.port)
    :ok
  end

  defp open(editor, path) do
    case MingaEditor.open_file(editor, path) do
      :ok -> :ok
      {:ok, _} -> :ok
      other -> raise "open failed: #{inspect(other)}"
    end
  end

  defp deadline, do: System.monotonic_time(:millisecond) + @settle_timeout_ms

  # Stamps each syntax publication the moment it arrives. The benchmark process itself calls the Editor, which can be
  # busy rendering for a long time; a publication waiting in its mailbox meanwhile would be stamped late.
  defp start_syntax_relay(registry) do
    parent = self()

    relay =
      spawn_link(fn ->
        :ok = Minga.Events.subscribe(:buffer_syntax_changed, registry: registry)
        send(parent, :syntax_relay_ready)
        relay_syntax(parent)
      end)

    receive do
      :syntax_relay_ready -> relay
    after
      5_000 -> raise "syntax relay did not subscribe"
    end
  end

  defp relay_syntax(parent) do
    receive do
      {:minga_event, :buffer_syntax_changed, %BufferSyntaxEvent{buffer: buffer, syntax: syntax}} ->
        settled? = Syntax.parse_settled?(syntax) and Syntax.completed(syntax) != nil
        send(parent, {:syntax_seen, System.monotonic_time(), buffer, settled?})
        relay_syntax(parent)

      _other ->
        relay_syntax(parent)
    end
  end

  defp await_completed_parse(buffer, acc, deadline) do
    remaining = max(deadline - System.monotonic_time(:millisecond), 0)

    receive do
      {:syntax_seen, at, ^buffer, settled?} ->
        acc = [{:syntax_published, at, %{settled: settled?}} | acc]
        if settled?, do: {acc, at}, else: await_completed_parse(buffer, acc, deadline)

      {:bench_telemetry, event, at, measurements, metadata} ->
        await_completed_parse(
          buffer,
          [{:telemetry, at, event, measurements, metadata} | acc],
          deadline
        )

      _other ->
        await_completed_parse(buffer, acc, deadline)
    after
      remaining -> raise "no completed parse within #{@settle_timeout_ms} ms"
    end
  end

  defp collect(acc) do
    receive do
      {:bench_telemetry, event, at, measurements, metadata} ->
        collect([{:telemetry, at, event, measurements, metadata} | acc])

      {:syntax_seen, at, _buffer, settled?} ->
        collect([{:syntax_published, at, %{settled: settled?}} | acc])

      _other ->
        collect(acc)
    after
      0 -> acc
    end
  end

  defp drain do
    receive do
      _ -> drain()
    after
      0 -> :ok
    end
  end

  defp sync(editor), do: GenServer.call(editor, :api_mode, 60_000) && :ok

  # ── Timeline ─────────────────────────────────────────────────────────────────

  # Folds stage, hydration, resident-work and emit telemetry into the render they belong to, which ends with its
  # pipeline stop. Traced calls and syntax publications stay their own entries.
  defp timeline(events, started) do
    {entries, pending} =
      Enum.reduce(events, {[], %{}}, fn event, {entries, pending} ->
        fold_event(event, started, entries, pending)
      end)

    entries =
      if pending == %{}, do: entries, else: [Map.put(pending, "event", "unattributed") | entries]

    Enum.reverse(entries)
  end

  # The pipeline span is reported twice per render; the second stop carries no stage of its own.
  defp fold_event(
         {:telemetry, _at, [:minga, :render, :pipeline, :stop], _m, _meta},
         _started,
         entries,
         pending
       )
       when pending == %{},
       do: {entries, pending}

  defp fold_event(
         {:telemetry, at, [:minga, :render, :pipeline, :stop], m, _meta},
         started,
         entries,
         pending
       ) do
    render =
      pending
      |> Map.merge(%{
        "event" => "render",
        "ended_ms" => ms(at - started),
        "duration_ms" => ms(m.duration)
      })

    {[render | entries], %{}}
  end

  defp fold_event(
         {:telemetry, _at, [:minga, :render, :stage, :stop], m, meta},
         _started,
         entries,
         pending
       ) do
    stages = Map.get(pending, "stages_ms", %{})
    stage = to_string(meta[:stage])

    {entries,
     Map.put(
       pending,
       "stages_ms",
       Map.update(stages, stage, ms(m.duration), &(&1 + ms(m.duration)))
     )}
  end

  defp fold_event(
         {:telemetry, _at, [:minga, :render, :full_hydration], _m, meta},
         _started,
         entries,
         pending
       ),
       do:
         {entries,
          Map.update(
            pending,
            "hydrations",
            [to_string(meta[:reason])],
            &(&1 ++ [to_string(meta[:reason])])
          )}

  defp fold_event(
         {:telemetry, _at, [:minga, :render, :resident_work], m, meta},
         _started,
         entries,
         pending
       ) do
    work = Map.merge(m, %{operation: meta[:operation]})
    {entries, Map.update(pending, "resident_work", [work], &(&1 ++ [work]))}
  end

  defp fold_event(
         {:telemetry, _at, [:minga, :port, :emit, :stop], m, meta},
         _started,
         entries,
         pending
       ) do
    emit = %{"bytes" => meta[:byte_count], "ms" => ms(m.duration)}
    {entries, Map.update(pending, "emits", [emit], &(&1 ++ [emit]))}
  end

  defp fold_event({:syntax_published, at, meta}, started, entries, pending),
    do:
      {[
         %{"event" => "syntax_published", "at_ms" => ms(at - started), "settled" => meta.settled}
         | entries
       ], pending}

  defp fold_event({:trace, at, entry}, started, entries, pending),
    do: {[Map.put(entry, "at_ms", ms(at - started)) | entries], pending}

  defp fold_event(_other, _started, entries, pending), do: {entries, pending}

  defp counts(timeline, packets) do
    renders = Enum.filter(timeline, &(&1["event"] == "render"))
    work = Enum.flat_map(renders, &Map.get(&1, "resident_work", []))

    %{
      "renders" => length(renders),
      "hydrations" =>
        renders |> Enum.flat_map(&Map.get(&1, "hydrations", [])) |> Enum.frequencies(),
      "rows_emitted" =>
        work
        |> Enum.group_by(&to_string(&1.operation))
        |> Map.new(fn {op, list} ->
          {op, list |> Enum.map(&Map.get(&1, :rows_emitted, 0)) |> Enum.sum()}
        end),
      "syntax_publications" => Enum.count(timeline, &(&1["event"] == "syntax_published")),
      "parser_writes" => Enum.count(timeline, &(&1["event"] == "parser_write")),
      "parser_reads" => Enum.count(timeline, &(&1["event"] == "parser_read")),
      "parser_bytes_in" =>
        timeline
        |> Enum.filter(&(&1["event"] == "parser_read"))
        |> Enum.map(& &1["bytes"])
        |> Enum.sum(),
      "packets" => length(packets),
      "frontend_bytes" => packets |> Enum.map(&byte_size/1) |> Enum.sum()
    }
  end

  defp first_at([]), do: nil
  defp first_at([first | _]), do: first["at_ms"]
  defp last_at([]), do: nil
  defp last_at(list), do: List.last(list)["at_ms"]

  defp ms(native),
    do: Float.round(System.convert_time_unit(native, :native, :microsecond) / 1000, 2)

  # ── Tracing ──────────────────────────────────────────────────────────────────

  # Traces only the named functions, and only the calls that belong to the open: parser port writes and reads,
  # message decodes, the buffer taking syntax or building a snapshot, and the Editor handling a syntax publication.
  defp start_tracer do
    parent = self()
    tracer = spawn_link(fn -> trace_loop(parent, %{}, []) end)
    _ = :erlang.trace(:all, true, [:call, :monotonic_timestamp, {:tracer, tracer}])

    for {mod, fun, arity, mode} <- @traced do
      Code.ensure_loaded!(mod)
      spec = if mode == :return, do: [{:_, [], [{:return_trace}]}], else: [{:_, [], []}]
      1 = :erlang.trace_pattern({mod, fun, arity}, spec, [:local])
    end

    tracer
  end

  defp stop_tracer(tracer) do
    _ = :erlang.trace(:all, false, [:call])

    for {mod, fun, arity, _mode} <- @traced,
        do: :erlang.trace_pattern({mod, fun, arity}, false, [:local])

    send(tracer, {:done, self()})

    receive do
      {:trace_events, events} -> events
    after
      10_000 -> raise "tracer did not answer"
    end
  end

  defp trace_loop(parent, open, events) do
    receive do
      {:trace_ts, pid, :call, {mod, fun, args}, ts} ->
        case classify(mod, fun, args) do
          nil ->
            trace_loop(parent, open, events)

          {:instant, entry} ->
            trace_loop(parent, open, [{:trace, ts, entry} | events])

          {:span, entry} ->
            trace_loop(
              parent,
              Map.update(open, {pid, mod, fun}, [{ts, entry}], &[{ts, entry} | &1]),
              events
            )
        end

      {:trace_ts, pid, :return_from, {mod, fun, _arity}, _result, ts} ->
        case Map.get(open, {pid, mod, fun}, []) do
          [{started, entry} | rest] ->
            entry = Map.put(entry, "duration_ms", ms(ts - started))

            trace_loop(parent, Map.put(open, {pid, mod, fun}, rest), [
              {:trace, started, entry} | events
            ])

          [] ->
            trace_loop(parent, open, events)
        end

      {:done, from} ->
        send(from, {:trace_events, Enum.reverse(events)})

      _other ->
        trace_loop(parent, open, events)
    end
  end

  defp classify(Minga.Parser.PortLifecycle, :write, [_port, commands]) do
    binary = IO.iodata_to_binary(commands)

    {:instant,
     %{"event" => "parser_write", "bytes" => byte_size(binary), "opcode" => first_byte(binary)}}
  end

  defp classify(Minga.Parser.Worker, :handle_info, [{_port, {:data, data}}, _state]),
    do:
      {:span,
       %{"event" => "parser_read", "bytes" => byte_size(data), "opcode" => first_byte(data)}}

  defp classify(Minga.Parser.Protocol, :decode_event, [data]) when byte_size(data) > 4_096,
    do:
      {:span,
       %{"event" => "parser_decode", "bytes" => byte_size(data), "opcode" => first_byte(data)}}

  defp classify(Minga.Buffer.Process, :handle_info, [{:deliver_syntax, delivery}, _state]),
    do: {:span, %{"event" => "buffer_take_syntax", "delivery" => delivery_kind(delivery)}}

  defp classify(Minga.Buffer.Process, :handle_info, [{:request_sync_snapshot, _, _, _}, _state]),
    do: {:span, %{"event" => "buffer_parse_snapshot"}}

  defp classify(MingaEditor, :handle_info, [
         {:minga_event, :buffer_syntax_changed, _event},
         _state
       ]),
       do: {:span, %{"event" => "editor_take_syntax"}}

  defp classify(_mod, _fun, _args), do: nil

  defp first_byte(<<byte, _rest::binary>>), do: "0x" <> Integer.to_string(byte, 16)
  defp first_byte(_), do: nil

  defp delivery_kind(delivery) when is_tuple(delivery), do: to_string(elem(delivery, 0))
  defp delivery_kind(_delivery), do: "other"

  # ── Capture ──────────────────────────────────────────────────────────────────

  defp write_capture(result, env, scenario, kind, output) do
    dir = Path.join(output, "captures")
    File.mkdir_p!(dir)
    name = "#{scenario.frontend}_#{scenario.fixture.name}_#{kind}_rep#{scenario.rep}"

    # The replays build their starting state from the packets before `measure_from_packet`, so the capture carries
    # every packet the frontend has seen, and the open's own packets are the last ones.
    all = HeadlessPort.packets(env.ctx.port)

    File.write!(
      Path.join(dir, "#{name}.packets"),
      Enum.map(all, &[<<byte_size(&1)::32-big>>, &1])
    )

    manifest = %{
      workload: name,
      frontend: scenario.frontend,
      viewport: "#{@width}x#{@height}",
      measure_from_packet: length(all) - length(result.packets),
      packet_count: length(all)
    }

    File.write!(Path.join(dir, "#{name}.json"), JSON.encode!(manifest) <> "\n")
  end
end

Minga.Bench.OpenFilePipeline.main(System.argv() |> Enum.drop_while(&(&1 == "--")))
