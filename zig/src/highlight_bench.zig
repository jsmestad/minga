//! Tree-sitter highlight benchmark.
//!
//! Without arguments it runs the synthetic Elixir edit loop that autoresearch tracks and prints `METRIC` lines.
//!
//! With a fixture, a language and an edit script (#4472) it replays the parser's `edit_buffer` work for every edit
//! (incremental parse, highlights with injections, folds, and the encoding of each message) and prints one JSON
//! object per edit on stdout. Counts are deterministic: every measured edit is applied to the same text and
//! reverted afterwards, and the benchmark checks that each iteration counted the same work. Times are information
//! only.
//!
//! Text-object targets and document symbols are not part of an edit; the editor asks for them (#4477). After each
//! measured parse the benchmark makes one `request_textobject_target` (the next function from the middle line) and
//! one `request_document_symbols` on the edited tree and reports their work under `requests`. Their counts being
//! nonzero proves the counters still see that work, which is what makes a gate of 0 per edit meaningful.
//!
//!     zig build highlight-bench -Doptimize=ReleaseSafe -- --fixture F --language elixir --edits F.edits
//!
//! Paths are relative to the directory `zig build` runs in. On macOS add `-Dtarget=aarch64-macos.15.0`, as the
//! Mix build does. `bench/highlight_pipeline.exs` writes the fixtures and runs this for every one of them.
//!
//! The edit script is the format `bench/fixtures/highlight_fixtures.exs` writes: one insertion per line,
//! `name<TAB>line<TAB>byte column<TAB>text`, with `\n`, `\t` and `\\` escaped in the text.

const std = @import("std");
const highlighter_mod = @import("highlighter.zig");
const protocol = @import("protocol.zig");

const Highlighter = highlighter_mod.Highlighter;
const InjectionLayers = highlighter_mod.InjectionLayers;
const Work = highlighter_mod.Work;
const WorkQuery = highlighter_mod.WorkQuery;

comptime {
    if (!highlighter_mod.work_counters_enabled) @compileError("the highlight benchmark needs the highlight_work_counters build option");
}

/// Entry point: the synthetic loop without arguments, the fixture benchmark with them.
pub fn main(init: std.process.Init) !void {
    const alloc = std.heap.smp_allocator;
    const args = try init.minimal.args.toSlice(init.arena.allocator());

    if (args.len <= 1) return runSynthetic(alloc);

    const options = parseOptions(args[1..]) catch |err| {
        std.debug.print("{s}\n", .{usage});
        return err;
    };

    var stdout_buf: [16 * 1024]u8 = undefined;
    var stdout_writer = std.Io.File.stdout().writer(init.io, &stdout_buf);
    const out = &stdout_writer.interface;
    try runFixture(alloc, init.io, options, out);
    try out.flush();
}

const usage =
    \\usage: highlight-bench [--fixture PATH --language NAME --edits PATH] [options]
    \\  --iterations N   measured repetitions of every edit (default 20)
    \\  --warmup N       unmeasured repetitions first (default 3)
    \\  --edit NAME      run only this edit (repeatable); `cold` is a full parse of the unedited fixture;
    \\                   `setup` (only when named) times a new parser taking the language, query by query
    \\  --budget-ms N    give every parse and request the parser's time budget of N ms, as `set_budget` does
;

const Options = struct {
    fixture: []const u8 = "",
    language: []const u8 = "",
    edits: []const u8 = "",
    iterations: usize = 20,
    warmup: usize = 3,
    only: [16][]const u8 = undefined,
    only_count: usize = 0,
    budget_ms: u32 = 0,

    fn wants(self: *const Options, name: []const u8) bool {
        if (self.only_count == 0) return true;
        for (self.only[0..self.only_count]) |wanted| {
            if (std.mem.eql(u8, wanted, name)) return true;
        }
        return false;
    }
};

