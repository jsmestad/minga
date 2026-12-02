# Zig builds share the project-wide local cache owned by the Mix Zig compiler.
Code.require_file("../mix/compilers/minga_zig.ex", __DIR__)
Code.require_file("fixtures/highlight_fixtures.exs", __DIR__)

defmodule Minga.Bench.HighlightPipeline do
  @moduledoc """
  Highlighting cost from an edit to restyled rows, as repeatable counts plus informational times (#4472).

  Counts gate, times inform. Every count here is deterministic for a given commit: the check in
  `bench/check_latency_budgets.exs --highlight-counts` fails when a gated count exceeds its budget in
  `bench/latency_budgets.json` or differs between runs. Times vary several-fold with machine load; read their
  minimums, and compare them only within one run or across alternating rounds on one machine.

  Two layers, one run:

    * Parser: `zig build highlight-bench` replays the parser's `edit_buffer` work for every edit of every
      fixture. Every edit runs the full highlight query on the incrementally reparsed tree. It reports
      query-cursor matches and captures per result kind, spans, bytes per message, and stage times. After each
      edit it also makes one text-object target request and one document symbols request on the edited tree
      (#4477) and reports their work under `requests`; an edit itself computes neither.
    * Editor: a real Editor (`Minga.Test.EditorCase`, headless frontend, 140x50) with a real `Minga.Parser.Manager` on a `ReleaseSafe` parser and the storyboard `ParserRelay`. Each edit is typed as keys. It reports full hydrations and their reasons, resident rows emitted by operation, renders, parses, the candidate lines a parse result's restyle hashed (`:restyle_candidates`), render stage times and the time from the key to settled highlights, with wrapping off and on. A burst types 20 edits 50 ms apart and reports the time from the last key to settled highlights, how many parses ran and the deepest Editor mailbox seen. On `elixir_7000`, a fake language server attached to the buffer answers semantic token requests with about four tokens per line: `semantic_response` is a response that changes the tokens of two lines, `semantic_edit` the middle edit with tokens attached, `agent_write` an agent's write the buffer adopts that changes the middle edit's line; the first two also report the words of the buffer's semantic layer, which is what a changed layer sends to the renderer.

  Settled means: the buffer's publication of its completed parse of its latest change sequence has reached the
  Editor and the Editor has finished the renders it caused. The headless frontend renders synchronously, so a call
  to the Editor after that publication reaches it is the barrier; no quiet period is used.

  The fixtures come from `bench/fixtures/highlight_fixtures.exs`; see its moduledoc for the edits.

  ## Running

      MIX_ENV=test mix run bench/highlight_pipeline.exs
      MIX_ENV=test mix run bench/highlight_pipeline.exs --profile ci --output /tmp/highlight.json

  The first run builds a `ReleaseSafe` parser and the benchmark binary into `_build/highlight_bench/` with
  `zig build` (several minutes cold, cached afterwards). `--parser PATH` and `--bench-binary PATH` use existing
  binaries instead.

  Options:

    * `--profile full|ci`: repetitions. `full` (default) repeats every parser edit 20 times and every editor
      edit 5 times; `ci` runs 5 and 2, and one burst per fixture. The count gate needs at least two
      repetitions of every record, because each record's `stable` flag compares its own repetitions.
    * `--only NAME,...`: fixtures to run, such as `elixir_7000`. Default: all ten.
    * `--skip-parser`, `--skip-editor`, `--skip-burst`: leave out a layer.
    * `--output PATH`: where the JSON result goes. Default `_build/highlight_bench/highlight_pipeline.json`.
    * `--update-baseline`: also write the gated counts and fixture digests to
      `bench/baselines/highlight_counts.json`. Do this only in a change that moves the measured path, and give
      the reason in the pull request.
    * `--write-fixtures DIR`: write the fixtures and edit scripts to DIR and stop.

  Prints `METRIC` lines for CI to track: `highlight_count_*` are the gated counts, the rest are times in
  milliseconds (editor) or microseconds (parser).
  """

  alias Minga.Bench.HighlightFixtures

  @root Path.expand("..", __DIR__)
  @build_dir Path.join([@root, "_build", "highlight_bench"])
  @baseline_path Path.join([__DIR__, "baselines", "highlight_counts.json"])

  @profiles %{
    "full" => %{parser_iterations: 20, parser_warmup: 3, editor_reps: 5, burst_reps: 3},
    "ci" => %{parser_iterations: 5, parser_warmup: 1, editor_reps: 2, burst_reps: 1}
  }

  @gated_fixture "elixir_7000"
  # The one-character edits: three literal edits, and the open string, which changes highlights on two lines.
  # Then a semantic token response that changes the tokens of two lines, and the middle edit with tokens attached.
  @candidate_gated_edits [
    "start",
    "middle",
    "end",
    "open_string",
    "semantic_response",
    "semantic_edit",
    "agent_write"
  ]

  @typedoc "Parsed command-line options."
  @type options :: %{
          profile: map(),
          profile_name: String.t(),
          only: [String.t()] | nil,
          parser?: boolean(),
          editor?: boolean(),
          burst?: boolean(),
          output: Path.t(),
          update_baseline?: boolean(),
          parser: Path.t() | nil,
          bench_binary: Path.t() | nil
        }

  @doc "Runs the benchmark from command-line arguments."
  @spec main([String.t()]) :: :ok
  def main(argv) do
    {parsed, _rest} =
      OptionParser.parse!(argv,
        strict: [
          profile: :string,
          only: :string,
          skip_parser: :boolean,
          skip_editor: :boolean,
          skip_burst: :boolean,
          output: :string,
          update_baseline: :boolean,
          write_fixtures: :string,
          parser: :string,
          bench_binary: :string
        ]
      )

    case Keyword.fetch(parsed, :write_fixtures) do
      {:ok, dir} -> write_fixtures_only(dir)
      :error -> run(options(parsed))
    end
  end

  defp options(parsed) do
    profile_name = Keyword.get(parsed, :profile, "full")

    %{
      profile: Map.fetch!(@profiles, profile_name),
      profile_name: profile_name,
      only: parsed |> Keyword.get(:only) |> split_list(),
      parser?: not Keyword.get(parsed, :skip_parser, false),
      editor?: not Keyword.get(parsed, :skip_editor, false),
      burst?: not Keyword.get(parsed, :skip_burst, false),
      output:
        Keyword.get(parsed, :output, Path.join(@build_dir, "highlight_pipeline.json"))
        |> Path.expand(),
      update_baseline?: Keyword.get(parsed, :update_baseline, false),
      parser: Keyword.get(parsed, :parser, System.get_env("MINGA_BENCH_PARSER")),
      bench_binary:
        Keyword.get(parsed, :bench_binary, System.get_env("MINGA_BENCH_HIGHLIGHT_BINARY"))
    }
  end

  defp split_list(nil), do: nil
  defp split_list(value), do: String.split(value, ",", trim: true)

  defp write_fixtures_only(dir) do
    for fixture <- HighlightFixtures.write!(dir) do
      IO.puts("#{fixture.path}\t#{line_count(fixture.content)} lines\t#{fixture.sha256}")
    end

    :ok
  end

  @doc "Runs every selected layer and writes the result."
  @spec run(options()) :: :ok
  def run(options) do
    fixtures =
      [@build_dir, "fixtures"]
      |> Path.join()
      |> HighlightFixtures.write!()
      |> Enum.filter(&(options.only == nil or &1.name in options.only))

    {parser_path, bench_path} = ensure_binaries(options)

    parser_records =
      if options.parser?, do: run_parser_bench(bench_path, fixtures, options), else: []

    {editor_records, burst_records} =
      if options.editor? or options.burst?,
        do: Minga.Bench.HighlightPipeline.Editor.run(fixtures, parser_path, options),
        else: {[], []}

    result = %{
      "schema" => "minga.highlight_pipeline.v1",
      "generated_at" => DateTime.utc_now() |> DateTime.to_iso8601(),
      "commit" => git_head(),
      "profile" => options.profile_name,
      "parser_binary" => parser_path,
      "fixtures" =>
        Map.new(fixtures, fn f ->
          {f.name,
           %{
             "sha256" => f.sha256,
             "lines" => line_count(f.content),
             "bytes" => byte_size(f.content)
           }}
        end),
      "parser" => parser_records,
      "editor" => editor_records,
      "burst" => burst_records,
      "gated" => gated_counts(parser_records, editor_records)
    }

    File.mkdir_p!(Path.dirname(options.output))
    File.write!(options.output, JSON.encode!(result) <> "\n")
    print_summary(result)
    print_metrics(result)
    IO.puts("Wrote #{options.output}")
    if options.update_baseline?, do: write_baseline(result, options)
    :ok
  end

  # ── Binaries ─────────────────────────────────────────────────────────────────

  defp ensure_binaries(%{parser: parser, bench_binary: bench})
       when is_binary(parser) and is_binary(bench),
       do: {Path.expand(parser), Path.expand(bench)}

  defp ensure_binaries(options) do
    prefix = Path.join(@build_dir, "ReleaseSafe")

    args =
      [
        "build",
        "install",
        "highlight-bench-install",
        "-Doptimize=ReleaseSafe",
        "--prefix",
        prefix
      ] ++
        zig_target_args()

    IO.puts("Building ReleaseSafe parser and highlight benchmark: zig #{Enum.join(args, " ")}")

    case System.cmd("zig", args,
           cd: Path.join(@root, "zig"),
           env: Mix.Tasks.Compile.MingaZig.zig_env(),
           stderr_to_stdout: true
         ) do
      {_output, 0} -> :ok
      {output, status} -> raise "zig build failed (#{status}):\n#{output}"
    end

    {Path.expand(options.parser || Path.join([prefix, "bin", "minga-parser"])),
     Path.expand(options.bench_binary || Path.join([prefix, "bin", "highlight-bench"]))}
  end

  # The same target pin as the Mix Zig compiler: Zig 0.16 cannot detect newer macOS versions as a native target.
  defp zig_target_args do
    case {:os.type(), :erlang.system_info(:system_architecture) |> to_string()} do
      {{:unix, :darwin}, "aarch64" <> _rest} -> ["-Dtarget=aarch64-macos.15.0"]
      {{:unix, :darwin}, "x86_64" <> _rest} -> ["-Dtarget=x86_64-macos.15.0"]
      _other -> []
    end
  end

  # ── Parser layer ─────────────────────────────────────────────────────────────

  defp run_parser_bench(bench_path, fixtures, options) do
    Enum.flat_map(fixtures, fn fixture ->
      IO.puts("Parser: #{fixture.name}")

      args = [
        "--fixture",
        fixture.path,
        "--language",
        fixture.language,
        "--edits",
        fixture.edits_path,
        "--iterations",
        Integer.to_string(options.profile.parser_iterations),
        "--warmup",
        Integer.to_string(options.profile.parser_warmup)
      ]

      case System.cmd(bench_path, args, stderr_to_stdout: false) do
        {output, 0} ->
          output
          |> String.split("\n", trim: true)
          |> Enum.map(&parser_record(&1, fixture))

        {output, status} ->
          raise "highlight-bench failed on #{fixture.name} (#{status}):\n#{output}"
      end
    end)
  end

  defp parser_record(line, fixture) do
    line
    |> JSON.decode!()
    |> Map.put("fixture", fixture.name)
    |> check_requests_counted!()
    |> check_injected_parses_counted!()
  end

  # Positive control for the per-edit zeros: on the gated fixture the target request finds a function and both
  # requests count query work. If they did not, a removed or renamed counter would make every gated zero pass, so
  # the run stops instead.
  defp check_requests_counted!(%{"fixture" => @gated_fixture} = record) do
    requests = record["counts"]["requests"]
    target = requests["textobject_target"]
    symbols = requests["document_symbols"]

    if target["found"] != true or target["captures"] == 0 or symbols["captures"] == 0 do
      raise "#{@gated_fixture}/#{record["edit"]}: the text-object target and symbols requests counted no work " <>
              "(#{inspect(requests)}); the per-edit zeros would prove nothing"
    end

    record
  end

  defp check_requests_counted!(record), do: record

  # Positive control for the per-edit injected_parses budgets (#4487, #4524): a parse of a Markdown or Elixir
  # fixture from nothing parses every injected layer. If it counted none, a removed or renamed counter would read 0
  # on every edit and pass its budget, so the run stops instead.
  defp check_injected_parses_counted!(%{"fixture" => fixture, "edit" => "cold"} = record) do
    if injected_fixture?(fixture) and record["counts"]["injected_parses"] == 0 do
      raise "#{record["fixture"]}/cold: a parse from nothing counted no injected parses " <>
              "(#{inspect(record["counts"])}); the per-edit budgets would prove nothing"
    end

    record
  end

  defp check_injected_parses_counted!(record), do: record

  # ── Gated counts ─────────────────────────────────────────────────────────────

  @doc """
  The counts the budget check gates, by metric name.

    * `editor.<fixture>.<wrap>.<edit>.full_hydrations` for every editor edit: a parse result must restyle rows,
      never rebuild and resend the document.
    * `editor.elixir_7000.<wrap>.middle.rows_emitted`: resident rows emitted for a one-character edit that
      changes highlights on one line, the edit's own frame plus the restyle after its parse.
    * `editor.elixir_7000.<wrap>.<edit>.candidate_lines` for the one-character edits `start`, `middle`, `end` and `open_string`: lines the restyles after the edit hashed, so a change that hashes lines whose highlights did not change fails (#4475).
    * `editor.elixir_7000.nowrap.agent_write.candidate_lines`: lines hashed after an agent's write that changes one line, with tokens attached; the buffer describes the write, so nothing hydrates and only that line is hashed (#4475).
    * `editor.elixir_7000.nowrap.semantic_response.candidate_lines` and `.semantic_edit.candidate_lines`: with a fake language server's semantic tokens on every line (about four per line), the lines hashed when a token response changes the tokens of two lines, and when the middle edit is typed with tokens attached (#4475, slice 4).
    * `parser.elixir_7000.<edit>.highlights.captures`: captures the highlight query visits per edit, so a change
      that makes the full query more expensive fails.
    * `parser.elixir_7000.<edit>.textobject_positions.captures` and `.symbols.captures`: captures the
      text-object positions and document symbols queries visit per edit. An edit runs neither (#4477), so
      both are budgeted at 0.
    * `parser.elixir_7000.<edit>.requests.textobject_target.captures` and
      `.requests.document_symbols.captures`: the same queries' work when the editor asks for a target or for
      symbols. These are the positive control for the zeros above: if the counters stopped seeing the queries,
      these would read 0 too, and the gate fails a count that is 0 where the baseline is not.
    * `parser.markdown_<size>.<edit>.injected_parses` for every Markdown edit: injected layers (one per
      paragraph, list item, heading and fenced block) parsed again (#4487). Each edit touches one layer, so it
      parses that one layer from nothing and keeps every other tree as it was: 1.
    * `parser.elixir_<size>.<edit>.injected_parses` for every Elixir edit (#4524): each doc string is a
      Markdown layer with an inline Markdown layer per paragraph. An edit in code touches no doc string and
      parses no layer: 0. The `doc` edit parses its doc string's Markdown and the paragraph's inline Markdown: 2.
    * `parser.markdown_<size>.cold.injected_parses` and `parser.elixir_<size>.cold.injected_parses`: the layers
      of a parse from nothing. They are the positive controls for the per-edit counts above.
  """
  @spec gated_counts([map()], [map()]) :: %{String.t() => non_neg_integer()}
  def gated_counts(parser_records, editor_records) do
    hydrations =
      for record <- editor_records, into: %{} do
        {"editor.#{record["fixture"]}.#{record["wrap"]}.#{record["edit"]}.full_hydrations",
         record["counts"]["full_hydrations"]}
      end

    rows =
      for %{"fixture" => @gated_fixture, "edit" => "middle"} = record <- editor_records,
          into: %{} do
        {"editor.#{@gated_fixture}.#{record["wrap"]}.middle.rows_emitted",
         record["counts"]["rows_emitted"]}
      end

    candidates =
      for %{"fixture" => @gated_fixture, "edit" => edit} = record <- editor_records,
          edit in @candidate_gated_edits,
          into: %{} do
        {"editor.#{@gated_fixture}.#{record["wrap"]}.#{edit}.candidate_lines",
         record["counts"]["candidate_lines"]}
      end

    gated_parser_records =
      for %{"fixture" => @gated_fixture, "edit" => edit} = record <- parser_records,
          edit != "cold",
          do: record

    parser =
      for %{"edit" => edit} = record <- gated_parser_records,
          query <- ["highlights", "textobject_positions", "symbols"],
          into: %{} do
        {"parser.#{@gated_fixture}.#{edit}.#{query}.captures",
         record["counts"]["work"][query]["captures"]}
      end

    requests =
      for %{"edit" => edit} = record <- gated_parser_records,
          request <- ["textobject_target", "document_symbols"],
          into: %{} do
        {"parser.#{@gated_fixture}.#{edit}.requests.#{request}.captures",
         record["counts"]["requests"][request]["captures"]}
      end

    injected =
      for %{"fixture" => fixture, "edit" => edit} = record <- parser_records,
          injected_fixture?(fixture),
          count <- injected_counts(edit),
          into: %{} do
        {"parser.#{fixture}.#{edit}.#{count}", record["counts"][count]}
      end

    unstable =
      for record <- parser_records ++ editor_records, record["stable"] == false do
        "#{record["fixture"]}/#{record["edit"]}/#{record["wrap"] || "parser"}"
      end

    if unstable != [],
      do: IO.puts("WARNING: counts differed between repetitions: #{inspect(unstable)}")

    hydrations
    |> Map.merge(rows)
    |> Map.merge(candidates)
    |> Map.merge(parser)
    |> Map.merge(requests)
    |> Map.merge(injected)
  end

  defp injected_counts(_edit), do: ["injected_parses"]

  defp injected_fixture?("markdown_" <> _), do: true
  defp injected_fixture?("elixir_" <> _), do: true
  defp injected_fixture?(_fixture), do: false

  defp write_baseline(result, options) do
    baseline = %{
      "schema" => "minga.highlight_counts.baseline.v1",
      "ticket" => 4472,
      "commit" => result["commit"],
      "command" =>
        "MIX_ENV=test mix run bench/highlight_pipeline.exs --profile #{options.profile_name} --update-baseline",
      "fixtures" => Map.new(result["fixtures"], fn {name, info} -> {name, info["sha256"]} end),
      "counts" => result["gated"]
    }

    File.write!(@baseline_path, pretty_json(baseline))
    IO.puts("Wrote baseline #{@baseline_path}")
  end

  # Stable key order and one entry per line, so a baseline change reads as a small diff.
  defp pretty_json(%{} = map) do
    entries =
      map
      |> Enum.sort_by(&elem(&1, 0))
      |> Enum.map_join(",\n", fn
        {key, %{} = value} ->
          inner =
            value
            |> Enum.sort_by(&elem(&1, 0))
            |> Enum.map_join(",\n", fn {k, v} -> "    #{JSON.encode!(k)}: #{JSON.encode!(v)}" end)

          "  #{JSON.encode!(key)}: {\n#{inner}\n  }"

        {key, value} ->
          "  #{JSON.encode!(key)}: #{JSON.encode!(value)}"
      end)

    "{\n#{entries}\n}\n"
  end

  # ── Output ───────────────────────────────────────────────────────────────────

  defp print_summary(result) do
    IO.puts("\nParser, per edit (counts; times in microseconds, min/median):")

    for r <- result["parser"] do
      c = r["counts"]
      w = c["work"]
      t = r["time_us"]

      IO.puts(
        "  #{pad(r["fixture"], 14)} #{pad(r["edit"], 11)} " <>
          "hl=#{w["highlights"]["matches"]}/#{w["highlights"]["captures"]} " <>
          "inj=#{w["injections"]["matches"]} injected_hl=#{w["injected_highlights"]["matches"]} " <>
          "injected parses=#{c["injected_parses"]} (kept #{c["injected_layers_kept"]}) " <>
          "positions=#{w["textobject_positions"]["captures"]} symbols=#{w["symbols"]["captures"]} " <>
          "requested positions=#{c["requests"]["textobject_target"]["captures"]} " <>
          "requested symbols=#{c["requests"]["document_symbols"]["captures"]} " <>
          "folds=#{w["folds"]["captures"]} spans=#{c["spans"]} bytes=#{c["bytes"]["total"]} " <>
          "(line_spans #{c["bytes"]["line_spans"]}) " <>
          "| parse #{time(t["parse"])} highlights #{time(t["highlights"])} " <>
          "encode #{time(t["encode_highlights"])} line_spans #{time(t["encode_line_spans"])} " <>
          "(injected parse #{time(t["injected_parse"])}) folds #{time(t["folds"])} " <>
          "total #{time(t["total"])} | requests: target #{time(t["request_textobject_target"])} " <>
          "symbols #{time(t["request_document_symbols"])}"
      )
    end

    IO.puts("\nEditor, per edit (counts; times in milliseconds, min/median):")

    for r <- result["editor"] do
      c = r["counts"]
      t = r["time_ms"]

      IO.puts(
        "  #{pad(r["fixture"], 14)} #{pad(r["wrap"], 6)} #{pad(r["edit"], 11)} " <>
          "hydrations=#{c["full_hydrations"]} rows=#{c["rows_emitted"]} " <>
          "(splices #{c["rows_emitted_splices"]}, restyle #{c["rows_emitted_restyle"]}) " <>
          "renders=#{c["renders"]} restyles=#{c["restyle_runs"]} candidates=#{c["candidate_lines"]} " <>
          "parses=#{c["parses"]} | key->frame #{time(t["key_frame"])} " <>
          "key->spans #{time(t["key_spans"])} key->settled #{time(t["key_settled"])} " <>
          "candidates #{time(t["restyle_candidates"])} content #{time(t["stage_content"])} " <>
          "emit #{time(t["stage_emit"])} renders #{time(t["render_total"])}"
      )
    end

    IO.puts("\nBurst, 20 edits 50 ms apart (times in milliseconds, min/median):")

    for r <- result["burst"] do
      IO.puts(
        "  #{pad(r["fixture"], 14)} last key->settled #{time(r["time_ms"]["last_key_settled"])} " <>
          "parses=#{inspect(r["parses"], charlists: :as_lists)} max queue=#{inspect(r["max_queue"], charlists: :as_lists)} " <>
          "hydrations=#{inspect(r["full_hydrations"], charlists: :as_lists)}"
      )
    end
  end

  defp print_metrics(result) do
    for {name, value} <- Enum.sort(result["gated"]) do
      IO.puts("METRIC highlight_count_#{metric_name(name)}=#{value}")
    end

    for r <- result["parser"], r["edit"] in ["cold", "middle", "open_string", "paragraph"] do
      prefix = "highlight_parser_#{r["fixture"]}_#{r["edit"]}"
      IO.puts("METRIC #{prefix}_total_us_min=#{r["time_us"]["total"]["min"]}")
      IO.puts("METRIC #{prefix}_total_us_median=#{r["time_us"]["total"]["median"]}")
    end

    for r <- result["editor"] do
      prefix = "highlight_editor_#{r["fixture"]}_#{r["wrap"]}_#{r["edit"]}"
      IO.puts("METRIC #{prefix}_key_settled_ms_median=#{r["time_ms"]["key_settled"]["median"]}")

      IO.puts(
        "METRIC #{prefix}_restyle_candidates_ms_median=#{r["time_ms"]["restyle_candidates"]["median"]}"
      )
    end

    for r <- result["burst"] do
      prefix = "highlight_burst_#{r["fixture"]}"

      IO.puts(
        "METRIC #{prefix}_last_key_settled_ms_median=#{r["time_ms"]["last_key_settled"]["median"]}"
      )

      IO.puts("METRIC #{prefix}_parses_max=#{Enum.max(r["parses"])}")
      IO.puts("METRIC #{prefix}_queue_max=#{Enum.max(r["max_queue"])}")
    end

    :ok
  end

  defp metric_name(name), do: String.replace(name, ".", "_")
  defp time(%{"min" => min, "median" => median}), do: "#{min}/#{median}"
  defp time(nil), do: "-"
  defp pad(value, width), do: String.pad_trailing(to_string(value), width)

  @doc "Lines in a fixture: newline-terminated, so the count of newlines."
  @spec line_count(String.t()) :: non_neg_integer()
  def line_count(content), do: content |> :binary.matches("\n") |> length()

  defp git_head do
    case System.cmd("git", ["rev-parse", "HEAD"], cd: @root, stderr_to_stdout: true) do
      {sha, 0} -> String.trim(sha)
      _other -> "unknown"
    end
  end
