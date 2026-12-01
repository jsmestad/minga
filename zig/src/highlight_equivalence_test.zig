//! Property tests for incremental highlighting (#4471).
//!
//! The parser process reparses an edited buffer incrementally, reusing the buffer's old tree, and then runs the full
//! highlight query on the new tree. It used to re-query only the edited line and reuse cached spans for the rest; each
//! defect of that shortcut (#4454, #4471) produced spans that differ from a full parse of the same bytes, and only a
//! comparison with a cold parse could see them. These tests apply generated edit sequences to a fixture for every
//! grammar that has a highlight query and compare the spans after every edit with a cold parse of the same bytes.
//!
//! The edits are shaped like those defects: delimiter tokens of the grammar (quotes, comment openers and closers, block
//! openers) inserted or deleted near line starts, line ends and just after block openers, newlines inserted, line
//! breaks deleted, and identifiers renamed in place, which changes no syntax but can flip a query predicate. Every case
//! is generated from a fixed seed that the failure message prints, so one case replays alone.
//!
//! Injected languages are compared too (#4487). The incremental path keeps each buffer's injected trees between
//! highlights and gives them the buffer's edits, as the parser process does. It keeps a tree unchanged when no edit
//! touched its region and the tree has no syntax error, and parses every other region from nothing, never from its old
//! tree (#4509); the cold parse builds every injected layer from nothing. Highlights, conceals and injection ranges
//! must agree.
//!
//! Every result, cold and incremental, is also encoded as highlight_line_spans (#4475) and must expand back to exactly
//! its spans, with every line's records equal to a brute-force clipping of the spans (`line_spans_test.zig`).
//!
//! The editor finds the lines an edit changed by comparing each line's records with the previous result's records for
//! the same line. A cold parse and an incremental parse that build the same tree query it alike, so they agree on span
//! order even where the order is arbitrary; only two different texts can show that it is. So every incremental result
//! is also compared with the previous result of its buffer: a line outside the edit whose text and whose records, as a
//! set, are unchanged must carry byte-identical records.

const std = @import("std");
const highlighter_mod = @import("highlighter.zig");
const protocol = @import("protocol.zig");
const line_spans_test = @import("line_spans_test.zig");

const Highlighter = highlighter_mod.Highlighter;
const HighlightResult = highlighter_mod.HighlightResult;
const InjectionLayers = highlighter_mod.InjectionLayers;
const Span = protocol.Span;
const c = highlighter_mod.c;

/// Every case seed derives from this value, the grammar's position in `grammars` and the case index.
const base_seed: u64 = 0x4471_0000_0000;
const cases_per_grammar = 10;
const min_edits_per_case = 5;
const max_edits_per_case = 8;
/// Steps in the two-buffer case. Each step edits one of the two buffers, chosen from the case's generator.
const two_buffer_steps = 16;
/// Lines prepended to the fixture to make the second buffer: every span sits at a different offset than in the first.
const second_buffer_prefix = "\n\n\n";

const EditKind = enum { insert_delimiter, delete_delimiter, insert_newline, join_lines, insert_identifier, rename_identifier };

const Edit = struct {
    kind: EditKind,
    start: usize,
    old_end: usize,
    text: []const u8,
};

const Grammar = struct {
    name: []const u8,
    /// About 20 lines of ASCII. Generated edits insert and delete ASCII only, so every position is a character boundary.
    source: []const u8,
    quotes: []const []const u8,
    /// Comment openers and closers.
    comments: []const []const u8,
    /// Tokens that open a block; edits are biased to the position just after them.
    openers: []const []const u8,
};

/// Why an incremental result differed from a cold parse.
const MismatchClass = enum {
    /// The incremental reparse built a different syntax tree than a cold parse, and the spans equal a full query of
    /// the incremental tree. The difference is tree-sitter's, not the highlighter's: one of the trees has an ERROR or
    /// MISSING node, and its error recovery depends on the old tree.
    incremental_tree,
    /// The same, with no ERROR or MISSING node in either tree: tree-sitter's incremental reparse of error-free text
    /// built a different tree than a cold parse of it (#4509).
    incremental_tree_error_free,
    /// The spans differ from a full query of the trees they came from. Every edit runs the full query, so this is a
    /// highlighter defect.
    highlighter,
};

/// An incremental result that differs from a cold parse for a reason this ticket does not fix.
/// The property tolerates a mismatch of that class for that grammar and edit kind only. The case then reparses the
/// buffer from nothing, as the parser process does on the next full parse, and goes on with its remaining edits.
/// Every entry must still reproduce: the test fails on an entry that no generated case reaches.
const KnownFailure = struct {
    scope: Scope,
    language: []const u8,
    kind: EditKind,
    class: MismatchClass,
};

/// Which run reached a known failure: the property's single-buffer or two-buffer cases, or the injection-heavy run
/// with its longer cases and several deltas per edit.
const Scope = enum { single_buffer, two_buffer, injection_heavy };

// Places where tree-sitter's incremental reparse builds a different tree than a parse of the same bytes from nothing:
// after an incremental edit, its error recovery can keep a different ERROR structure, so the highlights differ until
// the next full parse of the buffer. Every edit runs the full highlight query, so for these cases the spans equal a
// full query of the incremental tree by construction; the test still checks that, and what the property really
// asserts for them is that nothing other than the tree differs. Each entry is the first generated case that reaches
// it. A failure prints the entry to add, and an entry that no case reproduces any more fails with the entry to delete.
const known_failures = [_]KnownFailure{
    .{ .scope = .single_buffer, .language = "typescript", .kind = .insert_delimiter, .class = .incremental_tree },
    .{ .scope = .single_buffer, .language = "c", .kind = .delete_delimiter, .class = .incremental_tree },
    .{ .scope = .single_buffer, .language = "c", .kind = .insert_identifier, .class = .incremental_tree },
    .{ .scope = .single_buffer, .language = "dart", .kind = .delete_delimiter, .class = .incremental_tree },
    .{ .scope = .single_buffer, .language = "dart", .kind = .insert_delimiter, .class = .incremental_tree },
    .{ .scope = .single_buffer, .language = "dart", .kind = .insert_identifier, .class = .incremental_tree },
    .{ .scope = .single_buffer, .language = "dart", .kind = .insert_newline, .class = .incremental_tree },
    .{ .scope = .single_buffer, .language = "dart", .kind = .join_lines, .class = .incremental_tree },
    .{ .scope = .single_buffer, .language = "sql", .kind = .insert_delimiter, .class = .incremental_tree },
    .{ .scope = .two_buffer, .language = "dart", .kind = .delete_delimiter, .class = .incremental_tree },
    .{ .scope = .two_buffer, .language = "dart", .kind = .rename_identifier, .class = .incremental_tree },
    // A buffer whose language is `markdown_inline` reparses its outer tree incrementally, and the vendored grammar's
    // incremental reparse is not always a cold parse even without errors (#4509): `A *[modat* editor` with a newline
    // typed after `[` keeps `(inline)` where a cold parse finds emphasis. Injected layers never reparse with an old
    // tree; the outer tree of such a buffer still does. Two of the 40 injection-heavy cases reach every edit kind.
    .{ .scope = .injection_heavy, .language = "markdown_inline", .kind = .insert_newline, .class = .incremental_tree_error_free },
    .{ .scope = .injection_heavy, .language = "markdown_inline", .kind = .insert_delimiter, .class = .incremental_tree_error_free },
    .{ .scope = .injection_heavy, .language = "markdown_inline", .kind = .delete_delimiter, .class = .incremental_tree_error_free },
    .{ .scope = .injection_heavy, .language = "markdown_inline", .kind = .join_lines, .class = .incremental_tree_error_free },
    .{ .scope = .injection_heavy, .language = "markdown_inline", .kind = .rename_identifier, .class = .incremental_tree_error_free },
    .{ .scope = .injection_heavy, .language = "markdown_inline", .kind = .insert_identifier, .class = .incremental_tree_error_free },
    // Two deltas in one reparse of a Vim buffer whose earlier edits left ERROR nodes: error recovery again.
    .{ .scope = .injection_heavy, .language = "vim", .kind = .rename_identifier, .class = .incremental_tree },
};

const Stats = struct {
    /// Edits whose parse reused an old tree, the way the parser process handles `edit_buffer`.
    incremental_parses: usize = 0,
    edits: usize = 0,
    edits_by_kind: [@typeInfo(EditKind).@"enum".field_names.len]usize = @splat(0),
    known_failures_seen: [known_failures.len]bool = @splat(false),
    /// Results whose highlight_line_spans frame was checked against their spans.
    line_span_checks: usize = 0,
    /// Lines outside an edit with unchanged text and unchanged records, compared byte for byte with the previous result.
    unchanged_lines: usize = 0,
    /// Those of `unchanged_lines` with two records that differ only in their capture, the order the sort must fix.
    unchanged_tied_lines: usize = 0,
    /// Injected layers of incremental highlights: kept without a parse, or parsed from nothing.
    layers: highlighter_mod.LayerWork = .{},
};

test "highlight equivalence: every grammar with a highlight query has a fixture" {
    var hl = try Highlighter.init(std.testing.allocator);
    defer hl.deinit();

    // Only grammars without a fixture are activated here: activation compiles every query of a grammar, which the
    // property below does anyway for each fixture, and checks there.
    var it = hl.languages.keyIterator();
    while (it.next()) |name| {
        if (grammarNamed(name.*) != null) continue;
        try std.testing.expect(hl.setLanguage(name.*));
        if (hl.query == null) continue;
        std.debug.print("grammar {s} has a highlight query but no fixture in highlight_equivalence_test.zig\n", .{name.*});
        return error.MissingFixture;
    }
}

test "highlight equivalence: generated edits in one buffer and in two buffers highlight like a cold parse" {
    const alloc = std.testing.allocator;
    var stats: Stats = .{};

    for (grammars, 0..) |grammar, grammar_index| {
        // Activating a language compiles its queries, which costs far more than the parses. Each grammar gets one
        // highlighter for the incremental path and one for the cold parses, and every case starts with a parse from
        // nothing, so no case sees the tree of the case before it.
        var hl = try Highlighter.init(alloc);
        defer hl.deinit();
        var cold = try Highlighter.init(alloc);
        defer cold.deinit();
        try std.testing.expect(hl.setLanguage(grammar.name));
        try std.testing.expect(cold.setLanguage(grammar.name));
        if (cold.query == null) {
            std.debug.print("fixture {s} names no grammar with a highlight query\n", .{grammar.name});
            return error.FixtureWithoutQuery;
        }

        const layers_before = stats.layers;
        for (0..cases_per_grammar) |case_index| {
            try runSingleBufferCase(alloc, &hl, grammar_index, case_index, &cold, &stats);
        }
        try runTwoBufferCase(alloc, &hl, grammar_index, &cold, &stats);
        try expectRetainedLayersExercised(grammar.name, layers_before, stats.layers);
    }

    try expectKnownFailuresReproduce(stats, &.{ .single_buffer, .two_buffer });
    // Every edit must have reached the incremental reparse; a parse from nothing would make the comparison vacuous.
    try std.testing.expect(stats.edits > 0);
    try std.testing.expectEqual(stats.edits, stats.incremental_parses);
    // Every incremental result and every parse from nothing was checked as line spans.
    try std.testing.expect(stats.line_span_checks > stats.edits);
    // Unchanged lines were compared with the previous result, including lines whose order only the tie-break decides.
    try std.testing.expect(stats.unchanged_lines > 0);
    try std.testing.expect(stats.unchanged_tied_lines > 0);
    // Injected trees were kept and parsed again on the incremental path.
    try std.testing.expect(stats.layers.kept > 0 and stats.layers.parsed > 0);
    try std.testing.expectEqual(@as(usize, 0), highlighter_mod.live_injected_trees);
    for (stats.edits_by_kind, 0..) |count, kind| {
        if (count > 0) continue;
        std.debug.print("no generated edit is of kind {s}\n", .{@tagName(@as(EditKind, @fromBackingInt(@intCast(kind))))});
        return error.VacuousProperty;
    }
}

/// Applies `edit` through `parseIncremental` to the buffer's outer tree and its injected trees `layers`, and counts
/// it, after checking that the highlighter holds the buffer's old tree, so the reparse is incremental.
fn reparse(hl: *Highlighter, layers: *InjectionLayers, before: []const u8, edited: []const u8, edit: Edit, stats: *Stats) !void {
    stats.edits += 1;
    stats.edits_by_kind[@backingInt(edit.kind)] += 1;
    if (hl.tree != null) stats.incremental_parses += 1;
    try hl.parseIncremental(&.{editDelta(before, edited, edit)}, edited, layers);
}

/// Highlights the buffer the highlighter holds with its injected trees `layers`, as `edit_buffer` does, and counts
/// what happened to those trees.
fn highlightIncremental(hl: *Highlighter, layers: *InjectionLayers, stats: *Stats) !HighlightResult {
    const result = try hl.highlightWithInjections(layers);
    stats.layers.kept += layers.last.kept;
    stats.layers.parsed += layers.last.parsed;
    return result;
}

/// Grammars whose injection queries name only languages that cannot have an injected tree here: a language that is
/// not registered (`comment`, `regex`, `jq`, `nu`, `pod`, `latex`) is no region, and `heex` is registered without a
/// highlight query, so its regions are reported but never parsed. Elixir has layers: its doc strings are Markdown.
const grammars_without_injected_layers = [_][]const u8{ "zig", "xml", "swift", "protobuf", "fish" };

/// Grammars whose injected layers usually have a syntax error, so the fixed seeds may keep none of their trees: Rust's
/// macro token trees are injected as Rust source files, and a token tree such as `("{}", x)` is an expression statement
/// with a missing `;`. Other edits keep some (a stress run kept 132 Rust layers), so these grammars must only have
/// parsed layers; whether any was kept depends on the seed.
const grammars_with_erroneous_layers = [_][]const u8{"rust"};

/// A grammar whose fixture has injected layers must have kept some of them and parsed others again, or the property
/// says nothing about retained trees for it.
fn expectRetainedLayersExercised(name: []const u8, before: highlighter_mod.LayerWork, after: highlighter_mod.LayerWork) !void {
    const layers = after.kept + after.parsed - (before.kept + before.parsed);
    if (layers == 0) return;
    const kept = after.kept - before.kept;
    const parsed = after.parsed - before.parsed;
    const mostly_erroneous = for (grammars_with_erroneous_layers) |listed| {
        if (std.mem.eql(u8, listed, name)) break true;
    } else false;
    if (mostly_erroneous) {
        if (parsed > 0) return;
    } else if (kept > 0 and parsed > 0) return;
    std.debug.print("grammar {s}: generated edits kept {d} and parsed {d} injected trees\n", .{ name, kept, parsed });
    return error.VacuousProperty;
}