fn parseOptions(args: []const [:0]const u8) !Options {
    var options = Options{};
    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const flag = args[i];
        if (i + 1 >= args.len) return error.MissingValue;
        const value = args[i + 1];
        i += 1;
        if (std.mem.eql(u8, flag, "--fixture")) {
            options.fixture = value;
        } else if (std.mem.eql(u8, flag, "--language")) {
            options.language = value;
        } else if (std.mem.eql(u8, flag, "--edits")) {
            options.edits = value;
        } else if (std.mem.eql(u8, flag, "--iterations")) {
            options.iterations = try std.fmt.parseInt(usize, value, 10);
        } else if (std.mem.eql(u8, flag, "--warmup")) {
            options.warmup = try std.fmt.parseInt(usize, value, 10);
        } else if (std.mem.eql(u8, flag, "--budget-ms")) {
            options.budget_ms = try std.fmt.parseInt(u32, value, 10);
        } else if (std.mem.eql(u8, flag, "--edit")) {
            if (options.only_count == options.only.len) return error.TooManyEdits;
            options.only[options.only_count] = value;
            options.only_count += 1;
        } else {
            return error.UnknownOption;
        }
    }
    if (options.fixture.len == 0 or options.language.len == 0 or options.edits.len == 0) return error.MissingOption;
    if (options.iterations == 0) return error.NoIterations;
    return options;
}

// ── Edit scripts ───────────────────────────────────────────────────────────

/// One insertion from an edit script, with the deltas that apply and revert it.
const ScriptEdit = struct {
    name: []const u8,
    insert: protocol.EditDelta,
    revert: protocol.EditDelta,
};

fn loadEdits(alloc: std.mem.Allocator, script: []const u8, source: []const u8) ![]ScriptEdit {
    var edits: std.ArrayListUnmanaged(ScriptEdit) = .empty;
    var lines = std.mem.splitScalar(u8, script, '\n');
    while (lines.next()) |line| {
        if (line.len == 0) continue;
        var fields = std.mem.splitScalar(u8, line, '\t');
        const name = fields.next() orelse return error.BadEditScript;
        const row = try std.fmt.parseInt(u32, fields.next() orelse return error.BadEditScript, 10);
        const col = try std.fmt.parseInt(u32, fields.next() orelse return error.BadEditScript, 10);
        const text = try unescape(alloc, fields.rest());
        try edits.append(alloc, try insertion(name, row, col, text, source));
    }
    return edits.toOwnedSlice(alloc);
}

fn unescape(alloc: std.mem.Allocator, escaped: []const u8) ![]u8 {
    var out: std.ArrayListUnmanaged(u8) = .empty;
    var i: usize = 0;
    while (i < escaped.len) : (i += 1) {
        if (escaped[i] == '\\' and i + 1 < escaped.len) {
            i += 1;
            try out.append(alloc, switch (escaped[i]) {
                'n' => '\n',
                't' => '\t',
                else => escaped[i],
            });
        } else {
            try out.append(alloc, escaped[i]);
        }
    }
    return out.toOwnedSlice(alloc);
}

/// Deltas for inserting `text` at a zero-based row and byte column of `source`, and for removing it again.
fn insertion(name: []const u8, row: u32, col: u32, text: []const u8, source: []const u8) !ScriptEdit {
    const start = (lineStart(source, row) orelse return error.EditOutsideFixture) + col;
    if (start > source.len) return error.EditOutsideFixture;

    var end_row = row;
    var end_col = col;
    for (text) |byte| {
        if (byte == '\n') {
            end_row += 1;
            end_col = 0;
        } else {
            end_col += 1;
        }
    }

    const start_byte: u32 = @intCast(start);
    const end_byte: u32 = @intCast(start + text.len);
    return .{
        .name = name,
        .insert = .{
            .start_byte = start_byte,
            .old_end_byte = start_byte,
            .new_end_byte = end_byte,
            .start_row = row,
            .start_col = col,
            .old_end_row = row,
            .old_end_col = col,
            .new_end_row = end_row,
            .new_end_col = end_col,
            .inserted_text = text,
        },
        .revert = .{
            .start_byte = start_byte,
            .old_end_byte = end_byte,
            .new_end_byte = start_byte,
            .start_row = row,
            .start_col = col,
            .old_end_row = end_row,
            .old_end_col = end_col,
            .new_end_row = row,
            .new_end_col = col,
            .inserted_text = "",
        },
    };
}

fn lineStart(source: []const u8, row: u32) ?usize {
    var offset: usize = 0;
    var current: u32 = 0;
    while (current < row) : (current += 1) {
        const newline = std.mem.indexOfScalarPos(u8, source, offset, '\n') orelse return null;
        offset = newline + 1;
    }
    return offset;
}

fn applyDelta(alloc: std.mem.Allocator, source: *std.ArrayListUnmanaged(u8), delta: protocol.EditDelta) !void {
    try source.replaceRange(alloc, delta.start_byte, delta.old_end_byte - delta.start_byte, delta.inserted_text);
}

// ── One edit_buffer's work ─────────────────────────────────────────────────