end

defmodule Minga.Bench.HighlightPipeline.Editor do
  @moduledoc """
  The editor layer of `Minga.Bench.HighlightPipeline`.

  `Minga.Test.EditorCase.start_editor/2` supervises the editor under the calling ExUnit test, so this module runs
  each scenario as one test of a generated ExUnit module and collects the results in an Agent. One test per
  fixture and wrap setting lets ExUnit stop the editor, the parser manager and the parser OS process between
  scenarios.
  """

  alias Minga.Bench.HighlightFixtures
  alias Minga.Buffer.Process, as: BufferProcess
  alias Minga.Buffer.Syntax
  alias Minga.Events.BufferSyntaxEvent
  alias Minga.Test.EditorCase
  alias Minga.Test.Storyboard.ParserRelay

  @width 140
  @height 50
  @burst_edits 20
  @burst_interval_ms 50
  @settle_timeout_ms 120_000
  @semantic_legend {["variable", "function", "parameter"], []}
  # A semantic token response changes the tokens of the first two lines from here that have all four tokens.
  @semantic_changed_from 3000

  @telemetry_events [
    [:minga, :render, :pipeline, :stop],
    [:minga, :render, :stage, :stop],
    [:minga, :render, :full_hydration],
    [:minga, :render, :resident_work]
  ]

  @typedoc "One scenario: a fixture with wrapping off or on, a burst, or semantic tokens on a fixture."
  @type scenario :: %{
          kind: :edits | :burst | :semantic,
          fixture: map(),
          wrap: boolean(),
          reps: pos_integer()
        }

  @doc "Runs the editor scenarios under ExUnit and returns `{edit_records, burst_records}`."
  @spec run([map()], Path.t(), map()) :: {[map()], [map()]}
  def run(fixtures, parser_path, options) do
    prepare_test_environment()
    {:ok, collector} = Agent.start_link(fn -> [] end)

    edit_scenarios =
      for fixture <- fixtures, options.editor?, wrap <- [false, true] do
        %{kind: :edits, fixture: fixture, wrap: wrap, reps: options.profile.editor_reps}
      end

    burst_scenarios =
      for fixture <- fixtures, options.burst?, String.ends_with?(fixture.name, "_7000") do
        %{kind: :burst, fixture: fixture, wrap: false, reps: options.profile.burst_reps}
      end

    semantic_scenarios =
      for fixture <- fixtures, options.editor?, fixture.name == "elixir_7000" do
        %{kind: :semantic, fixture: fixture, wrap: false, reps: options.profile.editor_reps}
      end

    scenarios = edit_scenarios ++ semantic_scenarios ++ burst_scenarios

    :persistent_term.put({__MODULE__, :scenarios}, scenarios)
    :persistent_term.put({__MODULE__, :context}, %{collector: collector, parser: parser_path})

    ExUnit.start(autorun: false, capture_log: true, timeout: :infinity, exclude: [], seed: 0)
    Code.compile_quoted(test_module())
    %{failures: failures} = ExUnit.run()
    if failures > 0, do: raise("#{failures} editor scenario(s) failed")

    records = collector |> Agent.get(& &1) |> Enum.reverse()
    Agent.stop(collector)

    {for({:edits, r} <- records, do: r) |> List.flatten(), for({:burst, r} <- records, do: r)}
  end

  # Mirrors test/test_helper.exs: the stubs the editor's services expect in the test environment.
  defp prepare_test_environment do
    Minga.Git.Stub.ensure_table()
    Minga.Test.ProjectSearchStub.ensure_table()
    Minga.Tool.Installer.Stub.ensure_table()
  end

  defp test_module do
    quote do
      defmodule Minga.Bench.HighlightPipeline.EditorTest do
        @moduledoc false
        # Spawns parser OS processes and attaches global telemetry handlers.
        use ExUnit.Case, async: false

        for {scenario, index} <-
              Enum.with_index(
                :persistent_term.get({Minga.Bench.HighlightPipeline.Editor, :scenarios})
              ) do
          @tag scenario: index
          test "#{scenario.kind} #{scenario.fixture.name} wrap=#{scenario.wrap}", %{
            scenario: index
          } do
            Minga.Bench.HighlightPipeline.Editor.run_scenario(index)
          end
        end
      end
    end
  end

  @doc "Runs one scenario inside its ExUnit test and stores the records."
  @spec run_scenario(non_neg_integer()) :: :ok
  def run_scenario(index) do
    scenario = Enum.at(:persistent_term.get({__MODULE__, :scenarios}), index)
    %{collector: collector, parser: parser} = :persistent_term.get({__MODULE__, :context})
    IO.puts("Editor: #{scenario.kind} #{scenario.fixture.name} wrap=#{scenario.wrap}")

    handler_id = "highlight-pipeline-#{System.unique_integer([:positive])}"

    :ok =
      :telemetry.attach_many(
        handler_id,
        @telemetry_events,
        &__MODULE__.handle_telemetry/4,
        self()
      )

    try do
      env = start(scenario, parser)
      records = measure(scenario, env)
      kind = if scenario.kind == :semantic, do: :edits, else: scenario.kind
      Agent.update(collector, &[{kind, records} | &1])
    after
      :telemetry.detach(handler_id)
    end

    :ok
  end

  @doc false
  @spec handle_telemetry([atom()], map(), map(), pid()) :: :ok
  def handle_telemetry(event, measurements, metadata, pid) do
    send(
      pid,
      {:bench_telemetry, event, System.monotonic_time(), measurements,
       Map.take(metadata, [:stage, :reason, :operation, :count])}
    )

    :ok
  end

  # ── Setup ────────────────────────────────────────────────────────────────────

  defp start(scenario, parser) do
    fixture = scenario.fixture
    name = :"highlight_pipeline_parser_#{System.unique_integer([:positive])}"

    manager =
      ExUnit.Callbacks.start_supervised!({Minga.Parser.Pool, name: name, parser_path: parser})

    # The buffer reads its text from `content`, and its file must exist at `file_path` for filetype and
    # parser registration to see a real file.
    ctx =
      EditorCase.start_editor(fixture.content,
        file_path: fixture.path,
        parser_manager: manager,
        width: @width,
        height: @height
      )

    # The manager subscribed to the default events registry; each test editor has its own, so the relay
    # forwards this editor's buffer changes to the parser, as the storyboard harness does.
    ExUnit.Callbacks.start_supervised!(
      {ParserRelay, registry: ctx.events_registry, parser: manager}
    )

    # The parser sends the buffer its syntax, and the buffer publishes it to the editor on its events registry.
    :ok = Minga.Events.subscribe(:buffer_syntax_changed, registry: ctx.events_registry)

    {:ok, _} = BufferProcess.set_option(ctx.buffer, :wrap, scenario.wrap)
    {:ok, _} = BufferProcess.set_option(ctx.buffer, :autopair, false)

    env = %{ctx: ctx, manager: manager, fixture: fixture}

    # The first parse, then a cursor move so the window lays out with the wrap setting.
    events = settle_first_parse(env)
    keys(env, "gg")
    sync_editor(ctx.editor)
    events = events ++ Enum.reverse(collect_available([]))

    # Positive control: laying out the first frame hydrates the resident store. If the probe saw no hydration
    # here, a renamed or moved event would make every gated zero pass, so the run stops instead.
    setup_hydrations =
      Enum.count(events, &match?({:tel, [:minga, :render, :full_hydration], _, _, _}, &1))

    if setup_hydrations == 0 do
      raise "#{fixture.name}: no [:minga, :render, :full_hydration] event while the first frame was laid out"
    end

    Map.put(env, :setup_hydrations, setup_hydrations)
  end

  # ── Edits ────────────────────────────────────────────────────────────────────

  defp measure(%{kind: :edits} = scenario, env) do
    Enum.map(env.fixture.edits, fn edit ->
      samples = for rep <- 1..scenario.reps, do: measure_edit(env, edit, rep == 1)

      env.fixture
      |> summarize_edit(scenario.wrap, edit, samples)
      |> Map.put("setup_full_hydrations", env.setup_hydrations)
    end)
  end

  defp measure(%{kind: :burst} = scenario, env) do
    edit = Enum.find(env.fixture.edits, &(&1.name == "middle"))
    samples = for _rep <- 1..scenario.reps, do: measure_burst(env, edit)

    %{
      "fixture" => env.fixture.name,
      "wrap" => wrap_name(scenario.wrap),
      "edits" => @burst_edits,
      "interval_ms" => @burst_interval_ms,
      "parses" => Enum.map(samples, & &1.parses),
      "max_queue" => Enum.map(samples, & &1.max_queue),
      "full_hydrations" => Enum.map(samples, & &1.hydrations),
      "time_ms" => %{"last_key_settled" => stats(Enum.map(samples, & &1.last_key_settled))}
    }
  end

  # A fake language server answers semantic token requests with about four tokens per line.
  # `semantic_response` measures a response that changes the tokens of two lines.
  # `semantic_edit` measures the middle edit with tokens attached.
  # Tokens are requested only when a server announces the text it holds (#4483); this fake announces no edit.
  # Its answer is unset during the edits anyway, so a request no announcement made would stay unanswered.
  defp measure(%{kind: :semantic} = scenario, env) do
    parent = self()
    server = spawn_link(fn -> semantic_server(parent, nil) end)
    Minga.LSP.SyncServer.put_clients(env.ctx.buffer, [server])
    base = semantic_data(env.fixture.content, [], 0)
    answer_tokens(env, server, base)

    changed =
      env.fixture.content
      |> String.split("\n")
      |> Enum.with_index()
      |> Enum.filter(fn {text, line} ->
        line >= @semantic_changed_from and byte_size(text) > 6
      end)
      |> Enum.take(2)
      |> Enum.map(&elem(&1, 1))

    responses =
      for rep <- 1..scenario.reps do
        shift = if rem(rep, 2) == 1, do: 1, else: 0
        drain()
        started = System.monotonic_time()
        events = answer_tokens(env, server, semantic_data(env.fixture.content, changed, shift))
        sample(events, started) |> with_semantic_words(env)
      end

    middle = Enum.find(env.fixture.edits, &(&1.name == "middle"))

    edits =
      for _rep <- 1..scenario.reps do
        answer_tokens(env, server, base)
        send(server, {:data, nil})
        semantic_records!(env, "before the edit")
        sample = measure_edit(env, middle, false)

        # Positive control: the edit's count is only about tokens if they were attached throughout.
        semantic_records!(env, "after the edit and its undo")
        with_semantic_words(sample, env)
      end

    writes =
      for _rep <- 1..scenario.reps do
        answer_tokens(env, server, base)
        send(server, {:data, nil})
        semantic_records!(env, "before the agent write")
        sample = measure_agent_write(env, middle)
        semantic_records!(env, "after the agent write and its revert")
        sample
      end

    Minga.LSP.SyncServer.remove_buffer(env.ctx.buffer)

    [
      summarize_edit(env.fixture, false, %{name: "semantic_response"}, responses),
      summarize_edit(env.fixture, false, %{name: "semantic_edit"}, edits),
      summarize_edit(env.fixture, false, %{name: "agent_write"}, writes)
    ]
  end

  # An agent's write the buffer adopts (`accept_saved_content`, as the agent file-event workflow does) that changes
  # the middle edit's line, then its parse result. The buffer describes the change, so the highlight and the tokens
  # follow it like a keystroke.
  defp measure_agent_write(env, %{line: line}) do
    original = env.fixture.content

    written =
      original |> String.split("\n") |> List.update_at(line, &("x" <> &1)) |> Enum.join("\n")

    drain()
    sequence = current_sequence(env)
    started = System.monotonic_time()
    :ok = BufferProcess.accept_saved_content(env.ctx.buffer, written)
    events = settle(env, sequence + 1)

    unless Enum.any?(events, &match?({:tel, [:minga, :render, :resident_work], _, _, _}, &1)) do
      raise "#{env.fixture.name}: an agent write saw no [:minga, :render, :resident_work] event"
    end

    :ok = BufferProcess.accept_saved_content(env.ctx.buffer, original)
    settle(env, current_sequence(env))
    drain()
    sample(events, started)
  end

  # Positions the cursor and enters the state the edit's key needs, unmeasured. Returns the measured key.
  defp prepare_edit(env, %{name: "multiline", line: line}) do
    keys(env, "#{line + 1}G2yy")
    ?P
  end

  defp prepare_edit(env, %{line: line, col: col, text: <<char::utf8>>}) do
    move = if col > 0, do: "#{col}l", else: ""
    keys(env, "#{line + 1}G0#{move}i")
    char
  end

  defp revert_keys(%{name: "multiline"}), do: "u"
  defp revert_keys(_edit), do: "<Esc>u"

  defp measure_edit(env, edit, verify?) do
    key = prepare_edit(env, edit)
    drain()
    sequence = current_sequence(env)

    started = System.monotonic_time()
    send(env.ctx.editor, {:minga_input, {:key_press, key, 0}})
    events = settle(env, sequence + 1)

    # Positive control: every edit splices at least its own row. Without this, a renamed or silent
    # [:minga, :render, :resident_work] event would make rows_emitted read 0 and pass its budget.
    unless Enum.any?(events, &match?({:tel, [:minga, :render, :resident_work], _, _, _}, &1)) do
      raise "#{env.fixture.name}: #{edit.name} saw no [:minga, :render, :resident_work] event"
    end

    if verify?,
      do: verify_content(env, HighlightFixtures.apply_edit(env.fixture.content, edit), edit)

    keys(env, revert_keys(edit))
    settle(env, current_sequence(env))
    if verify?, do: verify_content(env, env.fixture.content, edit)
    drain()

    sample(events, started)
  end

  defp measure_burst(env, edit) do
    prepare_edit(env, edit)
    drain()
    editor = env.ctx.editor
    sampler = start_queue_sampler(editor)
    started = System.monotonic_time()

    last_key =
      Enum.reduce(0..(@burst_edits - 1), nil, fn i, _last ->
        pace_until(started, i * @burst_interval_ms)
        sent = System.monotonic_time()
        send(editor, {:minga_input, {:key_press, ?x, 0}})
        sent
      end)

    # A call returns only after the Editor processed every key, so the buffer has its final sequence.
    sync_editor(editor)
    events = settle(env, current_sequence(env))
    max_queue = stop_queue_sampler(sampler)

    # Undo may split the burst's insert session into several steps, so undo until the fixture is back.
    keys(env, "<Esc>")
    undo_until_restored(env, edit, @burst_edits + 5)
    drain()

    settled_at = settled_time(events)

    %{
      last_key_settled: ms(settled_at - last_key),
      parses: Enum.count(events, &match?({:parse_complete, _t, _seq}, &1)),
      max_queue: max_queue,
      hydrations:
        Enum.count(events, &match?({:tel, [:minga, :render, :full_hydration], _, _, _}, &1))
    }
  end

  # Sets the fake server's answer and announces that the server holds the buffer's current text.
  # A language client sends that announcement after a notification.
  # Waits until the Editor requested tokens, handled the answer, had the buffer convert it, installed it and rendered.
  # Returns the events in arrival order.
  defp answer_tokens(env, server, data) do
    send(server, {:data, data})
    snapshot = BufferProcess.text_snapshot(env.ctx.buffer)

    context = %Minga.LSP.DocumentContext{
      client: server,
      buffer: env.ctx.buffer,
      uri: "file://" <> env.fixture.path,
      buffer_revision: snapshot.version,
      buffer_sequence: snapshot.sequence,
      lsp_version: System.unique_integer([:positive]),
      encoding: :utf16
    }

    synced = %Minga.LSP.DocumentSyncedEvent{
      context: context,
      semantic_token_legend: @semantic_legend
    }

    send(env.ctx.editor, {:minga_event, :lsp_document_synced, synced})

    receive do
      {:semantic_answered, ^server} -> :ok
    after
      @settle_timeout_ms -> raise "the fake language server was never asked for semantic tokens"
    end

    # The Editor handles the answer and asks the buffer to convert it; the buffer sends the converted records back.
    sync_editor(env.ctx.editor)
    :sys.get_state(env.ctx.buffer)
    sync_editor(env.ctx.editor)
    events = Enum.reverse(collect_available([]))

    # Positive control: an answer renders. Without a render the candidate count would read 0 and pass.
    unless Enum.any?(events, &match?({:tel, [:minga, :render, :pipeline, :stop], _, _, _}, &1)) do
      raise "#{env.fixture.name}: a semantic token response rendered nothing"
    end

    events
  end

  defp semantic_server(parent, data) do
    receive do
      {:data, data} ->
        semantic_server(parent, data)

      {:"$gen_cast", {:semantic_tokens_request, _context, caller, ref}} when data != nil ->
        send(caller, {:lsp_response, ref, {:ok, %{"data" => data}}})
        send(parent, {:semantic_answered, self()})
        semantic_server(parent, data)

      # The Editor asks a buffer's servers what they offer after an edit; this one offers semantic tokens only.
      {:"$gen_call", from, :capabilities} ->
        GenServer.reply(from, %{})
        semantic_server(parent, data)

      _other ->
        semantic_server(parent, data)
    end
  end

  # Tokens of length 1 at columns 0, 2, 4 and 6 of every line long enough, in LSP's relative encoding. The type
  # cycles through the legend; on `changed` lines it moves on by `shift`.
  defp semantic_data(content, changed, shift) do
    content
    |> String.split("\n")
    |> Enum.with_index()
    |> Enum.flat_map(fn {text, line} ->
      moved = if line in changed, do: shift, else: 0
      for col <- [0, 2, 4, 6], col < byte_size(text), do: {line, col, rem(line + col + moved, 3)}
    end)
    |> Enum.flat_map_reduce({0, 0}, fn {line, col, type}, {prev_line, prev_col} ->
      start = if line == prev_line, do: col - prev_col, else: col
      {[line - prev_line, start, 1, type, 0], {line, col}}
    end)
    |> elem(0)
  end

  defp semantic_records!(env, moment) do
    layer =
      env.ctx.editor
      |> :sys.get_state()
      |> then(& &1.lsp.semantic_tokens)
      |> Map.get(env.ctx.buffer)

    unless layer && MingaEditor.UI.Highlight.SemanticLayer.any_records?(layer) do
      raise "#{env.fixture.name}: the buffer had no semantic tokens #{moment}; the semantic counts would prove nothing"
    end
  end

  # The words of the buffer's semantic layer in the Editor, which is what a changed layer sends to the renderer.
  defp with_semantic_words(sample, env) do
    words =
      env.ctx.editor
      |> :sys.get_state()
      |> then(& &1.lsp.semantic_tokens)
      |> Map.get(env.ctx.buffer)
      |> :erts_debug.flat_size()

    %{sample | counts: Map.put(sample.counts, "semantic_words", words)}
  end

  defp undo_until_restored(env, edit, 0), do: verify_content(env, env.fixture.content, edit)

  defp undo_until_restored(env, edit, attempts) do
    if EditorCase.buffer_content(env.ctx) == env.fixture.content do
      :ok
    else
      keys(env, "u")
      settle(env, current_sequence(env))
      undo_until_restored(env, edit, attempts - 1)
    end
  end

  # The one place a sleep belongs: pacing a typing burst against the wall clock.
  defp pace_until(started, offset_ms) do
    target = started + System.convert_time_unit(offset_ms, :millisecond, :native)
    remaining = System.convert_time_unit(target - System.monotonic_time(), :native, :millisecond)
    if remaining > 0, do: Process.sleep(remaining)
  end

  defp start_queue_sampler(editor) do
    parent = self()

    spawn_link(fn ->
      queue_sampler(editor, parent, 0)
    end)
  end

  defp queue_sampler(editor, parent, max) do
    max =
      case Process.info(editor, :message_queue_len) do
        {:message_queue_len, len} -> max(max, len)
        nil -> max
      end

    receive do
      {:stop, ^parent, ref} -> send(parent, {:queue_max, ref, max})
    after
      2 -> queue_sampler(editor, parent, max)
    end
  end

  defp stop_queue_sampler(sampler) do
    ref = make_ref()
    send(sampler, {:stop, self(), ref})

    receive do
      {:queue_max, ^ref, max} -> max
    after
      5_000 -> raise "queue sampler did not stop"
    end
  end

  # ── Settling ─────────────────────────────────────────────────────────────────

  # Collects events until the buffer published its completed parse of `sequence` or later and the Editor has
  # rendered everything it caused. Returns the events in arrival order.
  defp settle(env, sequence) do
    deadline = System.monotonic_time(:millisecond) + @settle_timeout_ms
    events = collect_until_parsed(env, sequence, deadline, [])

    # The buffer answers a call only after it finished publishing, so the Editor's copy of the publication is queued
    # by then. The Editor answers the next call only after handling it and rendering what it caused (headless renders
    # synchronously), so every telemetry event of the edit is already in this mailbox.
    _ = BufferProcess.sync_revision(env.ctx.buffer)
    sync_editor(env.ctx.editor)
    Enum.reverse(collect_available(events))
  end

  # The first parse can finish before this process subscribed above, and then its publication never reaches this
  # mailbox. The buffer answers the syntax call only after any earlier publication, so reading it after subscribing
  # settles the question: either the parse already settled on the current sequence, or its publication arrives later.
  defp settle_first_parse(env) do
    sequence = current_sequence(env)

    case completed_sequence(BufferProcess.syntax(env.ctx.buffer)) do
      parsed when is_integer(parsed) and parsed >= sequence ->
        _ = BufferProcess.sync_revision(env.ctx.buffer)
        sync_editor(env.ctx.editor)
        Enum.reverse(collect_available([{:parse_complete, System.monotonic_time(), parsed}]))

      _not_yet ->
        settle(env, sequence)
    end
  end

  defp collect_until_parsed(env, sequence, deadline, acc) do
    remaining = max(deadline - System.monotonic_time(:millisecond), 0)
    buffer = env.ctx.buffer

    receive do
      {:minga_event, :buffer_syntax_changed, %BufferSyntaxEvent{buffer: ^buffer} = event} =
          message ->
        acc = record(message, acc)

        case completed_sequence(event.syntax) do
          nil ->
            collect_until_parsed(env, sequence, deadline, acc)

          parsed ->
            acc = [{:parse_complete, System.monotonic_time(), parsed} | acc]

            if parsed >= sequence and parsed >= current_sequence(env),
              do: acc,
              else: collect_until_parsed(env, sequence, deadline, acc)
        end

      message ->
        collect_until_parsed(env, sequence, deadline, record(message, acc))
    after
      remaining ->
        raise "no completed parse for sequence #{sequence} within #{@settle_timeout_ms} ms"
    end
  end

  # The buffer publishes once when a parse completes, settled on that parse.
  @spec completed_sequence(Syntax.t()) :: non_neg_integer() | nil
  defp completed_sequence(syntax) do
    case {Syntax.parse_settled?(syntax), Syntax.completed(syntax)} do
      {true, {_generation, _version, parsed}} -> parsed
      _not_settled -> nil
    end
  end

  defp collect_available(acc) do
    receive do
      message -> collect_available(record(message, acc))
    after
      0 -> acc
    end
  end

  defp record({:bench_telemetry, event, at, measurements, metadata}, acc),
    do: [{:tel, event, at, measurements, metadata} | acc]

  defp record({:minga_event, :buffer_syntax_changed, _event}, acc),
    do: [{:syntax_published, System.monotonic_time()} | acc]

  defp record(_other, acc), do: acc

  defp drain do
    receive do
      {:bench_telemetry, _, _, _, _} -> drain()
      {:minga_highlight, _} -> drain()
      {:minga_event, :buffer_syntax_changed, _} -> drain()
    after
      0 -> :ok
    end
  end

  defp current_sequence(env) do
    {_version, sequence} = BufferProcess.sync_revision(env.ctx.buffer)
    sequence
  end

  defp keys(env, sequence), do: EditorCase.send_keys_async(env.ctx, sequence)

  # A cheap call as a barrier: `:sys.get_state/1` would copy a large Editor state into this process every time.
  defp sync_editor(editor), do: GenServer.call(editor, :api_mode, 60_000) && :ok

  defp verify_content(env, expected, edit) do
    if EditorCase.buffer_content(env.ctx) != expected do
      raise "#{env.fixture.name}: the editor's text after #{edit.name} differs from the edit script"
    end
  end

  # ── Samples ──────────────────────────────────────────────────────────────────

  defp sample(events, started) do
    telemetry =
      for {:tel, event, at, measurements, metadata} <- events,
          do: {event, at, measurements, metadata}

    renders =
      for {[:minga, :render, :pipeline, :stop], at, m, _} <- telemetry, do: {at, m.duration}

    hydrations =
      for {[:minga, :render, :full_hydration], _at, _m, meta} <- telemetry, do: meta.reason

    work =
      for {[:minga, :render, :resident_work], _at, m, meta} <- telemetry, do: {meta.operation, m}

    stages =
      Enum.reduce(telemetry, %{}, fn
        {[:minga, :render, :stage, :stop], _at, m, %{stage: stage}}, acc ->
          Map.update(acc, stage, m.duration, &(&1 + m.duration))

        _other, acc ->
          acc
      end)

    spans_at =
      Enum.find_value(events, fn
        {:syntax_published, at} -> at
        _other -> nil
      end)

    rows = fn operation -> work |> Enum.filter(&(elem(&1, 0) == operation)) |> sum_rows() end

    # One entry per restyle: the candidate lines it hashed.
    candidates =
      for {[:minga, :render, :stage, :stop], _at, _m, %{stage: :restyle_candidates, count: count}} <-
            telemetry,
          do: count

    %{
      counts: %{
        "full_hydrations" => length(hydrations),
        "hydration_reasons" => Enum.frequencies_by(hydrations, &to_string/1),
        "renders" => length(renders),
        "parses" => Enum.count(events, &match?({:parse_complete, _t, _seq}, &1)),
        "rows_emitted" => sum_rows(work),
        "rows_emitted_splices" => rows.(:splices),
        "rows_emitted_restyle" => rows.(:restyle),
        "restyle_runs" => length(candidates),
        "candidate_lines" => Enum.sum(candidates)
      },
      times:
        %{
          "key_frame" => renders |> List.first() |> then(&(&1 && ms(elem(&1, 0) - started))),
          "key_spans" => spans_at && ms(spans_at - started),
          "key_settled" => ms(settled_time(events) - started),
          "render_total" => renders |> Enum.map(&elem(&1, 1)) |> Enum.sum() |> ms(),
          "restyle_candidates" => ms(Map.get(stages, :restyle_candidates, 0))
        }
        # Every [:minga, :render, :stage] the edit's renders ran, summed per stage.
        |> Map.merge(Map.new(stages, fn {stage, native} -> {"stage_#{stage}", ms(native)} end))
    }
  end

  defp sum_rows(work),
    do: work |> Enum.map(fn {_op, m} -> Map.get(m, :rows_emitted, 0) end) |> Enum.sum()

  # The last render after the parse completed, or the arrival of its completion when nothing rendered after it.
  # A semantic token response has no parse, so its last render settles it.
  defp settled_time(events) do
    renders = for {:tel, [:minga, :render, :pipeline, :stop], at, _m, _meta} <- events, do: at
    completes = for {:parse_complete, at, _sequence} <- events, do: at
    Enum.max(renders ++ completes)
  end

  defp summarize_edit(fixture, wrap, edit, samples) do
    [first | _] = samples
    stable = Enum.all?(samples, &(&1.counts == first.counts))

    times =
      for key <- samples |> Enum.flat_map(&Map.keys(&1.times)) |> Enum.uniq(), into: %{} do
        values = samples |> Enum.map(& &1.times[key]) |> Enum.reject(&is_nil/1)
        {key, stats(values)}
      end

    %{
      "fixture" => fixture.name,
      "language" => fixture.language,
      "wrap" => wrap_name(wrap),
      "edit" => edit.name,
      "reps" => length(samples),
      "stable" => stable,
      "counts" => first.counts,
      "time_ms" => times
    }
  end

  defp wrap_name(true), do: "wrap"
  defp wrap_name(false), do: "nowrap"

  defp stats([]), do: nil

  defp stats(values) do
    sorted = Enum.sort(values)

    %{
      "min" => Float.round(hd(sorted), 2),
      "median" => Float.round(Enum.at(sorted, div(length(sorted), 2)), 2)
    }
  end

  defp ms(native), do: System.convert_time_unit(native, :native, :microsecond) / 1000
end

Minga.Bench.HighlightPipeline.main(System.argv())