/// Case `cases_per_grammar` of each grammar is its two-buffer case.
fn caseSeed(grammar_index: usize, case_index: usize) u64 {
    return base_seed | (@as(u64, grammar_index) << 16) | @as(u64, case_index);
}

fn grammarNamed(name: []const u8) ?Grammar {
    return grammars[grammarIndex(name) orelse return null];
}

fn grammarIndex(name: []const u8) ?usize {
    for (grammars, 0..) |grammar, index| {
        if (std.mem.eql(u8, grammar.name, name)) return index;
    }
    return null;
}

fn runSingleBufferCase(alloc: std.mem.Allocator, hl: *Highlighter, grammar_index: usize, case_index: usize, cold: *Highlighter, stats: *Stats) !void {
    return runSingleBufferCaseShaped(alloc, hl, grammar_index, case_index, cold, stats, .{});
}

/// The seeds and edit counts of a group of generated cases.
const CaseShape = struct {
    /// Every case seed of the group derives from this value.
    base: u64 = base_seed,
    min_edits: u64 = min_edits_per_case,
    max_edits: u64 = max_edits_per_case,
    /// The scope of the known failures the group may reach; null for the property's own cases.
    scope: ?Scope = null,
};

fn runSingleBufferCaseShaped(alloc: std.mem.Allocator, hl: *Highlighter, grammar_index: usize, case_index: usize, cold: *Highlighter, stats: *Stats, shape: CaseShape) !void {
    const grammar = grammars[grammar_index];
    const seed = shape.base | (@as(u64, grammar_index) << 16) | @as(u64, case_index);
    var prng = std.Random.DefaultPrng.init(seed);
    const rng = prng.random();

    var source = try alloc.dupe(u8, grammar.source);
    defer alloc.free(source);
    var layers: InjectionLayers = .{};
    defer layers.deinit();
    // The highlight_line_spans frame of the buffer's latest result, which the editor compares the next result with.
    var previous = try parseFromNothing(hl, &layers, source, stats);
    defer alloc.free(previous);

    const edit_count = rng.intRangeAtMost(u64, shape.min_edits, shape.max_edits);
    for (0..edit_count) |edit_index| {
        const edit = generateEdit(rng, grammar, source);
        const edited = try applyEdit(alloc, source, edit);

        try reparse(hl, &layers, source, edited, edit, stats);
        var incremental = try highlightIncremental(hl, &layers, stats);
        defer incremental.deinit();
        const frame = try expectLineSpans(edited, incremental.spans, stats);

        const before = source;
        source = edited;
        defer alloc.free(before);

        const failure: Failure = .{ .grammar = grammar, .seed = seed, .case_index = case_index, .edit_index = edit_index, .edit = edit, .before = before, .buffer = null, .scope = shape.scope };
        expectUnchangedLinesKeepRecords(alloc, before, previous, source, frame, edit, stats) catch |err| {
            alloc.free(frame);
            printFailure(failure, source);
            return err;
        };
        alloc.free(previous);
        previous = frame;

        switch (try compareWithColdParse(hl, &layers, &incremental, cold, source, failure, stats)) {
            .equal => {},
            .known_failure => {
                alloc.free(previous);
                previous = try parseFromNothing(hl, &layers, source, stats);
            },
        }
    }
}

/// What the parser process does for `parse_buffer`: a parse without an old tree, which discards the buffer's injected
/// trees `layers`, then a full highlight that leaves new ones there. Returns the result's highlight_line_spans frame,
/// which the caller owns.
fn parseFromNothing(hl: *Highlighter, layers: *InjectionLayers, source: []const u8, stats: *Stats) ![]u8 {
    try hl.parseFull(source, layers);
    var result = try hl.highlightWithInjections(layers);
    defer result.deinit();
    return expectLineSpans(source, result.spans, stats);
}

/// The result's spans grouped by line must expand back to exactly the spans. Returns the frame, which the caller owns.
fn expectLineSpans(source: []const u8, spans: []const Span, stats: *Stats) ![]u8 {
    stats.line_span_checks += 1;
    const alloc = std.testing.allocator;
    const frame = try protocol.encodeHighlightLineSpans(alloc, 1, 1, source, spans);
    errdefer alloc.free(frame);
    try line_spans_test.expectFrameMatchesSpans(alloc, frame, source, spans);
    return frame;
}

/// Compares every line outside `edit` with the line it was before the edit, the way the editor finds changed lines.
/// A line whose text and whose records, as a set, are unchanged must carry byte-identical records: otherwise the
/// editor repaints it for nothing, and where two tied records name different faces the painter, which lets the first
/// of equal records win, can change its color. `before_frame` and `after_frame` are highlight_line_spans frames of
/// `before` and `after`, and `after` is `before` with `edit` applied.
fn expectUnchangedLinesKeepRecords(alloc: std.mem.Allocator, before: []const u8, before_frame: []const u8, after: []const u8, after_frame: []const u8, edit: Edit, stats: *Stats) !void {
    var old_frame = try line_spans_test.decodeFrame(alloc, before_frame);
    defer old_frame.deinit(alloc);
    var new_frame = try line_spans_test.decodeFrame(alloc, after_frame);
    defer new_frame.deinit(alloc);
    const old_bytes = try line_spans_test.lineRecordBytes(alloc, before_frame);
    defer alloc.free(old_bytes);
    const new_bytes = try line_spans_test.lineRecordBytes(alloc, after_frame);
    defer alloc.free(new_bytes);

    // Lines before the edit keep their index; lines after it shift by the number of lines the edit added.
    const start_row = pointAt(before, edit.start).row;
    const old_end_row = pointAt(before, edit.old_end).row;
    const new_end_row = start_row + @as(u32, @intCast(std.mem.count(u8, edit.text, "\n")));

    for (new_frame.lines, 0..) |records, line_index| {
        const line: u32 = @intCast(line_index);
        const old_line: u32 = if (line < start_row) line else if (line > new_end_row) line - new_end_row + old_end_row else continue;
        if (!std.mem.eql(u8, lineText(before, old_line), lineText(after, line))) continue;
        if (!try sameRecordSet(alloc, old_frame.lines[old_line], records)) continue;

        stats.unchanged_lines += 1;
        if (hasTiedRecords(records)) stats.unchanged_tied_lines += 1;
        if (std.mem.eql(u8, old_bytes[old_line], new_bytes[line])) continue;

        std.debug.print(
            \\
            \\an unchanged line carries its records in a different order than before the edit
            \\  line {d} (line {d} before the edit): "{f}"
            \\  records before: {any}
            \\  records after:  {any}
            \\
        , .{ line, old_line, std.zig.fmtString(lineText(after, line)), old_frame.lines[old_line], records });
        return error.UnchangedLineRecordsReordered;
    }
}

fn lineText(source: []const u8, line: u32) []const u8 {
    return source[lineStart(source, line)..lineEnd(source, line)];
}

/// Whether two lines carry the same records, ignoring their order.
fn sameRecordSet(alloc: std.mem.Allocator, a: []const line_spans_test.Record, b: []const line_spans_test.Record) !bool {
    if (a.len != b.len) return false;
    const left = try alloc.dupe(line_spans_test.Record, a);
    defer alloc.free(left);
    const right = try alloc.dupe(line_spans_test.Record, b);
    defer alloc.free(right);
    std.mem.sortUnstable(line_spans_test.Record, left, {}, recordLessThan);
    std.mem.sortUnstable(line_spans_test.Record, right, {}, recordLessThan);
    for (left, right) |l, r| {
        if (!std.meta.eql(l, r)) return false;
    }
    return true;
}

/// A total order on every field of a record, for comparing sets.
fn recordLessThan(_: void, a: line_spans_test.Record, b: line_spans_test.Record) bool {
    inline for (.{ "start_col", "end_col", "width", "capture_id", "pattern_index", "layer", "flags" }) |field| {
        if (@field(a, field) != @field(b, field)) return @field(a, field) < @field(b, field);
    }
    return false;
}

/// Whether two records of a line cover the same bytes with the same layer and pattern but name different captures:
/// the painter cannot rank them, so their order decides which one paints.
fn hasTiedRecords(records: []const line_spans_test.Record) bool {
    for (records, 0..) |a, i| {
        for (records[i + 1 ..]) |b| {
            if (a.start_col == b.start_col and a.end_col == b.end_col and a.width == b.width and a.layer == b.layer and
                a.pattern_index == b.pattern_index and a.flags == b.flags and a.capture_id != b.capture_id) return true;
        }
    }
    return false;
}

/// Prints how to replay a failing edit.
fn printFailure(failure: Failure, source: []const u8) void {
    std.debug.print(
        \\  language: {s}
        \\  seed: 0x{x} (case {d}{s}), edit {d}{s}
        \\  edit: {s} at byte {d}, replaces {d} bytes with "{f}"
        \\  source before the edit:
        \\{s}
        \\  source after the edit:
        \\{s}
        \\
    , .{
        failure.grammar.name,
        failure.seed,
        failure.case_index,
        if (failure.buffer != null) ", two-buffer case" else "",
        failure.edit_index,
        if (failure.buffer) |id| (if (id == 1) " on buffer 1" else " on buffer 2") else "",
        @tagName(failure.edit.kind),
        failure.edit.start,
        failure.edit.old_end - failure.edit.start,
        std.zig.fmtString(failure.edit.text),
        failure.before,
        source,
    });
}

const BufferSlot = struct {
    id: u32,
    source: []u8,
    tree: ?*c.TSTree = null,
    /// The buffer's own injected trees, passed to the highlighter with every parse and highlight of this buffer.
    injections: InjectionLayers = .{},
    /// The highlight_line_spans frame of the buffer's latest result.
    frame: []const u8 = &.{},

    /// Installs this buffer in the highlighter the way the parser process does before every command.
    fn install(self: *BufferSlot, hl: *Highlighter) void {
        hl.tree = self.tree;
        self.tree = null;
        hl.current_source = self.source;
    }

    fn save(self: *BufferSlot, hl: *Highlighter) void {
        self.tree = hl.tree;
        hl.tree = null;
    }
};

fn runTwoBufferCase(alloc: std.mem.Allocator, hl: *Highlighter, grammar_index: usize, cold: *Highlighter, stats: *Stats) !void {
    const grammar = grammars[grammar_index];
    const seed = caseSeed(grammar_index, cases_per_grammar);
    var prng = std.Random.DefaultPrng.init(seed);
    const rng = prng.random();

    // The buffers below bring their own trees.
    if (hl.tree) |tree| c.ts_tree_delete(tree);
    hl.tree = null;

    var slots = [2]BufferSlot{
        .{ .id = 1, .source = try alloc.dupe(u8, grammar.source) },
        .{ .id = 2, .source = try std.mem.concat(alloc, u8, &.{ second_buffer_prefix, grammar.source }) },
    };
    defer for (&slots) |*slot| {
        if (slot.tree) |tree| c.ts_tree_delete(tree);
        slot.injections.deinit();
        alloc.free(slot.source);
        alloc.free(slot.frame);
    };

    for (&slots) |*slot| {
        slot.install(hl);
        slot.frame = try parseFromNothing(hl, &slot.injections, slot.source, stats);
        slot.save(hl);
    }

    // The buffer of each step comes from the generator, so some steps stay on one buffer and others switch buffers.
    for (0..two_buffer_steps) |step| {
        const index = rng.uintLessThan(u64, slots.len);
        const slot = &slots[index];
        const edit = generateEdit(rng, grammar, slot.source);
        const edited = try applyEdit(alloc, slot.source, edit);
        const before = slot.source;

        slot.install(hl);
        defer slot.save(hl);
        try reparse(hl, &slot.injections, before, edited, edit, stats);
        slot.source = edited;
        defer alloc.free(before);

        var incremental = try highlightIncremental(hl, &slot.injections, stats);
        defer incremental.deinit();
        const frame = try expectLineSpans(slot.source, incremental.spans, stats);

        const failure: Failure = .{ .grammar = grammar, .seed = seed, .case_index = cases_per_grammar, .edit_index = step, .edit = edit, .before = before, .buffer = slot.id };
        expectUnchangedLinesKeepRecords(alloc, before, slot.frame, slot.source, frame, edit, stats) catch |err| {
            alloc.free(frame);
            printFailure(failure, slot.source);
            return err;
        };
        alloc.free(slot.frame);
        slot.frame = frame;

        switch (try compareWithColdParse(hl, &slot.injections, &incremental, cold, slot.source, failure, stats)) {
            .equal => {},
            .known_failure => {
                alloc.free(slot.frame);
                slot.frame = try parseFromNothing(hl, &slot.injections, slot.source, stats);
            },
        }
    }
}

/// Everything needed to replay a failing edit.
const Failure = struct {
    grammar: Grammar,
    seed: u64,
    case_index: usize,
    edit_index: usize,
    edit: Edit,
    before: []const u8,
    /// The buffer id in the two-buffer case.
    buffer: ?u32,
    /// Set by runs other than the property's own.
    scope: ?Scope = null,
};

const Comparison = enum { equal, known_failure };