/// Deterministic work of one parse: query-cursor work per query, results produced, and bytes the parser writes.
const Counts = struct {
    work: [@typeInfo(WorkQuery).@"enum".field_names.len]highlighter_mod.QueryWork = undefined,
    injection_regions: u64 = 0,
    /// Injected layers parsed (always from nothing), and the layers kept from the previous highlight without a parse.
    injected_parses: u64 = 0,
    injected_layers_kept: u64 = 0,
    /// Injected trees the buffer holds after the parse, and of those the ones with a syntax error, which the next
    /// highlight parses again even if no edit touches them.
    injected_layers: u64 = 0,
    injected_layers_with_errors: u64 = 0,
    /// Regions and parses per injected language, in the order the languages were first highlighted; the names are in
    /// `Sample.injected_languages`.
    injected_language_regions: [8]u64 = @splat(0),
    injected_language_parses: [8]u64 = @splat(0),
    spans: u64 = 0,
    conceal_spans: u64 = 0,
    injection_ranges: u64 = 0,
    folds: u64 = 0,
    bytes: Bytes = .{},
    requests: Requests = .{},
};

/// Work of the two on-request queries on one edited tree. Not part of the edit: `runRequests` measures it after the
/// parse, so the edit's own counts for these queries stay 0.
const Requests = struct {
    textobject_target: highlighter_mod.QueryWork = .{},
    /// Whether the target request found a function after the middle line.
    target_found: bool = false,
    document_symbols: highlighter_mod.QueryWork = .{},
    symbols: u64 = 0,
    /// Bytes of each answer on the Port, including the 4-byte length prefix.
    target_bytes: u64 = 0,
    symbols_bytes: u64 = 0,
};

/// Bytes on the Port per message, each including its 4-byte length prefix. A message the parser would not send
/// counts zero.
const Bytes = struct {
    names: u64 = 0,
    /// highlight_line_spans (#4475): the result's spans grouped by line, the one highlight message of a parse.
    line_spans: u64 = 0,
    conceal: u64 = 0,
    injections: u64 = 0,
    folds: u64 = 0,
    parse_complete: u64 = 0,

    fn total(self: Bytes) u64 {
        return self.names + self.line_spans + self.conceal + self.injections + self.folds + self.parse_complete;
    }
};

/// `total` is the edit's parser work. The two request stages are the on-request queries, measured after it.
const Stage = enum { parse, highlights, injected_parse, injected_query, encode_highlights, encode_line_spans, folds, total, request_textobject_target, request_document_symbols };
const stage_count = @typeInfo(Stage).@"enum".field_names.len;

const Sample = struct {
    counts: Counts,
    ns: [stage_count]u64,
    injected_languages: [8]highlighter_mod.InjectedLanguageWork,
    injected_language_count: usize,
};

const frame_prefix = 4;

