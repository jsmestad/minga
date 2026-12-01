# Logging, Telemetry, and Benchmarks

How to surface runtime information, instrument performance, and keep benchmark output out of the tree.

## Logging and the `*Messages*` Buffer

Minga has a `*Messages*` buffer (viewable via `SPC b m`) that acts as the editor's runtime log, similar to Emacs's `*Messages*`. Use it liberally to surface information that helps users understand what the editor is doing and to aid debugging when things go wrong.

**When to log to `*Messages*`:**
- State transitions the user should know about: file opened, file saved, LSP server connected/disconnected, agent session started, config reloaded.
- Errors and warnings that don't warrant a hard failure: clipboard write failed, formatter returned non-zero, file watcher couldn't watch a path.
- Diagnostic context: which LSP server was chosen for a buffer, why a filetype was detected a certain way, what config file was loaded.
- Performance-relevant events during development: parse times, highlight setup duration, port restart recovery.

**How to log (Elixir side):**

Use subsystem-aware `Minga.Log` instead of direct `Logger` calls: `NoDirectLoggerCheck` (EX9003).

Current subsystems: `:render`, `:lsp`, `:agent`, `:editor`, `:config`, `:port`, `:distribution`, `:ext`. To add one, follow `docs/recipes/new-log-subsystem.md`.

**Two-tier logging model:** These are two distinct tiers of the same pipeline, not competing mechanisms.

- **`Minga.API.message(text)`** is the unconditional tier. Use it for user-visible lifecycle events that should always appear in `*Messages*` regardless of log level settings: file open/save/close, config reload, format-on-save, editor startup. It publishes a log-message event without calling the Editor synchronously.
- **`Minga.Log.{level}(:subsystem, text)`** is the filterable tier. Use it for diagnostic output gated by per-subsystem log levels: LSP traces, render timing, debug context.

Decision rule: if the user would be confused by its absence, use `Minga.API.message/1`. If it's noise unless you're debugging, use `Minga.Log`.

**Zig side:** Use `std.log` for debug output. Parser protocol log events pass through `Minga.Parser.EventRouter` to the editor's highlight handler and appear in `*Messages*` with a `[PARSER/{level}]` prefix. Frontend log events are handled separately by `MingaEditor.Frontend.Manager`.

**Guidelines:**
- Keep messages concise and actionable. `"LSP: elixir-ls connected (pid 42031)"` is better than `"The language server process has successfully been started."`
- Include relevant context (file paths, server names, error reasons) so the user doesn't have to guess.
- Don't log per-keystroke or per-frame events to `*Messages*`. Those belong in the log file only (via `Minga.Log.debug`).
- When in doubt, log it. A message the user never reads costs nothing. A missing message when debugging costs time.

## Telemetry and Performance Debugging

The keystroke-to-render critical path is instrumented with `:telemetry` spans via `Minga.Telemetry`. When diagnosing performance issues or adding new instrumented code paths, use these spans instead of ad-hoc timing.

**Viewing timing data:** Set `:log_level_render` to `:debug` to see per-stage render timing in `*Messages*`. The `Minga.Telemetry.DevHandler` (always attached at startup) routes span durations through `Minga.Log.debug`.

**Available spans:**

| Event | Metadata | What it measures |
|-------|----------|------------------|
| `[:minga, :render, :pipeline]` | `window_count` | Full render frame |
| `[:minga, :render, :stage]` | `stage` atom | Individual render stage (layout, scroll, content, agent_content, chrome, compose, emit) |
| `[:minga, :input, :dispatch]` | | Keystroke dispatch through input router |
| `[:minga, :command, :execute]` | `command` atom | Named command execution |
| `[:minga, :port, :emit]` | `byte_count` | Protocol encoding + port write |
| `[:minga, :swap, :write]` | `stage` atom (`snapshot`, `prepare`, `publish`), `byte_count` on `prepare` | One stage of a buffer's swap file write |

**Adding new spans:** Use `Minga.Telemetry.span/3` (not raw `:telemetry.span/3`). It handles the metadata passthrough correctly for telemetry 1.3:

```elixir
result = Minga.Telemetry.span([:minga, :my_domain, :operation], %{key: :value}, fn ->
  do_expensive_work()
end)
```

For fire-and-forget measurements (no duration), use `Minga.Telemetry.execute/3`.

**Do not** add ad-hoc `System.monotonic_time` timing or `Minga.Log.debug` timing strings. Use telemetry spans so all performance data is structured and aggregatable.

See [CONTRIBUTING.md](../../CONTRIBUTING.md#performance-debugging-with-telemetry) for the full usage guide including custom handler examples.

## Benchmark results stay out of the tree

Commit the benchmark, not its results. A bench script under `bench/` (with any fixtures it needs in `bench/fixtures/`) is the reproducible part and belongs in the repository; so do the baselines and budgets CI reads, `bench/baselines/keystroke_latency.json` and `bench/latency_budgets.json`. Run output (samples, summaries, identity files, logs, captures, per-run folders) and write-ups of a measurement do not: they describe one machine on one day, nothing reads them after review, and they go stale with the next change to the measured path.

Put the numbers where the decision is made: the PR description for a change you ship, or a comment on the issue for a measurement or a rejected approach. Include the command that produced them and the baseline and candidate commits, so anyone can rerun the script. `.gitignore` ignores everything under `bench/` except top-level `*.exs` scripts, `latency_budgets.json`, `fixtures/` and `baselines/`; do not force-add run output past it.