fn compareWithColdParse(hl: *Highlighter, layers: *const InjectionLayers, incremental: *const HighlightResult, cold: *Highlighter, source: []const u8, failure: Failure, stats: *Stats) !Comparison {
    // `parse` discards the previous tree and has no changed range, so the cold highlighter runs the full query on a
    // tree built from nothing, and every injected layer of `cold_layers` starts empty, so each is parsed from
    // nothing too. Only the compiled queries survive between parses, and they do not depend on the source.
    try cold.parse(source);
    var cold_layers: InjectionLayers = .{};
    defer cold_layers.deinit();
    var expected = try cold.highlightWithInjections(&cold_layers);
    defer expected.deinit();
    try std.testing.expectEqual(@as(u32, 0), cold_layers.last.kept);

    if (sameResult(&expected, incremental)) return .equal;

    const outer_equal = sameTree(hl.tree.?, cold.tree.?);
    const cold_has_error = c.ts_node_has_error(c.ts_tree_root_node(cold.tree.?));
    const trees_equal = outer_equal and sameLayerTrees(layers, &cold_layers);
    // Injected trees are never reparsed with an old tree: each is a parse from nothing of its regions, or a kept
    // tree of the same bytes. With equal outer trees, an injected tree that differs is the highlighter's defect.
    const class: MismatchClass = if (trees_equal or outer_equal) .highlighter else class: {
        // The outer trees differ. A full query of a copy of the incremental outer tree, with its injected layers
        // parsed from nothing, is what the highlighter must have returned for it; only then is the difference
        // tree-sitter's.
        c.ts_tree_delete(cold.tree.?);
        cold.tree = c.ts_tree_copy(hl.tree.?);
        var reference = try cold.highlightWithInjections(null);
        defer reference.deinit();
        if (!sameResult(&reference, incremental)) break :class .highlighter;
        break :class if (cold_has_error or c.ts_node_has_error(c.ts_tree_root_node(hl.tree.?))) .incremental_tree else .incremental_tree_error_free;
    };

    for (known_failures, 0..) |known, i| {
        const scope: Scope = failure.scope orelse if (failure.buffer == null) .single_buffer else .two_buffer;
        if (known.scope == scope and known.class == class and known.kind == failure.edit.kind and std.mem.eql(u8, known.language, failure.grammar.name)) {
            stats.known_failures_seen[i] = true;
            return .known_failure;
        }
    }

    try cold.parse(source);
    var cold_again = try cold.highlightWithInjections(null);
    defer cold_again.deinit();
    reportMismatch(class, trees_equal, &cold_again, incremental, source, failure);

    return error.IncrementalHighlightDiffersFromColdParse;
}

fn sameResult(expected: *const HighlightResult, actual: *const HighlightResult) bool {
    return sameSpans(expected.spans, actual.spans) and sameConceals(expected.conceal_spans, actual.conceal_spans) and
        sameInjectionRanges(expected.injection_ranges, actual.injection_ranges);
}

fn sameInjectionRanges(expected: []const highlighter_mod.InjectionRange, actual: []const highlighter_mod.InjectionRange) bool {
    if (expected.len != actual.len) return false;
    for (expected, actual) |e, a| {
        if (e.start_byte != a.start_byte or e.end_byte != a.end_byte) return false;
        if (!std.mem.eql(u8, e.language, a.language)) return false;
    }
    return true;
}

/// Whether two sets of injected layers have the same languages and trees, in the same order.
fn sameLayerTrees(a: *const InjectionLayers, b: *const InjectionLayers) bool {
    if (a.count() != b.count()) return false;
    for (a.layers.items, b.layers.items) |left, right| {
        if (!std.mem.eql(u8, left.language, right.language)) return false;
        if (!sameTree(left.tree, right.tree)) return false;
    }
    return true;
}

/// Compares field by field: `Span` has padding bytes, so a byte comparison of two slices is not meaningful.
fn sameSpans(expected: []const Span, actual: []const Span) bool {
    if (expected.len != actual.len) return false;
    for (expected, actual) |e, a| {
        if (!std.meta.eql(e, a)) return false;
    }
    return true;
}

fn sameConceals(expected: []const highlighter_mod.ConcealSpan, actual: []const highlighter_mod.ConcealSpan) bool {
    if (expected.len != actual.len) return false;
    for (expected, actual) |e, a| {
        if (e.start_byte != a.start_byte or e.end_byte != a.end_byte) return false;
        if (!std.mem.eql(u8, e.replacement, a.replacement)) return false;
    }
    return true;
}

/// Whether two trees have the same nodes over the same bytes. The S-expression of a tree has no positions, so two
/// trees of one shape whose nodes cover different bytes would look equal by it.
fn sameTree(a: *c.TSTree, b: *c.TSTree) bool {
    return sameNodes(c.ts_tree_root_node(a), c.ts_tree_root_node(b));
}

fn sameNodes(a: c.TSNode, b: c.TSNode) bool {
    if (c.ts_node_symbol(a) != c.ts_node_symbol(b)) return false;
    if (c.ts_node_start_byte(a) != c.ts_node_start_byte(b) or c.ts_node_end_byte(a) != c.ts_node_end_byte(b)) return false;
    if (c.ts_node_is_missing(a) != c.ts_node_is_missing(b)) return false;
    const count = c.ts_node_child_count(a);
    if (count != c.ts_node_child_count(b)) return false;
    for (0..count) |i| {
        if (!sameNodes(c.ts_node_child(a, @intCast(i)), c.ts_node_child(b, @intCast(i)))) return false;
    }
    return true;
}

fn reportMismatch(class: MismatchClass, trees_equal: bool, expected: *const HighlightResult, actual: *const HighlightResult, source: []const u8, failure: Failure) void {
    std.debug.print(
        \\
        \\incremental highlights differ from a cold parse
        \\  language: {s}
        \\  seed: 0x{x} (case {d}{s}), edit {d}{s}
        \\  edit: {s} at byte {d}, replaces {d} bytes with "{f}"
        \\  {s}
        \\  spans: cold {d}, incremental {d}; conceals: cold {d}, incremental {d}
        \\
    , .{
        failure.grammar.name,
        failure.seed,
        failure.case_index,
        if (failure.buffer != null) ", two-buffer case" else "",
        failure.edit_index,
        if (failure.buffer) |id| (if (id == 1) " on buffer 1" else " on buffer 2") else "",
        @tagName(failure.edit.kind),
        failure.edit.start,
        failure.edit.old_end - failure.edit.start,
        std.zig.fmtString(failure.edit.text),
        switch (class) {
            .highlighter => if (trees_equal)
                "class highlighter: the trees are equal, so the highlighter produced the difference"
            else
                "class highlighter: the outer trees are equal and an injected tree differs, or the spans differ from a full query of the incremental outer tree",
            .incremental_tree => "class incremental_tree: the trees differ, one has an ERROR or MISSING node, and the spans equal a full query of the incremental tree",
            .incremental_tree_error_free => "class incremental_tree_error_free: the trees differ, neither has an ERROR or MISSING node, and the spans equal a full query of the incremental tree",
        },
        expected.spans.len,
        actual.spans.len,
        expected.conceal_spans.len,
        actual.conceal_spans.len,
    });
    const shown = @max(expected.spans.len, actual.spans.len);
    for (0..shown) |i| {
        const e: ?Span = if (i < expected.spans.len) expected.spans[i] else null;
        const a: ?Span = if (i < actual.spans.len) actual.spans[i] else null;
        if (e != null and a != null and std.meta.eql(e.?, a.?)) continue;
        std.debug.print("  first differing span #{d}: cold {any}, incremental {any}\n", .{ i, e, a });
        break;
    }
    std.debug.print("  source before the edit:\n{s}\n  source after the edit:\n{s}\n", .{ failure.before, source });
    const entry_advice = switch (class) {
        .incremental_tree, .incremental_tree_error_free => "If this is a known tree-sitter difference, add this entry to `known_failures`:",
        .highlighter => "This is a highlighter defect: fix it. Listing it would hide the defect, but the entry would be:",
    };
    std.debug.print("  {s}\n    ", .{entry_advice});
    printEntry(.{ .scope = failure.scope orelse if (failure.buffer == null) .single_buffer else .two_buffer, .language = failure.grammar.name, .kind = failure.edit.kind, .class = class });
}

fn printEntry(entry: KnownFailure) void {
    std.debug.print(".{{ .scope = .{s}, .language = \"{s}\", .kind = .{s}, .class = .{s} }},\n", .{ @tagName(entry.scope), entry.language, @tagName(entry.kind), @tagName(entry.class) });
}

/// Fails on a known failure that no case reached, and prints every such entry to delete from `known_failures`.
fn expectKnownFailuresReproduce(stats: Stats, scopes: []const Scope) !void {
    var stale = false;
    for (known_failures, stats.known_failures_seen) |known, seen| {
        if (seen or std.mem.indexOfScalar(Scope, scopes, known.scope) == null) continue;
        if (!stale) std.debug.print("known failures that no generated case reproduces; delete these entries:\n", .{});
        stale = true;
        std.debug.print("    ", .{});
        printEntry(known);
    }
    if (stale) return error.StaleKnownFailure;
}

// ── Edit generation ──────────────────────────────────────────────────────

fn generateEdit(rng: std.Random, grammar: Grammar, source: []const u8) Edit {
    const kind = rng.enumValue(EditKind);
    switch (kind) {
        .insert_delimiter => {
            const at = pickPosition(rng, grammar, source);
            return .{ .kind = kind, .start = at, .old_end = at, .text = pickDelimiter(rng, grammar) };
        },
        .delete_delimiter => if (pickDelimiterOccurrence(rng, grammar, source)) |found| {
            return .{ .kind = kind, .start = found.start, .old_end = found.start + found.len, .text = "" };
        },
        .join_lines => if (pickLineBreak(rng, source)) |at| {
            return .{ .kind = kind, .start = at, .old_end = at + 1, .text = "" };
        },
        .insert_newline => {
            const at = pickPosition(rng, grammar, source);
            return .{ .kind = kind, .start = at, .old_end = at, .text = "\n" };
        },
        .rename_identifier => if (pickIdentifierLetter(rng, source)) |at| {
            return .{ .kind = kind, .start = at, .old_end = at + 1, .text = otherLetter(rng, source[at]) };
        },
        .insert_identifier => {},
    }
    // No delimiter, line break or identifier to edit: insert an identifier character instead.
    const at = pickPosition(rng, grammar, source);
    return .{ .kind = .insert_identifier, .start = at, .old_end = at, .text = "x" };
}

/// Line starts, line ends and the position just after a block opener, with an occasional position anywhere.
fn pickPosition(rng: std.Random, grammar: Grammar, source: []const u8) usize {
    const line = rng.uintLessThan(u64, lineCount(source));
    return switch (rng.uintLessThan(u8, 10)) {
        0...2 => lineStart(source, line),
        3...5 => lineEnd(source, line),
        6...8 => afterOpener(rng, grammar, source) orelse lineStart(source, line),
        else => rng.uintAtMost(u64, source.len),
    };
}

fn pickDelimiter(rng: std.Random, grammar: Grammar) []const u8 {
    const total = grammar.quotes.len + grammar.comments.len + grammar.openers.len;
    var index = rng.uintLessThan(u64, total);
    for ([_][]const []const u8{ grammar.quotes, grammar.comments, grammar.openers }) |tokens| {
        if (index < tokens.len) return tokens[index];
        index -= tokens.len;
    }
    unreachable;
}

const Occurrence = struct { start: usize, len: usize };

fn pickDelimiterOccurrence(rng: std.Random, grammar: Grammar, source: []const u8) ?Occurrence {
    const lists = [_][]const []const u8{ grammar.quotes, grammar.comments, grammar.openers };
    const total = countOccurrences(&lists, source);
    if (total == 0) return null;
    return nthOccurrence(&lists, source, rng.uintLessThan(u64, total));
}

fn afterOpener(rng: std.Random, grammar: Grammar, source: []const u8) ?usize {
    const lists = [_][]const []const u8{grammar.openers};
    const total = countOccurrences(&lists, source);
    if (total == 0) return null;
    const found = nthOccurrence(&lists, source, rng.uintLessThan(u64, total)).?;
    return found.start + found.len;
}

fn countOccurrences(lists: []const []const []const u8, source: []const u8) usize {
    var total: usize = 0;
    for (lists) |tokens| {
        for (tokens) |token| total += std.mem.count(u8, source, token);
    }
    return total;
}

fn nthOccurrence(lists: []const []const []const u8, source: []const u8, n: usize) ?Occurrence {
    var remaining = n;
    for (lists) |tokens| {
        for (tokens) |token| {
            var from: usize = 0;
            while (std.mem.indexOfPos(u8, source, from, token)) |at| : (from = at + token.len) {
                if (remaining == 0) return .{ .start = at, .len = token.len };
                remaining -= 1;
            }
        }
    }
    return null;
}

/// A letter of an identifier-like token (letters, digits and `_`, starting with a letter or `_`), keywords included.
fn pickIdentifierLetter(rng: std.Random, source: []const u8) ?usize {
    var total: usize = 0;
    for (source, 0..) |byte, i| {
        if (isIdentifierLetter(source, i, byte)) total += 1;
    }
    if (total == 0) return null;
    var remaining = rng.uintLessThan(u64, total);
    for (source, 0..) |byte, i| {
        if (!isIdentifierLetter(source, i, byte)) continue;
        if (remaining == 0) return i;
        remaining -= 1;
    }
    unreachable;
}

fn isIdentifierLetter(source: []const u8, at: usize, byte: u8) bool {
    if (!std.ascii.isAlphabetic(byte)) return false;
    var start = at;
    while (start > 0 and (std.ascii.isAlphanumeric(source[start - 1]) or source[start - 1] == '_')) start -= 1;
    return std.ascii.isAlphabetic(source[start]) or source[start] == '_';
}

const lowercase_letters = "abcdefghijklmnopqrstuvwxyz";

/// One lowercase letter other than `original`, as a slice of a static string so the edit can keep it.
fn otherLetter(rng: std.Random, original: u8) []const u8 {
    const skip = std.ascii.toLower(original) - 'a';
    var index = rng.uintLessThan(u64, lowercase_letters.len - 1);
    if (index >= skip) index += 1;
    return lowercase_letters[index..][0..1];
}

fn pickLineBreak(rng: std.Random, source: []const u8) ?usize {
    const total = std.mem.count(u8, source, "\n");
    if (total == 0) return null;
    var remaining = rng.uintLessThan(u64, total);
    for (source, 0..) |byte, i| {
        if (byte != '\n') continue;
        if (remaining == 0) return i;
        remaining -= 1;
    }
    unreachable;
}

fn lineCount(source: []const u8) usize {
    return std.mem.count(u8, source, "\n") + 1;
}

fn lineStart(source: []const u8, line: usize) usize {
    var at: usize = 0;
    for (0..line) |_| at = (std.mem.indexOfScalarPos(u8, source, at, '\n') orelse return source.len) + 1;
    return at;
}

fn lineEnd(source: []const u8, line: usize) usize {
    const start = lineStart(source, line);
    return std.mem.indexOfScalarPos(u8, source, start, '\n') orelse source.len;
}

fn applyEdit(alloc: std.mem.Allocator, source: []const u8, edit: Edit) ![]u8 {
    return std.mem.concat(alloc, u8, &.{ source[0..edit.start], edit.text, source[edit.old_end..] });
}