/// Runs what `handleEditBuffer` in parser_main.zig runs after the source is patched, or what `parse_buffer` runs when
/// `edits` is null. `injections` are the buffer's injected trees, which the parser keeps per buffer: the same two
/// highlighter calls as parser_main.zig give them the edits (or discard them on a parse from nothing) and the
/// highlight reuses them, so the benchmark measures the retained-tree path the parser runs.
fn runParse(hl: *Highlighter, alloc: std.mem.Allocator, source: []const u8, edits: ?[]const protocol.EditDelta, injections: *InjectionLayers) !Sample {
    var counts = Counts{};
    var ns: [stage_count]u64 = @splat(0);
    hl.resetWork();
    // One deadline for the parse and every query, as one parse unit has in parser_main.zig.
    hl.budget.start(budget_ms);

    const started = nanos();
    if (edits) |deltas| try hl.parseIncremental(deltas, source, injections) else try hl.parseFull(source, injections);
    const parsed = nanos();

    var result = try hl.highlightWithInjections(injections);
    defer result.deinit();
    const highlighted = nanos();

    const names = try protocol.encodeHighlightNames(alloc, 1, result.capture_names);
    alloc.free(names);
    counts.bytes.names = names.len + frame_prefix;
    if (result.conceal_spans.len > 0) {
        const conceal = try protocol.encodeConcealSpans(alloc, 1, 1, result.conceal_spans);
        alloc.free(conceal);
        counts.bytes.conceal = conceal.len + frame_prefix;
    }
    if (result.injection_ranges.len > 0) {
        const injection_frame = try protocol.encodeInjectionRanges(alloc, 1, result.injection_ranges);
        alloc.free(injection_frame);
        counts.bytes.injections = injection_frame.len + frame_prefix;
    }
    const encoded = nanos();

    const line_spans = try protocol.encodeHighlightLineSpans(alloc, 1, 1, source, result.spans);
    alloc.free(line_spans);
    counts.bytes.line_spans = line_spans.len + frame_prefix;
    const line_encoded = nanos();

    if (hl.fold_query != null) {
        if (try hl.runFoldQuery(alloc)) |ranges| {
            defer alloc.free(ranges);
            const folds = try protocol.encodeFoldRanges(alloc, 1, 1, ranges);
            alloc.free(folds);
            counts.folds = ranges.len;
            counts.bytes.folds = folds.len + frame_prefix;
        }
    }
    counts.bytes.parse_complete = 9 + frame_prefix;
    const finished = nanos();

    const work: Work = hl.work;
    for (std.enums.values(WorkQuery), 0..) |query, i| counts.work[i] = work.queries.get(query);
    counts.injection_regions = work.injection_regions;
    counts.injected_parses = work.injected_parses;
    counts.injected_layers_kept = work.injected_layers_kept;
    counts.injected_layers = injections.count();
    for (injections.layers.items) |layer| {
        if (highlighter_mod.c.ts_node_has_error(highlighter_mod.c.ts_tree_root_node(layer.tree))) counts.injected_layers_with_errors += 1;
    }
    for (work.injected_languages[0..work.injected_language_count], 0..) |entry, i| {
        counts.injected_language_regions[i] = entry.regions;
        counts.injected_language_parses[i] = entry.parses;
    }
    counts.spans = result.spans.len;
    counts.conceal_spans = result.conceal_spans.len;
    counts.injection_ranges = result.injection_ranges.len;

    ns[@backingInt(Stage.parse)] = parsed - started;
    ns[@backingInt(Stage.highlights)] = highlighted - parsed;
    ns[@backingInt(Stage.injected_parse)] = work.injected_parse_ns;
    ns[@backingInt(Stage.injected_query)] = work.injected_query_ns;
    ns[@backingInt(Stage.encode_highlights)] = encoded - highlighted;
    ns[@backingInt(Stage.encode_line_spans)] = line_encoded - encoded;
    ns[@backingInt(Stage.folds)] = finished - line_encoded;
    ns[@backingInt(Stage.total)] = finished - started;

    var sample = Sample{ .counts = counts, .ns = ns, .injected_languages = work.injected_languages, .injected_language_count = work.injected_language_count };
    try runRequests(hl, alloc, source, &sample);
    return sample;
}

/// Runs what `request_textobject_target` and `request_document_symbols` in parser_main.zig run, on the tree the
/// parse left, and records their work in `sample`. The parse's counters are read before this resets them.
fn runRequests(hl: *Highlighter, alloc: std.mem.Allocator, source: []const u8, sample: *Sample) !void {
    const middle_row: u32 = @intCast(std.mem.count(u8, source, "\n") / 2);

    hl.resetWork();
    hl.budget.start(budget_ms);
    const started = nanos();
    const target = hl.findTextobjectTarget(Highlighter.TEXTOBJ_FUNCTION, .next, middle_row, 0, 1);
    var target_buf: [14]u8 = undefined;
    const target_len = protocol.encodeTextobjectTargetResult(&target_buf, 1, target);
    const targeted = nanos();
    sample.counts.requests.textobject_target = hl.work.queries.get(.textobject_positions);
    sample.counts.requests.target_found = target != null;
    sample.counts.requests.target_bytes = target_len + frame_prefix;

    hl.resetWork();
    hl.budget.start(budget_ms);
    const symbols = hl.collectSymbols(alloc);
    defer if (symbols.len > 0) alloc.free(symbols);
    const symbol_bytes = try protocol.encodeDocumentSymbolsResult(alloc, 1, symbols);
    alloc.free(symbol_bytes);
    const finished = nanos();
    sample.counts.requests.document_symbols = hl.work.queries.get(.symbols);
    sample.counts.requests.symbols = symbols.len;
    sample.counts.requests.symbols_bytes = symbol_bytes.len + frame_prefix;

    sample.ns[@backingInt(Stage.request_textobject_target)] = targeted - started;
    sample.ns[@backingInt(Stage.request_document_symbols)] = finished - targeted;
    hl.budget.clear();
}

/// The `--budget-ms` of this run; 0 runs without a budget, as the gated counts do.
var budget_ms: u32 = 0;

// ── Fixture benchmark ──────────────────────────────────────────────────────

fn runFixture(alloc: std.mem.Allocator, io: std.Io, options: Options, out: *std.Io.Writer) !void {
    const cwd = std.Io.Dir.cwd();
    const fixture = try cwd.readFileAlloc(io, options.fixture, alloc, .limited(64 * 1024 * 1024));
    defer alloc.free(fixture);
    const script = try cwd.readFileAlloc(io, options.edits, alloc, .limited(1024 * 1024));
    defer alloc.free(script);

    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const edits = try loadEdits(arena_state.allocator(), script, fixture);

    const line_count = std.mem.count(u8, fixture, "\n");
    const name = std.fs.path.stem(options.fixture);
    budget_ms = options.budget_ms;

    // `setup` reports a different record shape, so it runs only when an `--edit setup` asks for it.
    if (options.only_count > 0 and options.wants("setup")) {
        try measureSetup(alloc, options, name, out);
    }

    if (options.wants("cold")) {
        try measureCold(alloc, options, fixture, name, line_count, out);
    }

    for (edits) |edit| {
        if (!options.wants(edit.name)) continue;
        try measureEdit(alloc, options, fixture, name, line_count, edit, out);
    }
}

fn newHighlighter(alloc: std.mem.Allocator, language: []const u8) !Highlighter {
    var hl = try Highlighter.init(alloc);
    errdefer hl.deinit();
    if (!hl.setLanguage(language)) return error.LanguageUnavailable;
    return hl;
}

const query_kinds = [_][]const u8{ "highlights", "injections", "folds", "indents", "textobjects", "tags" };

/// What a parser program pays the first time a buffer of a language reaches it: `Highlighter.init` registers the
/// grammars, and `setLanguage` compiles every query of the language. Each query's own compile is timed too, so the
/// record shows which queries the first colors wait for. Times are microseconds; the minimum and median of the
/// measured iterations, each on a fresh highlighter, because the compiled queries are cached per highlighter.
fn measureSetup(alloc: std.mem.Allocator, options: Options, name: []const u8, out: *std.Io.Writer) !void {
    const init_us = try alloc.alloc(f64, options.iterations);
    defer alloc.free(init_us);
    const set_language_us = try alloc.alloc(f64, options.iterations);
    defer alloc.free(set_language_us);
    var kind_us: [query_kinds.len][]f64 = undefined;
    for (&kind_us) |*samples| samples.* = try alloc.alloc(f64, options.iterations);
    defer for (kind_us) |samples| alloc.free(samples);
    var present: [query_kinds.len]bool = @splat(false);

    for (0..options.warmup + options.iterations) |round| {
        const init_started = nanos();
        var hl = try Highlighter.init(alloc);
        const init_ended = nanos();
        defer hl.deinit();
        const set_started = nanos();
        if (!hl.setLanguage(options.language)) return error.LanguageUnavailable;
        const set_ended = nanos();
        if (round < options.warmup) continue;
        const i = round - options.warmup;
        init_us[i] = micros(init_ended - init_started);
        set_language_us[i] = micros(set_ended - set_started);

        inline for (highlighter_mod.builtin_grammars) |entry| {
            if (std.mem.eql(u8, entry.name, options.language)) {
                const lang = entry.func() orelse return error.LanguageUnavailable;
                const sources = [_]?[]const u8{ entry.query, entry.injection_query, entry.fold_query, entry.indent_query, entry.textobject_query, entry.tags_query };
                for (sources, 0..) |maybe_source, k| {
                    kind_us[k][i] = 0;
                    if (maybe_source) |source| {
                        present[k] = true;
                        var err_off: u32 = 0;
                        var err_type: highlighter_mod.c.TSQueryError = highlighter_mod.c.TSQueryErrorNone;
                        const started = nanos();
                        const query = highlighter_mod.c.ts_query_new(lang, source.ptr, @intCast(source.len), &err_off, &err_type);
                        kind_us[k][i] = micros(nanos() - started);
                        if (query) |q| highlighter_mod.c.ts_query_delete(q);
                    }
                }
            }
        }
    }

    try out.print("{{\"fixture\":\"{s}\",\"language\":\"{s}\",\"edit\":\"setup\",\"iterations\":{d},\"time_us\":{{", .{ name, options.language, options.iterations });
    try printStat(out, "init", init_us);
    try out.writeAll(",");
    try printStat(out, "set_language", set_language_us);
    for (query_kinds, 0..) |kind, k| {
        if (!present[k]) continue;
        try out.writeAll(",");
        var label_buf: [32]u8 = undefined;
        const label = try std.fmt.bufPrint(&label_buf, "query_{s}", .{kind});
        try printStat(out, label, kind_us[k]);
    }
    try out.writeAll("}}\n");
}