/// The delta the BEAM sends for `edit`; all three points are derived from the bytes before and after it.
fn editDelta(before: []const u8, after: []const u8, edit: Edit) protocol.EditDelta {
    const start = pointAt(before, edit.start);
    const old_end = pointAt(before, edit.old_end);
    const new_end = pointAt(after, edit.start + edit.text.len);
    return .{
        .start_byte = @intCast(edit.start),
        .old_end_byte = @intCast(edit.old_end),
        .new_end_byte = @intCast(edit.start + edit.text.len),
        .start_row = start.row,
        .start_col = start.column,
        .old_end_row = old_end.row,
        .old_end_col = old_end.column,
        .new_end_row = new_end.row,
        .new_end_col = new_end.column,
        .inserted_text = edit.text,
    };
}

const Point = struct { row: u32, column: u32 };

fn pointAt(source: []const u8, byte: usize) Point {
    const prefix = source[0..byte];
    const line_start = if (std.mem.lastIndexOfScalar(u8, prefix, '\n')) |at| at + 1 else 0;
    return .{ .row = @intCast(std.mem.count(u8, prefix, "\n")), .column = @intCast(byte - line_start) };
}

test "highlight equivalence: captures tied on one node keep their order when an edit elsewhere changes the span count" {
    // Elixir's documentation pattern captures the `doc` identifier twice, as `@_identifier` and as
    // `@comment.documentation`: same node, same pattern, same layer. Only the sort's handling of that tie orders the
    // two. Opening a string near the end of the file and closing it again changes the span count between results, as
    // typing does, while every `@doc` line keeps its text and its records.
    const alloc = std.testing.allocator;
    var text: std.ArrayListUnmanaged(u8) = .empty;
    defer text.deinit(alloc);
    try text.appendSlice(alloc, "defmodule Docs do\n");
    for (0..60) |i| try text.print(alloc, "  @doc \"\"\"\n  Returns {d}.\n  \"\"\"\n  def f{d}, do: {d}\n\n", .{ i, i, i });
    const quote_at = text.items.len;
    try text.appendSlice(alloc, "  def last, do: :ok\nend\n");
    const original = text.items;

    var hl = try Highlighter.init(alloc);
    defer hl.deinit();
    try std.testing.expect(hl.setLanguage("elixir"));
    var stats: Stats = .{};
    var layers: InjectionLayers = .{};
    defer layers.deinit();
    const cold_frame = try parseFromNothing(&hl, &layers, original, &stats);
    defer alloc.free(cold_frame);

    const open: Edit = .{ .kind = .insert_delimiter, .start = quote_at, .old_end = quote_at, .text = "\"" };
    const opened = try applyEdit(alloc, original, open);
    defer alloc.free(opened);
    try reparse(&hl, &layers, original, opened, open, &stats);
    var open_result = try highlightIncremental(&hl, &layers, &stats);
    defer open_result.deinit();
    const open_frame = try expectLineSpans(opened, open_result.spans, &stats);
    defer alloc.free(open_frame);
    try expectUnchangedLinesKeepRecords(alloc, original, cold_frame, opened, open_frame, open, &stats);

    const close: Edit = .{ .kind = .delete_delimiter, .start = quote_at, .old_end = quote_at + 1, .text = "" };
    const closed = try applyEdit(alloc, opened, close);
    defer alloc.free(closed);
    try reparse(&hl, &layers, opened, closed, close, &stats);
    var closed_result = try highlightIncremental(&hl, &layers, &stats);
    defer closed_result.deinit();
    const closed_frame = try expectLineSpans(closed, closed_result.spans, &stats);
    defer alloc.free(closed_frame);
    try expectUnchangedLinesKeepRecords(alloc, opened, open_frame, closed, closed_frame, close, &stats);

    // Back at the original text by the incremental route, the frame equals the cold parse's byte for byte.
    try std.testing.expectEqualStrings(original, closed);
    try std.testing.expectEqualSlices(u8, cold_frame, closed_frame);
    // Every `@doc` line before the string was compared, both times, and carries the tie.
    try std.testing.expect(stats.unchanged_tied_lines >= 2 * 60);
}

test "highlight equivalence: edit deltas carry the rows and columns of a line join" {
    const before = "ab\ncd\n";
    const edit: Edit = .{ .kind = .join_lines, .start = 2, .old_end = 3, .text = "" };
    const after = try applyEdit(std.testing.allocator, before, edit);
    defer std.testing.allocator.free(after);

    const delta = editDelta(before, after, edit);
    try std.testing.expectEqualStrings("abcd\n", after);
    try std.testing.expectEqual(@as(u32, 0), delta.start_row);
    try std.testing.expectEqual(@as(u32, 2), delta.start_col);
    try std.testing.expectEqual(@as(u32, 1), delta.old_end_row);
    try std.testing.expectEqual(@as(u32, 0), delta.old_end_col);
    try std.testing.expectEqual(@as(u32, 0), delta.new_end_row);
    try std.testing.expectEqual(@as(u32, 2), delta.new_end_col);
}

// ── Fixtures ─────────────────────────────────────────────────────────────

const c_style_comments = &[_][]const u8{ "//", "/*", "*/" };
const hash_comments = &[_][]const u8{"#"};
const double_quote = &[_][]const u8{"\""};
const both_quotes = &[_][]const u8{ "\"", "'" };
const brackets = &[_][]const u8{ "{", "(", "[" };