fn printStat(out: *std.Io.Writer, label: []const u8, samples: []f64) !void {
    std.mem.sort(f64, samples, {}, std.sort.asc(f64));
    try out.print("\"{s}\":{{\"min\":{d:.1},\"median\":{d:.1}}}", .{ label, samples[0], samples[samples.len / 2] });
}

/// A full parse and every query of the unedited fixture, as `parse_buffer` runs them.
fn measureCold(alloc: std.mem.Allocator, options: Options, fixture: []const u8, name: []const u8, line_count: usize, out: *std.Io.Writer) !void {
    const samples = try alloc.alloc(Sample, options.iterations);
    defer alloc.free(samples);

    var hl = try newHighlighter(alloc, options.language);
    defer hl.deinit();
    var injections: InjectionLayers = .{};
    defer injections.deinit();

    for (0..options.warmup) |_| _ = try runParse(&hl, alloc, fixture, null, &injections);
    for (samples) |*sample| {
        const started = nanos();
        sample.* = runParse(&hl, alloc, fixture, null, &injections) catch |err| switch (err) {
            // A budget that runs out reports how long the unit ran, which is how late the cancellation was.
            error.BudgetExceeded => return out.print("{{\"fixture\":\"{s}\",\"edit\":\"cold\",\"budget_ms\":{d},\"budget_exceeded_after_us\":{d}}}\n", .{
                name, budget_ms, (nanos() - started) / std.time.ns_per_us,
            }),
            else => return err,
        };
    }
    try report(out, options, name, line_count, fixture.len, "cold", samples);
}

/// Applies the edit, measures the parse, then reverts it (unmeasured), so every iteration starts from the same
/// text and the same span cache.
fn measureEdit(alloc: std.mem.Allocator, options: Options, fixture: []const u8, name: []const u8, line_count: usize, edit: ScriptEdit, out: *std.Io.Writer) !void {
    const samples = try alloc.alloc(Sample, options.iterations);
    defer alloc.free(samples);

    var hl = try newHighlighter(alloc, options.language);
    defer hl.deinit();
    var injections: InjectionLayers = .{};
    defer injections.deinit();

    var source: std.ArrayListUnmanaged(u8) = .empty;
    defer source.deinit(alloc);
    try source.appendSlice(alloc, fixture);
    _ = try runParse(&hl, alloc, source.items, null, &injections);

    for (0..options.warmup + options.iterations) |i| {
        try applyDelta(alloc, &source, edit.insert);
        const sample = try runParse(&hl, alloc, source.items, &.{edit.insert}, &injections);
        if (i >= options.warmup) samples[i - options.warmup] = sample;

        try applyDelta(alloc, &source, edit.revert);
        _ = try runParse(&hl, alloc, source.items, &.{edit.revert}, &injections);
    }
    if (!std.mem.eql(u8, source.items, fixture)) return error.RevertDidNotRestoreFixture;
    try report(out, options, name, line_count, fixture.len, edit.name, samples);
}

// ── Output ─────────────────────────────────────────────────────────────────

fn report(out: *std.Io.Writer, options: Options, name: []const u8, line_count: usize, byte_count: usize, edit: []const u8, samples: []Sample) !void {
    const counts = samples[0].counts;
    var stable = true;
    for (samples[1..]) |sample| {
        if (!std.meta.eql(sample.counts, counts)) stable = false;
    }

    try out.print("{{\"fixture\":\"{s}\",\"language\":\"{s}\",\"lines\":{d},\"bytes\":{d},\"edit\":\"{s}\",\"iterations\":{d},\"stable\":{},\"counts\":{{\"work\":{{", .{
        name, options.language, line_count, byte_count, edit, samples.len, stable,
    });
    for (std.enums.values(WorkQuery), 0..) |query, i| {
        const work = counts.work[i];
        const separator = if (i + 1 == counts.work.len) "" else ",";
        try out.print("\"{s}\":{{\"cursors\":{d},\"matches\":{d},\"captures\":{d}}}{s}", .{ @tagName(query), work.cursors, work.matches, work.captures, separator });
    }
    try out.print("}},\"injection_regions\":{d},\"injected_parses\":{d},\"injected_layers_kept\":{d},\"injected_layers\":{d},\"injected_layers_with_errors\":{d},", .{
        counts.injection_regions, counts.injected_parses, counts.injected_layers_kept, counts.injected_layers, counts.injected_layers_with_errors,
    });
    try out.print("\"spans\":{d},\"conceal_spans\":{d},\"injection_ranges\":{d},\"folds\":{d},", .{
        counts.spans, counts.conceal_spans, counts.injection_ranges, counts.folds,
    });
    const b = counts.bytes;
    try out.print("\"bytes\":{{\"names\":{d},\"line_spans\":{d},\"conceal\":{d},\"injections\":{d},\"folds\":{d},\"parse_complete\":{d},\"total\":{d}}},", .{
        b.names, b.line_spans, b.conceal, b.injections, b.folds, b.parse_complete, b.total(),
    });
    const r = counts.requests;
    try out.print("\"requests\":{{\"textobject_target\":{{\"cursors\":{d},\"matches\":{d},\"captures\":{d},\"found\":{},\"bytes\":{d}}},", .{
        r.textobject_target.cursors, r.textobject_target.matches, r.textobject_target.captures, r.target_found, r.target_bytes,
    });
    try out.print("\"document_symbols\":{{\"cursors\":{d},\"matches\":{d},\"captures\":{d},\"symbols\":{d},\"bytes\":{d}}}}}}},\"time_us\":{{", .{
        r.document_symbols.cursors, r.document_symbols.matches, r.document_symbols.captures, r.symbols, r.symbols_bytes,
    });

    const values = try std.heap.smp_allocator.alloc(u64, samples.len);
    defer std.heap.smp_allocator.free(values);
    for (std.enums.values(Stage), 0..) |stage, s| {
        for (samples, 0..) |sample, i| values[i] = sample.ns[s];
        std.mem.sortUnstable(u64, values, {}, std.sort.asc(u64));
        const separator = if (s + 1 == stage_count) "" else ",";
        try out.print("\"{s}\":{{\"min\":{d:.1},\"median\":{d:.1}}}{s}", .{ @tagName(stage), micros(values[0]), micros(values[values.len / 2]), separator });
    }
    try out.print("}},\"injected_languages\":[", .{});
    const first = samples[0];
    for (first.injected_languages[0..first.injected_language_count], 0..) |entry, l| {
        for (samples, 0..) |sample, i| values[i] = if (l < sample.injected_language_count) sample.injected_languages[l].parse_ns else 0;
        std.mem.sortUnstable(u64, values, {}, std.sort.asc(u64));
        const parse_min = values[0];
        const parse_median = values[values.len / 2];
        for (samples, 0..) |sample, i| values[i] = if (l < sample.injected_language_count) sample.injected_languages[l].query_ns else 0;
        std.mem.sortUnstable(u64, values, {}, std.sort.asc(u64));
        const separator = if (l + 1 == first.injected_language_count) "" else ",";
        try out.print("{{\"language\":\"{s}\",\"regions\":{d},\"parses\":{d},\"parse_us\":{{\"min\":{d:.1},\"median\":{d:.1}}},\"query_us\":{{\"min\":{d:.1},\"median\":{d:.1}}}}}{s}", .{
            entry.language, entry.regions, first.counts.injected_language_parses[l], micros(parse_min), micros(parse_median), micros(values[0]), micros(values[values.len / 2]), separator,
        });
    }
    try out.print("]}}\n", .{});
    try out.flush();
}

fn nanos() u64 {
    const c = std.c;
    var ts: c.timespec = undefined;
    _ = c.clock_gettime(c.CLOCK.MONOTONIC, &ts);
    return @as(u64, @intCast(ts.sec)) * std.time.ns_per_s + @as(u64, @intCast(ts.nsec));
}

fn micros(ns: u64) f64 {
    return @as(f64, @floatFromInt(ns)) / std.time.ns_per_us;
}

// ── Synthetic loop (autoresearch) ──────────────────────────────────────────

const line_count_synthetic = 2000;
const iterations_synthetic = 160;
const warmup_iterations = 20;
const target_line = line_count_synthetic / 2;