const grammars = [_]Grammar{
    .{
        .name = "elixir",
        .source =
        \\defmodule Shop.Cart do
        \\  @moduledoc """
        \\  Keeps the items of one *cart*, with `add/2`.
        \\
        \\  ```elixir
        \\  cart = Shop.Cart.add(cart, "item")
        \\  ```
        \\  """
        \\
        \\  # Adds an item and returns the new cart.
        \\  def add(cart, item) do
        \\    items = [item | cart.items]
        \\    %{cart | items: items, note: "added #{item.name}"}
        \\  end
        \\
        \\  def total(cart) do
        \\    Enum.reduce(cart.items, 0, fn item, acc ->
        \\      acc + item.price * item.count
        \\    end)
        \\  end
        \\
        \\  defp label(:empty), do: 'none'
        \\  defp label(_), do: ~s(some)
        \\  def render(assigns), do: ~H"<p>{@name}</p>"
        \\end
        \\
        ,
        .quotes = &.{ "\"", "\"\"\"", "'", "~s(" },
        .comments = &.{"#"},
        .openers = &.{ " do", "fn ", "{", "(", "[", "#{" },
    },
    .{
        .name = "json",
        .source =
        \\{
        \\  "name": "minga",
        \\  "version": "0.1.0",
        \\  "private": true,
        \\  "count": 42,
        \\  "ratio": -1.5e3,
        \\  "tags": ["editor", "beam", "tree-sitter"],
        \\  "nested": {
        \\    "empty": {},
        \\    "list": [],
        \\    "nothing": null,
        \\    "escaped": "a \"quoted\" \\ word"
        \\  },
        \\  "items": [
        \\    {"id": 1, "label": "one"},
        \\    {"id": 2, "label": "two"}
        \\  ],
        \\  "last": false
        \\}
        \\
        ,
        .quotes = double_quote,
        .comments = &.{"//"},
        .openers = &.{ "{", "[" },
    },
    .{
        .name = "yaml",
        .source =
        \\# Build settings
        \\name: minga
        \\version: "0.1.0"
        \\enabled: true
        \\count: 3
        \\paths:
        \\  - lib
        \\  - 'test'
        \\matrix:
        \\  os: [ubuntu, macos]
        \\  otp: {major: 29, minor: 1}
        \\script: |
        \\  mix deps.get
        \\  mix test
        \\notes: >
        \\  folded text
        \\  on two lines
        \\anchor: &base
        \\  key: value
        \\copy: *base
        \\
        ,
        .quotes = both_quotes,
        .comments = hash_comments,
        .openers = &.{ ": ", "- ", "[", "{", "|" },
    },
    .{
        .name = "toml",
        .source =
        \\# Project settings
        \\title = "Minga"
        \\version = '0.1.0'
        \\
        \\[owner]
        \\name = "editor"
        \\born = 2024-01-02T03:04:05Z
        \\
        \\[build]
        \\jobs = 4
        \\ratio = 0.5
        \\debug = false
        \\targets = ["macos", "linux"]
        \\inline = { a = 1, b = "two" }
        \\
        \\[[plugins]]
        \\name = "git"
        \\doc = """
        \\multi line
        \\"""
        \\
        ,
        .quotes = &.{ "\"", "'", "\"\"\"" },
        .comments = hash_comments,
        .openers = &.{ "[", "{", "= " },
    },
    .{
        .name = "markdown",
        .source =
        \\# Minga
        \\
        \\A *modal* editor on the **BEAM**
        \\with `native` <kbd class="key">frontends</kbd>.
        \\
        \\Inline <b>bold</b> and <i>em</i> HTML.
        \\
        \\## Install
        \\
        \\1. Clone the [repository](https://example.com).
        \\2. Run the build:
        \\
        \\```elixir
        \\defmodule A do
        \\  @doc "Adds `one`."
        \\  def f(x), do: x + 1
        \\end
        \\```
        \\
        \\```json
        \\{"key": [1, 2]}
        \\```
        \\
        \\> A quoted line
        \\> with _emphasis_.
        \\
        \\<details>
        \\<summary>More</summary>
        \\
        \\- one [link] *two*
        \\- two
        \\
        \\</details>
        \\
        \\<div>
        \\<style>
        \\p { color: red; }
        \\</style>
        \\</div>
        \\
        \\````markdown
        \\Inner *text* <b>x</b>.
        \\
        \\```elixir
        \\x = :ok
        \\```
        \\````
        \\
        \\```javascript
        \\const view = html`<p>${x}</p><style>a { margin: 0; }</style>`;
        \\```
        \\
        ,
        .quotes = &.{ "`", "``", "```", "\"" },
        .comments = &.{ "<!--", "-->" },
        .openers = &.{ "# ", "> ", "- ", "[", "(", "*", "**", "_", "<details>", "</details>", "<summary>", "<b>", "<style>", "{" },
    },
    .{
        .name = "markdown_inline",
        .source =
        \\Plain text with *emphasis* and **strong** words.
        \\Inline `code spans` and ``double ticks``.
        \\A [link](https://example.com "title") and ![image](a.png).
        \\An autolink <https://example.com> and a footnote[^1].
        \\Escaped \* star and \_ underscore.
        \\Mixed *nested **strong** inside* text.
        \\Strike ~~through~~ text.
        \\Trailing text without markup.
        \\Another *line* with `code`.
        \\Last line with [ref][id] and <b>html</b>.
        \\
        ,
        .quotes = &.{ "`", "``", "\"" },
        .comments = &.{ "<!--", "-->" },
        .openers = &.{ "[", "(", "*", "**", "_", "~~" },
    },
    .{
        .name = "ruby",
        .source =
        \\# A small cart
        \\module Shop
        \\  class Cart
        \\    attr_reader :items
        \\
        \\    def initialize(items = [])
        \\      @items = items
        \\    end
        \\
        \\    def add(item)
        \\      @items << item
        \\      puts "added #{item.name}"
        \\      self
        \\    end
        \\
        \\    def total
        \\      @items.sum { |item| item.price * 2 }
        \\    end
        \\  end
        \\end
        \\
        ,
        .quotes = &.{ "\"", "'", "%w(" },
        .comments = &.{ "#", "=begin", "=end" },
        .openers = &.{ "def ", "class ", " do", "{", "(", "[", "#{" },
    },
    .{
        .name = "javascript",
        .source =
        \\// A small cart
        \\import { sum } from './math.js';
        \\
        \\/* Keeps the items. */
        \\export class Cart {
        \\  constructor(items = []) {
        \\    this.items = items;
        \\  }
        \\
        \\  add(item) {
        \\    this.items.push(item);
        \\    return `added ${item.name}`;
        \\  }
        \\
        \\  total() {
        \\    return sum(this.items.map((item) => item.price * 2));
        \\  }
        \\}
        \\
        \\const pattern = /cart\d+/g;
        \\const view = html`<p>${pattern}</p>`;
        \\
        ,
        .quotes = &.{ "\"", "'", "`", "/" },
        .comments = c_style_comments,
        .openers = &.{ "{", "(", "[", "${", "=> " },
    },
    .{
        .name = "typescript",
        .source =
        \\// A small cart
        \\interface Item {
        \\  name: string;
        \\  price: number;
        \\}
        \\
        \\/* Keeps the items. */
        \\export class Cart<T extends Item> {
        \\  private items: T[] = [];
        \\
        \\  add(item: T): string {
        \\    this.items.push(item);
        \\    return `added ${item.name}`;
        \\  }
        \\
        \\  total(): number {
        \\    return this.items.reduce((acc, item) => acc + item.price, 0);
        \\  }
        \\}
        \\
        \\type Label = 'empty' | "full";
        \\
        ,
        .quotes = &.{ "\"", "'", "`" },
        .comments = c_style_comments,
        .openers = &.{ "{", "(", "[", "<", "${" },
    },
    .{
        .name = "tsx",
        .source =
        \\// A small component
        \\import React from 'react';
        \\
        \\type Props = { name: string; count: number };
        \\
        \\/* Renders one cart line. */
        \\export function Line({ name, count }: Props) {
        \\  const label = `${name} x ${count}`;
        \\  return (
        \\    <div className="line">
        \\      <span title={label}>{name}</span>
        \\      {count > 1 && <b>many</b>}
        \\    </div>
        \\  );
        \\}
        \\
        \\export const Empty = () => <p>none</p>;
        \\
        ,
        .quotes = &.{ "\"", "'", "`" },
        .comments = c_style_comments,
        .openers = &.{ "{", "(", "<", "${" },
    },
    .{
        .name = "go",
        .source =
        \\// Package cart keeps items.
        \\package cart
        \\
        \\import "fmt"
        \\
        \\/* Item is one entry. */
        \\type Item struct {
        \\    Name  string
        \\    Price int
        \\}
        \\
        \\func Total(items []Item) int {
        \\    total := 0
        \\    for _, item := range items {
        \\        total += item.Price * 2
        \\    }
        \\    fmt.Println("total", total, 'x', `raw`)
        \\    return total
        \\}
        \\
        ,
        .quotes = &.{ "\"", "'", "`" },
        .comments = c_style_comments,
        .openers = &.{ "{", "(", "[" },
    },
    .{
        .name = "rust",
        .source =
        \\// A small cart.
        \\use std::fmt;
        \\
        \\/// One entry.
        \\#[derive(Debug, Clone)]
        \\pub struct Item {
        \\    name: String,
        \\    price: u32,
        \\}
        \\
        \\/* Sums the prices. */
        \\pub fn total(items: &[Item]) -> u32 {
        \\    let label = "total";
        \\    let raw = r#"raw "text""#;
        \\    let c = 'x';
        \\    println!("{} {} {}", label, raw, c);
        \\    items.iter().map(|item| item.price * 2).sum()
        \\}
        \\
        \\impl fmt::Display for Item { fn fmt(&self, f: &mut fmt::Formatter) -> fmt::Result { write!(f, "{}", self.name) } }
        \\
        ,
        .quotes = &.{ "\"", "'", "r#\"" },
        .comments = c_style_comments,
        .openers = &.{ "{", "(", "[", "|" },
    },
    .{
        .name = "zig",
        .source =
        \\//! A small cart.
        \\const std = @import("std");
        \\
        \\/// One entry.
        \\pub const Item = struct {
        \\    name: []const u8,
        \\    price: u32,
        \\};
        \\
        \\// Sums the prices.
        \\pub fn total(items: []const Item) u32 {
        \\    var sum: u32 = 0;
        \\    for (items) |item| {
        \\        sum += item.price * 2;
        \\    }
        \\    std.debug.print("total {d} {c}\n", .{ sum, 'x' });
        \\    const text =
        \\        \\multi line
        \\    ;
        \\    _ = text;
        \\    return sum;
        \\}
        \\
        ,
        .quotes = &.{ "\"", "'", "\\\\" },
        .comments = &.{ "//", "///" },
        .openers = &.{ "{", "(", "[", "|" },
    },
    .{
        .name = "erlang",
        .source =
        \\%% A small cart.
        \\-module(cart).
        \\-export([add/2, total/1]).
        \\
        \\-record(item, {name = "" :: string(), price = 0 :: integer()}).
        \\
        \\% Adds an item.
        \\add(Cart, Item) ->
        \\    [Item | Cart].
        \\
        \\total(Items) ->
        \\    lists:foldl(fun(#item{price = P}, Acc) ->
        \\        Acc + P * 2
        \\    end, 0, Items).
        \\
        \\label(empty) -> 'none';
        \\label(_) -> <<"some">>.
        \\
        ,
        .quotes = &.{ "\"", "'" },
        .comments = &.{"%"},
        .openers = &.{ "->", "fun(", "(", "[", "{", "<<" },
    },
    .{
        .name = "bash",
        .source =
        \\#!/usr/bin/env bash
        \\# Builds the project.
        \\set -euo pipefail
        \\
        \\name="minga"
        \\count=3
        \\
        \\build() {
        \\  local target=$1
        \\  echo "building ${target} for $name"
        \\  if [ "$count" -gt 2 ]; then
        \\    echo 'many'
        \\  fi
        \\  for f in lib/*.ex; do
        \\    wc -l "$f"
        \\  done
        \\}
        \\
        \\result=$(build macos)
        \\cat <<EOF
        \\$result
        \\EOF
        \\
        ,
        .quotes = &.{ "\"", "'", "$(" },
        .comments = hash_comments,
        .openers = &.{ "{", "(", "[", "then", "do", "${" },
    },
    .{
        .name = "c",
        .source =
        \\/* A small cart. */
        \\#include <stdio.h>
        \\#define MAX 16
        \\
        \\// One entry.
        \\struct item {
        \\    const char *name;
        \\    int price;
        \\};
        \\
        \\static int total(const struct item *items, int count) {
        \\    int sum = 0;
        \\    for (int i = 0; i < count; i++) {
        \\        sum += items[i].price * 2;
        \\    }
        \\    printf("total %d %c\n", sum, 'x');
        \\    return sum;
        \\}
        \\
        ,
        .quotes = both_quotes,
        .comments = c_style_comments,
        .openers = brackets,
    },
    .{
        .name = "cpp",
        .source =
        \\/* A small cart. */
        \\#include <string>
        \\#include <vector>
        \\
        \\namespace shop {
        \\// One entry.
        \\struct Item {
        \\    std::string name;
        \\    int price = 0;
        \\};
        \\
        \\template <typename T>
        \\int total(const std::vector<T>& items) {
        \\    int sum = 0;
        \\    for (const auto& item : items) { sum += item.price * 2; }
        \\    auto label = std::string("total") + 'x';
        \\    auto raw = R"(raw "text")";
        \\    auto query = R"sql(SELECT 1)sql";
        \\    return sum;
        \\}
        \\}  // namespace shop
        \\
        ,
        .quotes = &.{ "\"", "'", "R\"(" },
        .comments = c_style_comments,
        .openers = &.{ "{", "(", "[", "<" },
    },
    .{
        .name = "html",
        .source =
        \\<!DOCTYPE html>
        \\<html lang="en">
        \\<head>
        \\  <title>Minga</title>
        \\  <style>
        \\    body { color: red; }
        \\  </style>
        \\</head>
        \\<body>
        \\  <!-- the main list -->
        \\  <ul class='items'>
        \\    <li id="one">One &amp; two</li>
        \\    <li>Three</li>
        \\  </ul>
        \\  <script>
        \\    const x = "text";
        \\  </script>
        \\</body>
        \\</html>
        \\
        ,
        .quotes = both_quotes,
        .comments = &.{ "<!--", "-->" },
        .openers = &.{ "<", "<li>", "<ul " },
    },
    .{
        .name = "css",
        .source =
        \\/* Editor theme */
        \\@import url("base.css");
        \\
        \\:root {
        \\  --accent: #ff8800;
        \\}
        \\
        \\body, .editor > .line {
        \\  color: var(--accent);
        \\  font-family: "Iosevka", 'Menlo', monospace;
        \\  margin: 0 auto;
        \\}
        \\
        \\@media (max-width: 600px) {
        \\  .sidebar { display: none; }
        \\}
        \\
        \\a:hover::after { content: "x"; width: calc(100% - 2px); }
        \\
        ,
        .quotes = both_quotes,
        .comments = &.{ "/*", "*/" },
        .openers = &.{ "{", "(", ": " },
    },
    .{
        .name = "lua",
        .source =
        \\-- A small cart.
        \\local Cart = {}
        \\Cart.__index = Cart
        \\
        \\--[[ Creates a cart. ]]
        \\function Cart.new(items)
        \\  return setmetatable({ items = items or {} }, Cart)
        \\end
        \\
        \\function Cart:total()
        \\  local sum = 0
        \\  for _, item in ipairs(self.items) do
        \\    sum = sum + item.price * 2
        \\  end
        \\  print("total", sum, 'x', [[long string]])
        \\  ffi.cdef([[
        \\    int total(void);
        \\    int count(int items);
        \\  ]])
        \\  return sum
        \\end
        \\
        \\return Cart
        \\
        ,
        .quotes = &.{ "\"", "'", "[[" },
        .comments = &.{ "--", "--[[", "]]" },
        .openers = &.{ "function", " do", "{", "(", "then" },
    },
    .{
        .name = "python",
        .source =
        \\# A small cart.
        \\from dataclasses import dataclass
        \\
        \\
        \\@dataclass
        \\class Item:
        \\    """One entry."""
        \\    name: str
        \\    price: int = 0
        \\
        \\
        \\def total(items: list[Item]) -> int:
        \\    sum = 0
        \\    for item in items:
        \\        sum += item.price * 2
        \\    label = f"total {sum}"
        \\    print(label, 'x', [i for i in range(3)])
        \\    return sum
        \\
        ,
        .quotes = &.{ "\"", "'", "\"\"\"", "f\"" },
        .comments = hash_comments,
        .openers = &.{ ":", "(", "[", "{" },
    },
    .{
        .name = "kotlin",
        .source =
        \\// A small cart.
        \\package shop
        \\
        \\/* One entry. */
        \\data class Item(val name: String, val price: Int = 0)
        \\
        \\class Cart(private val items: MutableList<Item> = mutableListOf()) {
        \\    fun add(item: Item): String {
        \\        items.add(item)
        \\        return "added ${item.name}"
        \\    }
        \\
        \\    fun total(): Int = items.sumOf { it.price * 2 }
        \\
        \\    fun label(): Char = 'x'
        \\}
        \\
        \\val raw = """raw "text""""
        \\
        ,
        .quotes = &.{ "\"", "'", "\"\"\"" },
        .comments = c_style_comments,
        .openers = &.{ "{", "(", "<", "${" },
    },
    .{
        .name = "gleam",
        .source =
        \\//// A small cart.
        \\import gleam/int
        \\import gleam/list
        \\
        \\/// One entry.
        \\pub type Item {
        \\  Item(name: String, price: Int)
        \\}
        \\
        \\// Sums the prices.
        \\pub fn total(items: List(Item)) -> Int {
        \\  items
        \\  |> list.map(fn(item) { item.price * 2 })
        \\  |> int.sum
        \\}
        \\
        \\pub fn label(count: Int) -> String {
        \\  case count {
        \\    0 -> "none"
        \\    _ -> "some"
        \\  }
        \\}
        \\
        ,
        .quotes = double_quote,
        .comments = &.{ "//", "///" },
        .openers = &.{ "{", "(", "fn(", "-> " },
    },
    .{
        .name = "java",
        .source =
        \\// A small cart.
        \\package shop;
        \\
        \\import java.util.List;
        \\
        \\/** One cart. */
        \\public class Cart {
        \\    private final List<Item> items;
        \\
        \\    public Cart(List<Item> items) {
        \\        this.items = items;
        \\    }
        \\
        \\    /* Sums the prices. */
        \\    public int total() {
        \\        int sum = 0;
        \\        for (Item item : items) { sum += item.price() * 2; }
        \\        System.out.println("total " + sum + 'x');
        \\        return sum;
        \\    }
        \\}
        \\
        ,
        .quotes = both_quotes,
        .comments = &.{ "//", "/*", "*/", "/**" },
        .openers = &.{ "{", "(", "<" },
    },
    .{
        .name = "c_sharp",
        .source =
        \\// A small cart.
        \\using System;
        \\using System.Collections.Generic;
        \\
        \\namespace Shop
        \\{
        \\    /* One cart. */
        \\    public class Cart
        \\    {
        \\        private readonly List<Item> items = new();
        \\
        \\        public int Total()
        \\        {
        \\            var sum = 0;
        \\            foreach (var item in items) { sum += item.Price * 2; }
        \\            Console.WriteLine($"total {sum} {'x'}");
        \\            return sum;
        \\        }
        \\    }
        \\}
        \\
        ,
        .quotes = &.{ "\"", "'", "$\"", "@\"" },
        .comments = c_style_comments,
        .openers = &.{ "{", "(", "<" },
    },
    .{
        .name = "php",
        .source =
        \\// A small cart.
        \\namespace Shop;
        \\
        \\/* One cart. */
        \\class Cart
        \\{
        \\    private array $items = [];
        \\
        \\    public function add(Item $item): string
        \\    {
        \\        $this->items[] = $item;
        \\        return "added {$item->name}";
        \\    }
        \\
        \\    # Sums the prices.
        \\    public function total(): int
        \\    {
        \\        return array_sum(array_map(fn($i) => $i->price * 2, $this->items)) + strlen('x');
        \\    }
        \\}
        \\
        ,
        .quotes = both_quotes,
        .comments = &.{ "//", "#", "/*", "*/" },
        .openers = &.{ "{", "(", "[" },
    },
    .{
        .name = "dockerfile",
        .source =
        \\# Build image
        \\FROM elixir:1.20 AS build
        \\ARG MIX_ENV=prod
        \\ENV LANG=C.UTF-8 \
        \\    HOME="/app"
        \\WORKDIR /app
        \\
        \\COPY mix.exs mix.lock ./
        \\RUN mix deps.get && \
        \\    mix compile
        \\
        \\# Runtime image
        \\FROM debian:bookworm-slim
        \\COPY --from=build /app/_build /app
        \\EXPOSE 4000
        \\HEALTHCHECK CMD curl -f http://localhost:4000/ || exit 1
        \\CMD ["/app/bin/minga", 'start']
        \\
        ,
        .quotes = both_quotes,
        .comments = hash_comments,
        .openers = &.{ "[", "RUN ", "\\" },
    },
    .{
        .name = "hcl",
        .source =
        \\# Infrastructure
        \\variable "region" {
        \\  type    = string
        \\  default = "us-east-1"
        \\}
        \\
        \\/* The bucket */
        \\resource "aws_s3_bucket" "logs" {
        \\  bucket = "minga-${var.region}"
        \\  tags = {
        \\    Name = "logs"
        \\    Env  = 3
        \\  }
        \\  // keep forever
        \\  lifecycle { prevent_destroy = true }
        \\}
        \\
        \\output "names" { value = [for b in [1, 2] : b * 2] }
        \\
        ,
        .quotes = double_quote,
        .comments = &.{ "#", "//", "/*", "*/" },
        .openers = &.{ "{", "[", "${", "(" },
    },
    .{
        .name = "scss",
        .source =
        \\// Editor theme
        \\@use "sass:math";
        \\$accent: #ff8800;
        \\
        \\@mixin rounded($radius: 4px) {
        \\  border-radius: $radius;
        \\}
        \\
        \\/* The editor */
        \\.editor {
        \\  color: $accent;
        \\  font-family: "Iosevka", 'Menlo';
        \\  &:hover { color: darken($accent, 10%); }
        \\  .line {
        \\    @include rounded(2px);
        \\    width: math.div(100%, 3);
        \\  }
        \\}
        \\
        ,
        .quotes = both_quotes,
        .comments = c_style_comments,
        .openers = &.{ "{", "(", ": " },
    },
    .{
        .name = "graphql",
        .source =
        \\# The schema
        \\type Item {
        \\  id: ID!
        \\  name: String
        \\  price(currency: String = "EUR"): Int
        \\}
        \\
        \\"""
        \\A cart.
        \\"""
        \\type Cart {
        \\  items(first: Int = 10): [Item!]!
        \\}
        \\
        \\query Totals($id: ID!) {
        \\  cart(id: $id) {
        \\    items { name price }
        \\  }
        \\}
        \\
        ,
        .quotes = &.{ "\"", "\"\"\"" },
        .comments = hash_comments,
        .openers = &.{ "{", "(", "[" },
    },
    .{
        .name = "nix",
        .source =
        \\# A package
        \\{ pkgs ? import <nixpkgs> { } }:
        \\
        \\let
        \\  version = "0.1.0";
        \\  /* The source */
        \\  src = ./.;
        \\in
        \\pkgs.stdenv.mkDerivation {
        \\  pname = "minga";
        \\  inherit version src;
        \\  buildInputs = [ pkgs.elixir pkgs.zig ];
        \\  buildPhase = ''
        \\    mix compile
        \\    echo ${version}
        \\  '';
        \\  meta = { description = "editor-${version}"; };
        \\}
        \\
        ,
        .quotes = &.{ "\"", "''" },
        .comments = &.{ "#", "/*", "*/" },
        .openers = &.{ "{", "[", "(", "${", "let" },
    },
    .{
        .name = "ocaml",
        .source =
        \\(* A small cart. *)
        \\type item = { name : string; price : int }
        \\
        \\let total items =
        \\  List.fold_left (fun acc item -> acc + item.price * 2) 0 items
        \\
        \\let label = function
        \\  | [] -> "none"
        \\  | _ -> "some"
        \\
        \\module Cart = struct
        \\  let empty = []
        \\  let add item cart = item :: cart
        \\  let first = 'x'
        \\end
        \\
        \\let () = print_endline (label [])
        \\
        ,
        .quotes = both_quotes,
        .comments = &.{ "(*", "*)" },
        .openers = &.{ "(", "[", "{", "struct", "fun " },
    },
    .{
        .name = "haskell",
        .source =
        \\-- A small cart.
        \\module Cart where
        \\
        \\import Data.List (foldl')
        \\
        \\{- One entry. -}
        \\data Item = Item
        \\  { name :: String
        \\  , price :: Int
        \\  }
        \\
        \\total :: [Item] -> Int
        \\total items = foldl' (\acc item -> acc + price item * 2) 0 items
        \\
        \\label :: [Item] -> String
        \\label [] = "none"
        \\label _ = case 'x' of
        \\  _ -> "some"
        \\
        ,
        .quotes = both_quotes,
        .comments = &.{ "--", "{-", "-}" },
        .openers = &.{ "(", "[", "{", "where", "of" },
    },
    .{
        .name = "scala",
        .source =
        \\// A small cart.
        \\package shop
        \\
        \\/* One entry. */
        \\case class Item(name: String, price: Int = 0)
        \\
        \\object Cart {
        \\  def total(items: List[Item]): Int =
        \\    items.map(item => item.price * 2).sum
        \\
        \\  def label(count: Int): String = count match {
        \\    case 0 => "none"
        \\    case _ => s"some $count"
        \\  }
        \\
        \\  val first: Char = 'x'
        \\  val raw = """raw "text""""
        \\}
        \\
        ,
        .quotes = &.{ "\"", "'", "\"\"\"", "s\"" },
        .comments = c_style_comments,
        .openers = &.{ "{", "(", "[", "=> " },
    },
    .{
        .name = "r",
        .source =
        \\# A small cart.
        \\library(stats)
        \\
        \\item <- function(name, price = 0) {
        \\  list(name = name, price = price)
        \\}
        \\
        \\total <- function(items) {
        \\  sum <- 0
        \\  for (item in items) {
        \\    sum <- sum + item$price * 2
        \\  }
        \\  if (sum > 10) "many" else 'few'
        \\  sum
        \\}
        \\
        \\items <- list(item("a", 1), item("b", 2))
        \\print(total(items))
        \\
        ,
        .quotes = both_quotes,
        .comments = hash_comments,
        .openers = &.{ "{", "(", "[" },
    },
    .{
        .name = "dart",
        .source =
        \\// A small cart.
        \\import 'dart:math';
        \\
        \\/* One entry. */
        \\class Item {
        \\  final String name;
        \\  final int price;
        \\  const Item(this.name, [this.price = 0]);
        \\}
        \\
        \\/// Sums the prices.
        \\int total(List<Item> items) {
        \\  var sum = 0;
        \\  for (final item in items) {
        \\    sum += item.price * 2;
        \\  }
        \\  print("total $sum ${max(sum, 1)}");
        \\  return sum;
        \\}
        \\
        ,
        .quotes = both_quotes,
        .comments = &.{ "//", "///", "/*", "*/" },
        .openers = &.{ "{", "(", "[", "<", "${" },
    },
    .{
        .name = "make",
        .source = "# Build rules\n" ++
            "NAME := minga\n" ++
            "SOURCES = $(wildcard lib/*.ex)\n" ++
            "FLAGS ?= -O2\n" ++
            "\n" ++
            ".PHONY: all test\n" ++
            "\n" ++
            "all: build test\n" ++
            "\n" ++
            "build: $(SOURCES)\n" ++
            "\tmix compile\n" ++
            "\t@echo \"built $(NAME)\"\n" ++
            "\n" ++
            "test:\n" ++
            "\tmix test || echo 'failed'\n" ++
            "\n" ++
            "ifeq ($(CI),true)\n" ++
            "FLAGS += -g\n" ++
            "endif\n",
        .quotes = both_quotes,
        .comments = hash_comments,
        .openers = &.{ "$(", ": ", "ifeq" },
    },
    .{
        .name = "diff",
        .source =
        \\diff --git a/lib/cart.ex b/lib/cart.ex
        \\index 1234567..89abcde 100644
        \\--- a/lib/cart.ex
        \\+++ b/lib/cart.ex
        \\@@ -1,7 +1,8 @@ defmodule Cart do
        \\ defmodule Cart do
        \\-  def add(cart, item) do
        \\+  def add(cart, item, count) do
        \\     items = [item | cart.items]
        \\+    count = count + 1
        \\     %{cart | items: items}
        \\   end
        \\@@ -20,3 +21,3 @@ end
        \\-  def total(cart), do: 0
        \\+  def total(cart), do: 1
        \\ end
        \\
        ,
        .quotes = double_quote,
        .comments = &.{"#"},
        .openers = &.{ "@@ ", "+", "-", " " },
    },
    .{
        .name = "elisp",
        .source =
        \\;;; cart.el --- A small cart -*- lexical-binding: t -*-
        \\
        \\(defvar cart-items nil
        \\  "The items in the cart.")
        \\
        \\;; Adds an item.
        \\(defun cart-add (item)
        \\  "Add ITEM to the cart."
        \\  (push item cart-items)
        \\  (message "added %s" item))
        \\
        \\(defun cart-total ()
        \\  (let ((sum 0))
        \\    (dolist (item cart-items sum)
        \\      (setq sum (+ sum (* 2 (plist-get item :price)))))))
        \\
        \\(provide 'cart)
        \\
        ,
        .quotes = &.{ "\"", "'" },
        .comments = &.{ ";", ";;" },
        .openers = &.{ "(", "[" },
    },
    .{
        .name = "clojure",
        .source =
        \\;; A small cart.
        \\(ns shop.cart
        \\  (:require [clojure.string :as str]))
        \\
        \\(defn add
        \\  "Adds an item."
        \\  [cart item]
        \\  (update cart :items conj item))
        \\
        \\(defn total [cart]
        \\  (reduce + (map #(* 2 (:price %)) (:items cart))))
        \\
        \\(def empty-cart {:items [] :note "none" :char \x})
        \\
        \\#_(comment
        \\   (total empty-cart))
        \\
        ,
        .quotes = double_quote,
        .comments = &.{ ";", ";;", "#_" },
        .openers = &.{ "(", "[", "{", "#(" },
    },
    .{
        .name = "objc",
        .source =
        \\// A small cart.
        \\#import <Foundation/Foundation.h>
        \\
        \\/* One cart. */
        \\@interface Cart : NSObject
        \\@property (nonatomic, strong) NSMutableArray *items;
        \\- (NSInteger)total;
        \\@end
        \\
        \\@implementation Cart
        \\- (NSInteger)total {
        \\    NSInteger sum = 0;
        \\    for (NSNumber *price in self.items) {
        \\        sum += price.integerValue * 2;
        \\    }
        \\    NSLog(@"total %ld %c", (long)sum, 'x');
        \\    return sum;
        \\}
        \\@end
        \\
        ,
        .quotes = &.{ "\"", "'", "@\"" },
        .comments = c_style_comments,
        .openers = &.{ "{", "(", "[" },
    },
    .{
        .name = "sql",
        .source =
        \\-- Cart totals
        \\CREATE TABLE items (
        \\  id INTEGER PRIMARY KEY,
        \\  name TEXT NOT NULL,
        \\  price INTEGER DEFAULT 0
        \\);
        \\
        \\/* Totals per name */
        \\SELECT name, SUM(price * 2) AS total
        \\FROM items
        \\WHERE name <> 'none' AND price > 1.5
        \\GROUP BY name
        \\ORDER BY total DESC;
        \\
        \\INSERT INTO items (name, price) VALUES ('one', 1), ("two", 2);
        \\
        ,
        .quotes = both_quotes,
        .comments = &.{ "--", "/*", "*/" },
        .openers = &.{ "(", "SELECT ", "WHERE " },
    },
    .{
        .name = "xml",
        .source =
        \\<?xml version="1.0" encoding="UTF-8"?>
        \\<!-- A small cart -->
        \\<cart id="one" xmlns:x="urn:x">
        \\  <item name='first' price="1">
        \\    <note>Text &amp; more</note>
        \\  </item>
        \\  <item name="second" price="2"/>
        \\  <x:extra>
        \\    <![CDATA[raw <text>]]>
        \\  </x:extra>
        \\  <empty></empty>
        \\</cart>
        \\
        ,
        .quotes = both_quotes,
        .comments = &.{ "<!--", "-->" },
        .openers = &.{ "<", "<item ", "<![CDATA[" },
    },
    .{
        .name = "ini",
        .source =
        \\; Editor settings
        \\[core]
        \\editor = minga
        \\theme = "dark"
        \\
        \\# Fonts
        \\[font]
        \\family = 'Iosevka'
        \\size = 14
        \\
        \\[paths]
        \\home = /usr/local
        \\cache = ~/.cache/minga
        \\
        ,
        .quotes = both_quotes,
        .comments = &.{ ";", "#" },
        .openers = &.{ "[", "= " },
    },
    .{
        .name = "swift",
        .source =
        \\// A small cart.
        \\import Foundation
        \\
        \\/* One entry. */
        \\struct Item {
        \\    let name: String
        \\    var price: Int = 0
        \\}
        \\
        \\final class Cart {
        \\    private var items: [Item] = []
        \\
        \\    func add(_ item: Item) -> String {
        \\        items.append(item)
        \\        return "added \(item.name)"
        \\    }
        \\
        \\    func total() -> Int { items.reduce(0) { $0 + $1.price * 2 } }
        \\    let raw = """
        \\    multi line
        \\    """
        \\}
        \\
        ,
        .quotes = &.{ "\"", "\"\"\"" },
        .comments = c_style_comments,
        .openers = &.{ "{", "(", "[", "\\(" },
    },
    .{
        .name = "vim",
        .source =
        \\" Editor settings
        \\set number
        \\set tabstop=4
        \\let g:name = 'minga'
        \\
        \\function! Total(items) abort
        \\  let l:sum = 0
        \\  for item in a:items
        \\    let l:sum += item.price * 2
        \\  endfor
        \\  echo "total " . l:sum
        \\  return l:sum
        \\endfunction
        \\
        \\if has('nvim')
        \\  nnoremap <leader>t :call Total([])<CR>
        \\endif
        \\lua << EOF
        \\print("total")
        \\EOF
        \\
        ,
        .quotes = both_quotes,
        .comments = double_quote,
        .openers = &.{ "function!", "for ", "if ", "(", "[" },
    },
    .{
        .name = "protobuf",
        .source =
        \\// Cart messages.
        \\syntax = "proto3";
        \\
        \\package shop;
        \\
        \\import "google/protobuf/timestamp.proto";
        \\
        \\/* One entry. */
        \\message Item {
        \\  string name = 1;
        \\  int32 price = 2 [deprecated = true];
        \\  repeated string tags = 3;
        \\}
        \\
        \\enum Kind {
        \\  KIND_UNSPECIFIED = 0;
        \\  KIND_FOOD = 1;
        \\}
        \\
        \\service Carts { rpc Total(Item) returns (Item); }
        \\
        ,
        .quotes = both_quotes,
        .comments = c_style_comments,
        .openers = &.{ "{", "(", "[" },
    },
    .{
        .name = "fish",
        .source =
        \\# Builds the project.
        \\set -l name minga
        \\set -x count 3
        \\
        \\function build --argument target
        \\    echo "building $target for $name"
        \\    if test $count -gt 2
        \\        echo 'many'
        \\    end
        \\    for f in lib/*.ex
        \\        wc -l $f
        \\    end
        \\end
        \\
        \\set result (build macos)
        \\switch $result
        \\    case '*done*'
        \\        echo ok
        \\end
        \\
        ,
        .quotes = both_quotes,
        .comments = hash_comments,
        .openers = &.{ "function ", "if ", "for ", "(", "switch " },
    },
    .{
        .name = "perl",
        .source =
        \\#!/usr/bin/perl
        \\# A small cart.
        \\use strict;
        \\use warnings;
        \\
        \\my @items = ({ name => 'one', price => 1 }, { name => "two", price => 2 });
        \\
        \\sub total {
        \\    my ($items) = @_;
        \\    my $sum = 0;
        \\    for my $item (@$items) {
        \\        $sum += $item->{price} * 2;
        \\    }
        \\    print "total $sum\n" if $sum =~ /\d+/;
        \\    $sum =~ s/(\d+)/sum($1, 2)/e;
        \\    return $sum;
        \\}
        \\
        \\total(\@items);
        \\
        ,
        .quotes = &.{ "\"", "'", "/" },
        .comments = hash_comments,
        .openers = &.{ "{", "(", "[", "sub " },
    },
};

test "highlight equivalence: every grammar with injections injects regions, and layers wherever a layer can exist" {
    const alloc = std.testing.allocator;
    for (grammars) |grammar| {
        var hl = try Highlighter.init(alloc);
        defer hl.deinit();
        try std.testing.expect(hl.setLanguage(grammar.name));
        if (hl.injection_query == null) continue;

        var layers: InjectionLayers = .{};
        defer layers.deinit();
        try hl.parseFull(grammar.source, &layers);
        var result = try hl.highlightWithInjections(&layers);
        defer result.deinit();

        const without_layers = for (grammars_without_injected_layers) |name| {
            if (std.mem.eql(u8, name, grammar.name)) break true;
        } else false;
        if (without_layers) {
            // A layer here would mean the list above is stale: the grammar can be tested like the others.
            try std.testing.expectEqual(@as(usize, 0), layers.count());
            continue;
        }
        if (result.injection_ranges.len > 0 and layers.count() > 0) continue;
        std.debug.print("fixture {s} has {d} injection regions and {d} injected layers; give it injected content\n", .{ grammar.name, result.injection_ranges.len, layers.count() });
        return error.FixtureWithoutInjections;
    }

    // Elixir's `~H` is a region whose language has no highlight query, so it is reported and never parsed: the
    // fixture's layers are its doc string's Markdown and the languages nested in that.
    var hl = try Highlighter.init(alloc);
    defer hl.deinit();
    try std.testing.expect(hl.setLanguage("elixir"));
    var layers: InjectionLayers = .{};
    defer layers.deinit();
    try hl.parseFull(grammarNamed("elixir").?.source, &layers);
    var result = try hl.highlightWithInjections(&layers);
    defer result.deinit();
    var heex: usize = 0;
    for (result.injection_ranges) |range| {
        if (std.mem.eql(u8, range.language, "heex")) heex += 1;
    }
    try std.testing.expectEqual(@as(usize, 1), heex);
    for (layers.layers.items) |layer| try std.testing.expect(!std.mem.eql(u8, layer.language, "heex"));
    // Markdown, its inline Markdown and the fenced Elixir: three languages below the file's own.
    var nested_elixir = false;
    for (layers.layers.items) |layer| nested_elixir = nested_elixir or std.mem.eql(u8, layer.language, "elixir");
    try std.testing.expect(nested_elixir);
}

/// Applies `edit` to the buffer `hl` holds and its injected trees `layers`, highlights it, and fails unless the
/// result equals a cold parse of the same bytes, injection ranges included. Returns the edited source, which the
/// caller owns, and leaves the result's injection region count in `regions`.
fn expectMarkdownEditLikeCold(alloc: std.mem.Allocator, hl: *Highlighter, layers: *InjectionLayers, cold: *Highlighter, before: []const u8, edit: Edit, regions: *usize) ![]u8 {
    const edited = try applyEdit(alloc, before, edit);
    errdefer alloc.free(edited);
    try hl.parseIncremental(&.{editDelta(before, edited, edit)}, edited, layers);
    var incremental = try hl.highlightWithInjections(layers);
    defer incremental.deinit();

    try cold.parse(edited);
    var expected = try cold.highlightWithInjections(null);
    defer expected.deinit();
    if (!sameResult(&expected, &incremental)) {
        std.debug.print("markdown edit {s} at byte {d} (\"{f}\") highlights unlike a cold parse of:\n{s}\n", .{ @tagName(edit.kind), edit.start, std.zig.fmtString(edit.text), edited });
        return error.IncrementalHighlightDiffersFromColdParse;
    }
    regions.* = incremental.injection_ranges.len;
    return edited;
}

test "highlight equivalence: Markdown edits that create, delete, split and merge injected regions highlight like a cold parse" {
    const alloc = std.testing.allocator;
    const original =
        \\# Title
        \\
        \\First paragraph line one
        \\and line two with `code`.
        \\
        \\Second paragraph.
        \\
        \\```elixir
        \\x = "one"
        \\```
        \\
        \\```json
        \\{"key": [1, 2]}
        \\```
        \\
    ;
    var hl = try Highlighter.init(alloc);
    defer hl.deinit();
    var cold = try Highlighter.init(alloc);
    defer cold.deinit();
    try std.testing.expect(hl.setLanguage("markdown"));
    try std.testing.expect(cold.setLanguage("markdown"));
    var layers: InjectionLayers = .{};
    defer layers.deinit();

    var source = try alloc.dupe(u8, original);
    defer alloc.free(source);
    try hl.parseFull(source, &layers);
    {
        var first = try hl.highlightWithInjections(&layers);
        defer first.deinit();
        // The heading, the two paragraphs and the two code blocks.
        try std.testing.expectEqual(@as(usize, 5), first.injection_ranges.len);
    }

    const Step = struct { kind: EditKind, at: []const u8, old: []const u8, text: []const u8, regions: usize, layers: highlighter_mod.LayerWork };
    const steps = [_]Step{
        // Typing a fence line opens a block without a language that runs to the next bare fence: the second
        // paragraph and the Elixir block stop being regions. The heading, the first paragraph and the JSON block
        // keep their trees.
        .{ .kind = .insert_delimiter, .at = "Second paragraph.", .old = "", .text = "```\n", .regions = 3, .layers = .{ .kept = 3 } },
        // Deleting it again brings them back, parsed from nothing.
        .{ .kind = .delete_delimiter, .at = "```\nSecond", .old = "```\n", .text = "", .regions = 5, .layers = .{ .kept = 3, .parsed = 2 } },
        // A blank line inside the first paragraph splits it in two, and both halves are parsed.
        .{ .kind = .insert_newline, .at = "\nand line two", .old = "", .text = "\n", .regions = 6, .layers = .{ .kept = 4, .parsed = 2 } },
        // Deleting it joins them again.
        .{ .kind = .join_lines, .at = "\n\nand line two", .old = "\n", .text = "", .regions = 5, .layers = .{ .kept = 4, .parsed = 1 } },
        // Joining the two paragraphs makes one region of them.
        .{ .kind = .join_lines, .at = "\n\nSecond paragraph", .old = "\n", .text = "", .regions = 4, .layers = .{ .kept = 3, .parsed = 1 } },
        // Typing inside the Elixir block reparses that block alone.
        .{ .kind = .insert_identifier, .at = "one\"", .old = "", .text = "x", .regions = 4, .layers = .{ .kept = 3, .parsed = 1 } },
    };
    for (steps) |step| {
        const at = std.mem.indexOf(u8, source, step.at).?;
        const edit: Edit = .{ .kind = step.kind, .start = at, .old_end = at + step.old.len, .text = step.text };
        try std.testing.expectEqualStrings(step.old, source[at..edit.old_end]);
        var regions: usize = 0;
        const edited = try expectMarkdownEditLikeCold(alloc, &hl, &layers, &cold, source, edit, &regions);
        alloc.free(source);
        source = edited;
        try std.testing.expectEqual(step.regions, regions);
        // Trees no edit touched are kept; regions an edit touched or created are parsed from nothing.
        try std.testing.expectEqual(step.layers, layers.last);
    }
}

test "highlight equivalence: several deltas in one edit reach the injected trees in order" {
    // The editor batches the edits made while a parse runs into one edit_buffer, so one reparse can carry deltas
    // whose offsets each assume the deltas before them: here a heading edit that shifts every region, then the
    // removal of a fence line further down, then typing in the paragraph between them.
    const alloc = std.testing.allocator;
    const original =
        \\# Title
        \\
        \\A paragraph with *emphasis*.
        \\
        \\```elixir
        \\x = "one"
        \\```
        \\
        \\```json
        \\{"key": [1, 2]}
        \\```
        \\
        \\Last paragraph.
        \\
    ;
    var hl = try Highlighter.init(alloc);
    defer hl.deinit();
    var cold = try Highlighter.init(alloc);
    defer cold.deinit();
    try std.testing.expect(hl.setLanguage("markdown"));
    try std.testing.expect(cold.setLanguage("markdown"));
    var layers: InjectionLayers = .{};
    defer layers.deinit();
    try hl.parseFull(original, &layers);
    {
        var first = try hl.highlightWithInjections(&layers);
        defer first.deinit();
        try std.testing.expectEqual(@as(usize, 5), layers.count());
    }

    const Step = struct { at: []const u8, old: []const u8, text: []const u8 };
    const steps = [_]Step{
        .{ .at = "Title", .old = "", .text = "New " },
        .{ .at = "```json\n", .old = "```json\n", .text = "" },
        .{ .at = "paragraph with", .old = "", .text = "x" },
    };
    var texts: [steps.len + 1][]u8 = undefined;
    texts[0] = try alloc.dupe(u8, original);
    var deltas: [steps.len]protocol.EditDelta = undefined;
    defer for (texts) |text| alloc.free(text);
    for (steps, 0..) |step, i| {
        const at = std.mem.indexOf(u8, texts[i], step.at).?;
        const edit: Edit = .{ .kind = .insert_identifier, .start = at, .old_end = at + step.old.len, .text = step.text };
        texts[i + 1] = try applyEdit(alloc, texts[i], edit);
        deltas[i] = editDelta(texts[i], texts[i + 1], edit);
    }
    const final = texts[steps.len];

    try hl.parseIncremental(&deltas, final, &layers);
    var incremental = try hl.highlightWithInjections(&layers);
    defer incremental.deinit();
    try cold.parse(final);
    var expected = try cold.highlightWithInjections(null);
    defer expected.deinit();
    try std.testing.expect(sameResult(&expected, &incremental));

    // The heading and the paragraph took edits and were parsed again, and the Elixir block was
    // shifted and kept. Without its opening fence the JSON line is a new paragraph, parsed from nothing, and its
    // closing fence opens a block that holds the last paragraph, so the JSON and last-paragraph layers are gone.
    try std.testing.expectEqual(@as(usize, 4), layers.count());
    try std.testing.expectEqual(highlighter_mod.LayerWork{ .kept = 1, .parsed = 3 }, layers.last);
}

test "highlight equivalence: a highlight that runs out of memory partway frees every injected tree it held or built" {
    // A highlight carries trees forward, reparses others and builds new ones before it can fail on a later
    // allocation; every one of them must be deleted exactly once, and the buffer must be left with no trees.
    var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{});
    var hl = try Highlighter.init(failing.allocator());
    defer hl.deinit();
    try std.testing.expect(hl.setLanguage("markdown"));
    var layers: InjectionLayers = .{};
    defer layers.deinit();

    const source = grammarNamed("markdown").?.source;
    const at = std.mem.indexOf(u8, source, "editor on").?;
    const edit: Edit = .{ .kind = .insert_identifier, .start = at, .old_end = at, .text = "x" };
    const edited = try applyEdit(std.testing.allocator, source, edit);
    defer std.testing.allocator.free(edited);
    const delta = editDelta(source, edited, edit);

    var failures: usize = 0;
    var fail_after: usize = 0;
    while (true) : (fail_after += 1) {
        // Retained layers first, compiled queries included, then the edit, then a highlight whose allocations fail
        // from its `fail_after`th on (the failing allocator keeps failing once it starts).
        try hl.parseFull(source, &layers);
        var warm = try hl.highlightWithInjections(&layers);
        warm.deinit();
        try std.testing.expect(layers.count() > 2);
        try hl.parseIncremental(&.{delta}, edited, &layers);

        failing.fail_index = failing.alloc_index + fail_after;
        const outcome = hl.highlightWithInjections(&layers);
        failing.fail_index = std.math.maxInt(usize);
        if (outcome) |result| {
            var done = result;
            done.deinit();
            try std.testing.expectEqual(highlighter_mod.LayerWork{ .kept = @intCast(layers.count() - 1), .parsed = 1 }, layers.last);
            break;
        } else |err| {
            try std.testing.expectEqual(error.OutOfMemory, err);
            try std.testing.expectEqual(@as(usize, 0), layers.count());
            try std.testing.expectEqual(@as(usize, 0), highlighter_mod.live_injected_trees);
            failures += 1;
        }
    }
    // The sweep reached allocations before, among and after the injected parses.
    try std.testing.expect(failures > 10);
}

/// Fails unless two trees have the same nodes at the same byte offsets and rows and columns, node for node.
fn expectSameNodes(expected: c.TSNode, actual: c.TSNode) !void {
    try std.testing.expectEqual(c.ts_node_symbol(expected), c.ts_node_symbol(actual));
    try std.testing.expectEqual(c.ts_node_start_byte(expected), c.ts_node_start_byte(actual));
    try std.testing.expectEqual(c.ts_node_end_byte(expected), c.ts_node_end_byte(actual));
    try std.testing.expectEqual(c.ts_node_start_point(expected), c.ts_node_start_point(actual));
    try std.testing.expectEqual(c.ts_node_end_point(expected), c.ts_node_end_point(actual));
    const count = c.ts_node_child_count(expected);
    try std.testing.expectEqual(count, c.ts_node_child_count(actual));
    for (0..count) |i| try expectSameNodes(c.ts_node_child(expected, @intCast(i)), c.ts_node_child(actual, @intCast(i)));
}

test "highlight equivalence: a kept injected tree has the positions of a cold parse after edits that only move it" {
    // A layer no edit touched is kept without a reparse; only `ts_tree_edit` moves it. Text typed earlier on the
    // region's own line moves its columns, and new lines above it move its rows. Its nodes must then sit exactly
    // where a cold parse puts them, not only produce the same spans.
    const alloc = std.testing.allocator;
    const original =
        \\# Title *one*
        \\
        \\- item with *emphasis*
        \\- another `item`
        \\
        \\> quoted *text*
        \\
    ;
    var hl = try Highlighter.init(alloc);
    defer hl.deinit();
    var cold = try Highlighter.init(alloc);
    defer cold.deinit();
    try std.testing.expect(hl.setLanguage("markdown"));
    try std.testing.expect(cold.setLanguage("markdown"));
    var layers: InjectionLayers = .{};
    defer layers.deinit();
    try hl.parseFull(original, &layers);
    {
        var first = try hl.highlightWithInjections(&layers);
        defer first.deinit();
    }
    const layer_count = layers.count();
    try std.testing.expectEqual(@as(usize, 4), layer_count);

    const Step = struct { at: usize, text: []const u8 };
    const steps = [_]Step{
        // A second `#` before the heading's text: same line, the inline region moves one column right.
        .{ .at = 0, .text = "#" },
        // Two spaces before a list item's marker: the item's inline region moves two columns right.
        .{ .at = std.mem.indexOf(u8, original, "- another").?, .text = "  " },
        // A second quote marker right after the first: the quoted text moves one column right.
        .{ .at = std.mem.indexOf(u8, original, "> quoted").? + 1, .text = ">" },
        // New lines at the top move every region down two rows.
        .{ .at = 0, .text = "\n\n" },
    };
    var source = try alloc.dupe(u8, original);
    defer alloc.free(source);
    for (steps) |step| {
        // Offsets were taken in the original text, and every earlier insertion lies before them, except at offset 0.
        const shift: usize = source.len - original.len;
        const at = if (step.at == 0) 0 else step.at + shift;
        const edit: Edit = .{ .kind = .insert_identifier, .start = at, .old_end = at, .text = step.text };
        const edited = try applyEdit(alloc, source, edit);
        try hl.parseIncremental(&.{editDelta(source, edited, edit)}, edited, &layers);
        alloc.free(source);
        source = edited;

        var incremental = try hl.highlightWithInjections(&layers);
        defer incremental.deinit();
        try cold.parse(source);
        var cold_layers: InjectionLayers = .{};
        defer cold_layers.deinit();
        var expected = try cold.highlightWithInjections(&cold_layers);
        defer expected.deinit();
        try std.testing.expect(sameResult(&expected, &incremental));

        // Every layer was kept, and every kept tree has the cold parse's nodes, positions included.
        try std.testing.expectEqual(highlighter_mod.LayerWork{ .kept = @intCast(layer_count) }, layers.last);
        try std.testing.expectEqual(cold_layers.count(), layers.count());
        for (layers.layers.items, cold_layers.layers.items) |kept, fresh| {
            try std.testing.expectEqualStrings(fresh.language, kept.language);
            try expectSameNodes(c.ts_tree_root_node(fresh.tree), c.ts_tree_root_node(kept.tree));
        }
    }
}

/// Highlights `source` with retained injected trees, applies one edit replacing `old_len` bytes at `at` with `text`,
/// highlights again, and fails unless the result equals a cold parse of the edited bytes. Returns what the second
/// highlight did with its layers.
fn expectEditedLikeCold(language: []const u8, source: []const u8, at: usize, old_len: usize, text: []const u8) !highlighter_mod.LayerWork {
    const alloc = std.testing.allocator;
    var hl = try Highlighter.init(alloc);
    defer hl.deinit();
    var cold = try Highlighter.init(alloc);
    defer cold.deinit();
    try std.testing.expect(hl.setLanguage(language));
    try std.testing.expect(cold.setLanguage(language));
    var layers: InjectionLayers = .{};
    defer layers.deinit();

    try hl.parseFull(source, &layers);
    var first = try hl.highlightWithInjections(&layers);
    first.deinit();

    const edit: Edit = .{ .kind = .insert_identifier, .start = at, .old_end = at + old_len, .text = text };
    const edited = try applyEdit(alloc, source, edit);
    defer alloc.free(edited);
    try hl.parseIncremental(&.{editDelta(source, edited, edit)}, edited, &layers);
    var incremental = try hl.highlightWithInjections(&layers);
    defer incremental.deinit();

    try cold.parse(edited);
    var expected = try cold.highlightWithInjections(null);
    defer expected.deinit();
    if (!sameResult(&expected, &incremental)) {
        std.debug.print("{s}: the edited highlight differs from a cold parse of:\n{s}\n", .{ language, edited });
        const shown = @max(expected.spans.len, incremental.spans.len);
        for (0..shown) |i| {
            const e: ?Span = if (i < expected.spans.len) expected.spans[i] else null;
            const a: ?Span = if (i < incremental.spans.len) incremental.spans[i] else null;
            if (e != null and a != null and std.meta.eql(e.?, a.?)) continue;
            std.debug.print("  first differing span #{d}: cold {any}, incremental {any}\n", .{ i, e, a });
            break;
        }
        return error.IncrementalHighlightDiffersFromColdParse;
    }
    return layers.last;
}

test "highlight equivalence: a touched inline region highlights like a cold parse where tree-sitter's reparse does not (#4509)" {
    // Error-free Markdown whose `markdown_inline` reparse with the old tree builds `(inline)` where a cold parse
    // builds `(inline (emphasis ...))`: the touched region must be parsed from nothing.
    _ = try expectEditedLikeCold("markdown", "A *[modat* editor\n", 4, 0, "\n");
}

test "highlight equivalence: a region that replaces an overlapping old one highlights like a cold parse (#4509)" {
    // Deleting a backtick of the closing fence turns the block into a paragraph with a code span over its text.
    // The new inline region overlaps the old one without matching it; reusing that tree lost the code span.
    _ = try expectEditedLikeCold("markdown", "``elixir\nend\n```\n", 15, 1, "");
}

test "highlight equivalence: an injected tree with syntax errors is parsed again when lines above it move (#4509)" {
    // Error recovery counts the padding before the region's first token, so the recovery a cold parse picks for
    // the Lua chunk depends on how far down the file it starts. A kept tree would keep the old recovery.
    const alloc = std.testing.allocator;
    var text: std.ArrayListUnmanaged(u8) = .empty;
    defer text.deinit(alloc);
    for (0..21) |_| try text.appendSlice(alloc, "set number\n");
    try text.appendSlice(alloc, "lua << EOF\n'print(\"total\")\nEOF\n");
    _ = try expectEditedLikeCold("vim", text.items, 0, 0, "set number\n");
}

test "highlight equivalence: a nested tree is kept when an edit reparses its parent but misses its own bytes (#4524)" {
    // A layer's ranges are document offsets, and its parse reads only the bytes inside them, so a fresh parse of the parent that finds the same ranges again needs no new parse of the child.
    // The layers: the fenced Markdown (depth 1), its paragraph's inline Markdown and its fenced Elixir (2), and the paragraph's HTML (3).
    const source = "````markdown\nInner *text* <b>x</b>.\n\n```elixir\nx = :ok\n```\n````\n";
    // Typing in the Elixir block: the fenced Markdown and the Elixir layer take the edit; the paragraph's inline layer and its HTML are kept.
    try std.testing.expectEqual(
        highlighter_mod.LayerWork{ .kept = 2, .parsed = 2 },
        try expectEditedLikeCold("markdown", source, std.mem.indexOf(u8, source, ":ok").?, 0, "y"),
    );
    // Typing in the paragraph's text before the tag: the inline layer is parsed again, and its HTML layer, which starts after the edit, is moved and kept, as is the Elixir layer.
    try std.testing.expectEqual(
        highlighter_mod.LayerWork{ .kept = 2, .parsed = 2 },
        try expectEditedLikeCold("markdown", source, std.mem.indexOf(u8, source, "text").?, 0, "y"),
    );
    // Typing inside the tag reparses the HTML layer too.
    try std.testing.expectEqual(
        highlighter_mod.LayerWork{ .kept = 1, .parsed = 3 },
        try expectEditedLikeCold("markdown", source, std.mem.indexOf(u8, source, "<b>").? + 1, 0, "y"),
    );
}

test "highlight equivalence: a deleted parent region frees the trees of every layer inside it (#4524)" {
    const alloc = std.testing.allocator;
    const source = "Intro *x*.\n\n````markdown\nInner *text* <b>x</b>.\n\n```elixir\nx = :ok\n```\n````\n";
    var hl = try Highlighter.init(alloc);
    defer hl.deinit();
    var cold = try Highlighter.init(alloc);
    defer cold.deinit();
    try std.testing.expect(hl.setLanguage("markdown"));
    try std.testing.expect(cold.setLanguage("markdown"));
    {
        var layers: InjectionLayers = .{};
        defer layers.deinit();
        try hl.parseFull(source, &layers);
        var first = try hl.highlightWithInjections(&layers);
        first.deinit();
        // The intro, the fenced Markdown, its paragraph, that paragraph's HTML and the Elixir block.
        try std.testing.expectEqual(@as(usize, 5), layers.count());
        try std.testing.expectEqual(layers.count(), highlighter_mod.live_injected_trees);

        // Deleting the fence and everything in it leaves the intro's layer alone.
        const fence = std.mem.indexOf(u8, source, "````markdown").?;
        var regions: usize = 0;
        const edited = try expectMarkdownEditLikeCold(alloc, &hl, &layers, &cold, source, .{ .kind = .delete_delimiter, .start = fence, .old_end = source.len, .text = "" }, &regions);
        defer alloc.free(edited);
        try std.testing.expectEqual(@as(usize, 1), layers.count());
        try std.testing.expectEqual(highlighter_mod.LayerWork{ .kept = 1 }, layers.last);
        try std.testing.expectEqual(@as(usize, 1), highlighter_mod.live_injected_trees);
    }
    try std.testing.expectEqual(@as(usize, 0), highlighter_mod.live_injected_trees);
}

test "highlight equivalence: an HTML block split by Markdown content is one HTML document (#4509)" {
    const alloc = std.testing.allocator;
    const source = "# T\n\n<details>\n<summary>Title</summary>\n\nBody **text**.\n\n</details>\n";
    var hl = try Highlighter.init(alloc);
    defer hl.deinit();
    try std.testing.expect(hl.setLanguage("markdown"));
    try hl.parse(source);
    var result = try hl.highlightWithInjections(null);
    defer result.deinit();
    // The closing `</details>` tag's name, 59..66, is a tag only when both blocks parse as one document.
    const close = std.mem.lastIndexOf(u8, source, "details").?;
    try std.testing.expectEqual(@as(usize, 59), close);
    for (result.spans) |span| {
        if (span.start_byte == close and span.end_byte == close + "details".len and span.layer == 1 and
            std.mem.eql(u8, result.capture_names[span.capture_id], "tag")) return;
    }
    return error.ClosingTagNotHighlighted;
}

/// Seeds of the injection-heavy cases below, apart from the property's own.
const injection_seed: u64 = 0x4509_0000_0000;

/// How many more generated cases a grammar with injected layers gets, and how long each one is. Markdown is where
/// the vendored inline grammar's incremental reparse differed from a cold parse (#4509), so it gets the most. The
/// whole run costs about a minute in the Debug test build, on top of the property's own minute.
fn injectionShape(name: []const u8) struct { cases: usize, shape: CaseShape } {
    if (std.mem.eql(u8, name, "markdown")) return .{ .cases = 60, .shape = .{ .base = injection_seed, .min_edits = 20, .max_edits = 25, .scope = .injection_heavy } };
    if (std.mem.eql(u8, name, "markdown_inline")) return .{ .cases = 40, .shape = .{ .base = injection_seed, .min_edits = 20, .max_edits = 25, .scope = .injection_heavy } };
    return .{ .cases = 8, .shape = .{ .base = injection_seed, .min_edits = 10, .max_edits = 15, .scope = .injection_heavy } };
}

const multi_delta_steps = 40;

test "highlight equivalence: many generated edits, and several deltas in one edit, highlight like a cold parse where injected trees are kept" {
    const alloc = std.testing.allocator;
    var stats: Stats = .{};
    var multi: usize = 0;

    for (grammars, 0..) |grammar, grammar_index| {
        var hl = try Highlighter.init(alloc);
        defer hl.deinit();
        var cold = try Highlighter.init(alloc);
        defer cold.deinit();
        try std.testing.expect(hl.setLanguage(grammar.name));
        try std.testing.expect(cold.setLanguage(grammar.name));
        if (hl.injection_query == null) continue;
        const without_layers = for (grammars_without_injected_layers) |name| {
            if (std.mem.eql(u8, name, grammar.name)) break true;
        } else false;
        if (without_layers) continue;

        const plan = injectionShape(grammar.name);
        for (0..plan.cases) |case_index| {
            try runSingleBufferCaseShaped(alloc, &hl, grammar_index, case_index, &cold, &stats, plan.shape);
        }
        multi += try runMultiDeltaCase(alloc, &hl, grammar_index, &cold, &stats);
    }

    try expectKnownFailuresReproduce(stats, &.{.injection_heavy});
    // The generated edits kept trees and parsed touched layers again, and several deltas reached one reparse.
    try std.testing.expect(stats.layers.kept > 0 and stats.layers.parsed > 0);
    try std.testing.expect(multi > multi_delta_steps);
    try std.testing.expectEqual(@as(usize, 0), highlighter_mod.live_injected_trees);
}

/// Applies two to four generated edits per step, each to the text the previous one left, and hands them to one
/// `parseIncremental` as the editor does with edits batched while a parse runs. Every step must highlight like a
/// cold parse. Returns the number of deltas applied.
fn runMultiDeltaCase(alloc: std.mem.Allocator, hl: *Highlighter, grammar_index: usize, cold: *Highlighter, stats: *Stats) !usize {
    const grammar = grammars[grammar_index];
    const seed = injection_seed | 0x8000_0000 | (@as(u64, grammar_index) << 16);
    var prng = std.Random.DefaultPrng.init(seed);
    const rng = prng.random();

    var layers: InjectionLayers = .{};
    defer layers.deinit();
    var source = try alloc.dupe(u8, grammar.source);
    defer alloc.free(source);
    alloc.free(try parseFromNothing(hl, &layers, source, stats));

    var applied: usize = 0;
    for (0..multi_delta_steps) |step| {
        const count = rng.intRangeAtMost(usize, 2, 4);
        var deltas: [4]protocol.EditDelta = undefined;
        var texts: [5][]u8 = undefined;
        texts[0] = source;
        var last_edit: Edit = undefined;
        for (0..count) |i| {
            last_edit = generateEdit(rng, grammar, texts[i]);
            texts[i + 1] = try applyEdit(alloc, texts[i], last_edit);
            deltas[i] = editDelta(texts[i], texts[i + 1], last_edit);
        }
        stats.edits += 1;
        try hl.parseIncremental(deltas[0..count], texts[count], &layers);
        applied += count;

        var incremental = try highlightIncremental(hl, &layers, stats);
        defer incremental.deinit();
        alloc.free(try expectLineSpans(texts[count], incremental.spans, stats));

        const failure: Failure = .{ .grammar = grammar, .seed = seed, .case_index = 0, .edit_index = step, .edit = last_edit, .before = texts[count - 1], .buffer = null, .scope = .injection_heavy };
        const outcome = compareWithColdParse(hl, &layers, &incremental, cold, texts[count], failure, stats) catch |err| {
            std.debug.print("  that step applied {d} deltas in one reparse to:\n{s}\n", .{ count, source });
            for (texts[1..count]) |text| alloc.free(text);
            return err;
        };
        // The deltas' intermediate texts are done with; the last one is the buffer's text now.
        for (texts[1..count]) |text| alloc.free(text);
        alloc.free(source);
        source = texts[count];
        if (outcome == .known_failure) alloc.free(try parseFromNothing(hl, &layers, source, stats));
    }
    return applied;
}