fn runSynthetic(alloc: std.mem.Allocator) !void {
    var source = try buildElixirSource(alloc);
    defer source.deinit(alloc);

    var hl = try Highlighter.init(alloc);
    defer hl.deinit();

    if (!hl.setLanguage("elixir")) return error.LanguageUnavailable;
    var injections: InjectionLayers = .{};
    defer injections.deinit();
    try hl.parseFull(source.items, &injections);

    for (0..warmup_iterations) |i| {
        const edit = try mutateOneLine(alloc, &source, i);
        try hl.parseIncremental(&.{edit}, source.items, &injections);
        var result = try hl.highlightWithInjections(&injections);
        result.deinit();
    }

    var parse_times = try alloc.alloc(f64, iterations_synthetic);
    defer alloc.free(parse_times);
    var highlight_times = try alloc.alloc(f64, iterations_synthetic);
    defer alloc.free(highlight_times);
    var total_times = try alloc.alloc(f64, iterations_synthetic);
    defer alloc.free(total_times);
    var span_counts = try alloc.alloc(f64, iterations_synthetic);
    defer alloc.free(span_counts);

    for (0..iterations_synthetic) |i| {
        const edit = try mutateOneLine(alloc, &source, i + warmup_iterations);

        const start_ns = nanos();
        try hl.parseIncremental(&.{edit}, source.items, &injections);
        const parse_ns = nanos();

        var result = try hl.highlightWithInjections(&injections);
        const end_ns = nanos();

        parse_times[i] = micros(parse_ns - start_ns);
        highlight_times[i] = micros(end_ns - parse_ns);
        total_times[i] = micros(end_ns - start_ns);
        span_counts[i] = @floatFromInt(result.spans.len);
        result.deinit();
    }

    printMetric("ts_update_highlight_us", percentile(total_times, 0.50));
    printMetric("ts_update_highlight_p95_us", percentile(total_times, 0.95));
    printMetric("ts_parse_us", percentile(parse_times, 0.50));
    printMetric("ts_highlight_us", percentile(highlight_times, 0.50));
    printMetric("ts_highlight_p95_us", percentile(highlight_times, 0.95));
    printMetric("ts_span_count", percentile(span_counts, 0.50));
    printMetric("ts_line_count", @as(f64, @floatFromInt(line_count_synthetic)));
}

fn buildElixirSource(alloc: std.mem.Allocator) !std.ArrayListUnmanaged(u8) {
    var source = std.ArrayListUnmanaged(u8).empty;
    errdefer source.deinit(alloc);

    for (0..line_count_synthetic) |i| {
        const line = try alloc.print(
            "def render_row_{d}(value), do: value |> Kernel.+({d}) |> Integer.to_string() # benchmark line {d}\n",
            .{ i, i, i },
        );
        defer alloc.free(line);
        try source.appendSlice(alloc, line);
    }

    return source;
}

fn mutateOneLine(alloc: std.mem.Allocator, source: *std.ArrayListUnmanaged(u8), iteration: usize) !protocol.EditDelta {
    const marker = "# benchmark line ";
    const found = findNthMarker(source.items, marker, target_line) orelse return error.MarkerNotFound;
    const start = found + marker.len;
    var line_start = start;
    while (line_start > 0 and source.items[line_start - 1] != '\n') : (line_start -= 1) {}
    var end = start;
    while (end < source.items.len and source.items[end] != '\n') : (end += 1) {}

    var buf: [32]u8 = undefined;
    const replacement = try std.fmt.bufPrint(&buf, "{d}", .{iteration});
    // The edited line is `target_line`; tree-sitter needs its real row to reuse the tree around it.
    const edit = protocol.EditDelta{
        .start_byte = @intCast(start),
        .old_end_byte = @intCast(end),
        .new_end_byte = @intCast(start + replacement.len),
        .start_row = target_line,
        .start_col = @intCast(start - line_start),
        .old_end_row = target_line,
        .old_end_col = @intCast(end - line_start),
        .new_end_row = target_line,
        .new_end_col = @intCast(start - line_start + replacement.len),
        .inserted_text = replacement,
    };
    try source.replaceRange(alloc, start, end - start, replacement);
    return edit;
}

fn findNthMarker(source: []const u8, marker: []const u8, target_index: usize) ?usize {
    var search_start: usize = 0;
    var current: usize = 0;
    while (std.mem.indexOfPos(u8, source, search_start, marker)) |found| {
        if (current == target_index) return found;
        current += 1;
        search_start = found + marker.len;
    }
    return null;
}

fn percentile(values: []f64, p: f64) f64 {
    std.mem.sortUnstable(f64, values, {}, std.sort.asc(f64));
    if (values.len == 0) return 0;
    const idx_float = @as(f64, @floatFromInt(values.len - 1)) * p;
    const idx: usize = @intFromFloat(idx_float);
    return values[@min(idx, values.len - 1)];
}

fn printMetric(name: []const u8, value: f64) void {
    std.debug.print("METRIC {s}={d:.2}\n", .{ name, value });
}
