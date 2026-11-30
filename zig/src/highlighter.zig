const std = @import("std");
pub const c = @import("parser_c");
const predicates_mod = @import("predicates.zig");
const TextobjectQueries = @import("textobject_queries.zig").TextobjectQueries;
const query_loader = @import("query_loader.zig");
const language_aliases = @import("generated/language_aliases.zig");
const build_options = @import("build_options");
const builtin = @import("builtin");

/// Whether query-cursor work counters are compiled in. Only the highlight benchmark sets the build option, so the
/// parser that ships and the tests carry none of the counting code.
pub const work_counters_enabled: bool = build_options.highlight_work_counters;

/// A query whose cursor work `Work` counts separately.
pub const WorkQuery = enum { highlights, injections, injected_highlights, folds, textobject_positions, symbols };

/// Cursor work for one query kind: cursors executed, matches the cursor returned (before predicates are evaluated)
/// and captures in those matches. Deterministic for a given tree and query, unlike wall time.
pub const QueryWork = struct {
    cursors: u64 = 0,
    matches: u64 = 0,
    captures: u64 = 0,
};

/// Work recorded since the last `resetWork`. Exists only when `work_counters_enabled`.
pub const Work = struct {
    queries: std.EnumArray(WorkQuery, QueryWork) = .initFill(.{}),
    /// Injection regions the full highlight pass found, before grouping by language.
    injection_regions: u64 = 0,
    /// Injected layers parsed, always with no old tree. A layer is one region, or every region of a pattern that sets
    /// `injection.combined`.
    injected_parses: u64 = 0,
    /// Layers whose tree was kept from the previous highlight without parsing, because no edit touched them.
    injected_layers_kept: u64 = 0,
    /// Nanoseconds spent parsing injected languages, and running their highlight queries.
    injected_parse_ns: u64 = 0,
    injected_query_ns: u64 = 0,
    /// The same, per injected language, in the order the languages were first highlighted. Holds the first eight.
    injected_languages: [8]InjectedLanguageWork = @splat(.{}),
    injected_language_count: usize = 0,
};

/// Work for one injected language in one highlight pass.
pub const InjectedLanguageWork = struct {
    /// Registered language name; points into the highlighter's language registry.
    language: []const u8 = "",
    /// Injection regions of this language in its layers.
    regions: u64 = 0,
    /// Layers of this language, kept or parsed.
    layers: u64 = 0,
    /// Layers parsed, always with no old tree.
    parses: u64 = 0,
    parse_ns: u64 = 0,
    query_ns: u64 = 0,
};

/// How many injected layers a highlight runs between its own budget checks.
const layers_per_budget_check = 16;

/// Monotonic nanoseconds, for the benchmark-only stage timers.
fn workNanos() u64 {
    return monotonicNanos();
}

const c_std = std.c;

/// The wall-clock deadline of one unit of parser work (#4476): a parse with every query it runs, or one request.
/// `Minga.Parser.Manager` chooses the budget and sends it with `set_budget`; this process only enforces it.
///
/// Tree-sitter consults it through progress callbacks: `ts_parser_parse_with_options` calls back every 100 parse
/// actions (and every 100 steps of the rebalancing that ends a parse), and `ts_query_cursor_exec_with_options` every
/// 100 steps of the cursor's tree walk. A callback that finds the deadline passed stops the parse or the query. No
/// callback runs inside an external scanner, inside the lexing of one token, inside a grammar's initializer or
/// `ts_parser_set_language`, inside query compilation, or in this process's own loops, so the Manager's stall timer
/// stays the backstop for those.
pub const Budget = struct {
    /// The parse or query a budget can stop.
    /// `injected_layers` is the check between injected layers; `injected_parse` is a check inside one layer's parse.
    pub const Stage = enum { parse, injected_layers, injected_parse, highlights, injections, injected_highlights, folds, indent, textobjects, symbols };

    /// `monotonicNanos` after which work stops, or null for no limit.
    deadline_ns: ?u64 = null,
    /// Set by the first check that found the deadline passed. The parse or query that check ran was stopped and its
    /// result is incomplete. A stopped query cursor ends its matches exactly as a finished one does, so functions that
    /// cannot fail (the request queries) return a short result, and their caller reads this flag before answering.
    exceeded: bool = false,
    /// Test seam: a budget that passes at the check after this many, instead of by the clock, so tests can stop a
    /// unit in a chosen stage deterministically.
    checks_left: ?u64 = null,
    /// The parse or query running now, and the one the deadline stopped.
    stage: Stage = .parse,
    stopped_in: ?Stage = null,

    /// Starts a deadline `milliseconds` from now; 0 means no limit.
    pub fn start(self: *Budget, milliseconds: u32) void {
        self.* = .{};
        if (milliseconds > 0) self.deadline_ns = monotonicNanos() + @as(u64, milliseconds) * std.time.ns_per_ms;
    }

    /// Removes the deadline, as at the start of every frame.
    pub fn clear(self: *Budget) void {
        self.* = .{};
    }

    /// Whether a deadline is set, so parses and queries need progress callbacks.
    pub fn active(self: *const Budget) bool {
        return self.deadline_ns != null or self.checks_left != null;
    }

    /// Returns true, and records it, once the deadline has passed.
    fn check(self: *Budget) bool {
        if (self.exceeded) return true;
        if (self.checks_left) |left| {
            if (left == 0) return self.stop();
            self.checks_left = left - 1;
            return false;
        }
        const deadline = self.deadline_ns orelse return false;
        if (monotonicNanos() < deadline) return false;
        return self.stop();
    }

    fn stop(self: *Budget) bool {
        self.exceeded = true;
        self.stopped_in = self.stage;
        return true;
    }

    fn parseProgress(state: [*c]c.TSParseState) callconv(.c) bool {
        const budget: *Budget = @ptrCast(@alignCast(state.*.payload));
        return budget.check();
    }

    fn queryProgress(state: [*c]c.TSQueryCursorState) callconv(.c) bool {
        const budget: *Budget = @ptrCast(@alignCast(state.*.payload));
        return budget.check();
    }
};

/// The clock of budget deadlines: one that stops while the machine sleeps, so a sleep in the middle of a parse is not
/// charged to it. Darwin's `CLOCK_MONOTONIC` counts sleep and its `CLOCK_UPTIME_RAW` does not; Linux's
/// `CLOCK_MONOTONIC` does not.
const budget_clock = if (builtin.os.tag.isDarwin()) c_std.CLOCK.UPTIME_RAW else c_std.CLOCK.MONOTONIC;

/// Nanoseconds of `budget_clock`, for budget deadlines and the benchmark's stage timers.
fn monotonicNanos() u64 {
    var ts: c_std.timespec = undefined;
    _ = c_std.clock_gettime(budget_clock, &ts);
    return @as(u64, @intCast(ts.sec)) * std.time.ns_per_s + @as(u64, @intCast(ts.nsec));
}

/// The `TSInput` of a source held in one slice, as `ts_parser_parse_string` builds it.
const StringInput = struct {
    source: []const u8,

    fn read(payload: ?*anyopaque, byte_index: u32, position: c.TSPoint, bytes_read: [*c]u32) callconv(.c) [*c]const u8 {
        _ = position;
        const self: *const StringInput = @ptrCast(@alignCast(payload));
        if (byte_index >= self.source.len) {
            bytes_read.* = 0;
            return "";
        }
        bytes_read.* = @intCast(self.source.len - byte_index);
        return self.source.ptr + byte_index;
    }
};

/// A highlight span: byte range + capture index.
/// `pattern_index` is used for priority sorting (higher = more specific)
/// but is NOT serialized in the port protocol.
const protocol = @import("protocol.zig");
pub const Span = protocol.Span;

/// A conceal span: byte range + replacement text from `#set! conceal "X"`.
pub const ConcealSpan = struct {
    start_byte: u32,
    end_byte: u32,
    /// Replacement text (from the query's string table, not owned).
    /// Empty string means hide entirely (no replacement character).
    replacement: []const u8,
};

/// Result of a highlight operation.
pub const HighlightResult = struct {
    spans: []Span,
    capture_names: [][]const u8,
    conceal_spans: []ConcealSpan,
    /// Embedded-language regions of the highlighted source, empty when the language injects nothing.
    /// Each entry's `language` is a key of the highlighter's language registry, so it lives as long as the highlighter.
    /// The result owns the slice until `takeInjectionRanges` hands it to the buffer that was highlighted.
    injection_ranges: []InjectionRange = &.{},
    allocator: std.mem.Allocator,

    /// Frees the spans, capture names, conceal spans and any injection ranges not taken.
    pub fn deinit(self: *HighlightResult) void {
        self.allocator.free(self.spans);
        self.allocator.free(self.capture_names);
        self.allocator.free(self.conceal_spans);
        if (self.injection_ranges.len > 0) self.allocator.free(self.injection_ranges);
        self.injection_ranges = &.{};
    }

    /// Transfers the injection ranges to the caller, who frees them with this result's allocator.
    /// The result keeps an empty slice, so `deinit` does not free them again.
    pub fn takeInjectionRanges(self: *HighlightResult) []InjectionRange {
        const ranges = self.injection_ranges;
        self.injection_ranges = &.{};
        return ranges;
    }
};

/// Compiled-in grammar language function type.
const LanguageFn = *const fn () callconv(.c) ?*const c.TSLanguage;

/// Built-in grammar entry with optional embedded highlight, injection, fold, and indent queries.
const BuiltinGrammar = struct {
    name: []const u8,
    func: LanguageFn,
    query: ?[]const u8 = null,
    injection_query: ?[]const u8 = null,
    fold_query: ?[]const u8 = null,
    indent_query: ?[]const u8 = null,
    textobject_query: ?[]const u8 = null,
    tags_query: ?[]const u8 = null,
};

pub const InjectionRange = protocol.InjectionRange;

/// Whether `live_injected_trees` is kept. Tests read it to prove that every path that drops injected trees frees
/// them, and the benchmark reports it; the parser that ships does not count.
const count_injected_trees: bool = builtin.is_test or work_counters_enabled;

/// Injected-language trees that exist now: created by an injected parse or a copy, ended by `deleteInjectedTree`.
/// Tree-sitter allocates trees with its own allocator, so `std.testing.allocator` cannot see one leak; this can.
pub var live_injected_trees: usize = 0;

fn adoptInjectedTree(tree: *c.TSTree) *c.TSTree {
    if (comptime count_injected_trees) live_injected_trees += 1;
    return tree;
}

fn deleteInjectedTree(tree: *c.TSTree) void {
    if (comptime count_injected_trees) live_injected_trees -= 1;
    c.ts_tree_delete(tree);
}

/// One injected tree of a buffer: a parse of one language over one injection region, or over every region of one
/// pattern that sets `injection.combined`.
const InjectionLayer = struct {
    /// Registry key of the injected language.
    language: []const u8,
    tree: *c.TSTree,
    /// From the start of the tree's first included range to the end of its last, in the coordinates of the buffer's
    /// current text: `InjectionLayers.applyEdit` moves it the way `ts_tree_edit` moves the tree's ranges.
    bounds: c.TSRange,
    range_count: u32,
    /// Whether an edit since the tree was built touched `bounds`. A tree no edit touched, whose ranges the next
    /// highlight finds again, was parsed from the same bytes, so that highlight may keep it without parsing.
    edited: bool = false,
};

/// What one highlight did with the injected layers it found. Deterministic for a tree and its edits.
pub const LayerWork = struct {
    /// Layers whose tree was kept as it was: no edit touched its ranges and it has no syntax error.
    kept: u32 = 0,
    /// Layers parsed with no old tree: new, touched by an edit, or kept trees with a syntax error.
    parsed: u32 = 0,
};

/// The injected-language trees of one buffer, from its latest highlight (#4487). The buffer owns them, like its outer
/// tree and its injection ranges; the highlighter holds none between commands. `Highlighter.parseIncremental` gives
/// them the edits it gives the outer tree, `Highlighter.parseFull` discards them, and
/// `Highlighter.highlightWithInjections` takes them, keeps the trees that still describe the text exactly and leaves
/// the trees of its own result here.
pub const InjectionLayers = struct {
    layers: std.ArrayListUnmanaged(InjectionLayer) = .empty,
    /// The highlighter's allocator, which allocated `layers`; set by the first highlight that leaves trees here.
    allocator: ?std.mem.Allocator = null,
    /// What the latest highlight that used these layers did.
    last: LayerWork = .{},

    /// Applies one edit to every tree, as `ts_tree_edit` applies it to the outer tree, and marks the trees whose
    /// ranges it touched. Edits must arrive in the order the outer tree receives them.
    pub fn applyEdit(self: *InjectionLayers, edit: *const c.TSInputEdit) void {
        for (self.layers.items) |*layer| {
            if (edit.start_byte <= layer.bounds.end_byte and edit.old_end_byte >= layer.bounds.start_byte) layer.edited = true;
            c.ts_tree_edit(layer.tree, edit);
            editRange(&layer.bounds, edit);
        }
    }

    /// Deletes every tree. The next highlight parses each injected layer from nothing.
    pub fn discard(self: *InjectionLayers) void {
        for (self.layers.items) |layer| deleteInjectedTree(layer.tree);
        self.layers.clearRetainingCapacity();
    }

    /// The number of injected trees held.
    pub fn count(self: *const InjectionLayers) usize {
        return self.layers.items.len;
    }

    /// Deletes every tree and frees the list.
    pub fn deinit(self: *InjectionLayers) void {
        self.discard();
        if (self.allocator) |allocator| self.layers.deinit(allocator);
        self.* = .{};
    }

    /// Replaces the (empty) list with the layers of a new highlight, allocated with `allocator`.
    fn install(self: *InjectionLayers, allocator: std.mem.Allocator, layers: std.ArrayListUnmanaged(InjectionLayer), work: LayerWork) void {
        std.debug.assert(self.layers.items.len == 0);
        if (self.allocator) |previous| self.layers.deinit(previous);
        self.layers = layers;
        self.allocator = allocator;
        self.last = work;
    }
};

/// Tree-sitter's free function: memory the runtime hands out, such as `ts_tree_included_ranges`, goes back through
/// whatever allocator `ts_set_allocator` installed.
extern var ts_current_free: *const fn (?*anyopaque) callconv(.c) void;

/// Moves a range the way tree-sitter's `ts_range_edit` (get_changed_ranges.c) moves a tree's included ranges.
fn editRange(range: *c.TSRange, edit: *const c.TSInputEdit) void {
    if (range.end_byte >= edit.old_end_byte) {
        if (range.end_byte != std.math.maxInt(u32)) {
            range.end_byte = edit.new_end_byte +% (range.end_byte - edit.old_end_byte);
            range.end_point = pointAdd(edit.new_end_point, pointSub(range.end_point, edit.old_end_point));
            if (range.end_byte < edit.new_end_byte) {
                range.end_byte = std.math.maxInt(u32);
                range.end_point = .{ .row = std.math.maxInt(u32), .column = std.math.maxInt(u32) };
            }
        }
    } else if (range.end_byte > edit.start_byte) {
        range.end_byte = edit.start_byte;
        range.end_point = edit.start_point;
    }

    if (range.start_byte >= edit.old_end_byte) {
        range.start_byte = edit.new_end_byte +% (range.start_byte - edit.old_end_byte);
        range.start_point = pointAdd(edit.new_end_point, pointSub(range.start_point, edit.old_end_point));
        if (range.start_byte < edit.new_end_byte) {
            range.start_byte = std.math.maxInt(u32);
            range.start_point = .{ .row = std.math.maxInt(u32), .column = std.math.maxInt(u32) };
        }
    } else if (range.start_byte > edit.start_byte) {
        range.start_byte = edit.start_byte;
        range.start_point = edit.start_point;
    }
}

/// tree-sitter's `point_add` (point.h).
fn pointAdd(a: c.TSPoint, b: c.TSPoint) c.TSPoint {
    if (b.row > 0) return .{ .row = a.row +% b.row, .column = b.column };
    return .{ .row = a.row, .column = a.column +% b.column };
}

/// tree-sitter's `point_sub` (point.h).
fn pointSub(a: c.TSPoint, b: c.TSPoint) c.TSPoint {
    if (a.row > b.row) return .{ .row = a.row - b.row, .column = a.column };
    return .{ .row = 0, .column = a.column -% b.column };
}

fn sameRange(a: c.TSRange, b: c.TSRange) bool {
    return a.start_byte == b.start_byte and a.end_byte == b.end_byte and
        a.start_point.row == b.start_point.row and a.start_point.column == b.start_point.column and
        a.end_point.row == b.end_point.row and a.end_point.column == b.end_point.column;
}

/// How many embedded levels a highlight builds below the document: a layer at this depth runs no injection query, so
/// its own embedded languages stay uncolored. Elixir doc strings use four (Markdown, inline Markdown, a fenced Elixir
/// block, and its own doc strings); the cap stops a chain that alternates languages, such as Markdown, a `gleam` fence,
/// its doc comment's Markdown, another `gleam` fence and so on, from recursing without bound. A language that embeds
/// itself is stopped sooner, by the rule below.
///
/// A language injects itself once in a row: a layer with the language of the layer it was found in (a Rust macro's
/// token tree in a Rust file, a `markdown` fence in Markdown) injects no region of that language, though it injects
/// every other language. A language that injects itself does so in a token tree or fence its own parse already covers,
/// and such a layer is usually not error-free (a token tree parsed as a Rust file lacks a `;`), so it is parsed again on
/// every edit. Without the rule, every macro inside a `macro_rules!` body is one more layer parsed on every keystroke:
/// Rust std's `core/src/num/uint_macros.rs` had 871. A different language in between resets it, so Elixir, then its doc
/// string's Markdown, then a fenced Elixir block, then its doc strings nest up to this limit.
pub const max_injection_depth: u16 = 8;

/// How many layers nested inside other injected layers (depth 2 and deeper) a highlight builds. Once that many are
/// found, no further layer runs its injection query, so later regions inside injected layers are neither highlighted
/// nor reported. The limit is checked before each layer's injection query, so every layer the last query found is
/// kept, and one layer with many regions (an HTML block of thousands of `style` elements) can go far past the limit. Layers are
/// found one depth at a time, so every depth-1 layer, which a highlight without nesting had, is still built; the limit
/// takes deeper layers, and those near the end of the file, first. Which layers are built depends on the source alone.
/// The depth limit bounds how often a byte is parsed; this bounds how many trees a highlight queries on every
/// keystroke. A Markdown file of 22,000 paragraphs, each with an inline HTML link anchor, has 22,000 nested layers; a
/// 7,000-line file with inline HTML in every paragraph has about 2,200.
pub const max_nested_layers: usize = 10_000;

/// One injection region a highlight found: `len` ranges from `first` of the highlight's region ranges, its registered
/// language, the pattern that matched it and its depth below the document.
const InjectionRegion = struct {
    first: u32,
    len: u32,
    language: []const u8,
    pattern: u32,
    /// Whether the pattern sets `injection.combined`.
    combined: bool,
    /// 1 for a region of the document's own injection query, one more for each layer it is embedded in.
    depth: u16,
};

/// One injected parse of a highlight: `len` ranges from `first` of the highlight's layer ranges, in one language.
const LayerSpec = struct {
    language: []const u8,
    first: u32,
    len: u32,
    /// Whether the layer has the language of the layer it was found in. Such a layer injects no region of its own
    /// language: see `max_injection_depth`.
    self_injected: bool = false,
};

/// How a highlight got a layer's tree.
const LayerOutcome = enum { kept, parsed };

/// Groups the regions one host found into the parses of one highlight and appends them to `specs`. A region of a
/// pattern without `injection.combined` is its own layer, so a construct left open in one fenced block or paragraph
/// cannot change how the next one parses. All regions of a combined pattern and language in one host are one layer,
/// with their ranges ordered by start and every range that starts inside the previous one dropped: tree-sitter rejects
/// overlapping included ranges. Combining stops at the host, so an edit in one paragraph never touches the combined
/// layer of another. A region equal to an uncombined region already taken, in the same language, is the same layer.
/// The host's layers come out in the order of their first range, so equal sources produce equal layers in equal order.
fn buildLayerSpecs(
    alloc: std.mem.Allocator,
    regions: []const InjectionRegion,
    region_ranges: []const c.TSRange,
    ranges: *std.ArrayListUnmanaged(c.TSRange),
    specs: *std.ArrayListUnmanaged(LayerSpec),
) !void {
    const order = try alloc.alloc(u32, regions.len);
    defer alloc.free(order);
    for (order, 0..) |*index, i| index.* = @intCast(i);
    const Context = struct { regions: []const InjectionRegion, ranges: []const c.TSRange };
    std.mem.sort(u32, order, Context{ .regions = regions, .ranges = region_ranges }, struct {
        // By start; a region before the regions it contains; then by language.
        fn lessThan(ctx: Context, a: u32, b: u32) bool {
            const ra = ctx.regions[a];
            const rb = ctx.regions[b];
            const a_start = ctx.ranges[ra.first].start_byte;
            const b_start = ctx.ranges[rb.first].start_byte;
            if (a_start != b_start) return a_start < b_start;
            const a_end = ctx.ranges[ra.first + ra.len - 1].end_byte;
            const b_end = ctx.ranges[rb.first + rb.len - 1].end_byte;
            if (a_end != b_end) return a_end > b_end;
            return std.mem.lessThan(u8, ra.language, rb.language);
        }
    }.lessThan);

    const Group = struct { language: []const u8, pattern: u32, ranges: std.ArrayListUnmanaged(c.TSRange) = .empty };
    var groups: std.ArrayListUnmanaged(Group) = .empty;
    defer {
        for (groups.items) |*group| group.ranges.deinit(alloc);
        groups.deinit(alloc);
    }

    const first_spec = specs.items.len;
    var last_single: ?InjectionRegion = null;
    for (order) |index| {
        const region = regions[index];
        const own = region_ranges[region.first..][0..region.len];
        if (region.combined) {
            const group = for (groups.items) |*group| {
                if (group.pattern == region.pattern and std.mem.eql(u8, group.language, region.language)) break group;
            } else group: {
                try groups.append(alloc, .{ .language = region.language, .pattern = region.pattern });
                break :group &groups.items[groups.items.len - 1];
            };
            try group.ranges.appendSlice(alloc, own);
            continue;
        }
        if (last_single) |previous| {
            if (std.mem.eql(u8, previous.language, region.language) and equalRanges(region_ranges[previous.first..][0..previous.len], own)) continue;
        }
        last_single = region;
        try specs.append(alloc, .{ .language = region.language, .first = @intCast(ranges.items.len), .len = region.len });
        try ranges.appendSlice(alloc, own);
    }
    for (groups.items) |*group| {
        // The regions are in start order, but the ranges of one region may interleave with another's.
        std.mem.sort(c.TSRange, group.ranges.items, {}, struct {
            fn lessThan(_: void, a: c.TSRange, b: c.TSRange) bool {
                if (a.start_byte != b.start_byte) return a.start_byte < b.start_byte;
                return a.end_byte > b.end_byte;
            }
        }.lessThan);
        const first: u32 = @intCast(ranges.items.len);
        var end: u32 = 0;
        for (group.ranges.items) |range| {
            if (ranges.items.len > first and range.start_byte < end) continue;
            try ranges.append(alloc, range);
            end = range.end_byte;
        }
        try specs.append(alloc, .{ .language = group.language, .first = first, .len = @intCast(ranges.items.len - first) });
    }

    const all = ranges.items;
    std.mem.sort(LayerSpec, specs.items[first_spec..], all, struct {
        fn lessThan(layer_ranges: []const c.TSRange, a: LayerSpec, b: LayerSpec) bool {
            return layer_ranges[a.first].start_byte < layer_ranges[b.first].start_byte;
        }
    }.lessThan);
}

fn equalRanges(a: []const c.TSRange, b: []const c.TSRange) bool {
    if (a.len != b.len) return false;
    for (a, b) |x, y| {
        if (!sameRange(x, y)) return false;
    }
    return true;
}

/// The index of the first of `ranges`, ordered and without overlap, that ends after `byte`; `ranges.len` if none does.
fn firstRangeEndingAfter(ranges: []const c.TSRange, byte: u32) usize {
    var low: usize = 0;
    var high: usize = ranges.len;
    while (low < high) {
        const mid = low + (high - low) / 2;
        if (ranges[mid].end_byte <= byte) low = mid + 1 else high = mid;
    }
    return low;
}

/// Calls `emit` with each part of `range` that lies inside `limits` (ordered, without overlap), in order. Each part
/// keeps the point of whichever of its two ranges it starts and ends with, so its points stay exact.
fn clipRange(range: c.TSRange, limits: []const c.TSRange, context: anytype, comptime emit: fn (@TypeOf(context), c.TSRange) anyerror!void) !void {
    var i = firstRangeEndingAfter(limits, range.start_byte);
    while (i < limits.len and limits[i].start_byte < range.end_byte) : (i += 1) {
        const limit = limits[i];
        var part = range;
        if (limit.start_byte > part.start_byte) {
            part.start_byte = limit.start_byte;
            part.start_point = limit.start_point;
        }
        if (limit.end_byte < part.end_byte) {
            part.end_byte = limit.end_byte;
            part.end_point = limit.end_point;
        }
        if (part.end_byte > part.start_byte) try emit(context, part);
    }
}

/// Builds the included ranges of one region from the nodes its match captured as `@injection.content`, in order:
/// one range per node, or with `dedent` one range per line, which leaves out each line's heredoc indentation. Every
/// range is clipped to `host_ranges`, the ranges of the layer the region was found in (null for the document), so a
/// region sees only the bytes its host parsed. Ranges that would overlap an earlier one, or are empty, are left out.
const RegionRanges = struct {
    alloc: std.mem.Allocator,
    out: *std.ArrayListUnmanaged(c.TSRange),
    first: usize,
    host_ranges: ?[]const c.TSRange,

    fn append(self: *RegionRanges, range: c.TSRange) !void {
        if (self.host_ranges) |limits| return clipRange(range, limits, self, appendClipped);
        return appendClipped(self, range);
    }

    fn appendClipped(self: *RegionRanges, range: c.TSRange) anyerror!void {
        if (range.end_byte <= range.start_byte) return;
        if (self.out.items.len > self.first and range.start_byte < self.out.items[self.out.items.len - 1].end_byte) return;
        try self.out.append(self.alloc, range);
    }
};

fn appendRegionRanges(
    alloc: std.mem.Allocator,
    out: *std.ArrayListUnmanaged(c.TSRange),
    source: []const u8,
    nodes: []const c.TSNode,
    dedent: bool,
    host_ranges: ?[]const c.TSRange,
) !void {
    var builder: RegionRanges = .{ .alloc = alloc, .out = out, .first = out.items.len, .host_ranges = host_ranges };
    const indent = if (dedent) closingIndent(source, nodes[nodes.len - 1]) else 0;
    for (nodes) |node| {
        const whole: c.TSRange = .{
            .start_byte = c.ts_node_start_byte(node),
            .end_byte = c.ts_node_end_byte(node),
            .start_point = c.ts_node_start_point(node),
            .end_point = c.ts_node_end_point(node),
        };
        if (indent == 0 or whole.end_byte > source.len) {
            try builder.append(whole);
            continue;
        }
        // One range per line. A line that starts inside the node starts after up to `indent` bytes of its leading
        // blanks; the line break stays at the end of its line, so the injected parser still sees line ends.
        var start = whole.start_byte;
        var point = whole.start_point;
        if (start == 0 or source[start - 1] == '\n') {
            const skip = leadingBlanks(source, start, whole.end_byte, indent);
            start += skip;
            point.column += skip;
        }
        var at = start;
        while (std.mem.indexOfScalarPos(u8, source[0..whole.end_byte], at, '\n')) |newline| {
            try builder.append(.{
                .start_byte = start,
                .end_byte = @intCast(newline + 1),
                .start_point = point,
                .end_point = .{ .row = point.row + 1, .column = 0 },
            });
            const line = newline + 1;
            const skip = leadingBlanks(source, @intCast(line), whole.end_byte, indent);
            start = @intCast(line + skip);
            point = .{ .row = point.row + 1, .column = skip };
            at = start;
        }
        try builder.append(.{ .start_byte = start, .end_byte = whole.end_byte, .start_point = point, .end_point = whole.end_point });
    }
}

/// The indentation of a heredoc's closing delimiter, which Elixir strips from every line of its content: the blanks
/// between the last line break of the content's last node and its end, when nothing else is there. 0 for content that
/// does not end on a line of its own, such as a one-line string.
fn closingIndent(source: []const u8, last: c.TSNode) u32 {
    const start = c.ts_node_start_byte(last);
    const end = c.ts_node_end_byte(last);
    if (end > source.len or end <= start) return 0;
    const newline = std.mem.lastIndexOfScalar(u8, source[start..end], '\n') orelse return 0;
    const tail = source[start + newline + 1 .. end];
    for (tail) |byte| {
        if (byte != ' ' and byte != '\t') return 0;
    }
    return @intCast(tail.len);
}

/// How many of the at most `limit` bytes from `start` (and before `end`) are spaces or tabs, counted from `start`.
fn leadingBlanks(source: []const u8, start: u32, end: u32, limit: u32) u32 {
    var count: u32 = 0;
    while (count < limit and start + count < end and (source[start + count] == ' ' or source[start + count] == '\t')) count += 1;
    return count;
}

/// Appends `span` to `spans` clipped to `ranges`, the ordered ranges of the layer it came from: whole when one range
/// holds it, as one part per range when it crosses the gaps between them, and not at all outside them. A layer's nodes
/// can span the bytes between its ranges (the indentation a doc string leaves out, the Markdown between two parts of
/// one HTML document), which are not the layer's text.
fn appendLayerSpan(alloc: std.mem.Allocator, spans: *std.ArrayListUnmanaged(Span), ranges: []const c.TSRange, span: Span) !void {
    var i = firstRangeEndingAfter(ranges, span.start_byte);
    while (i < ranges.len and ranges[i].start_byte < span.end_byte) : (i += 1) {
        var part = span;
        part.start_byte = @max(span.start_byte, ranges[i].start_byte);
        part.end_byte = @min(span.end_byte, ranges[i].end_byte);
        if (part.end_byte > part.start_byte) try spans.append(alloc, part);
    }
}

/// One injected language prepared for one highlight.
const InjectedLanguage = struct {
    name: []const u8,
    ts_language: *const c.TSLanguage,
    parser: *c.TSParser,
    query: *c.TSQuery,
    /// The result's capture id of each capture of `query`.
    remap: []u16,
    predicates: ?predicates_mod.PredicateTable,
    /// The language's own injection query and its predicates, which make each of its layers a host of the next depth.
    injection_query: ?*c.TSQuery,
    injection_predicates: ?predicates_mod.PredicateTable,
    /// Whether every pattern of `injection_query` injects this language itself (Rust's macro token trees), so a layer
    /// that may not inject its own language need not run the query.
    injects_only_itself: bool,
};

const InjectedLanguages = struct {
    items: std.ArrayListUnmanaged(InjectedLanguage) = .empty,

    fn append(self: *InjectedLanguages, alloc: std.mem.Allocator, language: InjectedLanguage) !void {
        try self.items.append(alloc, language);
    }

    fn find(self: *const InjectedLanguages, name: []const u8) ?*const InjectedLanguage {
        for (self.items.items) |*language| {
            if (std.mem.eql(u8, language.name, name)) return language;
        }
        return null;
    }

    fn deinit(self: *InjectedLanguages, alloc: std.mem.Allocator) void {
        for (self.items.items) |language| {
            c.ts_parser_delete(language.parser);
            alloc.free(language.remap);
        }
        self.items.deinit(alloc);
    }
};

/// Whether every pattern of an injection query injects `language`, named with `#set! injection.language`. A query
/// that takes a language from a capture, such as a fence's info string, can inject any language.
fn injectsOnly(query: *c.TSQuery, language: []const u8) bool {
    if (findCaptureId(query, "injection.language") != null) return false;
    const patterns = c.ts_query_pattern_count(query);
    for (0..patterns) |pattern| {
        const raw = getInjectionLanguagePredicate(query, @intCast(pattern)) orelse return false;
        var buf: [max_lang_label_len]u8 = undefined;
        const canonical = canonicalLangNameLower(raw, &buf) orelse return false;
        if (!std.mem.eql(u8, canonical, language)) return false;
    }
    return true;
}

/// Whether an injection query pattern sets the property `key` with `#set!`, such as `injection.combined`.
fn injectionFlag(query: *c.TSQuery, pattern_index: u32, key: []const u8) bool {
    var step_count: u32 = 0;
    const steps = c.ts_query_predicates_for_pattern(query, pattern_index, &step_count);
    var i: u32 = 0;
    while (i + 1 < step_count) : (i += 1) {
        if (steps[i].type != c.TSQueryPredicateStepTypeString or steps[i + 1].type != c.TSQueryPredicateStepTypeString) continue;
        var len: u32 = 0;
        const name = c.ts_query_string_value_for_id(query, steps[i].value_id, &len);
        if (!std.mem.eql(u8, name[0..len], "set!")) continue;
        var key_len: u32 = 0;
        const found = c.ts_query_string_value_for_id(query, steps[i + 1].value_id, &key_len);
        if (std.mem.eql(u8, found[0..key_len], key)) return true;
    }
    return false;
}

/// The capture ids an injection query reports regions with, or null when it has no `@injection.content`.
const InjectionCaptures = struct {
    content: u32,
    language: ?u32,

    fn of(query: *c.TSQuery) ?InjectionCaptures {
        const content = findCaptureId(query, "injection.content") orelse return null;
        return .{ .content = content, .language = findCaptureId(query, "injection.language") };
    }
};

/// A tree whose injection query a highlight runs: the document, or one injected layer.
const InjectionHost = struct {
    root: c.TSNode,
    query: *c.TSQuery,
    predicates: ?predicates_mod.PredicateTable,
    /// The host's language: a layer found in it with the same language is self-injected.
    language: []const u8,
    /// The language whose regions the host does not report, its own when it is self-injected (see
    /// `max_injection_depth`).
    skip_language: ?[]const u8 = null,
    /// The host layer's ranges in the highlight's layer ranges; `len` 0 for the document, which has no limits.
    first: u32 = 0,
    len: u32 = 0,
};

/// The injected layers of the previous highlight while a highlight decides which trees to carry forward. Every tree
/// it does not carry is deleted by `deinit`, on every return path.
///
/// A tree is carried forward unchanged or not at all. No tree is ever the old tree of a new parse: tree-sitter's
/// incremental reparse is not always equal to a cold parse, even on input without errors (the vendored
/// `markdown_inline` builds `(inline)` for `A *[\nmodat* editor` after an edit, where a cold parse finds emphasis),
/// so a layer an edit touched is parsed from nothing (#4509).
const PreviousLayers = struct {
    layers: std.ArrayListUnmanaged(InjectionLayer),
    allocator: ?std.mem.Allocator,
    /// One entry per layer: whether this highlight carries its tree forward.
    carried: []bool,

    fn take(injections: ?*InjectionLayers, scratch: std.mem.Allocator) PreviousLayers {
        const inj = injections orelse return .{ .layers = .empty, .allocator = null, .carried = &.{} };
        var previous: PreviousLayers = .{ .layers = inj.layers, .allocator = inj.allocator, .carried = &.{} };
        inj.layers = .empty;
        inj.allocator = null;
        inj.last = .{};
        if (previous.layers.items.len > 0) {
            previous.carried = scratch.alloc(bool, previous.layers.items.len) catch {
                // Without the bookkeeping no tree can be kept; they are deleted, and every layer parses cold.
                previous.deinitTrees();
                return previous;
            };
            @memset(previous.carried, false);
        }
        return previous;
    }

    fn deinitTrees(self: *PreviousLayers) void {
        for (self.layers.items) |layer| deleteInjectedTree(layer.tree);
        self.layers.clearRetainingCapacity();
    }

    fn deinit(self: *PreviousLayers, scratch: std.mem.Allocator) void {
        for (self.layers.items, 0..) |layer, i| {
            if (!self.carried[i]) deleteInjectedTree(layer.tree);
        }
        if (self.allocator) |allocator| self.layers.deinit(allocator);
        if (self.carried.len > 0) scratch.free(self.carried);
    }

    /// The tree that describes `ranges` of `language` exactly as a cold parse would, if the previous highlight left
    /// one: the same language, ranges equal to `ranges` after the edits moved them, no edit touched them, and no
    /// syntax error. The bytes inside the ranges are then the bytes it was parsed from, and the lexer reads nothing
    /// else, so its nodes are the cold parse's nodes, moved by `ts_tree_edit`. A tree with an error is never kept:
    /// error recovery counts the padding before the region's first token, so the recovery a cold parse picks depends
    /// on where the region starts in the file (a Lua chunk with an error under 21 or 22 lines of Vim script).
    fn keepable(self: *const PreviousLayers, language: *const c.TSLanguage, name: []const u8, ranges: []const c.TSRange) ?usize {
        const items = self.layers.items;
        const first = ranges[0];
        const last = ranges[ranges.len - 1];

        // The layers are in the order their first range starts, and edits keep that order.
        var low: usize = 0;
        var high: usize = items.len;
        while (low < high) {
            const mid = low + (high - low) / 2;
            if (items[mid].bounds.start_byte < first.start_byte) low = mid + 1 else high = mid;
        }
        var i = low;
        while (i < items.len and items[i].bounds.start_byte == first.start_byte) : (i += 1) {
            const layer = items[i];
            if (self.carried[i] or layer.edited) continue;
            // A grammar loaded again under the same name is a different language; its old trees cannot be kept.
            if (c.ts_tree_language(layer.tree) != language or !std.mem.eql(u8, layer.language, name)) continue;
            if (layer.range_count != ranges.len or layer.bounds.end_byte != last.end_byte) continue;
            if (!sameRanges(layer, ranges)) continue;
            if (c.ts_node_has_error(c.ts_tree_root_node(layer.tree))) continue;
            return i;
        }
        return null;
    }

    fn sameRanges(layer: InjectionLayer, ranges: []const c.TSRange) bool {
        if (ranges.len == 1) return sameRange(layer.bounds, ranges[0]);
        var count: u32 = 0;
        const own = c.ts_tree_included_ranges(layer.tree, &count);
        defer ts_current_free(own);
        if (count != ranges.len) return false;
        for (own[0..count], ranges) |a, b| {
            if (!sameRange(a, b)) return false;
        }
        return true;
    }
};

/// Tree-sitter highlighter. Owns a parser, optional tree, and query.
/// Grammar languages are registered at init time (compiled-in) or
/// loaded dynamically via `loadGrammar`.
pub const Highlighter = struct {
    parser: *c.TSParser,
    tree: ?*c.TSTree = null,
    query: ?*c.TSQuery = null,
    injection_query: ?*c.TSQuery = null,
    fold_query: ?*c.TSQuery = null,
    indent_query: ?*c.TSQuery = null,
    /// Active text-object queries, copied so cache rehashing cannot invalidate them. The cache owns them.
    textobjects: ?TextobjectQueries = null,
    tags_query: ?*c.TSQuery = null,
    // Indent, textobject and tags queries serve requests, not the parse that paints a buffer, so a language compiles
    // them on the first request that needs them. Each is attempted once per language selection.
    indent_attempted: bool = false,
    textobjects_attempted: bool = false,
    tags_attempted: bool = false,
    current_language: ?*const c.TSLanguage = null,
    current_language_name: ?[]const u8 = null,
    current_source: ?[]const u8 = null,
    languages: std.StringHashMapUnmanaged(*const c.TSLanguage),
    /// Names of dynamically loaded grammars. `languages` borrows these as keys, so they live as long as the map.
    dynamic_language_names: std.ArrayListUnmanaged([]u8) = .empty,
    query_cache: std.StringHashMapUnmanaged(*c.TSQuery),
    predicate_cache: std.StringHashMapUnmanaged(predicates_mod.PredicateTable),
    injection_query_cache: std.StringHashMapUnmanaged(*c.TSQuery),
    /// Predicates of each cached injection query, such as the `#any-of?` that limits Elixir's heex injection to `~H`.
    injection_predicate_cache: std.StringHashMapUnmanaged(predicates_mod.PredicateTable) = .empty,
    fold_query_cache: std.StringHashMapUnmanaged(*c.TSQuery),
    indent_query_cache: std.StringHashMapUnmanaged(*c.TSQuery),
    textobject_query_cache: std.StringHashMapUnmanaged(TextobjectQueries),
    tags_query_cache: std.StringHashMapUnmanaged(*c.TSQuery),
    /// Active predicate table, copied so cache rehashing cannot invalidate it.
    current_predicates: ?predicates_mod.PredicateTable = null,
    /// Predicate table of the active injection query, copied for the same reason.
    current_injection_predicates: ?predicates_mod.PredicateTable = null,
    /// Capture id for @conceal in the active highlight query, if present.
    current_conceal_capture_id: ?u32 = null,
    /// Last highlight result sizes, used to pre-size hot-path result buffers.
    last_highlight_span_count: usize = 0,
    last_highlight_conceal_count: usize = 0,
    allocator: std.mem.Allocator,

    /// Query-cursor work since the last `resetWork`; zero-sized unless the benchmark compiles counters in.
    work: if (work_counters_enabled) Work else void = if (work_counters_enabled) .{} else {},

    /// The deadline of the unit of work in progress. Parses and queries that scale with the document stop when it
    /// passes and fail with `error.BudgetExceeded`; the request queries return a short result instead (see
    /// `Budget.exceeded`).
    budget: Budget = .{},
    /// The nested-layer limit of every highlight: `max_nested_layers`, smaller in tests.
    nested_layer_limit: usize = max_nested_layers,
    /// The options of the query cursor last started with a budget. A cursor keeps a pointer to its options while it
    /// runs, so they live here, beside the budget they point to, rather than on a stack frame.
    query_options: c.TSQueryCursorOptions = .{ .payload = null, .progress_callback = null },

    /// Starts `query` on `node`. With a budget the cursor calls back to it, and stops when it passes; without one it is
    /// started exactly as before budgets existed. After the match loop, `queryStopped` tells a stopped cursor from a
    /// finished one, which `ts_query_cursor_next_match` cannot.
    fn execQuery(self: *Highlighter, stage: Budget.Stage, cursor: *c.TSQueryCursor, query: *const c.TSQuery, node: c.TSNode) void {
        if (!self.budget.active()) return c.ts_query_cursor_exec(cursor, query, node);
        self.budget.stage = stage;
        self.query_options = .{ .payload = &self.budget, .progress_callback = Budget.queryProgress };
        c.ts_query_cursor_exec_with_options(cursor, query, node, &self.query_options);
    }

    /// Fails when the budget stopped the query whose matches were just read, so its short result is never used.
    fn queryStopped(self: *const Highlighter) error{BudgetExceeded}!void {
        if (self.budget.exceeded) return error.BudgetExceeded;
    }

    /// Parses `source` with `parser`, reusing `old_tree` when given. With a budget the parse stops when it passes.
    /// A stopped parse is left in the parser to be resumed, and the next parse with that parser would resume it on
    /// another document, so it is reset here. Resetting touches only the parser: trees are reference counted, and no
    /// buffer's tree is changed.
    fn parseSource(self: *Highlighter, stage: Budget.Stage, parser: *c.TSParser, old_tree: ?*const c.TSTree, source: []const u8) error{ ParseFailed, BudgetExceeded }!*c.TSTree {
        if (!self.budget.active()) {
            return c.ts_parser_parse_string(parser, old_tree, source.ptr, @intCast(source.len)) orelse error.ParseFailed;
        }
        self.budget.stage = stage;
        var input = StringInput{ .source = source };
        const tree = c.ts_parser_parse_with_options(
            parser,
            old_tree,
            .{ .payload = &input, .read = StringInput.read, .encoding = c.TSInputEncodingUTF8, .decode = null },
            .{ .payload = &self.budget, .progress_callback = Budget.parseProgress },
        );
        if (tree) |parsed| return parsed;
        c.ts_parser_reset(parser);
        return if (self.budget.exceeded) error.BudgetExceeded else error.ParseFailed;
    }

    /// Clears the work counters. Does nothing unless counters are compiled in.
    pub fn resetWork(self: *Highlighter) void {
        if (comptime work_counters_enabled) self.work = .{};
    }

    inline fn countCursor(self: *Highlighter, comptime query: WorkQuery) void {
        if (comptime work_counters_enabled) self.work.queries.getPtr(query).cursors += 1;
    }

    inline fn countMatch(self: *Highlighter, comptime query: WorkQuery, match: *const c.TSQueryMatch) void {
        if (comptime work_counters_enabled) {
            const entry = self.work.queries.getPtr(query);
            entry.matches += 1;
            entry.captures += match.capture_count;
        }
    }

    /// Register compiled-in grammars; compile queries on first use.
    pub fn init(allocator: std.mem.Allocator) !Highlighter {
        const parser = c.ts_parser_new() orelse return error.ParserCreateFailed;

        var hl = Highlighter{
            .parser = parser,
            .languages = .empty,
            .query_cache = .empty,
            .predicate_cache = .empty,
            .injection_query_cache = .empty,
            .fold_query_cache = .empty,
            .indent_query_cache = .empty,
            .textobject_query_cache = .empty,
            .tags_query_cache = .empty,
            .allocator = allocator,
        };

        // Register all compiled-in grammars (instant).
        inline for (builtin_grammars) |entry| {
            if (entry.func()) |lang| {
                hl.languages.put(allocator, entry.name, lang) catch {};
            }
        }

        return hl;
    }

    /// Free all resources.
    pub fn deinit(self: *Highlighter) void {
        // Free all cached queries
        var qit = self.query_cache.iterator();
        while (qit.next()) |entry| {
            c.ts_query_delete(entry.value_ptr.*);
        }
        self.query_cache.deinit(self.allocator);

        // Free all cached predicate tables
        var pit = self.predicate_cache.iterator();
        while (pit.next()) |entry| {
            entry.value_ptr.deinit();
        }
        self.predicate_cache.deinit(self.allocator);

        // Free all cached injection queries
        var iqit = self.injection_query_cache.iterator();
        while (iqit.next()) |entry| {
            c.ts_query_delete(entry.value_ptr.*);
        }
        self.injection_query_cache.deinit(self.allocator);

        var ipit = self.injection_predicate_cache.iterator();
        while (ipit.next()) |entry| {
            entry.value_ptr.deinit();
        }
        self.injection_predicate_cache.deinit(self.allocator);

        // Free all cached fold queries
        var fqit = self.fold_query_cache.iterator();
        while (fqit.next()) |entry| {
            c.ts_query_delete(entry.value_ptr.*);
        }
        self.fold_query_cache.deinit(self.allocator);

        // Free all cached indent queries
        var idit = self.indent_query_cache.iterator();
        while (idit.next()) |entry| {
            c.ts_query_delete(entry.value_ptr.*);
        }
        self.indent_query_cache.deinit(self.allocator);

        // Free all cached textobject queries
        var toit = self.textobject_query_cache.iterator();
        while (toit.next()) |entry| {
            entry.value_ptr.deinit();
        }
        self.textobject_query_cache.deinit(self.allocator);

        // Free all cached tags queries
        var tait = self.tags_query_cache.iterator();
        while (tait.next()) |entry| {
            c.ts_query_delete(entry.value_ptr.*);
        }
        self.tags_query_cache.deinit(self.allocator);

        if (self.tree) |t| c.ts_tree_delete(t);
        c.ts_parser_delete(self.parser);
        self.languages.deinit(self.allocator);
        for (self.dynamic_language_names.items) |owned| self.allocator.free(owned);
        self.dynamic_language_names.deinit(self.allocator);
    }

    /// Set the active language by name. Returns false if unavailable or rejected.
    /// Restores cached highlight and injection queries for this language.
    pub fn setLanguage(self: *Highlighter, name: []const u8) bool {
        const registered = self.languages.getEntry(name) orelse return false;
        const lang = registered.value_ptr.*;
        if (!c.ts_parser_set_language(self.parser, lang)) {
            // Tree-sitter clears its previous language before validating the candidate.
            _ = c.ts_parser_set_language(self.parser, self.current_language);
            return false;
        }
        self.current_language = lang;
        // Keep the registry's own key: the caller's slice may be a frame or buffer string that is freed later,
        // and this name becomes the key of the per-language query caches.
        self.current_language_name = registered.key_ptr.*;
        // Invalidate existing tree since language changed
        if (self.tree) |t| {
            c.ts_tree_delete(t);
            self.tree = null;
        }
        // Restore cached queries, or compile this language's color queries on first use.
        {
            self.cacheColorQueries(registered.key_ptr.*, lang);
            self.query = self.query_cache.get(name);
            self.current_predicates = self.predicate_cache.get(name);
            self.current_conceal_capture_id = findCaptureId(self.query, "conceal");
            self.injection_query = self.injection_query_cache.get(name);
            self.current_injection_predicates = self.injection_predicate_cache.get(name);
            self.fold_query = self.fold_query_cache.get(name);

            // Request-only queries: restored when this program compiled them before, otherwise compiled on first use.
            self.indent_query = self.indent_query_cache.get(name);
            self.textobjects = self.textobject_query_cache.get(name);
            self.tags_query = self.tags_query_cache.get(name);
            self.indent_attempted = false;
            self.textobjects_attempted = false;
            self.tags_attempted = false;
        }
        return true;
    }

    /// Compiles a registered language's color queries, without taking the language.
    ///
    /// A parser program pays this compile the first time any buffer of the language reaches it. The BEAM sends
    /// `prepare_language` to the programs a language's buffers have not reached yet, so the compile runs while they
    /// are idle instead of in front of a buffer's first parse. The current language, its queries and its tree are left
    /// as they are. Returns false for a language this program does not have.
    pub fn prepareLanguage(self: *Highlighter, name: []const u8) bool {
        const registered = self.languages.getEntry(name) orelse return false;
        self.cacheColorQueries(registered.key_ptr.*, registered.value_ptr.*);
        return true;
    }

    /// Compiles into the caches whichever of a builtin language's highlight, injection and fold queries are not there.
    /// Those three run on every parse that paints a buffer. `name` must outlive the caches, as a registry key does.
    fn cacheColorQueries(self: *Highlighter, name: []const u8, lang: *const c.TSLanguage) void {
        inline for (builtin_grammars) |entry| {
            if (std.mem.eql(u8, entry.name, name)) {
                if (self.query_cache.get(entry.name) == null) {
                    if (entry.query) |query_source| {
                        var err_off: u32 = 0;
                        var err_type: c.TSQueryError = c.TSQueryErrorNone;
                        if (c.ts_query_new(lang, query_source.ptr, @intCast(query_source.len), &err_off, &err_type)) |compiled| {
                            self.query_cache.put(self.allocator, entry.name, compiled) catch {};
                            if (self.predicate_cache.get(entry.name) == null) {
                                const table = predicates_mod.PredicateTable.init(compiled, self.allocator);
                                self.predicate_cache.put(self.allocator, entry.name, table) catch {};
                            }
                        }
                    }
                }
                if (self.injection_query_cache.get(entry.name) == null) {
                    if (entry.injection_query) |inj_source| {
                        var err_off: u32 = 0;
                        var err_type: c.TSQueryError = c.TSQueryErrorNone;
                        if (c.ts_query_new(lang, inj_source.ptr, @intCast(inj_source.len), &err_off, &err_type)) |compiled| {
                            self.injection_query_cache.put(self.allocator, entry.name, compiled) catch {};
                            self.cacheInjectionPredicates(entry.name, compiled);
                        }
                    }
                }
                if (self.fold_query_cache.get(entry.name) == null) {
                    if (entry.fold_query) |fold_source| {
                        var err_off: u32 = 0;
                        var err_type: c.TSQueryError = c.TSQueryErrorNone;
                        if (c.ts_query_new(lang, fold_source.ptr, @intCast(fold_source.len), &err_off, &err_type)) |compiled| {
                            self.fold_query_cache.put(self.allocator, entry.name, compiled) catch {};
                        }
                    }
                }
            }
        }
    }

    /// Compiles the current builtin language's indent query on its first use.
    fn ensureIndentQuery(self: *Highlighter) void {
        if (self.indent_query != null or self.indent_attempted) return;
        self.indent_attempted = true;
        const name = self.current_language_name orelse return;
        const lang = self.current_language orelse return;
        if (self.indent_query_cache.get(name)) |cached| {
            self.indent_query = cached;
            return;
        }
        inline for (builtin_grammars) |entry| {
            if (std.mem.eql(u8, entry.name, name)) {
                if (entry.indent_query) |indent_source| {
                    var err_off: u32 = 0;
                    var err_type: c.TSQueryError = c.TSQueryErrorNone;
                    if (c.ts_query_new(lang, indent_source.ptr, @intCast(indent_source.len), &err_off, &err_type)) |compiled| {
                        self.indent_query = compiled;
                        self.indent_query_cache.put(self.allocator, entry.name, compiled) catch {};
                    }
                }
            }
        }
    }

    /// Compiles the current builtin language's textobject queries on their first use.
    pub fn ensureTextobjects(self: *Highlighter) void {
        if (self.textobjects != null or self.textobjects_attempted) return;
        self.textobjects_attempted = true;
        const name = self.current_language_name orelse return;
        const lang = self.current_language orelse return;
        if (self.textobject_query_cache.get(name)) |cached| {
            self.textobjects = cached;
            return;
        }
        inline for (builtin_grammars) |entry| {
            if (std.mem.eql(u8, entry.name, name)) {
                if (entry.textobject_query) |textobj_source| {
                    if (TextobjectQueries.compile(lang, textobj_source, self.allocator)) |compiled| {
                        self.installTextobjectQueries(entry.name, compiled) catch |err| {
                            std.log.warn("Textobject queries for {s} not installed: {s}", .{ entry.name, @errorName(err) });
                        };
                    } else |err| {
                        std.log.warn("Textobject queries for {s} not compiled: {s}", .{ entry.name, @errorName(err) });
                    }
                }
            }
        }
    }

    /// Compiles the current builtin language's tags query on its first use.
    fn ensureTagsQuery(self: *Highlighter) void {
        if (self.tags_query != null or self.tags_attempted) return;
        self.tags_attempted = true;
        const name = self.current_language_name orelse return;
        const lang = self.current_language orelse return;
        if (self.tags_query_cache.get(name)) |cached| {
            self.tags_query = cached;
            return;
        }
        inline for (builtin_grammars) |entry| {
            if (std.mem.eql(u8, entry.name, name)) {
                if (entry.tags_query) |tags_source| {
                    var err_off: u32 = 0;
                    var err_type: c.TSQueryError = c.TSQueryErrorNone;
                    if (c.ts_query_new(lang, tags_source.ptr, @intCast(tags_source.len), &err_off, &err_type)) |compiled| {
                        self.tags_query = compiled;
                        self.tags_query_cache.put(self.allocator, entry.name, compiled) catch {};
                    }
                }
            }
        }
    }

    /// Compile a highlight query (.scm source) for the current language.
    /// Caches the compiled query so subsequent `setLanguage` calls restore it.
    pub fn setHighlightQuery(self: *Highlighter, source: []const u8) !void {
        const lang = self.current_language orelse return error.NoLanguageSet;
        const name = self.current_language_name orelse return error.NoLanguageSet;

        // If we already have a cached query for this language, skip recompilation
        if (self.query_cache.get(name)) |cached| {
            self.query = cached;
            return;
        }

        var error_offset: u32 = 0;
        var error_type: c.TSQueryError = c.TSQueryErrorNone;

        const new_query = c.ts_query_new(
            lang,
            source.ptr,
            @intCast(source.len),
            &error_offset,
            &error_type,
        ) orelse {
            std.log.warn("Query compile error at offset {d}, type {d}", .{
                error_offset, error_type,
            });
            return error.QueryCompileFailed;
        };

        self.query = new_query;
        self.query_cache.put(self.allocator, name, new_query) catch {};
    }

    /// Compile an injection query (.scm source) for the current language.
    /// Caches the compiled query so subsequent `setLanguage` calls restore it.
    pub fn setInjectionQuery(self: *Highlighter, source: []const u8) !void {
        const lang = self.current_language orelse return error.NoLanguageSet;
        const name = self.current_language_name orelse return error.NoLanguageSet;

        // If we already have a cached injection query, skip recompilation
        if (self.injection_query_cache.get(name)) |cached| {
            self.injection_query = cached;
            return;
        }

        var error_offset: u32 = 0;
        var error_type: c.TSQueryError = c.TSQueryErrorNone;

        const new_query = c.ts_query_new(
            lang,
            source.ptr,
            @intCast(source.len),
            &error_offset,
            &error_type,
        ) orelse {
            std.log.warn("Injection query compile error at offset {d}, type {d}", .{
                error_offset, error_type,
            });
            return error.QueryCompileFailed;
        };

        self.injection_query = new_query;
        self.injection_query_cache.put(self.allocator, name, new_query) catch {};
        self.cacheInjectionPredicates(name, new_query);
        self.current_injection_predicates = self.injection_predicate_cache.get(name);
    }

    /// Builds the predicate table of an injection query so its matches are filtered like highlight matches.
    /// `#set!` directives such as `injection.language` are not filters; `getInjectionLanguagePredicate` reads them.
    fn cacheInjectionPredicates(self: *Highlighter, name: []const u8, query: *c.TSQuery) void {
        var table = predicates_mod.PredicateTable.init(query, self.allocator);
        const replaced = self.injection_predicate_cache.fetchPut(self.allocator, name, table) catch {
            table.deinit();
            return;
        };
        if (replaced) |entry| {
            var old = entry.value;
            old.deinit();
        }
    }

    /// Whether an injection query match passes the query's predicates.
    fn injectionMatchAccepted(self: *const Highlighter, match: c.TSQueryMatch, source: []const u8) bool {
        const preds = self.current_injection_predicates orelse return true;
        return preds.evaluate(match, source);
    }

    /// Compile a fold query (.scm source) for the current language.
    /// Caches the compiled query so subsequent `setLanguage` calls restore it.
    pub fn setFoldQuery(self: *Highlighter, source: []const u8) !void {
        const lang = self.current_language orelse return error.NoLanguageSet;
        const name = self.current_language_name orelse return error.NoLanguageSet;

        if (self.fold_query_cache.get(name)) |cached| {
            self.fold_query = cached;
            return;
        }

        var error_offset: u32 = 0;
        var error_type: c.TSQueryError = c.TSQueryErrorNone;

        const new_query = c.ts_query_new(
            lang,
            source.ptr,
            @intCast(source.len),
            &error_offset,
            &error_type,
        ) orelse {
            std.log.warn("Fold query compile error at offset {d}, type {d}", .{
                error_offset, error_type,
            });
            return error.QueryCompileFailed;
        };

        self.fold_query = new_query;
        self.fold_query_cache.put(self.allocator, name, new_query) catch {};
    }

    /// A single fold range: start_line .. end_line (0-indexed).
    pub const FoldRange = protocol.FoldRange;

    /// Run the fold query against the current tree and return fold ranges.
    /// Returns null if no fold query is set or no tree exists.
    /// Caller owns the returned slice and must free it.
    pub fn runFoldQuery(self: *Highlighter, alloc: std.mem.Allocator) !?[]FoldRange {
        const fq = self.fold_query orelse return null;
        const tree = self.tree orelse return null;

        const root = c.ts_tree_root_node(tree);
        const cursor = c.ts_query_cursor_new() orelse return error.CursorCreateFailed;
        defer c.ts_query_cursor_delete(cursor);
        self.execQuery(.folds, cursor, fq, root);
        self.countCursor(.folds);

        var ranges: std.ArrayListUnmanaged(FoldRange) = .empty;
        errdefer ranges.deinit(alloc);

        var match: c.TSQueryMatch = undefined;
        while (c.ts_query_cursor_next_match(cursor, &match)) {
            self.countMatch(.folds, &match);
            const captures = if (match.captures == null) continue else match.captures[0..@intCast(match.capture_count)];
            for (captures) |cap| {
                const node = cap.node;
                const start_line: u32 = @intCast(c.ts_node_start_point(node).row);
                const end_line: u32 = @intCast(c.ts_node_end_point(node).row);
                // Only include folds spanning multiple lines.
                if (end_line > start_line) {
                    try ranges.append(alloc, .{
                        .start_line = start_line,
                        .end_line = end_line,
                    });
                }
            }
        }
        try self.queryStopped();

        if (ranges.items.len == 0) {
            ranges.deinit(alloc);
            return null;
        }

        return try ranges.toOwnedSlice(alloc);
    }

    /// Compile an indent query (.scm source) for the current language.
    pub fn setIndentQuery(self: *Highlighter, source: []const u8) !void {
        const lang = self.current_language orelse return error.NoLanguageSet;
        const name = self.current_language_name orelse return error.NoLanguageSet;

        if (self.indent_query_cache.get(name)) |cached| {
            self.indent_query = cached;
            return;
        }

        var error_offset: u32 = 0;
        var error_type: c.TSQueryError = c.TSQueryErrorNone;

        const new_query = c.ts_query_new(
            lang,
            source.ptr,
            @intCast(source.len),
            &error_offset,
            &error_type,
        ) orelse {
            std.log.warn("Indent query compile error at offset {d}, type {d}", .{
                error_offset, error_type,
            });
            return error.QueryCompileFailed;
        };

        self.indent_query = new_query;
        self.indent_query_cache.put(self.allocator, name, new_query) catch {};
    }

    /// Compute the indent level for a given line using the indent query.
    /// Returns the indent delta: positive means indent, negative means outdent.
    /// The BEAM side multiplies this by tab_size to get whitespace columns.
    ///
    /// Algorithm (simplified Helix approach):
    /// 1. Find the deepest node at the start of the given line
    /// 2. Walk up ancestors, checking which ones match @indent or @outdent captures
    /// 3. Net indent = count of @indent ancestors - count of @outdent on this line
    pub fn computeIndent(self: *Highlighter, line: u32) i32 {
        self.ensureIndentQuery();
        const iq = self.indent_query orelse return 0;
        const tree = self.tree orelse return 0;
        const root = c.ts_tree_root_node(tree);

        // Find capture IDs for @indent and @outdent
        const pattern_count = c.ts_query_capture_count(iq);
        var indent_id: ?u32 = null;
        var outdent_id: ?u32 = null;

        for (0..pattern_count) |i| {
            var name_len: u32 = 0;
            const name_ptr = c.ts_query_capture_name_for_id(iq, @intCast(i), &name_len);
            if (name_ptr == null) continue;
            const cap_name = name_ptr[0..name_len];
            if (std.mem.eql(u8, cap_name, "indent")) indent_id = @intCast(i);
            if (std.mem.eql(u8, cap_name, "outdent")) outdent_id = @intCast(i);
        }

        if (indent_id == null and outdent_id == null) return 0;

        // Run the query, scoped to the area around this line
        const cursor = c.ts_query_cursor_new() orelse return 0;
        defer c.ts_query_cursor_delete(cursor);

        // Set range to a few lines before and after for context
        const context_start = if (line > 0) line - 1 else 0;
        _ = c.ts_query_cursor_set_point_range(
            cursor,
            .{ .row = context_start, .column = 0 },
            .{ .row = line +| 1, .column = 0 },
        );
        self.execQuery(.indent, cursor, iq, root);

        var indent_count: i32 = 0;
        var match: c.TSQueryMatch = undefined;

        while (c.ts_query_cursor_next_match(cursor, &match)) {
            const captures = if (match.captures == null) continue else match.captures[0..@intCast(match.capture_count)];
            for (captures) |cap| {
                const node = cap.node;
                const node_start = c.ts_node_start_point(node).row;
                const node_end = c.ts_node_end_point(node).row;

                if (indent_id) |iid| {
                    if (cap.index == iid) {
                        // If the indent node starts before our line and ends
                        // at or after our line, we're inside it: indent.
                        if (node_start < line and node_end >= line) {
                            indent_count += 1;
                        }
                    }
                }
                if (outdent_id) |oid| {
                    if (cap.index == oid) {
                        // If the outdent node starts on our line, dedent.
                        if (node_start == line) {
                            indent_count -= 1;
                        }
                    }
                }
            }
        }

        return indent_count;
    }

    /// Compile and cache a user-provided textobject query for the current language.
    ///
    /// The query goes through the same compilation as a shipped query: its predicates are evaluated and positions run from a derived query without the captures positions do not read.
    pub fn setTextobjectQuery(self: *Highlighter, source: []const u8) !void {
        const lang = self.current_language orelse return error.NoLanguageSet;
        const name = self.current_language_name orelse return error.NoLanguageSet;

        if (self.textobject_query_cache.get(name)) |cached| {
            self.textobjects = cached;
            return;
        }

        try self.installTextobjectQueries(name, try TextobjectQueries.compile(lang, source, self.allocator));
    }

    /// Cache `queries` under `name` and make them active. Frees them and clears the active queries if caching fails.
    fn installTextobjectQueries(self: *Highlighter, name: []const u8, queries: TextobjectQueries) error{OutOfMemory}!void {
        var owned = queries;
        self.textobject_query_cache.put(self.allocator, name, owned) catch |err| {
            owned.deinit();
            self.textobjects = null;
            return err;
        };
        self.textobjects = owned;
    }

    /// Compile and cache a user-provided tags query for the current language.
    pub fn setTagsQuery(self: *Highlighter, source: []const u8) !void {
        const lang = self.current_language orelse return error.NoLanguageSet;
        const name = self.current_language_name orelse return error.NoLanguageSet;

        var error_offset: u32 = 0;
        var error_type: c.TSQueryError = c.TSQueryErrorNone;

        const new_query = c.ts_query_new(
            lang,
            source.ptr,
            @intCast(source.len),
            &error_offset,
            &error_type,
        ) orelse {
            std.log.warn("Tags query compile error at offset {d}, type {d}", .{
                error_offset, error_type,
            });
            return error.QueryCompileFailed;
        };

        if (self.tags_query_cache.fetchRemove(name)) |old_entry| {
            c.ts_query_delete(old_entry.value);
        }

        self.tags_query = new_query;
        self.tags_query_cache.put(self.allocator, name, new_query) catch {};
    }

    fn symbolKindForCapture(capture_name: []const u8) ?u8 {
        if (!std.mem.startsWith(u8, capture_name, "definition.")) return null;
        const suffix = capture_name["definition.".len..];
        if (std.mem.eql(u8, suffix, "function")) return protocol.SYMBOL_FUNCTION;
        if (std.mem.eql(u8, suffix, "module")) return protocol.SYMBOL_MODULE;
        if (std.mem.eql(u8, suffix, "class")) return protocol.SYMBOL_MODULE;
        if (std.mem.eql(u8, suffix, "method")) return protocol.SYMBOL_METHOD;
        if (std.mem.eql(u8, suffix, "interface")) return protocol.SYMBOL_INTERFACE;
        if (std.mem.eql(u8, suffix, "protocol")) return protocol.SYMBOL_INTERFACE;
        if (std.mem.eql(u8, suffix, "test")) return protocol.SYMBOL_TEST;
        if (std.mem.eql(u8, suffix, "macro")) return protocol.SYMBOL_FUNCTION;
        return null;
    }

    fn findCaptureNode(captures: []const c.TSQueryCapture, capture_id: u32) ?c.TSNode {
        for (captures) |cap| {
            if (cap.index == capture_id) return cap.node;
        }
        return null;
    }

    /// Alias for the shared DocumentSymbol type.
    pub const DocumentSymbol = protocol.DocumentSymbol;

    /// Collect document symbols from @definition.* captures in the current tags query.
    ///
    /// Each symbol is paired with the @name capture from the same query match. Only
    /// definition captures are emitted; reference captures are ignored.
    pub fn collectSymbols(self: *Highlighter, allocator: std.mem.Allocator) []DocumentSymbol {
        self.ensureTagsQuery();
        const tq = self.tags_query orelse return &.{};
        const tree = self.tree orelse return &.{};
        const source = self.current_source orelse return &.{};
        const root = c.ts_tree_root_node(tree);
        var predicate_table = predicates_mod.PredicateTable.init(tq, allocator);
        defer predicate_table.deinit();

        const cap_count = c.ts_query_capture_count(tq);
        var name_capture_id: ?u32 = null;
        var cap_to_kind: [128]?u8 = @splat(null);
        var has_definition = false;

        for (0..@min(cap_count, 128)) |i| {
            var name_len: u32 = 0;
            const name_ptr = c.ts_query_capture_name_for_id(tq, @intCast(i), &name_len);
            if (name_ptr == null) continue;
            const cap_name = name_ptr[0..name_len];

            if (std.mem.eql(u8, cap_name, "name")) {
                name_capture_id = @intCast(i);
            } else if (symbolKindForCapture(cap_name)) |kind| {
                cap_to_kind[i] = kind;
                has_definition = true;
            }
        }

        if (name_capture_id == null or !has_definition) return &.{};

        const cursor = c.ts_query_cursor_new() orelse return &.{};
        defer c.ts_query_cursor_delete(cursor);
        self.execQuery(.symbols, cursor, tq, root);
        self.countCursor(.symbols);

        var symbols: std.ArrayListUnmanaged(DocumentSymbol) = .empty;

        var match: c.TSQueryMatch = undefined;
        while (c.ts_query_cursor_next_match(cursor, &match)) {
            self.countMatch(.symbols, &match);
            if (!predicate_table.evaluate(match, source)) continue;
            const captures = if (match.captures == null) continue else match.captures[0..@intCast(match.capture_count)];
            const name_node = findCaptureNode(captures, name_capture_id.?) orelse continue;
            const name_start = c.ts_node_start_byte(name_node);
            const name_end = c.ts_node_end_byte(name_node);
            if (name_end <= name_start or name_end > source.len) continue;
            const symbol_name = source[name_start..name_end];

            for (captures) |cap| {
                if (cap.index >= 128) continue;
                const kind = cap_to_kind[cap.index] orelse continue;
                const start = c.ts_node_start_point(cap.node);
                const end = c.ts_node_end_point(cap.node);
                symbols.append(allocator, .{
                    .kind = kind,
                    .name = symbol_name,
                    .start_row = start.row,
                    .start_col = start.column,
                    .end_row = end.row,
                    .end_col = end.column,
                }) catch continue;
            }
        }

        const items = symbols.items;
        std.mem.sortUnstable(DocumentSymbol, items, {}, struct {
            fn lessThan(_: void, a: DocumentSymbol, b: DocumentSymbol) bool {
                if (a.start_row != b.start_row) return a.start_row < b.start_row;
                if (a.start_col != b.start_col) return a.start_col < b.start_col;
                return std.mem.lessThan(u8, a.name, b.name);
            }
        }.lessThan);

        return symbols.toOwnedSlice(allocator) catch &.{};
    }

    /// Alias for the shared TextobjectResult type.
    pub const TextobjectResult = protocol.TextobjectResult;

    /// Find the smallest text object matching `capture_name` (e.g., "function.inside",
    /// "class.around") that contains the cursor position (row, col).
    ///
    /// Returns null if no matching capture spans the cursor position.
    pub fn findTextobject(self: *Highlighter, row: u32, col: u32, capture_name: []const u8) ?TextobjectResult {
        self.ensureTextobjects();
        const queries = self.textobjects orelse return null;
        const tq = queries.selection;
        const tree = self.tree orelse return null;
        const source = self.current_source orelse return null;
        const root = c.ts_tree_root_node(tree);

        // Find the capture ID matching the requested name.
        const cap_count = c.ts_query_capture_count(tq);
        var target_id: ?u32 = null;

        for (0..cap_count) |i| {
            var name_len: u32 = 0;
            const name_ptr = c.ts_query_capture_name_for_id(tq, @intCast(i), &name_len);
            if (name_ptr == null) continue;
            const cap_name = name_ptr[0..name_len];
            if (std.mem.eql(u8, cap_name, capture_name)) {
                target_id = @intCast(i);
                break;
            }
        }

        const tid = target_id orelse return null;

        const cursor = c.ts_query_cursor_new() orelse return null;
        defer c.ts_query_cursor_delete(cursor);
        self.execQuery(.textobjects, cursor, tq, root);

        // Find the smallest (innermost) capture that contains the cursor.
        var best: ?TextobjectResult = null;
        var best_size: u64 = std.math.maxInt(u64);

        var match: c.TSQueryMatch = undefined;
        while (c.ts_query_cursor_next_match(cursor, &match)) {
            if (!queries.predicates.evaluate(match, source)) continue;
            const captures = if (match.captures == null) continue else match.captures[0..@intCast(match.capture_count)];
            for (captures) |cap| {
                if (cap.index != tid) continue;

                const node = cap.node;
                const start = c.ts_node_start_point(node);
                const end = c.ts_node_end_point(node);

                // Check if cursor is within this node
                const cursor_after_start = (row > start.row) or (row == start.row and col >= start.column);
                const cursor_before_end = (row < end.row) or (row == end.row and col <= end.column);

                if (cursor_after_start and cursor_before_end) {
                    const start_byte = c.ts_node_start_byte(node);
                    const end_byte = c.ts_node_end_byte(node);
                    const size: u64 = end_byte - start_byte;

                    if (size < best_size) {
                        best = .{
                            .start_row = start.row,
                            .start_col = start.column,
                            .end_row = end.row,
                            .end_col = end.column,
                        };
                        best_size = size;
                    }
                }
            }
        }

        return best;
    }

    /// Alias for the shared MatchItemResult type.
    pub const MatchItemResult = protocol.MatchItemResult;

    /// Find the tree-sitter item that structurally matches the delimiter, keyword, quote, or tag at the cursor.
    pub fn findMatchingItem(self: *Highlighter, row: u32, col: u32) ?MatchItemResult {
        const tree = self.tree orelse return null;
        const source = self.current_source orelse return null;
        const root = c.ts_tree_root_node(tree);
        const node = nodeAtPoint(root, row, col);
        if (isNullNode(node)) return null;
        if (hasCommentAncestor(node)) return null;

        if (matchStringBoundary(node, source, row, col)) |matched| return matched;
        if (matchHtmlTag(node)) |matched| return resultForNodeStart(matched);

        if (!hasStringAncestorBeforeInterpolation(node)) {
            if (matchBracketToken(node, source)) |matched| return resultForNodeStart(matched);
            if (matchKeywordToken(node, source, self.current_language_name)) |matched| return resultForNodeStart(matched);
        }

        return null;
    }

    /// Alias for the shared StructuralNavResult type.
    pub const StructuralNavResult = protocol.StructuralNavResult;

    /// Navigate from the deepest named node at `row, col` to a structural relative.
    pub fn structuralNav(self: *Highlighter, row: u32, col: u32, action: protocol.StructuralNavAction) ?StructuralNavResult {
        const tree = self.tree orelse return null;
        const root = c.ts_tree_root_node(tree);
        const node = namedNodeAtPoint(root, row, col);
        if (isNullNode(node)) return null;

        const target = structuralNavTarget(node, action) orelse return null;
        const start = c.ts_node_start_point(target);
        const end = c.ts_node_end_point(target);

        return .{
            .start_row = start.row,
            .start_col = start.column,
            .end_row = end.row,
            .end_col = end.column,
            .type_name = nodeType(target),
        };
    }

    /// The start of one text-object target: a distinct start point of an `.around` capture whose predicates pass.
    pub const TextobjectEntry = struct {
        type_id: u8,
        row: u32,
        col: u32,
    };

    /// Alias for the shared TextobjectTarget type.
    pub const TextobjectTarget = protocol.TextobjectTarget;

    /// Well-known textobject type IDs (match order in around_types below).
    pub const TEXTOBJ_FUNCTION: u8 = 0;
    pub const TEXTOBJ_CLASS: u8 = 1;
    pub const TEXTOBJ_PARAMETER: u8 = 2;
    pub const TEXTOBJ_BLOCK: u8 = 3;
    pub const TEXTOBJ_COMMENT: u8 = 4;
    pub const TEXTOBJ_TEST: u8 = 5;
    pub const TEXTOBJ_TYPE_COUNT: u8 = 6;

    const around_types = [_][]const u8{
        "function.around",
        "class.around",
        "parameter.around",
        "block.around",
        "comment.around",
        "test.around",
    };

    /// The start of the `count`-th text object of type `kind` after (`.next`) or before (`.prev`) the point `row, col`.
    ///
    /// Targets are the distinct start points of the kind's `.around` captures whose query predicates pass, sorted by position.
    /// Only `.around` captures are read since navigation (`]f`/`[f`) targets the start of the outer structure.
    /// A target counts as after or before only when it starts strictly after or before the point, so a target at the point is never the answer.
    /// When fewer than `count` targets lie in that direction the farthest one is the answer, as a counted Vim motion stops at the last target it reaches.
    /// Returns null when no target lies in that direction, when `count` is 0, for an unknown `kind`, or when the language has no text-object query.
    ///
    /// The query runs only over the part of the tree in that direction: a cursor point range returns every match that intersects it, and a target
    /// that starts after (or before) the point always intersects the range from the point to the end (or from the start to the point).
    /// Matches that merely overlap the range, such as an enclosing definition, are filtered by their start like any other.
    pub fn findTextobjectTarget(self: *Highlighter, kind: u8, direction: protocol.TextobjectDirection, row: u32, col: u32, count: u16) ?TextobjectTarget {
        if (count == 0 or kind >= TEXTOBJ_TYPE_COUNT) return null;
        // Nothing starts before the document's first point. The range would also end at (0, 0), which tree-sitter reads
        // as the end of the document.
        if (direction == .prev and row == 0 and col == 0) return null;
        self.ensureTextobjects();
        const queries = self.textobjects orelse return null;
        const point: c.TSPoint = .{ .row = row, .column = col };
        const range: PointRange = switch (direction) {
            .next => .{ .start = point, .end = .{ .row = std.math.maxInt(u32), .column = std.math.maxInt(u32) } },
            .prev => .{ .start = .{ .row = 0, .column = 0 }, .end = point },
        };
        const entries = self.collectPositionsFrom(queries.positions, &queries.predicates, self.allocator, null, kind, range);
        defer if (entries.len > 0) self.allocator.free(entries);
        return selectTextobjectTarget(entries, direction, row, col, count);
    }

    /// Picks the answer of `findTextobjectTarget` from the sorted, distinct targets of one kind.
    fn selectTextobjectTarget(entries: []const TextobjectEntry, direction: protocol.TextobjectDirection, row: u32, col: u32, count: u16) ?TextobjectTarget {
        if (count == 0) return null;
        const steps: usize = count - 1;
        const index = switch (direction) {
            .next => next: {
                var first_after: usize = 0;
                while (first_after < entries.len and !startsAfter(entries[first_after], row, col)) : (first_after += 1) {}
                if (first_after == entries.len) return null;
                break :next @min(first_after + steps, entries.len - 1);
            },
            .prev => prev: {
                var before_count: usize = 0;
                while (before_count < entries.len and startsBefore(entries[before_count], row, col)) : (before_count += 1) {}
                if (before_count == 0) return null;
                const last_before = before_count - 1;
                break :prev last_before - @min(steps, last_before);
            },
        };
        return .{ .row = entries[index].row, .col = entries[index].col };
    }

    fn startsBefore(entry: TextobjectEntry, row: u32, col: u32) bool {
        return entry.row < row or (entry.row == row and entry.col < col);
    }

    fn startsAfter(entry: TextobjectEntry, row: u32, col: u32) bool {
        return entry.row > row or (entry.row == row and entry.col > col);
    }

    /// The part of the tree a positions query runs over.
    const PointRange = struct { start: c.TSPoint, end: c.TSPoint };

    /// Deterministic count of the query cursor work behind one positions collection, for the work gate test.
    const PositionsWork = struct {
        /// Matches the cursor returned, including matches whose predicates fail.
        matches: u64 = 0,
        /// Captures in the largest match.
        max_match_captures: u64 = 0,
        /// Sum over matches of the squared capture count.
        /// While a match is in progress, the cursor copies and compares its capture list as it grows, so a match that ends with k captures costs on the order of k² capture operations.
        /// This is a proxy for that internal cost, which tree-sitter does not report.
        capture_work: u64 = 0,
    };

    /// Collects the sorted, distinct targets of the `.around` captures of `tq` whose predicates pass, or only those of type `only_kind`.
    /// With a `range`, only matches that intersect it are collected. Returns an empty slice without running the query when no capture names a
    /// wanted type.
    fn collectPositionsFrom(
        self: *Highlighter,
        tq: *c.TSQuery,
        predicates: *const predicates_mod.PredicateTable,
        allocator: std.mem.Allocator,
        work: ?*PositionsWork,
        only_kind: ?u8,
        range: ?PointRange,
    ) []TextobjectEntry {
        const tree = self.tree orelse return &.{};
        const source = self.current_source orelse return &.{};
        const root = c.ts_tree_root_node(tree);

        // Map capture index → type_id for .around captures.
        const cap_count = c.ts_query_capture_count(tq);
        var cap_to_type: [64]?u8 = @splat(null);
        var has_any = false;

        for (0..@min(cap_count, 64)) |i| {
            var name_len: u32 = 0;
            const name_ptr = c.ts_query_capture_name_for_id(tq, @intCast(i), &name_len);
            if (name_ptr == null) continue;
            const cap_name = name_ptr[0..name_len];

            for (around_types, 0..) |atype, tidx| {
                if (only_kind) |kind| if (tidx != kind) continue;
                if (std.mem.eql(u8, cap_name, atype)) {
                    cap_to_type[i] = @intCast(tidx);
                    has_any = true;
                    break;
                }
            }
        }

        if (!has_any) return &.{};

        const cursor = c.ts_query_cursor_new() orelse return &.{};
        defer c.ts_query_cursor_delete(cursor);
        if (range) |r| _ = c.ts_query_cursor_set_point_range(cursor, r.start, r.end);
        self.execQuery(.textobjects, cursor, tq, root);
        self.countCursor(.textobject_positions);

        var entries: std.ArrayListUnmanaged(TextobjectEntry) = .empty;

        var match: c.TSQueryMatch = undefined;
        while (c.ts_query_cursor_next_match(cursor, &match)) {
            self.countMatch(.textobject_positions, &match);
            if (work) |w| {
                const count: u64 = match.capture_count;
                w.matches += 1;
                w.max_match_captures = @max(w.max_match_captures, count);
                w.capture_work += count * count;
            }
            if (!predicates.evaluate(match, source)) continue;
            const captures = if (match.captures == null) continue else match.captures[0..@intCast(match.capture_count)];
            for (captures) |cap| {
                if (cap.index >= 64) continue;
                const type_id = cap_to_type[cap.index] orelse continue;
                const start = c.ts_node_start_point(cap.node);
                entries.append(allocator, .{
                    .type_id = type_id,
                    .row = start.row,
                    .col = start.column,
                }) catch continue;
            }
        }

        // Sort by (row, col) so a target request can walk them in order; type_id makes the order total.
        std.mem.sortUnstable(TextobjectEntry, entries.items, {}, struct {
            fn lessThan(_: void, a: TextobjectEntry, b: TextobjectEntry) bool {
                if (a.row != b.row) return a.row < b.row;
                if (a.col != b.col) return a.col < b.col;
                return a.type_id < b.type_id;
            }
        }.lessThan);

        // Several matches can report the same target, so keep one entry per (row, col, type_id).
        var unique_len: usize = 0;
        for (entries.items) |entry| {
            if (unique_len > 0 and std.meta.eql(entries.items[unique_len - 1], entry)) continue;
            entries.items[unique_len] = entry;
            unique_len += 1;
        }
        entries.shrinkRetainingCapacity(unique_len);

        return entries.toOwnedSlice(allocator) catch &.{};
    }

    /// Parse source text. Full re-parse (no incremental).
    /// Stores a reference to the source for injection highlighting.
    /// A parse stopped by the budget fails with `error.BudgetExceeded` and leaves no tree.
    pub fn parse(self: *Highlighter, source: []const u8) !void {
        if (self.tree) |t| c.ts_tree_delete(t);
        // A failed parse must not leave the deleted tree behind.
        self.tree = null;

        self.tree = try self.parseSource(.parse, self.parser, null, source);

        self.current_source = source;
    }

    /// Parses `source` from nothing, as `parse_buffer` does, for a buffer whose injected trees are `injections`.
    /// No edit maps their text to `source`, so they are discarded and the next highlight parses every injected layer
    /// from nothing.
    pub fn parseFull(self: *Highlighter, source: []const u8, injections: ?*InjectionLayers) !void {
        if (injections) |inj| inj.discard();
        return self.parse(source);
    }

    /// Apply edit deltas to the existing tree and incrementally reparse.
    /// `injections` are the buffer's injected trees: each delta is applied to them right after the outer tree, in the
    /// same order, which moves the trees no delta touched to where the new text has them and marks the others, so the
    /// next highlight can keep the first and parse the second again. A parse from nothing (no old tree, or a failed
    /// incremental parse) discards them, because nothing maps them to the new text.
    ///
    /// A parse stopped by the budget fails with `error.BudgetExceeded` and is not retried from nothing: the edited old
    /// tree stays in `tree` and the edited injected trees in `injections`, and neither describes a finished parse, so
    /// the caller discards both.
    pub fn parseIncremental(self: *Highlighter, edits: []const protocol.EditDelta, new_source: []const u8, injections: ?*InjectionLayers) !void {
        const old_tree = self.tree orelse {
            // No existing tree; fall back to full parse.
            return self.parseFull(new_source, injections);
        };

        // Apply each edit to the old trees (tells tree-sitter what changed).
        for (edits) |edit| {
            const input_edit = c.TSInputEdit{
                .start_byte = edit.start_byte,
                .old_end_byte = edit.old_end_byte,
                .new_end_byte = edit.new_end_byte,
                .start_point = .{ .row = edit.start_row, .column = edit.start_col },
                .old_end_point = .{ .row = edit.old_end_row, .column = edit.old_end_col },
                .new_end_point = .{ .row = edit.new_end_row, .column = edit.new_end_col },
            };
            c.ts_tree_edit(old_tree, &input_edit);
            if (injections) |inj| inj.applyEdit(&input_edit);
        }

        // Incremental parse: pass old_tree so tree-sitter reuses unchanged subtrees.
        const new_tree = self.parseSource(.parse, self.parser, old_tree, new_source) catch |err| {
            if (err == error.BudgetExceeded) return err;
            // Incremental parse failed; fall back to full parse.
            c.ts_tree_delete(old_tree);
            self.tree = null;
            return self.parseFull(new_source, injections);
        };

        self.current_source = new_source;
        c.ts_tree_delete(old_tree);
        self.tree = new_tree;
    }

    /// Run highlight query on the current tree, returning spans and conceal spans.
    pub fn highlight(self: *Highlighter) !HighlightResult {
        const tree = self.tree orelse return error.NoTree;
        const query = self.query orelse return error.NoQuery;
        const alloc = self.allocator;

        const root = c.ts_tree_root_node(tree);
        const cursor = c.ts_query_cursor_new() orelse return error.CursorCreateFailed;
        defer c.ts_query_cursor_delete(cursor);

        self.execQuery(.highlights, cursor, query, root);
        self.countCursor(.highlights);

        // Collect spans and conceal spans
        var spans: std.ArrayListUnmanaged(Span) = .empty;
        errdefer spans.deinit(alloc);
        if (self.last_highlight_span_count > 0) try spans.ensureTotalCapacity(alloc, self.last_highlight_span_count);
        var conceals: std.ArrayListUnmanaged(ConcealSpan) = .empty;
        errdefer conceals.deinit(alloc);
        if (self.last_highlight_conceal_count > 0) try conceals.ensureTotalCapacity(alloc, self.last_highlight_conceal_count);

        const source = self.current_source orelse &.{};

        var match: c.TSQueryMatch = undefined;
        while (c.ts_query_cursor_next_match(cursor, &match)) {
            self.countMatch(.highlights, &match);
            // Evaluate predicates (#any-of?, #match?, #eq?, etc.)
            if (self.current_predicates) |preds| {
                if (!preds.evaluate(match, source)) continue;
            }

            // Check for #set! conceal directive on this pattern.
            const conceal_replacement: ?[]const u8 = if (self.current_predicates) |preds|
                if (preds.has_conceal_replacements) preds.getConcealReplacement(@intCast(match.pattern_index)) else null
            else
                null;

            const captures = if (match.captures == null) continue else match.captures[0..match.capture_count];
            for (captures) |cap| {
                const node = cap.node;
                const start = c.ts_node_start_byte(node);
                const end = c.ts_node_end_byte(node);

                const is_conceal_capture = self.current_conceal_capture_id != null and cap.index == self.current_conceal_capture_id.?;

                if (is_conceal_capture and conceal_replacement != null) {
                    // Emit a conceal span instead of a regular highlight span.
                    try conceals.append(alloc, .{
                        .start_byte = start,
                        .end_byte = end,
                        .replacement = conceal_replacement.?,
                    });
                } else {
                    try spans.append(alloc, .{
                        .start_byte = start,
                        .end_byte = end,
                        .capture_id = @intCast(cap.index),
                        .pattern_index = @intCast(match.pattern_index),
                    });
                }
            }
        }

        try self.queryStopped();

        sortSpans(spans.items);
        self.last_highlight_span_count = spans.items.len;
        self.last_highlight_conceal_count = conceals.items.len;

        // Collect capture names
        const pattern_count = c.ts_query_capture_count(query);
        const names = try alloc.alloc([]const u8, pattern_count);
        for (0..pattern_count) |i| {
            var length: u32 = 0;
            const name_ptr = c.ts_query_capture_name_for_id(query, @intCast(i), &length);
            names[i] = name_ptr[0..length];
        }

        return .{
            .spans = try spans.toOwnedSlice(alloc),
            .capture_names = names,
            .conceal_spans = try conceals.toOwnedSlice(alloc),
            .allocator = alloc,
        };
    }

    /// Run highlight query on the current tree with injection support.
    /// If the current language has an injection query, finds embedded language
    /// regions, highlights them with the appropriate grammar, and merges all
    /// spans into a single sorted result with correct capture name remapping.
    /// Falls back to plain `highlight()` when no injection query exists.
    ///
    /// Each injected layer is one parse: one region, or every region of one pattern that sets `injection.combined`,
    /// which is what that property means in nvim-treesitter and Helix. `injections` are the buffer's injected trees
    /// from its previous highlight, edited since by `parseIncremental`: this keeps the error-free trees no edit
    /// touched, parses every other layer from nothing (see `PreviousLayers`) and leaves the trees of this result in
    /// `injections`. With `null`, every layer is parsed from nothing and no tree is kept. On error, `injections` is
    /// left empty.
    pub fn highlightWithInjections(self: *Highlighter, injections: ?*InjectionLayers) !HighlightResult {
        const alloc = self.allocator;
        // Every tree of the previous highlight that this one does not carry forward is deleted on return.
        var previous = PreviousLayers.take(injections, alloc);
        defer previous.deinit(alloc);

        const inj_query = self.injection_query orelse return self.highlight();
        const tree = self.tree orelse return error.NoTree;
        const query = self.query orelse return error.NoQuery;
        const source = self.current_source orelse return error.NoTree;

        const root = c.ts_tree_root_node(tree);

        // ── Phase 1: Outer highlight ──────────────────────────────────────
        const cursor = c.ts_query_cursor_new() orelse return error.CursorCreateFailed;
        defer c.ts_query_cursor_delete(cursor);
        self.execQuery(.highlights, cursor, query, root);
        self.countCursor(.highlights);

        var spans: std.ArrayListUnmanaged(Span) = .empty;
        errdefer spans.deinit(alloc);
        if (self.last_highlight_span_count > 0) try spans.ensureTotalCapacity(alloc, self.last_highlight_span_count);
        var conceals: std.ArrayListUnmanaged(ConcealSpan) = .empty;
        errdefer conceals.deinit(alloc);
        if (self.last_highlight_conceal_count > 0) try conceals.ensureTotalCapacity(alloc, self.last_highlight_conceal_count);

        var match: c.TSQueryMatch = undefined;
        while (c.ts_query_cursor_next_match(cursor, &match)) {
            self.countMatch(.highlights, &match);
            // Evaluate predicates (#any-of?, #match?, #eq?, etc.)
            if (self.current_predicates) |preds| {
                if (!preds.evaluate(match, source)) continue;
            }

            // Check for #set! conceal directive on this pattern.
            const conceal_replacement: ?[]const u8 = if (self.current_predicates) |preds|
                if (preds.has_conceal_replacements) preds.getConcealReplacement(@intCast(match.pattern_index)) else null
            else
                null;

            const captures = if (match.captures == null) continue else match.captures[0..match.capture_count];
            for (captures) |cap| {
                const start = c.ts_node_start_byte(cap.node);
                const end = c.ts_node_end_byte(cap.node);

                const is_conceal = self.current_conceal_capture_id != null and cap.index == self.current_conceal_capture_id.?;

                if (is_conceal and conceal_replacement != null) {
                    try conceals.append(alloc, .{
                        .start_byte = start,
                        .end_byte = end,
                        .replacement = conceal_replacement.?,
                    });
                } else {
                    try spans.append(alloc, .{
                        .start_byte = start,
                        .end_byte = end,
                        .capture_id = @intCast(cap.index),
                        .pattern_index = @intCast(match.pattern_index),
                        .layer = 0,
                    });
                }
            }
        }

        try self.queryStopped();

        // Build unified capture name list, starting with outer query names
        var name_list: std.ArrayListUnmanaged([]const u8) = .empty;
        defer name_list.deinit(alloc);

        const outer_capture_count = c.ts_query_capture_count(query);
        try name_list.ensureTotalCapacity(alloc, outer_capture_count + 16);
        for (0..outer_capture_count) |i| {
            var length: u32 = 0;
            const name_ptr = c.ts_query_capture_name_for_id(query, @intCast(i), &length);
            try name_list.append(alloc, name_ptr[0..length]);
        }

        // ── Phase 2: Injected layers, one depth at a time ────────────────
        // The document is the host of depth 1. Every layer of a depth whose language has an injection query is a host
        // of the next depth, until a depth finds no region or reaches `max_injection_depth`. A depth is finished
        // before the next starts, so the query cursors and the budget's query options are never in use twice.
        var regions: std.ArrayListUnmanaged(InjectionRegion) = .empty;
        defer regions.deinit(alloc);
        var region_ranges: std.ArrayListUnmanaged(c.TSRange) = .empty;
        defer region_ranges.deinit(alloc);
        var layer_ranges: std.ArrayListUnmanaged(c.TSRange) = .empty;
        defer layer_ranges.deinit(alloc);
        var specs: std.ArrayListUnmanaged(LayerSpec) = .empty;
        defer specs.deinit(alloc);
        var hosts: std.ArrayListUnmanaged(InjectionHost) = .empty;
        defer hosts.deinit(alloc);

        var languages: InjectedLanguages = .{};
        defer languages.deinit(alloc);

        const inj_cursor = c.ts_query_cursor_new() orelse return error.CursorCreateFailed;
        defer c.ts_query_cursor_delete(inj_cursor);
        const hl_cursor = c.ts_query_cursor_new() orelse return error.CursorCreateFailed;
        defer c.ts_query_cursor_delete(hl_cursor);

        // The trees of this highlight. They go to `injections` on success, in the order of their first range.
        var next: std.ArrayListUnmanaged(InjectionLayer) = .empty;
        errdefer {
            for (next.items) |layer| deleteInjectedTree(layer.tree);
            next.deinit(alloc);
        }
        var layer_work: LayerWork = .{};
        var layers_started: usize = 0;

        // Layers at depth 2 or deeper found so far, for `nested_layer_limit`.
        var nested_found: usize = 0;
        try hosts.append(alloc, .{ .root = root, .query = inj_query, .predicates = self.current_injection_predicates, .language = self.current_language_name orelse return error.NoLanguageSet });
        var depth: u16 = 1;
        while (hosts.items.len > 0) : (depth += 1) {
            specs.clearRetainingCapacity();
            for (hosts.items, 0..) |host, host_index| {
                // A small layer's injection query never reaches a progress callback, and a depth can have one host per
                // Markdown paragraph, so this loop checks the budget every 16th host, as the layer loop does.
                if (host_index % layers_per_budget_check == 0 and self.budget.active()) {
                    self.budget.stage = .injections;
                    if (self.budget.check()) return error.BudgetExceeded;
                }
                // Past the nested-layer limit, no injected layer looks for layers inside it (see `max_nested_layers`).
                if (depth >= 2 and nested_found >= self.nested_layer_limit) break;
                const host_ranges: ?[]const c.TSRange = if (host.len == 0) null else layer_ranges.items[host.first..][0..host.len];
                const first_region = regions.items.len;
                try self.collectInjectionRegions(alloc, inj_cursor, host, host_ranges, source, depth, &regions, &region_ranges);
                const first_spec = specs.items.len;
                try buildLayerSpecs(alloc, regions.items[first_region..], region_ranges.items, &layer_ranges, &specs);
                for (specs.items[first_spec..]) |*spec| spec.self_injected = std.mem.eql(u8, spec.language, host.language);
                if (depth >= 2) nested_found += specs.items.len - first_spec;
            }
            hosts.clearRetainingCapacity();
            try self.resolveInjectedLanguages(alloc, specs.items, &name_list, &languages);

            for (specs.items) |spec| {
                // Every parse and query restarts tree-sitter's count to its next callback, so a document of many small
                // layers (one per Markdown paragraph) could run them all without one. The loop checks every 16th layer,
                // counted across depths: a clock read per layer of a large Markdown file costs more than the layers it
                // would stop early.
                if (layers_started % layers_per_budget_check == 0 and self.budget.active()) {
                    self.budget.stage = .injected_layers;
                    if (self.budget.check()) return error.BudgetExceeded;
                }
                layers_started += 1;
                const language = languages.find(spec.language) orelse continue;
                const ranges = layer_ranges.items[spec.first..][0..spec.len];
                try next.ensureUnusedCapacity(alloc, 1);

                const kept: ?usize = if (previous.carried.len > 0) previous.keepable(language.ts_language, spec.language, ranges) else null;
                const parse_started = if (comptime work_counters_enabled) workNanos() else {};
                const outcome: LayerOutcome, const layer_tree: *c.TSTree = layer: {
                    if (kept) |index| {
                        previous.carried[index] = true;
                        break :layer .{ .kept, previous.layers.items[index].tree };
                    }
                    // buildLayerSpecs orders a layer's ranges without overlap, so tree-sitter accepts them. If it did
                    // not, the parser would keep the whole document as its range; skip the layer instead.
                    if (!c.ts_parser_set_included_ranges(language.parser, ranges.ptr, @intCast(ranges.len))) continue;
                    // Never an old tree: see `PreviousLayers`.
                    // A layer the budget stops ends the whole highlight: its result would lack the layer's spans.
                    const parsed = self.parseSource(.injected_parse, language.parser, null, source) catch |err| switch (err) {
                        error.BudgetExceeded => return err,
                        error.ParseFailed => continue,
                    };
                    break :layer .{ .parsed, adoptInjectedTree(parsed) };
                };
                next.appendAssumeCapacity(.{
                    .language = spec.language,
                    .tree = layer_tree,
                    .bounds = .{
                        .start_byte = ranges[0].start_byte,
                        .start_point = ranges[0].start_point,
                        .end_byte = ranges[ranges.len - 1].end_byte,
                        .end_point = ranges[ranges.len - 1].end_point,
                    },
                    .range_count = @intCast(ranges.len),
                });
                switch (outcome) {
                    .kept => layer_work.kept += 1,
                    .parsed => layer_work.parsed += 1,
                }

                try self.highlightLayer(alloc, hl_cursor, language, layer_tree, ranges, depth, source, &spans, parse_started, outcome);

                // A self-injected layer whose query could only find its own language again looks for no layers.
                if (depth < max_injection_depth and !(spec.self_injected and language.injects_only_itself)) {
                    if (language.injection_query) |layer_injections| try hosts.append(alloc, .{
                        .root = c.ts_tree_root_node(layer_tree),
                        .query = layer_injections,
                        .predicates = language.injection_predicates,
                        .language = spec.language,
                        .skip_language = if (spec.self_injected) spec.language else null,
                        .first = spec.first,
                        .len = spec.len,
                    });
                }
            }
        }

        try self.queryStopped();
        if (comptime work_counters_enabled) self.work.injection_regions += regions.items.len;

        // ── Injection regions for language-at-position queries ──
        // Innermost first: deeper regions before the regions they are embedded in, so the first region that holds a
        // position names the innermost language there (`languageAt`, and comment toggling on the BEAM). The
        // result carries them to the buffer that owns this source; the highlighter keeps no copy.
        const inj_ranges: []InjectionRange = if (regions.items.len > 0)
            try alloc.alloc(InjectionRange, regions.items.len)
        else
            &.{};
        errdefer if (inj_ranges.len > 0) alloc.free(inj_ranges);
        if (regions.items.len > 0) {
            std.mem.sort(InjectionRegion, regions.items, {}, struct {
                fn lessThan(_: void, a: InjectionRegion, b: InjectionRegion) bool {
                    return a.depth > b.depth;
                }
            }.lessThan);
        }
        for (regions.items, inj_ranges) |reg, *range| {
            range.* = .{
                .start_byte = region_ranges.items[reg.first].start_byte,
                .end_byte = region_ranges.items[reg.first + reg.len - 1].end_byte,
                .language = reg.language,
            };
        }

        // ── Phase 3: Sort and return ─────────────────────────────────────
        // All spans (outer layer 0, and each injected layer at its depth) are sent to the BEAM with full metadata. The
        // BEAM-side innermost-wins sweep resolves overlaps using (layer DESC, width ASC, pattern_index DESC), and among
        // spans equal in all three the first one wins.
        sortSpans(spans.items);
        self.last_highlight_span_count = spans.items.len;
        self.last_highlight_conceal_count = conceals.items.len;

        const names = try alloc.alloc([]const u8, name_list.items.len);
        errdefer alloc.free(names);
        @memcpy(names, name_list.items);
        const owned_spans = try spans.toOwnedSlice(alloc);
        errdefer alloc.free(owned_spans);
        const owned_conceals = try conceals.toOwnedSlice(alloc);

        // Nothing below fails: the trees go to the buffer, or are deleted when there is no buffer to keep them.
        if (injections) |inj| {
            // The next highlight finds a kept tree by its first range, so the layers of every depth are in its order.
            std.mem.sort(InjectionLayer, next.items, {}, struct {
                fn lessThan(_: void, a: InjectionLayer, b: InjectionLayer) bool {
                    return a.bounds.start_byte < b.bounds.start_byte;
                }
            }.lessThan);
            inj.install(alloc, next, layer_work);
        } else {
            for (next.items) |layer| deleteInjectedTree(layer.tree);
            next.deinit(alloc);
        }

        return .{
            .spans = owned_spans,
            .capture_names = names,
            .conceal_spans = owned_conceals,
            .injection_ranges = inj_ranges,
            .allocator = alloc,
        };
    }

    /// Runs one injection query over `host` and appends the regions it finds at `depth`, with their ranges. A match's
    /// `@injection.content` nodes are one region, such as every piece of an Elixir string that escapes and
    /// interpolations split. `injection.dedent` leaves out each line's heredoc indentation (see `appendRegionRanges`).
    /// A region of a layer is clipped to that layer's ranges, so it holds only bytes its host parsed.
    ///
    /// `injection.include-children` is not read: a content node's whole range is injected, its children included.
    fn collectInjectionRegions(
        self: *Highlighter,
        alloc: std.mem.Allocator,
        cursor: *c.TSQueryCursor,
        host: InjectionHost,
        host_ranges: ?[]const c.TSRange,
        source: []const u8,
        depth: u16,
        regions: *std.ArrayListUnmanaged(InjectionRegion),
        region_ranges: *std.ArrayListUnmanaged(c.TSRange),
    ) !void {
        const captures = InjectionCaptures.of(host.query) orelse return;
        self.execQuery(.injections, cursor, host.query, host.root);
        self.countCursor(.injections);

        var nodes: std.ArrayListUnmanaged(c.TSNode) = .empty;
        defer nodes.deinit(alloc);
        var match: c.TSQueryMatch = undefined;
        while (c.ts_query_cursor_next_match(cursor, &match)) {
            self.countMatch(.injections, &match);
            if (host.predicates) |preds| {
                if (!preds.evaluate(match, source)) continue;
            }
            nodes.clearRetainingCapacity();
            var lang_from_capture: ?[]const u8 = null;
            const caps = if (match.captures == null) continue else match.captures[0..match.capture_count];
            for (caps) |cap| {
                if (cap.index == captures.content) {
                    try nodes.append(alloc, cap.node);
                } else if (captures.language != null and cap.index == captures.language.?) {
                    // Language name from captured node text (e.g. fenced code info string)
                    const start = c.ts_node_start_byte(cap.node);
                    const end = c.ts_node_end_byte(cap.node);
                    if (end > start and end <= source.len) lang_from_capture = source[start..end];
                }
            }
            if (nodes.items.len == 0) continue;

            // Determine language: captured text takes priority, then #set! predicate
            const raw_lang_name = lang_from_capture orelse
                getInjectionLanguagePredicate(host.query, match.pattern_index) orelse
                continue;

            // Resolve short/alternate fence labels (e.g. "js", "c++") to the canonical grammar name before lookup,
            // ASCII-lowercasing first so mixed-case labels (`JS`, `Bash`, `Rust`) resolve like the Elixir path does.
            // Skip over-long labels and unknown grammars.
            var lang_buf: [max_lang_label_len]u8 = undefined;
            const canonical = canonicalLangNameLower(raw_lang_name, &lang_buf) orelse continue;

            // Use the registered key slice (static, lives past `lang_buf`) so regions and query-cache keys reference
            // a stable name.
            const lang_name = self.languages.getKey(canonical) orelse continue;
            if (host.skip_language) |skipped| {
                if (std.mem.eql(u8, lang_name, skipped)) continue;
            }

            // A quantified capture yields its nodes in document order; sort anyway, the ranges must be ordered.
            std.mem.sort(c.TSNode, nodes.items, {}, struct {
                fn lessThan(_: void, a: c.TSNode, b: c.TSNode) bool {
                    return c.ts_node_start_byte(a) < c.ts_node_start_byte(b);
                }
            }.lessThan);
            const first = region_ranges.items.len;
            try appendRegionRanges(alloc, region_ranges, source, nodes.items, injectionFlag(host.query, match.pattern_index, "injection.dedent"), host_ranges);
            const len = region_ranges.items.len - first;
            if (len == 0) continue;
            try regions.append(alloc, .{
                .first = @intCast(first),
                .len = @intCast(len),
                .language = lang_name,
                .pattern = match.pattern_index,
                .combined = injectionFlag(host.query, match.pattern_index, "injection.combined"),
                .depth = depth,
            });
        }
        try self.queryStopped();
    }

    /// Runs `language`'s highlight query over one injected layer and appends its spans at `depth`, clipped to the
    /// layer's `ranges`.
    fn highlightLayer(
        self: *Highlighter,
        alloc: std.mem.Allocator,
        cursor: *c.TSQueryCursor,
        language: *const InjectedLanguage,
        tree: *c.TSTree,
        ranges: []const c.TSRange,
        depth: u16,
        source: []const u8,
        spans: *std.ArrayListUnmanaged(Span),
        parse_started: if (work_counters_enabled) u64 else void,
        outcome: LayerOutcome,
    ) !void {
        const query_started = if (comptime work_counters_enabled) workNanos() else {};
        const language_work = if (comptime work_counters_enabled) self.recordInjectedLayer(language.name, ranges.len, outcome, query_started - parse_started) else {};
        defer if (comptime work_counters_enabled) {
            const query_ns = workNanos() - query_started;
            self.work.injected_query_ns += query_ns;
            if (language_work) |slot| slot.query_ns += query_ns;
        };

        self.execQuery(.injected_highlights, cursor, language.query, c.ts_tree_root_node(tree));
        self.countCursor(.injected_highlights);

        var match: c.TSQueryMatch = undefined;
        while (c.ts_query_cursor_next_match(cursor, &match)) {
            self.countMatch(.injected_highlights, &match);
            if (language.predicates) |preds| {
                if (!preds.evaluate(match, source)) continue;
            }
            const caps = if (match.captures == null) continue else match.captures[0..match.capture_count];
            for (caps) |cap| {
                try appendLayerSpan(alloc, spans, ranges, .{
                    .start_byte = c.ts_node_start_byte(cap.node),
                    .end_byte = c.ts_node_end_byte(cap.node),
                    .capture_id = language.remap[cap.index],
                    .pattern_index = @intCast(match.pattern_index),
                    .layer = depth,
                });
            }
        }
        try self.queryStopped();
    }

    /// The highlight query of an injected language, compiled from the embedded source on first use.
    fn injectedHighlightQuery(self: *Highlighter, lang_name: []const u8, lang: *const c.TSLanguage) ?*c.TSQuery {
        if (self.query_cache.get(lang_name)) |cached| return cached;
        inline for (builtin_grammars) |bg| {
            if (std.mem.eql(u8, bg.name, lang_name)) {
                if (bg.query) |qs| {
                    var err_off: u32 = 0;
                    var err_type: c.TSQueryError = c.TSQueryErrorNone;
                    if (c.ts_query_new(lang, qs.ptr, @intCast(qs.len), &err_off, &err_type)) |compiled| {
                        self.query_cache.put(self.allocator, bg.name, compiled) catch {};
                        // Build predicate table alongside query
                        if (self.predicate_cache.get(bg.name) == null) {
                            const pt = predicates_mod.PredicateTable.init(compiled, self.allocator);
                            self.predicate_cache.put(self.allocator, bg.name, pt) catch {};
                        }
                        return compiled;
                    }
                }
            }
        }
        return null;
    }

    /// The injection query of an injected language: the one `setInjectionQuery` cached for it, or its embedded
    /// source compiled on first use. Its predicates are cached beside it.
    fn injectedInjectionQuery(self: *Highlighter, lang_name: []const u8, lang: *const c.TSLanguage) ?*c.TSQuery {
        if (self.injection_query_cache.get(lang_name)) |cached| return cached;
        inline for (builtin_grammars) |bg| {
            if (std.mem.eql(u8, bg.name, lang_name)) {
                if (bg.injection_query) |qs| {
                    var err_off: u32 = 0;
                    var err_type: c.TSQueryError = c.TSQueryErrorNone;
                    if (c.ts_query_new(lang, qs.ptr, @intCast(qs.len), &err_off, &err_type)) |compiled| {
                        self.injection_query_cache.put(self.allocator, bg.name, compiled) catch {
                            c.ts_query_delete(compiled);
                            return null;
                        };
                        self.cacheInjectionPredicates(bg.name, compiled);
                        return compiled;
                    }
                }
            }
        }
        return null;
    }

    /// Prepares every language of `specs` that `languages` does not hold yet: its parser, highlight query, predicates,
    /// capture ids in the result and injection query. New languages are resolved in name order, so the capture-name
    /// list depends on which languages each depth injects, not on where they first appear. A language with no
    /// highlight query, or that a parser rejects, gets no entry, and its layers are skipped.
    fn resolveInjectedLanguages(self: *Highlighter, alloc: std.mem.Allocator, specs: []const LayerSpec, name_list: *std.ArrayListUnmanaged([]const u8), languages: *InjectedLanguages) !void {
        var names: std.ArrayListUnmanaged([]const u8) = .empty;
        defer names.deinit(alloc);
        for (specs) |spec| {
            if (languages.find(spec.language) != null) continue;
            for (names.items) |known| {
                if (std.mem.eql(u8, known, spec.language)) break;
            } else try names.append(alloc, spec.language);
        }
        std.mem.sortUnstable([]const u8, names.items, {}, struct {
            fn lessThan(_: void, a: []const u8, b: []const u8) bool {
                return std.mem.lessThan(u8, a, b);
            }
        }.lessThan);

        for (names.items) |lang_name| {
            const lang = self.languages.get(lang_name) orelse continue;
            const hl_query = self.injectedHighlightQuery(lang_name, lang) orelse continue;

            // Build capture ID remap: injection capture names → unified name list
            const inj_cap_count = c.ts_query_capture_count(hl_query);
            const remap = try alloc.alloc(u16, inj_cap_count);
            errdefer alloc.free(remap);
            for (0..inj_cap_count) |i| {
                var length: u32 = 0;
                const name_ptr = c.ts_query_capture_name_for_id(hl_query, @intCast(i), &length);
                const cap_name = name_ptr[0..length];

                // Find existing name or add new one
                var found: ?u16 = null;
                for (name_list.items, 0..) |existing, idx| {
                    if (std.mem.eql(u8, existing, cap_name)) {
                        found = @intCast(idx);
                        break;
                    }
                }
                if (found) |idx| {
                    remap[i] = idx;
                } else {
                    remap[i] = @intCast(name_list.items.len);
                    try name_list.append(alloc, cap_name);
                }
            }

            const layer_injections = self.injectedInjectionQuery(lang_name, lang);

            // One parser per injected language per highlight; creating one is cheap next to a parse.
            const parser = c.ts_parser_new() orelse return error.ParserCreateFailed;
            if (!c.ts_parser_set_language(parser, lang)) {
                c.ts_parser_delete(parser);
                alloc.free(remap);
                continue;
            }
            languages.append(alloc, .{
                .name = lang_name,
                .ts_language = lang,
                .parser = parser,
                .query = hl_query,
                .remap = remap,
                // Copies, so later insertions into the caches cannot invalidate them.
                .predicates = self.predicate_cache.get(lang_name),
                .injection_query = layer_injections,
                .injection_predicates = if (layer_injections != null) self.injection_predicate_cache.get(lang_name) else null,
                .injects_only_itself = if (layer_injections) |query_injections| injectsOnly(query_injections, lang_name) else false,
            }) catch |err| {
                c.ts_parser_delete(parser);
                return err;
            };
        }
    }

    /// Benchmark-only: records one injected layer in its language's entry and returns the entry, if it fits.
    fn recordInjectedLayer(self: *Highlighter, language: []const u8, regions: usize, outcome: LayerOutcome, parse_ns: u64) ?*InjectedLanguageWork {
        switch (outcome) {
            .kept => self.work.injected_layers_kept += 1,
            .parsed => self.work.injected_parses += 1,
        }
        const parsed = outcome != .kept;
        if (parsed) self.work.injected_parse_ns += parse_ns;

        const entry = for (self.work.injected_languages[0..self.work.injected_language_count]) |*slot| {
            if (std.mem.eql(u8, slot.language, language)) break slot;
        } else entry: {
            if (self.work.injected_language_count == self.work.injected_languages.len) return null;
            const slot = &self.work.injected_languages[self.work.injected_language_count];
            self.work.injected_language_count += 1;
            slot.* = .{ .language = language };
            break :entry slot;
        };
        entry.regions += regions;
        entry.layers += 1;
        if (parsed) {
            entry.parses += 1;
            entry.parse_ns += parse_ns;
        }
        return entry;
    }

    /// Returns the language name at a given byte offset of the active buffer: the innermost embedded language there,
    /// or the buffer's own language. `injection_ranges` must be the ranges from that buffer's last highlight, which
    /// the buffer owns; a highlight lists them innermost first, so the first region that holds the offset wins.
    /// Returns null only if no language is set at all.
    pub fn languageAt(self: *const Highlighter, injection_ranges: []const InjectionRange, byte_offset: u32) ?[]const u8 {
        // Check injection regions (inner languages win over outer)
        for (injection_ranges) |range| {
            if (byte_offset >= range.start_byte and byte_offset < range.end_byte) {
                return range.language;
            }
        }
        // Fall back to the outer language
        return self.current_language_name;
    }

    /// Dynamically load a grammar from a shared library.
    /// The library must export `tree_sitter_{name}() -> *TSLanguage`.
    pub fn loadGrammar(self: *Highlighter, name: []const u8, lib_path: []const u8) !void {
        var symbol_buf: [256]u8 = undefined;
        const symbol_name = std.mem.printSentinel(&symbol_buf, "tree_sitter_{s}", .{name}, 0) catch
            return error.NameTooLong;

        // Null-terminate for dlopen/dlsym
        var path_buf: [4096]u8 = undefined;
        if (lib_path.len >= path_buf.len) return error.PathTooLong;
        @memcpy(path_buf[0..lib_path.len], lib_path);
        path_buf[lib_path.len] = 0;

        var lib = std.DynLib.open(path_buf[0..lib_path.len :0]) catch
            return error.LibraryLoadFailed;
        // A rejected library is unloaded. A registered one stays loaded: the language points into its memory.
        errdefer lib.close();

        const func = lib.lookup(LanguageFn, symbol_name) orelse
            return error.SymbolNotFound;

        const lang = func() orelse return error.LanguageInitFailed;

        // A grammar built for another runtime ABI cannot be parsed with; refuse it here so the caller is told
        // the load failed, instead of reporting success and failing every later parse.
        if (!languageAbiSupported(c.ts_language_abi_version(lang))) return error.IncompatibleLanguageVersion;
        // The runtime walks a grammar's symbols with a 16-bit `TSSymbol` counter bounded by the grammar's 32-bit
        // symbol count (`ts_lookahead_iterator__next`, run by error recovery and query compilation). A count past the
        // counter's range would wrap it and never end the walk, so such a grammar is refused before any parse uses it.
        if (!languageSymbolsFit(c.ts_language_symbol_count(lang))) return error.TooManySymbols;

        try self.registerDynamicLanguage(name, lang);
    }

    /// Registers a dynamically loaded language under its own copy of `name`.
    /// `name` is usually a slice of a protocol frame that is freed after the command, so the registry cannot borrow it.
    ///
    /// Loading the same library again is a no-op. A different language under a registered name is refused: compiled
    /// queries and buffer trees for that name belong to the first language and cannot be used with another one.
    fn registerDynamicLanguage(self: *Highlighter, name: []const u8, lang: *const c.TSLanguage) !void {
        if (self.languages.get(name)) |existing| {
            if (existing == lang) return;
            return error.LanguageAlreadyRegistered;
        }
        const owned = try self.allocator.dupe(u8, name);
        errdefer self.allocator.free(owned);
        try self.dynamic_language_names.append(self.allocator, owned);
        errdefer _ = self.dynamic_language_names.pop();
        try self.languages.put(self.allocator, owned, lang);
    }
};

/// Returns whether every symbol of a grammar with `count` symbols fits the runtime's 16-bit `TSSymbol`, so a walk over
/// its symbols ends.
fn languageSymbolsFit(count: u32) bool {
    return count <= std.math.maxInt(c.TSSymbol);
}

/// Returns whether this tree-sitter runtime can parse with a grammar of the given ABI version.
fn languageAbiSupported(abi: u32) bool {
    return abi >= c.TREE_SITTER_MIN_COMPATIBLE_LANGUAGE_VERSION and abi <= c.TREE_SITTER_LANGUAGE_VERSION;
}

// ── Match-item helpers ────────────────────────────────────────────────────

fn nodeAtPoint(root: c.TSNode, row: u32, col: u32) c.TSNode {
    const start = c.TSPoint{ .row = row, .column = col };
    const end = c.TSPoint{ .row = row, .column = col +| 1 };
    return c.ts_node_descendant_for_point_range(root, start, end);
}

fn namedNodeAtPoint(root: c.TSNode, row: u32, col: u32) c.TSNode {
    const start = c.TSPoint{ .row = row, .column = col };
    const end = c.TSPoint{ .row = row, .column = col +| 1 };
    return c.ts_node_named_descendant_for_point_range(root, start, end);
}

fn structuralNavTarget(node: c.TSNode, action: protocol.StructuralNavAction) ?c.TSNode {
    return switch (action) {
        .parent => firstMeaningfulNamedParent(node),
        .first_child => nullIfNull(c.ts_node_named_child(node, 0)),
        .next_sibling => nullIfNull(c.ts_node_next_named_sibling(node)),
        .prev_sibling => nullIfNull(c.ts_node_prev_named_sibling(node)),
        _ => namedAncestor(node, action.ancestorDepth() orelse return null),
    };
}

/// Returns `node` for depth 0, or its `depth`-th meaningful named parent; null past the last one below the root.
fn namedAncestor(node: c.TSNode, depth: u8) ?c.TSNode {
    var current = node;
    var remaining = depth;
    while (remaining > 0) : (remaining -= 1) {
        current = firstMeaningfulNamedParent(current) orelse return null;
    }
    return current;
}

fn firstMeaningfulNamedParent(node: c.TSNode) ?c.TSNode {
    var parent = c.ts_node_parent(node);
    while (!isNullNode(parent)) : (parent = c.ts_node_parent(parent)) {
        if (isRootNode(parent)) return null;
        if (c.ts_node_is_named(parent)) return parent;
    }
    return null;
}

fn nullIfNull(node: c.TSNode) ?c.TSNode {
    if (isNullNode(node)) return null;
    return node;
}

fn isRootNode(node: c.TSNode) bool {
    return isNullNode(c.ts_node_parent(node));
}

fn isNullNode(node: c.TSNode) bool {
    return c.ts_node_is_null(node);
}

fn nodeType(node: c.TSNode) []const u8 {
    return std.mem.span(c.ts_node_type(node));
}

fn nodeText(source: []const u8, node: c.TSNode) []const u8 {
    const start: usize = @intCast(c.ts_node_start_byte(node));
    const end: usize = @intCast(c.ts_node_end_byte(node));
    if (start > end or end > source.len) return "";
    return source[start..end];
}

fn resultForNodeStart(node: c.TSNode) protocol.MatchItemResult {
    const point = c.ts_node_start_point(node);
    return .{ .row = point.row, .col = point.column };
}

fn resultForByte(source: []const u8, byte_offset: usize) protocol.MatchItemResult {
    const point = pointForByte(source, byte_offset);
    return .{ .row = point.row, .col = point.column };
}

fn pointForByte(source: []const u8, byte_offset: usize) c.TSPoint {
    var row: u32 = 0;
    var col: u32 = 0;
    var i: usize = 0;
    const target = @min(byte_offset, source.len);
    while (i < target) : (i += 1) {
        if (source[i] == '\n') {
            row += 1;
            col = 0;
        } else {
            col += 1;
        }
    }
    return .{ .row = row, .column = col };
}

fn byteForPoint(source: []const u8, row: u32, col: u32) usize {
    var current_row: u32 = 0;
    var current_col: u32 = 0;
    var i: usize = 0;
    while (i < source.len) : (i += 1) {
        if (current_row == row and current_col == col) return i;
        if (source[i] == '\n') {
            current_row += 1;
            current_col = 0;
        } else {
            current_col += 1;
        }
    }
    return source.len;
}

fn hasCommentAncestor(node: c.TSNode) bool {
    var current = node;
    while (!isNullNode(current)) {
        if (isCommentType(nodeType(current))) return true;
        current = c.ts_node_parent(current);
    }
    return false;
}

fn isCommentType(typ: []const u8) bool {
    return std.mem.indexOf(u8, typ, "comment") != null;
}

fn hasStringAncestorBeforeInterpolation(node: c.TSNode) bool {
    var current = node;
    while (!isNullNode(current)) {
        const typ = nodeType(current);
        if (isInterpolationType(typ)) return false;
        if (isStringLikeType(typ)) return true;
        current = c.ts_node_parent(current);
    }
    return false;
}

fn isInterpolationType(typ: []const u8) bool {
    return std.mem.indexOf(u8, typ, "interpolation") != null or std.mem.eql(u8, typ, "interpolated_expression");
}

fn isStringLikeType(typ: []const u8) bool {
    if (std.mem.indexOf(u8, typ, "string") != null and std.mem.indexOf(u8, typ, "content") == null) return true;
    if (std.mem.indexOf(u8, typ, "heredoc") != null) return true;
    return std.mem.eql(u8, typ, "char") or std.mem.eql(u8, typ, "quoted_content");
}

fn matchStringBoundary(node: c.TSNode, source: []const u8, row: u32, col: u32) ?protocol.MatchItemResult {
    const string_node = nearestStringLikeNode(node) orelse return null;
    const start: usize = @intCast(c.ts_node_start_byte(string_node));
    const end: usize = @intCast(c.ts_node_end_byte(string_node));
    if (end <= start or end > source.len) return null;

    const text = source[start..end];
    const delim_len = stringDelimiterLen(text);
    if (delim_len == 0 or text.len < delim_len * 2) return null;

    const cursor_byte = byteForPoint(source, row, col);
    const close_start = end - delim_len;

    if (cursor_byte >= start and cursor_byte < start + delim_len) {
        return resultForByte(source, close_start);
    }
    if (cursor_byte >= close_start and cursor_byte < end) {
        return resultForByte(source, start);
    }
    return null;
}

fn nearestStringLikeNode(node: c.TSNode) ?c.TSNode {
    var current = node;
    while (!isNullNode(current)) {
        const typ = nodeType(current);
        if (isInterpolationType(typ)) return null;
        if (isStringContentType(typ)) {
            current = c.ts_node_parent(current);
            continue;
        }
        if (isStringLikeType(typ)) return current;
        current = c.ts_node_parent(current);
    }
    return null;
}

fn isStringContentType(typ: []const u8) bool {
    return std.mem.indexOf(u8, typ, "fragment") != null or
        std.mem.indexOf(u8, typ, "content") != null or
        std.mem.indexOf(u8, typ, "escape") != null;
}

fn stringDelimiterLen(text: []const u8) usize {
    if (std.mem.startsWith(u8, text, "\"\"\"") and std.mem.endsWith(u8, text, "\"\"\"")) return 3;
    if (std.mem.startsWith(u8, text, "'''") and std.mem.endsWith(u8, text, "'''")) return 3;
    if (std.mem.startsWith(u8, text, "\"") and std.mem.endsWith(u8, text, "\"")) return 1;
    if (std.mem.startsWith(u8, text, "'") and std.mem.endsWith(u8, text, "'")) return 1;
    if (std.mem.startsWith(u8, text, "`") and std.mem.endsWith(u8, text, "`")) return 1;
    return 0;
}

fn matchBracketToken(node: c.TSNode, source: []const u8) ?c.TSNode {
    const token = tokenText(source, node);
    const pair = bracketPair(token) orelse return null;
    return matchSiblingToken(node, pair.open, pair.close, pair.forward);
}

const BracketPair = struct { open: []const u8, close: []const u8, forward: bool };

fn bracketPair(token: []const u8) ?BracketPair {
    if (std.mem.eql(u8, token, "(")) return .{ .open = "(", .close = ")", .forward = true };
    if (std.mem.eql(u8, token, ")")) return .{ .open = "(", .close = ")", .forward = false };
    if (std.mem.eql(u8, token, "[")) return .{ .open = "[", .close = "]", .forward = true };
    if (std.mem.eql(u8, token, "]")) return .{ .open = "[", .close = "]", .forward = false };
    if (std.mem.eql(u8, token, "{")) return .{ .open = "{", .close = "}", .forward = true };
    if (std.mem.eql(u8, token, "}")) return .{ .open = "{", .close = "}", .forward = false };
    return null;
}

fn matchSiblingToken(node: c.TSNode, open: []const u8, close: []const u8, forward: bool) ?c.TSNode {
    const parent = c.ts_node_parent(node);
    if (isNullNode(parent)) return null;
    const count = c.ts_node_child_count(parent);
    const idx = childIndex(parent, node) orelse return null;
    var depth: i32 = 1;

    if (forward) {
        var i = idx + 1;
        while (i < count) : (i += 1) {
            const child = c.ts_node_child(parent, i);
            const typ = nodeType(child);
            if (std.mem.eql(u8, typ, open)) depth += 1;
            if (std.mem.eql(u8, typ, close)) {
                depth -= 1;
                if (depth == 0) return child;
            }
        }
    } else {
        var i = idx;
        while (i > 0) {
            i -= 1;
            const child = c.ts_node_child(parent, i);
            const typ = nodeType(child);
            if (std.mem.eql(u8, typ, close)) depth += 1;
            if (std.mem.eql(u8, typ, open)) {
                depth -= 1;
                if (depth == 0) return child;
            }
        }
    }
    return null;
}

fn childIndex(parent: c.TSNode, node: c.TSNode) ?u32 {
    const count = c.ts_node_child_count(parent);
    var i: u32 = 0;
    while (i < count) : (i += 1) {
        if (c.ts_node_eq(c.ts_node_child(parent, i), node)) return i;
    }
    return null;
}

fn tokenText(source: []const u8, node: c.TSNode) []const u8 {
    const typ = nodeType(node);
    if (!c.ts_node_is_named(node) and typ.len <= 8) return typ;
    const text = nodeText(source, node);
    if (text.len <= 32) return text;
    return "";
}

fn matchKeywordToken(node: c.TSNode, source: []const u8, language_name: ?[]const u8) ?c.TSNode {
    const allow_named_keywords = languageAllowsNamedMatchKeywords(language_name);
    if (c.ts_node_is_named(node) and !allow_named_keywords) return null;

    const token = tokenText(source, node);
    if (!isKnownMatchKeyword(token)) return null;

    if (language_name) |lang| {
        if (std.mem.eql(u8, lang, "elixir") and std.mem.eql(u8, token, "end")) {
            if (matchElixirEndToHead(node, source)) |head| return head;
        }
    }

    if (matchKeywordInAncestors(node, source, token, allow_named_keywords)) |matched| return matched;
    return null;
}

fn languageAllowsNamedMatchKeywords(language_name: ?[]const u8) bool {
    const lang = language_name orelse return false;
    return std.mem.eql(u8, lang, "elixir");
}

fn isKnownMatchKeyword(token: []const u8) bool {
    return std.mem.eql(u8, token, "do") or std.mem.eql(u8, token, "end") or
        std.mem.eql(u8, token, "fn") or std.mem.eql(u8, token, "def") or
        std.mem.eql(u8, token, "defp") or std.mem.eql(u8, token, "defmodule") or
        std.mem.eql(u8, token, "if") or std.mem.eql(u8, token, "unless") or
        std.mem.eql(u8, token, "begin") or std.mem.eql(u8, token, "case") or
        std.mem.eql(u8, token, "fi") or std.mem.eql(u8, token, "done") or
        std.mem.eql(u8, token, "esac") or std.mem.eql(u8, token, "else") or
        std.mem.eql(u8, token, "elif") or std.mem.eql(u8, token, "class") or
        std.mem.eql(u8, token, "module") or std.mem.eql(u8, token, "for") or
        std.mem.eql(u8, token, "while");
}

fn matchKeywordInAncestors(node: c.TSNode, source: []const u8, token: []const u8, allow_named_keywords: bool) ?c.TSNode {
    var parent = c.ts_node_parent(node);
    while (!isNullNode(parent)) : (parent = c.ts_node_parent(parent)) {
        if (matchKeywordInNode(parent, source, node, token, allow_named_keywords)) |matched| return matched;
    }
    return null;
}

fn matchKeywordInNode(parent: c.TSNode, source: []const u8, original: c.TSNode, token: []const u8, allow_named_keywords: bool) ?c.TSNode {
    if (std.mem.eql(u8, token, "if")) {
        if (findLastToken(parent, source, original, matchesFi, allow_named_keywords)) |matched| return matched;
        if (findLastToken(parent, source, original, matchesEnd, allow_named_keywords)) |matched| return matched;
        if (findLastToken(parent, source, original, matchesPythonElse, allow_named_keywords)) |matched| return matched;
    }
    if (std.mem.eql(u8, token, "do")) {
        if (findLastToken(parent, source, original, matchesDone, allow_named_keywords)) |matched| return matched;
        if (findLastToken(parent, source, original, matchesEnd, allow_named_keywords)) |matched| return matched;
    }
    if (std.mem.eql(u8, token, "case")) {
        if (findLastToken(parent, source, original, matchesEsac, allow_named_keywords)) |matched| return matched;
        if (findLastToken(parent, source, original, matchesEnd, allow_named_keywords)) |matched| return matched;
    }
    if (isEndKeyword(token)) return findFirstToken(parent, source, original, matchesEndOpenKeyword, allow_named_keywords);
    if (std.mem.eql(u8, token, "fi")) return findFirstToken(parent, source, original, matchesIf, allow_named_keywords);
    if (std.mem.eql(u8, token, "done")) return findFirstToken(parent, source, original, matchesDo, allow_named_keywords);
    if (std.mem.eql(u8, token, "esac")) return findFirstToken(parent, source, original, matchesCase, allow_named_keywords);
    if (std.mem.eql(u8, token, "else") or std.mem.eql(u8, token, "elif")) return findFirstToken(parent, source, original, matchesIf, allow_named_keywords);
    return findLastToken(parent, source, original, matchesEnd, allow_named_keywords);
}

fn isEndKeyword(token: []const u8) bool {
    return std.mem.eql(u8, token, "end");
}

fn matchElixirEndToHead(node: c.TSNode, source: []const u8) ?c.TSNode {
    const block = c.ts_node_parent(node);
    if (isNullNode(block) or !std.mem.eql(u8, nodeType(block), "do_block")) return null;
    const owner = c.ts_node_parent(block);
    if (isNullNode(owner)) return null;
    return findFirstToken(owner, source, block, matchesElixirBlockHead, true);
}

const TokenMatcher = *const fn ([]const u8) bool;

fn findFirstToken(node: c.TSNode, source: []const u8, skip: c.TSNode, matcher: TokenMatcher, allow_named_keywords: bool) ?c.TSNode {
    if (!c.ts_node_eq(node, skip) and tokenNodeMatches(node, source, matcher, allow_named_keywords)) return node;
    const count = c.ts_node_child_count(node);
    var i: u32 = 0;
    while (i < count) : (i += 1) {
        const child = c.ts_node_child(node, i);
        if (c.ts_node_eq(child, skip)) continue;
        if (findFirstToken(child, source, skip, matcher, allow_named_keywords)) |matched| return matched;
    }
    return null;
}

fn findLastToken(node: c.TSNode, source: []const u8, skip: c.TSNode, matcher: TokenMatcher, allow_named_keywords: bool) ?c.TSNode {
    var result: ?c.TSNode = null;
    if (!c.ts_node_eq(node, skip) and tokenNodeMatches(node, source, matcher, allow_named_keywords)) result = node;
    const count = c.ts_node_child_count(node);
    var i: u32 = 0;
    while (i < count) : (i += 1) {
        const child = c.ts_node_child(node, i);
        if (c.ts_node_eq(child, skip)) continue;
        if (findLastToken(child, source, skip, matcher, allow_named_keywords)) |matched| result = matched;
    }
    return result;
}

fn tokenNodeMatches(node: c.TSNode, source: []const u8, matcher: TokenMatcher, allow_named_keywords: bool) bool {
    if (c.ts_node_is_named(node) and !allow_named_keywords) return false;
    return matcher(tokenText(source, node));
}

fn matchesEnd(token: []const u8) bool {
    return std.mem.eql(u8, token, "end");
}
fn matchesDone(token: []const u8) bool {
    return std.mem.eql(u8, token, "done");
}
fn matchesFi(token: []const u8) bool {
    return std.mem.eql(u8, token, "fi");
}
fn matchesEsac(token: []const u8) bool {
    return std.mem.eql(u8, token, "esac");
}
fn matchesIf(token: []const u8) bool {
    return std.mem.eql(u8, token, "if");
}
fn matchesDo(token: []const u8) bool {
    return std.mem.eql(u8, token, "do");
}
fn matchesCase(token: []const u8) bool {
    return std.mem.eql(u8, token, "case");
}
fn matchesPythonElse(token: []const u8) bool {
    return std.mem.eql(u8, token, "else") or std.mem.eql(u8, token, "elif");
}

fn matchesElixirBlockHead(token: []const u8) bool {
    return std.mem.eql(u8, token, "def") or std.mem.eql(u8, token, "defp") or
        std.mem.eql(u8, token, "defmodule") or std.mem.eql(u8, token, "fn") or
        std.mem.eql(u8, token, "if") or std.mem.eql(u8, token, "unless") or
        std.mem.eql(u8, token, "case") or std.mem.eql(u8, token, "for") or
        std.mem.eql(u8, token, "while");
}

fn matchesEndOpenKeyword(token: []const u8) bool {
    return matchesElixirBlockHead(token) or std.mem.eql(u8, token, "do") or
        std.mem.eql(u8, token, "begin") or std.mem.eql(u8, token, "class") or
        std.mem.eql(u8, token, "module");
}

fn matchHtmlTag(node: c.TSNode) ?c.TSNode {
    if (!std.mem.eql(u8, nodeType(node), "tag_name")) return null;
    const tag = nearestTagNode(node) orelse return null;
    const tag_type = nodeType(tag);
    if (std.mem.eql(u8, tag_type, "self_closing_tag")) return null;

    const element = c.ts_node_parent(tag);
    if (isNullNode(element)) return null;
    const want_end = std.mem.eql(u8, tag_type, "start_tag");
    const count = c.ts_node_child_count(element);
    var i: u32 = 0;
    while (i < count) : (i += 1) {
        const child = c.ts_node_child(element, i);
        const typ = nodeType(child);
        if (want_end and std.mem.eql(u8, typ, "end_tag")) return tagNameChild(child) orelse child;
        if (!want_end and std.mem.eql(u8, typ, "start_tag")) return tagNameChild(child) orelse child;
    }
    return null;
}

fn nearestTagNode(node: c.TSNode) ?c.TSNode {
    var current = node;
    while (!isNullNode(current)) : (current = c.ts_node_parent(current)) {
        const typ = nodeType(current);
        if (std.mem.eql(u8, typ, "start_tag") or std.mem.eql(u8, typ, "end_tag") or std.mem.eql(u8, typ, "self_closing_tag")) return current;
        if (std.mem.eql(u8, typ, "element")) return null;
    }
    return null;
}

fn tagNameChild(tag: c.TSNode) ?c.TSNode {
    const count = c.ts_node_child_count(tag);
    var i: u32 = 0;
    while (i < count) : (i += 1) {
        const child = c.ts_node_child(tag, i);
        if (std.mem.eql(u8, nodeType(child), "tag_name")) return child;
    }
    return null;
}

// ── Injection helpers ─────────────────────────────────────────────────────

/// Upper bound on a fence label we are willing to canonicalize. Real grammar
/// names and aliases are tiny; anything longer is not a language label and is
/// treated as no-match by the case-insensitive path.
const max_lang_label_len = 64;

/// Lowercases `raw` (ASCII) into `buf` and canonicalizes the result, mirroring
/// the Elixir path which `String.downcase`es the fence label before lookup.
///
/// Returns the canonical grammar name slice (pointing into `buf` for an
/// un-aliased label, or a static alias target). Returns null when `raw` is
/// longer than `buf`, in which case the caller treats it as no-match. `buf`
/// must outlive the returned slice and be at least `max_lang_label_len`.
fn canonicalLangNameLower(raw: []const u8, buf: []u8) ?[]const u8 {
    if (raw.len > buf.len) return null;
    const lowered = std.ascii.lowerString(buf[0..raw.len], raw);
    return canonicalLangName(lowered);
}

/// Maps short or alternate fenced-code-block labels (the kind LLMs and docs
/// emit, e.g. `js`, `c++`, `py3`) to the canonical grammar name we ship.
///
/// This mirrors `Minga.Language.Registry`'s `@grammar_aliases` on the Elixir
/// side. It is applied to injection language names (markdown fences, chat
/// replies, hover popups) before any `self.languages.get(...)` lookup so that
/// aliased fences resolve to a registered grammar and get highlighted.
///
/// `name` is expected to already be ASCII-lowercased (see
/// `canonicalLangNameLower`), so both the alias comparison here and the
/// caller's `self.languages.get(...)` lookup operate on the lowercased value:
/// `JS`/`Js`/`js` all resolve to `javascript`, and an un-aliased mixed-case
/// canonical name like `Rust` still hits the registered lowercase `rust` key.
///
/// Returns a canonical grammar name slice. Unknown or already-canonical labels
/// are returned unchanged.
fn canonicalLangName(name: []const u8) []const u8 {
    for (language_aliases.aliases) |alias| {
        if (std.mem.eql(u8, name, alias.from)) return alias.to;
    }
    return name;
}

/// Reads `#set! injection.language "..."` predicates from a query pattern.
/// Returns the language name string if found, or null.
fn getInjectionLanguagePredicate(query: *c.TSQuery, pattern_index: u32) ?[]const u8 {
    var step_count: u32 = 0;
    const steps = c.ts_query_predicates_for_pattern(query, pattern_index, &step_count);
    if (step_count == 0) return null;

    // Walk predicate steps looking for: "set!" "injection.language" "<value>"
    var i: u32 = 0;
    while (i < step_count) {
        const step = steps[i];
        if (step.type == c.TSQueryPredicateStepTypeDone) {
            i += 1;
            continue;
        }

        // Check for a "set!" string step
        if (step.type == c.TSQueryPredicateStepTypeString) {
            var len: u32 = 0;
            const str = c.ts_query_string_value_for_id(query, step.value_id, &len);
            const name = str[0..len];

            if (std.mem.eql(u8, name, "set!") and i + 2 < step_count) {
                const key_step = steps[i + 1];
                const val_step = steps[i + 2];

                if (key_step.type == c.TSQueryPredicateStepTypeString and
                    val_step.type == c.TSQueryPredicateStepTypeString)
                {
                    var key_len: u32 = 0;
                    const key_str = c.ts_query_string_value_for_id(query, key_step.value_id, &key_len);
                    const key = key_str[0..key_len];

                    if (std.mem.eql(u8, key, "injection.language")) {
                        var val_len: u32 = 0;
                        const val_str = c.ts_query_string_value_for_id(query, val_step.value_id, &val_len);
                        return val_str[0..val_len];
                    }
                }
            }
        }
        i += 1;
    }
    return null;
}

/// A byte range representing an injection region (for internal trimming).

// ── Span ordering ─────────────────────────────────────────────────────────

/// Find a capture id by name in a compiled query.
fn findCaptureId(query: ?*c.TSQuery, target: []const u8) ?u32 {
    const q = query orelse return null;
    const count = c.ts_query_capture_count(q);
    for (0..count) |i| {
        var length: u32 = 0;
        const name_ptr = c.ts_query_capture_name_for_id(q, @intCast(i), &length);
        if (std.mem.eql(u8, name_ptr[0..length], target)) return @intCast(i);
    }
    return null;
}

/// Puts collected spans in the order a highlight result promises: start_byte ASC, layer DESC, pattern_index DESC,
/// end_byte ASC, and spans equal in all four keep the order the query cursor captured them in.
///
/// In the shipped queries, spans equal in all four come from one match of one pattern: either one node captured under
/// several names, such as `(comment) @comment @spell` or Elixir's `doc` identifier as `@_identifier` and
/// `@comment.documentation`, or a node and its only child with the same bytes, such as Clojure's `sym_lit` as
/// `@keyword.function` and its `sym_name` as `@_keyword.function.name`. The cursor yields the captures of a match in
/// the order of the pattern's steps, parent before child, and a step's names in the order the pattern lists them, so
/// their order depends only on the query. The sort is stable for that reason: an unstable sort orders them by where
/// they happen to land in the whole slice, which changes with distant edits and makes the editor see lines as changed
/// that are not. The painter lets the first of equal records win, so this order also decides which of two visible
/// names paints.
///
/// A stream that is already in order is left alone, which is exactly what the stable sort would produce.
fn sortSpans(spans: []Span) void {
    if (spansAreSorted(spans)) return;
    std.mem.sort(Span, spans, {}, spanLessThan);
}

fn spansAreSorted(spans: []const Span) bool {
    if (spans.len < 2) return true;
    var i: usize = 1;
    while (i < spans.len) : (i += 1) {
        if (spanLessThan({}, spans[i], spans[i - 1])) return false;
    }
    return true;
}

/// Comparator for highlight spans.
/// Order: start_byte ASC, layer DESC, pattern_index DESC, end_byte ASC; spans equal in all four compare equal, and
/// `sortSpans` keeps their capture order.
/// This ensures injection spans (higher layer) win over outer spans at the
/// same byte position, and within a layer the most specific pattern wins.
fn spanLessThan(_: void, a: Span, b: Span) bool {
    if (a.start_byte != b.start_byte) return a.start_byte < b.start_byte;
    if (a.layer != b.layer) return a.layer > b.layer;
    if (a.pattern_index != b.pattern_index) return a.pattern_index > b.pattern_index;
    return a.end_byte < b.end_byte;
}

// ── Compiled-in grammar registry ──────────────────────────────────────────

// Extern declarations for all compiled-in grammars.
extern fn tree_sitter_elixir() ?*const c.TSLanguage;
extern fn tree_sitter_heex() ?*const c.TSLanguage;
extern fn tree_sitter_json() ?*const c.TSLanguage;
extern fn tree_sitter_yaml() ?*const c.TSLanguage;
extern fn tree_sitter_toml() ?*const c.TSLanguage;
extern fn tree_sitter_markdown() ?*const c.TSLanguage;
extern fn tree_sitter_markdown_inline() ?*const c.TSLanguage;
extern fn tree_sitter_ruby() ?*const c.TSLanguage;
extern fn tree_sitter_javascript() ?*const c.TSLanguage;
extern fn tree_sitter_typescript() ?*const c.TSLanguage;
extern fn tree_sitter_tsx() ?*const c.TSLanguage;
extern fn tree_sitter_go() ?*const c.TSLanguage;
extern fn tree_sitter_rust() ?*const c.TSLanguage;
extern fn tree_sitter_zig() ?*const c.TSLanguage;
extern fn tree_sitter_erlang() ?*const c.TSLanguage;
extern fn tree_sitter_bash() ?*const c.TSLanguage;
extern fn tree_sitter_c() ?*const c.TSLanguage;
extern fn tree_sitter_cpp() ?*const c.TSLanguage;
extern fn tree_sitter_html() ?*const c.TSLanguage;
extern fn tree_sitter_css() ?*const c.TSLanguage;
extern fn tree_sitter_lua() ?*const c.TSLanguage;
extern fn tree_sitter_python() ?*const c.TSLanguage;
extern fn tree_sitter_kotlin() ?*const c.TSLanguage;
extern fn tree_sitter_gleam() ?*const c.TSLanguage;
extern fn tree_sitter_java() ?*const c.TSLanguage;
extern fn tree_sitter_c_sharp() ?*const c.TSLanguage;
extern fn tree_sitter_php_only() ?*const c.TSLanguage;
extern fn tree_sitter_dockerfile() ?*const c.TSLanguage;
extern fn tree_sitter_hcl() ?*const c.TSLanguage;
extern fn tree_sitter_scss() ?*const c.TSLanguage;
extern fn tree_sitter_graphql() ?*const c.TSLanguage;
extern fn tree_sitter_nix() ?*const c.TSLanguage;
extern fn tree_sitter_ocaml() ?*const c.TSLanguage;
extern fn tree_sitter_haskell() ?*const c.TSLanguage;
extern fn tree_sitter_scala() ?*const c.TSLanguage;
extern fn tree_sitter_r() ?*const c.TSLanguage;
extern fn tree_sitter_dart() ?*const c.TSLanguage;
extern fn tree_sitter_make() ?*const c.TSLanguage;
extern fn tree_sitter_diff() ?*const c.TSLanguage;
extern fn tree_sitter_elisp() ?*const c.TSLanguage;
extern fn tree_sitter_clojure() ?*const c.TSLanguage;
extern fn tree_sitter_objc() ?*const c.TSLanguage;
extern fn tree_sitter_sql() ?*const c.TSLanguage;
extern fn tree_sitter_xml() ?*const c.TSLanguage;
extern fn tree_sitter_ini() ?*const c.TSLanguage;
extern fn tree_sitter_swift() ?*const c.TSLanguage;
extern fn tree_sitter_vim() ?*const c.TSLanguage;
extern fn tree_sitter_proto() ?*const c.TSLanguage;
extern fn tree_sitter_fish() ?*const c.TSLanguage;
extern fn tree_sitter_perl() ?*const c.TSLanguage;

/// Helper to resolve a highlight query via the query_loader, which handles
/// `; inherits:` directives at comptime. All parent queries are prepended
/// automatically before the query reaches ts_query_new.
fn ql(comptime name: []const u8) ?[]const u8 {
    return comptime query_loader.resolve(name, .highlights);
}

/// Helper to resolve an injection query via the query_loader.
fn qlInj(comptime name: []const u8) ?[]const u8 {
    return comptime query_loader.resolve(name, .injections);
}

/// Helper to resolve a fold query via the query_loader.
fn qlFold(comptime name: []const u8) ?[]const u8 {
    return comptime query_loader.resolve(name, .folds);
}

/// Helper to resolve an indent query via the query_loader.
fn qlIndent(comptime name: []const u8) ?[]const u8 {
    return comptime query_loader.resolve(name, .indents);
}

/// Helper to resolve a textobjects query via the query_loader.
fn qlTextobj(comptime name: []const u8) ?[]const u8 {
    return comptime query_loader.resolve(name, .textobjects);
}

/// Helper to resolve a tags query via the query_loader.
fn qlTags(comptime name: []const u8) ?[]const u8 {
    return comptime query_loader.resolve(name, .tags);
}

pub const builtin_grammars = [_]BuiltinGrammar{
    .{ .name = "elixir", .func = tree_sitter_elixir, .query = ql("elixir"), .injection_query = qlInj("elixir"), .fold_query = qlFold("elixir"), .indent_query = qlIndent("elixir"), .textobject_query = qlTextobj("elixir"), .tags_query = qlTags("elixir") },
    .{ .name = "heex", .func = tree_sitter_heex },
    .{ .name = "json", .func = tree_sitter_json, .query = ql("json"), .fold_query = qlFold("json"), .indent_query = qlIndent("json") },
    .{ .name = "yaml", .func = tree_sitter_yaml, .query = ql("yaml"), .fold_query = qlFold("yaml"), .indent_query = qlIndent("yaml") },
    .{ .name = "toml", .func = tree_sitter_toml, .query = ql("toml"), .fold_query = qlFold("toml") },
    .{ .name = "markdown", .func = tree_sitter_markdown, .query = ql("markdown"), .injection_query = qlInj("markdown"), .fold_query = qlFold("markdown") },
    .{ .name = "markdown_inline", .func = tree_sitter_markdown_inline, .query = ql("markdown_inline"), .injection_query = qlInj("markdown_inline") },
    .{ .name = "ruby", .func = tree_sitter_ruby, .query = ql("ruby"), .fold_query = qlFold("ruby"), .indent_query = qlIndent("ruby"), .textobject_query = qlTextobj("ruby"), .tags_query = qlTags("ruby") },
    .{ .name = "javascript", .func = tree_sitter_javascript, .query = ql("javascript"), .injection_query = qlInj("javascript"), .fold_query = qlFold("javascript"), .indent_query = qlIndent("javascript"), .textobject_query = qlTextobj("javascript"), .tags_query = qlTags("javascript") },
    .{ .name = "typescript", .func = tree_sitter_typescript, .query = ql("typescript"), .fold_query = qlFold("typescript"), .indent_query = qlIndent("typescript"), .textobject_query = qlTextobj("typescript"), .tags_query = qlTags("typescript") },
    .{ .name = "tsx", .func = tree_sitter_tsx, .query = ql("tsx"), .fold_query = qlFold("tsx"), .textobject_query = qlTextobj("tsx"), .tags_query = qlTags("tsx") },
    .{ .name = "go", .func = tree_sitter_go, .query = ql("go"), .fold_query = qlFold("go"), .indent_query = qlIndent("go"), .textobject_query = qlTextobj("go"), .tags_query = qlTags("go") },
    .{ .name = "rust", .func = tree_sitter_rust, .query = ql("rust"), .injection_query = qlInj("rust"), .fold_query = qlFold("rust"), .indent_query = qlIndent("rust"), .textobject_query = qlTextobj("rust"), .tags_query = qlTags("rust") },
    .{ .name = "zig", .func = tree_sitter_zig, .query = ql("zig"), .injection_query = qlInj("zig"), .fold_query = qlFold("zig"), .indent_query = qlIndent("zig"), .textobject_query = qlTextobj("zig") },
    .{ .name = "erlang", .func = tree_sitter_erlang, .query = ql("erlang"), .fold_query = qlFold("erlang") },
    .{ .name = "bash", .func = tree_sitter_bash, .query = ql("bash"), .fold_query = qlFold("bash"), .indent_query = qlIndent("bash"), .textobject_query = qlTextobj("bash") },
    .{ .name = "c", .func = tree_sitter_c, .query = ql("c"), .fold_query = qlFold("c"), .indent_query = qlIndent("c"), .textobject_query = qlTextobj("c"), .tags_query = qlTags("c") },
    .{ .name = "cpp", .func = tree_sitter_cpp, .query = ql("cpp"), .injection_query = qlInj("cpp"), .fold_query = qlFold("cpp"), .indent_query = qlIndent("cpp"), .textobject_query = qlTextobj("cpp"), .tags_query = qlTags("cpp") },
    .{ .name = "html", .func = tree_sitter_html, .query = ql("html"), .injection_query = qlInj("html"), .fold_query = qlFold("html") },
    .{ .name = "css", .func = tree_sitter_css, .query = ql("css"), .fold_query = qlFold("css"), .indent_query = qlIndent("css") },
    .{ .name = "lua", .func = tree_sitter_lua, .query = ql("lua"), .injection_query = qlInj("lua"), .fold_query = qlFold("lua"), .indent_query = qlIndent("lua"), .textobject_query = qlTextobj("lua"), .tags_query = qlTags("lua") },
    .{ .name = "python", .func = tree_sitter_python, .query = ql("python"), .fold_query = qlFold("python"), .indent_query = qlIndent("python"), .textobject_query = qlTextobj("python"), .tags_query = qlTags("python") },
    .{ .name = "kotlin", .func = tree_sitter_kotlin, .query = ql("kotlin"), .fold_query = qlFold("kotlin"), .indent_query = qlIndent("kotlin"), .textobject_query = qlTextobj("kotlin") },
    .{ .name = "gleam", .func = tree_sitter_gleam, .query = ql("gleam"), .injection_query = qlInj("gleam"), .fold_query = qlFold("gleam"), .tags_query = qlTags("gleam") },
    .{ .name = "java", .func = tree_sitter_java, .query = ql("java"), .fold_query = qlFold("java"), .indent_query = qlIndent("java"), .textobject_query = qlTextobj("java") },
    .{ .name = "c_sharp", .func = tree_sitter_c_sharp, .query = ql("c_sharp"), .tags_query = qlTags("c_sharp") },
    .{ .name = "php", .func = tree_sitter_php_only, .query = ql("php"), .fold_query = qlFold("php") },
    .{ .name = "dockerfile", .func = tree_sitter_dockerfile, .query = ql("dockerfile") },
    .{ .name = "hcl", .func = tree_sitter_hcl, .query = ql("hcl") },
    .{ .name = "scss", .func = tree_sitter_scss, .query = ql("scss"), .fold_query = qlFold("scss") },
    .{ .name = "graphql", .func = tree_sitter_graphql, .query = ql("graphql") },
    .{ .name = "nix", .func = tree_sitter_nix, .query = ql("nix"), .fold_query = qlFold("nix"), .indent_query = qlIndent("nix"), .textobject_query = qlTextobj("nix"), .tags_query = qlTags("nix") },
    .{ .name = "ocaml", .func = tree_sitter_ocaml, .query = ql("ocaml"), .fold_query = qlFold("ocaml"), .indent_query = qlIndent("ocaml"), .tags_query = qlTags("ocaml") },
    .{ .name = "haskell", .func = tree_sitter_haskell, .query = ql("haskell"), .fold_query = qlFold("haskell"), .textobject_query = qlTextobj("haskell") },
    .{ .name = "scala", .func = tree_sitter_scala, .query = ql("scala"), .fold_query = qlFold("scala"), .indent_query = qlIndent("scala"), .textobject_query = qlTextobj("scala"), .tags_query = qlTags("scala") },
    .{ .name = "r", .func = tree_sitter_r, .query = ql("r"), .tags_query = qlTags("r") },
    .{ .name = "dart", .func = tree_sitter_dart, .query = ql("dart"), .fold_query = qlFold("dart"), .indent_query = qlIndent("dart"), .textobject_query = qlTextobj("dart") },
    .{ .name = "make", .func = tree_sitter_make, .query = ql("make"), .fold_query = qlFold("make") },
    .{ .name = "diff", .func = tree_sitter_diff, .query = ql("diff"), .fold_query = qlFold("diff") },
    .{ .name = "elisp", .func = tree_sitter_elisp, .query = ql("elisp"), .tags_query = qlTags("elisp") },
    .{ .name = "clojure", .func = tree_sitter_clojure, .query = ql("clojure") },
    .{ .name = "objc", .func = tree_sitter_objc, .query = ql("objc") },
    .{ .name = "sql", .func = tree_sitter_sql, .query = ql("sql"), .fold_query = qlFold("sql"), .indent_query = qlIndent("sql"), .textobject_query = qlTextobj("sql") },
    .{ .name = "xml", .func = tree_sitter_xml, .query = ql("xml"), .injection_query = qlInj("xml"), .fold_query = qlFold("xml"), .indent_query = qlIndent("xml"), .textobject_query = qlTextobj("xml") },
    .{ .name = "ini", .func = tree_sitter_ini, .query = ql("ini"), .fold_query = qlFold("ini"), .indent_query = qlIndent("ini"), .textobject_query = qlTextobj("ini") },
    .{ .name = "swift", .func = tree_sitter_swift, .query = ql("swift"), .injection_query = qlInj("swift"), .fold_query = qlFold("swift"), .indent_query = qlIndent("swift"), .textobject_query = qlTextobj("swift") },
    .{ .name = "vim", .func = tree_sitter_vim, .query = ql("vim"), .injection_query = qlInj("vim"), .fold_query = qlFold("vim"), .indent_query = qlIndent("vim"), .textobject_query = qlTextobj("vim") },
    .{ .name = "protobuf", .func = tree_sitter_proto, .query = ql("protobuf"), .injection_query = qlInj("protobuf"), .fold_query = qlFold("protobuf"), .indent_query = qlIndent("protobuf"), .textobject_query = qlTextobj("protobuf") },
    .{ .name = "fish", .func = tree_sitter_fish, .query = ql("fish"), .injection_query = qlInj("fish"), .indent_query = qlIndent("fish"), .textobject_query = qlTextobj("fish") },
    .{ .name = "perl", .func = tree_sitter_perl, .query = ql("perl"), .injection_query = qlInj("perl"), .fold_query = qlFold("perl"), .indent_query = qlIndent("perl"), .textobject_query = qlTextobj("perl") },
};

// ── Tests ─────────────────────────────────────────────────────────────────

test "highlighter: init registers all grammars" {
    var hl = try Highlighter.init(std.testing.allocator);
    defer hl.deinit();

    try std.testing.expect(hl.languages.count() == builtin_grammars.len);
    try std.testing.expect(hl.languages.get("elixir") != null);
    try std.testing.expect(hl.languages.get("zig") != null);
    try std.testing.expect(hl.languages.get("nonexistent") == null);
}

test "highlighter: canonicalLangName resolves aliases to shipped grammars" {
    // Aliased fence labels resolve to the canonical grammar name.
    try std.testing.expectEqualStrings("javascript", canonicalLangName("js"));
    try std.testing.expectEqualStrings("javascript", canonicalLangName("jsx"));
    try std.testing.expectEqualStrings("typescript", canonicalLangName("ts"));
    try std.testing.expectEqualStrings("bash", canonicalLangName("sh"));
    try std.testing.expectEqualStrings("bash", canonicalLangName("shell"));
    try std.testing.expectEqualStrings("bash", canonicalLangName("zsh"));
    try std.testing.expectEqualStrings("cpp", canonicalLangName("c++"));
    try std.testing.expectEqualStrings("c", canonicalLangName("h"));
    try std.testing.expectEqualStrings("c_sharp", canonicalLangName("cs"));
    try std.testing.expectEqualStrings("ruby", canonicalLangName("rb"));
    try std.testing.expectEqualStrings("yaml", canonicalLangName("yml"));
    try std.testing.expectEqualStrings("python", canonicalLangName("py3"));
    try std.testing.expectEqualStrings("go", canonicalLangName("golang"));
    try std.testing.expectEqualStrings("rust", canonicalLangName("rs"));
    try std.testing.expectEqualStrings("kotlin", canonicalLangName("kt"));

    // Already-canonical and unknown labels pass through unchanged.
    try std.testing.expectEqualStrings("elixir", canonicalLangName("elixir"));
    try std.testing.expectEqualStrings("nonexistent", canonicalLangName("nonexistent"));

    // Case-insensitive resolution via the lowercasing helper: aliases hit
    // regardless of case, and un-aliased mixed-case canonical names lowercase
    // to the registered key.
    var lbuf: [max_lang_label_len]u8 = undefined;
    try std.testing.expectEqualStrings("javascript", canonicalLangNameLower("JS", &lbuf).?);
    try std.testing.expectEqualStrings("javascript", canonicalLangNameLower("Js", &lbuf).?);
    try std.testing.expectEqualStrings("bash", canonicalLangNameLower("Bash", &lbuf).?);
    try std.testing.expectEqualStrings("cpp", canonicalLangNameLower("C++", &lbuf).?);
    try std.testing.expectEqualStrings("rust", canonicalLangNameLower("Rust", &lbuf).?);
    try std.testing.expectEqualStrings("go", canonicalLangNameLower("Go", &lbuf).?);
    // Labels longer than the buffer are treated as no-match.
    const too_long: [max_lang_label_len + 1]u8 = @splat('a');
    try std.testing.expect(canonicalLangNameLower(&too_long, &lbuf) == null);

    // Every alias target must be a grammar we actually register.
    var hl = try Highlighter.init(std.testing.allocator);
    defer hl.deinit();
    for (language_aliases.targets) |t| {
        try std.testing.expect(hl.languages.get(t) != null);
    }
}

test "highlighter: setLanguage" {
    var hl = try Highlighter.init(std.testing.allocator);
    defer hl.deinit();

    try std.testing.expect(hl.setLanguage("elixir"));
    try std.testing.expect(hl.current_language != null);
    try std.testing.expect(!hl.setLanguage("nonexistent"));
}

test "highlighter: parse Elixir source" {
    var hl = try Highlighter.init(std.testing.allocator);
    defer hl.deinit();

    try std.testing.expect(hl.setLanguage("elixir"));
    try hl.parse("defmodule Foo do\n  def bar, do: :ok\nend\n");

    try std.testing.expect(hl.tree != null);
}

test "highlighter: parse and highlight Elixir" {
    var hl = try Highlighter.init(std.testing.allocator);
    defer hl.deinit();

    try std.testing.expect(hl.setLanguage("elixir"));

    const source = "defmodule Foo do\n  def bar, do: :ok\nend\n";
    try hl.parse(source);

    // Minimal Elixir highlight query for testing
    const query_source =
        \\(call target: (identifier) @keyword
        \\  (#match? @keyword "^(defmodule|def|defp|do|end)$"))
        \\(atom) @string.special.symbol
    ;
    try hl.setHighlightQuery(query_source);

    var result = try hl.highlight();
    defer result.deinit();

    // Should have some spans and capture names
    try std.testing.expect(result.spans.len > 0);
    try std.testing.expect(result.capture_names.len > 0);

    // Verify at least one span covers "defmodule" (bytes 0-9)
    var found_defmodule = false;
    for (result.spans) |span| {
        if (span.start_byte == 0 and span.end_byte == 9) {
            found_defmodule = true;
            break;
        }
    }
    try std.testing.expect(found_defmodule);
}

test "highlighter: parse JSON" {
    var hl = try Highlighter.init(std.testing.allocator);
    defer hl.deinit();

    try std.testing.expect(hl.setLanguage("json"));
    try hl.parse("{\"key\": 42}");
    try std.testing.expect(hl.tree != null);
}

test "highlighter: missing grammar languages parse and highlight" {
    const Sample = struct {
        name: []const u8,
        source: []const u8,
        require_structural_queries: bool = false,
    };
    const samples = [_]Sample{
        .{ .name = "sql", .source = "SELECT id, name FROM users WHERE active = true;\n", .require_structural_queries = true },
        .{ .name = "xml", .source = "<root><item name=\"one\">value</item></root>\n", .require_structural_queries = true },
        .{ .name = "ini", .source = "[core]\neditor = minga\n", .require_structural_queries = true },
        .{ .name = "swift", .source = "func greet(name: String) { print(name) }\n", .require_structural_queries = true },
        .{ .name = "vim", .source = "function! Test()\n  echo \"hi\"\nendfunction\n", .require_structural_queries = true },
        .{ .name = "protobuf", .source = "syntax = \"proto3\";\nmessage User { string name = 1; }\n" },
        .{ .name = "fish", .source = "function greet\n  echo hi\nend\n" },
        .{ .name = "perl", .source = "sub greet { print \"hi\"; }\n" },
    };

    for (samples) |sample| {
        var hl = try Highlighter.init(std.testing.allocator);
        defer hl.deinit();

        try std.testing.expect(hl.setLanguage(sample.name));
        try std.testing.expect(hl.query != null);
        if (sample.require_structural_queries) {
            try std.testing.expect(hl.fold_query != null);
            hl.ensureIndentQuery();
            hl.ensureTextobjects();
            try std.testing.expect(hl.indent_query != null);
            try std.testing.expect(hl.textobjects != null);
        }

        try hl.parse(sample.source);
        var result = try hl.highlightWithInjections(null);
        defer result.deinit();
        try std.testing.expect(result.spans.len > 0);
    }
}

test "highlighter: new indent queries use supported captures" {
    var sql = try Highlighter.init(std.testing.allocator);
    defer sql.deinit();

    try std.testing.expect(sql.setLanguage("sql"));
    try sql.parse("SELECT\n  id\nFROM users;\n");
    try std.testing.expect(sql.computeIndent(1) > 0);

    var swift = try Highlighter.init(std.testing.allocator);
    defer swift.deinit();

    try std.testing.expect(swift.setLanguage("swift"));
    try swift.parse("class Greeter {\n  let name = \"Minga\"\n}\n");
    try std.testing.expect(swift.computeIndent(1) > 0);

    try std.testing.expect(swift.setLanguage("swift"));
    try swift.parse("struct Box<\n  T\n> {\n}\n");
    try std.testing.expect(swift.computeIndent(1) > 0);
    try std.testing.expectEqual(@as(i32, 0), swift.computeIndent(2));
}

test "highlighter: SQL numeric predicates classify integer and float literals" {
    var hl = try Highlighter.init(std.testing.allocator);
    defer hl.deinit();

    try std.testing.expect(hl.setLanguage("sql"));

    const source = "SELECT 42, 3.14, 'x';\n";
    try hl.parse(source);

    var result = try hl.highlightWithInjections(null);
    defer result.deinit();

    var number_id: ?u16 = null;
    var float_id: ?u16 = null;
    for (result.capture_names, 0..) |name, i| {
        if (std.mem.eql(u8, name, "number")) number_id = @intCast(i);
        if (std.mem.eql(u8, name, "float")) float_id = @intCast(i);
    }

    try std.testing.expect(number_id != null);
    try std.testing.expect(float_id != null);

    const integer_start = std.mem.indexOf(u8, source, "42") orelse unreachable;
    const float_start = std.mem.indexOf(u8, source, "3.14") orelse unreachable;

    var found_integer = false;
    var found_float = false;
    for (result.spans) |span| {
        if (span.start_byte == integer_start and span.end_byte == integer_start + 2 and span.capture_id == number_id.?) {
            found_integer = true;
        }
        if (span.start_byte == float_start and span.end_byte == float_start + 4 and span.capture_id == float_id.?) {
            found_float = true;
        }
    }

    try std.testing.expect(found_integer);
    try std.testing.expect(found_float);
}

test "highlighter: Perl shebang predicate does not tag ordinary first comments as preproc" {
    var hl = try Highlighter.init(std.testing.allocator);
    defer hl.deinit();

    try std.testing.expect(hl.setLanguage("perl"));

    const comment_source = "# ordinary comment\nsub greet { print \"hi\"; }\n";
    try hl.parse(comment_source);

    var comment_result = try hl.highlightWithInjections(null);
    defer comment_result.deinit();

    var preproc_id: ?u16 = null;
    for (comment_result.capture_names, 0..) |name, i| {
        if (std.mem.eql(u8, name, "preproc")) preproc_id = @intCast(i);
    }
    try std.testing.expect(preproc_id != null);

    for (comment_result.spans) |span| {
        if (span.start_byte == 0 and span.capture_id == preproc_id.?) {
            return error.OrdinaryCommentTaggedAsPreproc;
        }
    }

    try std.testing.expect(hl.setLanguage("perl"));

    const shebang_source = "#!/usr/bin/env perl\nsub greet { print \"hi\"; }\n";
    try hl.parse(shebang_source);

    var shebang_result = try hl.highlightWithInjections(null);
    defer shebang_result.deinit();

    preproc_id = null;
    for (shebang_result.capture_names, 0..) |name, i| {
        if (std.mem.eql(u8, name, "preproc")) preproc_id = @intCast(i);
    }
    try std.testing.expect(preproc_id != null);

    const shebang_end = std.mem.indexOf(u8, shebang_source, "\n") orelse unreachable;
    var found_shebang = false;
    for (shebang_result.spans) |span| {
        if (span.start_byte == 0 and span.end_byte == shebang_end and span.capture_id == preproc_id.?) {
            found_shebang = true;
        }
    }
    try std.testing.expect(found_shebang);
}

test "highlighter: structural nav parent moves from function body to function declaration" {
    var hl = try Highlighter.init(std.testing.allocator);
    defer hl.deinit();

    try std.testing.expect(hl.setLanguage("javascript"));
    try hl.parse("function add(a, b) {\n  return a + b;\n}\n");

    const result = hl.structuralNav(0, 20, .parent) orelse return error.NoMatch;
    try std.testing.expectEqual(@as(u32, 0), result.start_row);
    try std.testing.expectEqual(@as(u32, 0), result.start_col);
    try std.testing.expectEqualStrings("function_declaration", result.type_name);
}

test "highlighter: structural nav first child moves from function to name" {
    var hl = try Highlighter.init(std.testing.allocator);
    defer hl.deinit();

    try std.testing.expect(hl.setLanguage("javascript"));
    try hl.parse("function add(a, b) { return a + b; }");

    const result = hl.structuralNav(0, 0, .first_child) orelse return error.NoMatch;
    try std.testing.expectEqual(@as(u32, 0), result.start_row);
    try std.testing.expectEqual(@as(u32, 9), result.start_col);
    try std.testing.expectEqualStrings("identifier", result.type_name);
}

test "highlighter: structural nav next and previous siblings move between arguments" {
    var hl = try Highlighter.init(std.testing.allocator);
    defer hl.deinit();

    try std.testing.expect(hl.setLanguage("javascript"));
    try hl.parse("f(a, b, c);");

    const next = hl.structuralNav(0, 2, .next_sibling) orelse return error.NoMatch;
    try std.testing.expectEqual(@as(u32, 0), next.start_row);
    try std.testing.expectEqual(@as(u32, 5), next.start_col);
    try std.testing.expectEqualStrings("identifier", next.type_name);

    const prev = hl.structuralNav(0, 8, .prev_sibling) orelse return error.NoMatch;
    try std.testing.expectEqual(@as(u32, 0), prev.start_row);
    try std.testing.expectEqual(@as(u32, 5), prev.start_col);
    try std.testing.expectEqualStrings("identifier", prev.type_name);
}

test "highlighter: structural nav ancestors walk outward from the node at the point" {
    var hl = try Highlighter.init(std.testing.allocator);
    defer hl.deinit();

    try std.testing.expect(hl.setLanguage("javascript"));
    try hl.parse("f(a, b, c);");

    const base = protocol.StructuralNavAction.ancestor_base;
    const self_node = hl.structuralNav(0, 2, @fromBackingInt(@intCast(base))) orelse return error.NoMatch;
    try std.testing.expectEqualStrings("identifier", self_node.type_name);
    try std.testing.expectEqual(@as(u32, 2), self_node.start_col);
    try std.testing.expectEqual(@as(u32, 3), self_node.end_col);

    const args = hl.structuralNav(0, 2, @fromBackingInt(@intCast(base + 1))) orelse return error.NoMatch;
    try std.testing.expectEqualStrings("arguments", args.type_name);

    const call = hl.structuralNav(0, 2, @fromBackingInt(@intCast(base + 2))) orelse return error.NoMatch;
    try std.testing.expectEqualStrings("call_expression", call.type_name);

    try std.testing.expect(hl.structuralNav(0, 2, @fromBackingInt(@intCast(base + 10))) == null);
}

test "highlighter: a dynamic language stays registered after the caller's name buffer is reused" {
    var hl = try Highlighter.init(std.testing.allocator);
    defer hl.deinit();

    const json = hl.languages.get("json") orelse return error.MissingGrammar;

    // The parser passes a slice of a protocol frame, then frees the frame.
    const frame = try std.testing.allocator.dupe(u8, "jsondyn");
    try hl.registerDynamicLanguage(frame, json);
    @memset(frame, 'x');
    std.testing.allocator.free(frame);

    try std.testing.expect(hl.setLanguage("jsondyn"));
    try hl.parse("{\"a\": [1, 2]}");
    try std.testing.expect(hl.tree != null);
}

test "highlighter: a registered language name keeps its first language" {
    var hl = try Highlighter.init(std.testing.allocator);
    defer hl.deinit();

    const json = hl.languages.get("json") orelse return error.MissingGrammar;
    const zig_lang = hl.languages.get("zig") orelse return error.MissingGrammar;

    // Loading the same library again is accepted and changes nothing.
    try hl.registerDynamicLanguage("reloaded", json);
    try hl.registerDynamicLanguage("reloaded", json);
    try std.testing.expectEqual(@as(usize, 1), hl.dynamic_language_names.items.len);

    // Queries and trees cached for a name belong to its first language, so another language is refused.
    try std.testing.expectError(error.LanguageAlreadyRegistered, hl.registerDynamicLanguage("reloaded", zig_lang));
    try std.testing.expectError(error.LanguageAlreadyRegistered, hl.registerDynamicLanguage("json", zig_lang));
    try std.testing.expect(hl.languages.get("reloaded").? == json);
    try std.testing.expect(hl.languages.get("json").? == json);
}

test "highlighter: loadGrammar rejects a name too long for its symbol without loading anything" {
    var hl = try Highlighter.init(std.testing.allocator);
    defer hl.deinit();

    // "tree_sitter_" plus 244 bytes fills the symbol buffer and leaves no room for the terminator.
    const name: [244]u8 = @splat('n');
    try std.testing.expectError(error.NameTooLong, hl.loadGrammar(&name, "/nonexistent/lib.dylib"));
    try std.testing.expectError(error.LibraryLoadFailed, hl.loadGrammar(name[0..243], "/nonexistent/lib.dylib"));
}

test "highlighter: the active language name does not borrow the caller's buffer" {
    var hl = try Highlighter.init(std.testing.allocator);
    defer hl.deinit();

    // A buffer owns its language name and frees it when it closes or changes language.
    const buffer_name = try std.testing.allocator.dupe(u8, "json");
    try std.testing.expect(hl.setLanguage(buffer_name));
    @memset(buffer_name, 'x');
    std.testing.allocator.free(buffer_name);

    try std.testing.expectEqualStrings("json", hl.current_language_name.?);
}

test "highlighter: only grammar ABI versions this runtime supports are accepted" {
    try std.testing.expect(!languageAbiSupported(0));
    try std.testing.expect(!languageAbiSupported(c.TREE_SITTER_MIN_COMPATIBLE_LANGUAGE_VERSION - 1));
    try std.testing.expect(languageAbiSupported(c.TREE_SITTER_MIN_COMPATIBLE_LANGUAGE_VERSION));
    try std.testing.expect(languageAbiSupported(c.TREE_SITTER_LANGUAGE_VERSION));
    try std.testing.expect(!languageAbiSupported(c.TREE_SITTER_LANGUAGE_VERSION + 1));
}

test "highlighter: only grammars whose symbols fit a 16-bit symbol are accepted" {
    try std.testing.expect(languageSymbolsFit(0));
    try std.testing.expect(languageSymbolsFit(std.math.maxInt(u16)));
    try std.testing.expect(!languageSymbolsFit(@as(u32, std.math.maxInt(u16)) + 1));
    try std.testing.expect(!languageSymbolsFit(std.math.maxInt(u32)));
}

test "highlighter: every bundled grammar's symbols fit a 16-bit symbol" {
    var hl = try Highlighter.init(std.testing.allocator);
    defer hl.deinit();
    var languages = hl.languages.iterator();
    var checked: usize = 0;
    while (languages.next()) |entry| : (checked += 1) {
        errdefer std.debug.print("{s} has {d} symbols\n", .{ entry.key_ptr.*, c.ts_language_symbol_count(entry.value_ptr.*) });
        try std.testing.expect(languageSymbolsFit(c.ts_language_symbol_count(entry.value_ptr.*)));
    }
    try std.testing.expect(checked > 0);
}

test "highlighter: requests at the largest row and column answer without a result" {
    var hl = try Highlighter.init(std.testing.allocator);
    defer hl.deinit();

    try std.testing.expect(hl.setLanguage("elixir"));
    try hl.parse("defmodule A do\n  def f(x), do: x + 1\nend\n");

    const max = std.math.maxInt(u32);
    try std.testing.expectEqual(@as(i32, 0), hl.computeIndent(max));
    try std.testing.expect(hl.findMatchingItem(0, max) == null);
    try std.testing.expect(hl.findMatchingItem(max, max) == null);
    try std.testing.expect(hl.structuralNav(max, max, .parent) == null);
    try std.testing.expect(hl.findTextobject(max, max, "function.outer") == null);
    try std.testing.expectEqualStrings("elixir", hl.languageAt(&.{}, max).?);
}

test "highlighter: structural nav returns null when no target exists" {
    var hl = try Highlighter.init(std.testing.allocator);
    defer hl.deinit();

    try std.testing.expect(hl.setLanguage("javascript"));
    try hl.parse("function add(a, b) { return a + b; }");

    try std.testing.expect(hl.structuralNav(0, 0, .parent) == null);
    try std.testing.expect(hl.structuralNav(0, 9, .prev_sibling) == null);
}

test "highlighter: match item finds structural brackets" {
    var hl = try Highlighter.init(std.testing.allocator);
    defer hl.deinit();

    try std.testing.expect(hl.setLanguage("javascript"));
    try hl.parse("const x = (1 + 2);");

    const result = hl.findMatchingItem(0, 10) orelse return error.NoMatch;
    try std.testing.expectEqual(@as(u32, 0), result.row);
    try std.testing.expectEqual(@as(u32, 16), result.col);
}

test "highlighter: match item ignores unrelated separators" {
    var hl = try Highlighter.init(std.testing.allocator);
    defer hl.deinit();

    try std.testing.expect(hl.setLanguage("javascript"));
    try hl.parse("foo(a, b, c);");

    try std.testing.expect(hl.findMatchingItem(0, 5) == null);
}

test "highlighter: match item ignores brackets inside strings and comments" {
    var hl = try Highlighter.init(std.testing.allocator);
    defer hl.deinit();

    try std.testing.expect(hl.setLanguage("javascript"));
    try hl.parse("const s = \"(\"; // )\nconst x = (1);\n");

    try std.testing.expect(hl.findMatchingItem(0, 11) == null);
    try std.testing.expect(hl.findMatchingItem(0, 18) == null);

    const result = hl.findMatchingItem(1, 10) orelse return error.NoMatch;
    try std.testing.expectEqual(@as(u32, 1), result.row);
    try std.testing.expectEqual(@as(u32, 12), result.col);
}

test "highlighter: match item matches Elixir block keywords" {
    var hl = try Highlighter.init(std.testing.allocator);
    defer hl.deinit();

    try std.testing.expect(hl.setLanguage("elixir"));
    try hl.parse("def foo do\n  :ok\nend\n");

    const from_def = hl.findMatchingItem(0, 0) orelse return error.NoMatch;
    try std.testing.expectEqual(@as(u32, 2), from_def.row);
    try std.testing.expectEqual(@as(u32, 0), from_def.col);

    const from_do = hl.findMatchingItem(0, 8) orelse return error.NoMatch;
    try std.testing.expectEqual(@as(u32, 2), from_do.row);
    try std.testing.expectEqual(@as(u32, 0), from_do.col);

    const from_end = hl.findMatchingItem(2, 0) orelse return error.NoMatch;
    try std.testing.expectEqual(@as(u32, 0), from_end.row);
    try std.testing.expectEqual(@as(u32, 0), from_end.col);
}

test "highlighter: match item matches string delimiters" {
    var hl = try Highlighter.init(std.testing.allocator);
    defer hl.deinit();

    try std.testing.expect(hl.setLanguage("javascript"));
    try hl.parse("const s = \"hello\";");

    const from_open = hl.findMatchingItem(0, 10) orelse return error.NoMatch;
    try std.testing.expectEqual(@as(u32, 0), from_open.row);
    try std.testing.expectEqual(@as(u32, 16), from_open.col);

    const from_close = hl.findMatchingItem(0, 16) orelse return error.NoMatch;
    try std.testing.expectEqual(@as(u32, 0), from_close.row);
    try std.testing.expectEqual(@as(u32, 10), from_close.col);
}

test "highlighter: match item ignores string content" {
    var hl = try Highlighter.init(std.testing.allocator);
    defer hl.deinit();

    try std.testing.expect(hl.setLanguage("javascript"));
    try hl.parse("const s = \"hello\";");

    try std.testing.expect(hl.findMatchingItem(0, 11) == null);
    try std.testing.expect(hl.findMatchingItem(0, 15) == null);
}

test "highlighter: match item ignores identifiers that look like shell keywords" {
    var hl = try Highlighter.init(std.testing.allocator);
    defer hl.deinit();

    try std.testing.expect(hl.setLanguage("javascript"));
    try hl.parse("do { done(); } while (ok);");

    try std.testing.expect(hl.findMatchingItem(0, 0) == null);
    try std.testing.expect(hl.findMatchingItem(0, 5) == null);
}

test "highlighter: match item keeps HTML attributes out of tag matching" {
    var hl = try Highlighter.init(std.testing.allocator);
    defer hl.deinit();

    try std.testing.expect(hl.setLanguage("html"));
    try hl.parse("<div title=\"x\"></div>");

    try std.testing.expect(hl.findMatchingItem(0, 11) == null);
    try std.testing.expect(hl.findMatchingItem(0, 12) == null);
}

test "highlighter: match item matches HTML tags and ignores self-closing tags" {
    var hl = try Highlighter.init(std.testing.allocator);
    defer hl.deinit();

    try std.testing.expect(hl.setLanguage("html"));
    try hl.parse("<div><br/></div>");

    const from_open = hl.findMatchingItem(0, 1) orelse return error.NoMatch;
    try std.testing.expectEqual(@as(u32, 0), from_open.row);
    try std.testing.expectEqual(@as(u32, 12), from_open.col);

    const from_close = hl.findMatchingItem(0, 12) orelse return error.NoMatch;
    try std.testing.expectEqual(@as(u32, 0), from_close.row);
    try std.testing.expectEqual(@as(u32, 1), from_close.col);

    try std.testing.expect(hl.findMatchingItem(0, 6) == null);
}

test "highlighter: match item matches Ruby if end" {
    var hl = try Highlighter.init(std.testing.allocator);
    defer hl.deinit();

    try std.testing.expect(hl.setLanguage("ruby"));
    try hl.parse("if ok\n  puts :ok\nend\n");

    const result = hl.findMatchingItem(0, 0) orelse return error.NoMatch;
    try std.testing.expectEqual(@as(u32, 2), result.row);
    try std.testing.expectEqual(@as(u32, 0), result.col);

    const reverse = hl.findMatchingItem(2, 0) orelse return error.NoMatch;
    try std.testing.expectEqual(@as(u32, 0), reverse.row);
    try std.testing.expectEqual(@as(u32, 0), reverse.col);
}

test "highlighter: setLanguage invalidates tree, restores cached query" {
    var hl = try Highlighter.init(std.testing.allocator);
    defer hl.deinit();

    try std.testing.expect(hl.setLanguage("elixir"));
    try hl.parse("defmodule Foo do end");
    try std.testing.expect(hl.tree != null);
    try std.testing.expect(hl.query != null);

    // Switching language should clear tree but restore cached query
    try std.testing.expect(hl.setLanguage("json"));
    try std.testing.expect(hl.tree == null);
    try std.testing.expect(hl.query != null);
}

test "highlighter: markdown query compiles and highlights" {
    // Requires tree-sitter >= 0.25.0 (ABI 15 support)
    var hl = try Highlighter.init(std.testing.allocator);
    defer hl.deinit();

    try std.testing.expect(hl.setLanguage("markdown"));

    const query_source =
        \\[
        \\  (atx_h1_marker)
        \\  (atx_h2_marker)
        \\  (atx_h3_marker)
        \\] @punctuation.special
        \\(fenced_code_block) @text.literal
        \\(link_destination) @text.uri
    ;
    try hl.setHighlightQuery(query_source);

    const source = "# Hello\n\n```\ncode\n```\n";
    try hl.parse(source);

    var result = try hl.highlight();
    defer result.deinit();

    try std.testing.expect(result.spans.len > 0);
}

test "highlighter: query cache restores on language switch" {
    var hl = try Highlighter.init(std.testing.allocator);
    defer hl.deinit();

    try std.testing.expect(hl.setLanguage("elixir"));
    try std.testing.expect(hl.query != null);
    const elixir_query = hl.query;

    // HEEx has no embedded highlight query.
    try std.testing.expect(hl.setLanguage("heex"));
    try std.testing.expect(hl.query == null);

    // Switch back to elixir — query should be restored from cache
    try std.testing.expect(hl.setLanguage("elixir"));
    try std.testing.expect(hl.query != null);
    try std.testing.expect(hl.query == elixir_query);
}

test "highlighter: injection query loaded for markdown" {
    var hl = try Highlighter.init(std.testing.allocator);
    defer hl.deinit();

    try std.testing.expect(hl.setLanguage("markdown"));
    try std.testing.expect(hl.injection_query != null);

    // JSON has no injection query
    try std.testing.expect(hl.setLanguage("json"));
    try std.testing.expect(hl.injection_query == null);

    // Switch back: injection query restored from cache
    try std.testing.expect(hl.setLanguage("markdown"));
    try std.testing.expect(hl.injection_query != null);
}

/// Highlights `source` with `text` inserted at the start of `row`, once through an incremental edit of a highlighted
/// buffer and once through a cold parse of the edited bytes, and expects the same spans from both.
fn expectIncrementalHighlightMatchesColdParse(language: []const u8, source: []const u8, row: u32, text: []const u8) !void {
    var start: usize = 0;
    var line: u32 = 0;
    while (line < row) : (line += 1) start = std.mem.indexOfScalarPos(u8, source, start, '\n').? + 1;
    try expectEditHighlightsLikeColdParse(language, source, start, start, text);
}

/// Replaces `source[start..old_end]` with `text` through an incremental edit of a highlighted buffer, and expects the
/// same spans as a cold parse of the edited bytes.
fn expectEditHighlightsLikeColdParse(language: []const u8, source: []const u8, start: usize, old_end: usize, text: []const u8) !void {
    const alloc = std.testing.allocator;
    const edited = try std.mem.concat(alloc, u8, &.{ source[0..start], text, source[old_end..] });
    defer alloc.free(edited);

    var incremental = try Highlighter.init(alloc);
    defer incremental.deinit();
    try std.testing.expect(incremental.setLanguage(language));
    try incremental.parse(source);
    var before = try incremental.highlightWithInjections(null);
    before.deinit();

    const start_point = pointForByte(source, start);
    const old_end_point = pointForByte(source, old_end);
    const new_end_point = pointForByte(edited, start + text.len);
    const edit = protocol.EditDelta{
        .start_byte = @intCast(start),
        .old_end_byte = @intCast(old_end),
        .new_end_byte = @intCast(start + text.len),
        .start_row = start_point.row,
        .start_col = start_point.column,
        .old_end_row = old_end_point.row,
        .old_end_col = old_end_point.column,
        .new_end_row = new_end_point.row,
        .new_end_col = new_end_point.column,
        .inserted_text = text,
    };
    try incremental.parseIncremental(&.{edit}, edited, null);
    var after = try incremental.highlightWithInjections(null);
    defer after.deinit();

    var cold = try Highlighter.init(alloc);
    defer cold.deinit();
    try std.testing.expect(cold.setLanguage(language));
    try cold.parse(edited);
    var expected = try cold.highlightWithInjections(null);
    defer expected.deinit();

    try std.testing.expectEqualSlices(Span, expected.spans, after.spans);
}

test "highlighter: an edit that changes later lines highlights like a cold parse" {
    const elixir =
        \\defmodule A do
        \\  def f(x), do: x + 1
        \\  def g(y), do: y
        \\  def h(z), do: "s"
        \\end
        \\
    ;
    const swift =
        \\struct A {
        \\    let x = 1
        \\    let y = "s"
        \\    func f() -> Int { return x } /* done */
        \\}
        \\
    ;

    // An opening quote or comment delimiter turns the following lines into a string or a comment.
    try expectIncrementalHighlightMatchesColdParse("elixir", elixir, 2, "\"");
    try expectIncrementalHighlightMatchesColdParse("swift", swift, 1, "\"");
    try expectIncrementalHighlightMatchesColdParse("swift", swift, 1, "/* ");
}

test "highlighter: an edit confined to its line highlights like a cold parse" {
    const elixir =
        \\defmodule A do
        \\  def f(x), do: x + 1
        \\  def g(y), do: y
        \\end
        \\
    ;

    try expectIncrementalHighlightMatchesColdParse("elixir", elixir, 2, " ");
    try expectIncrementalHighlightMatchesColdParse("elixir", elixir, 2, "x");
}

test "highlighter: an edit next to a neighbouring text node or a MISSING token highlights like a cold parse" {
    // The XML text node of the line break after `<a/>` merges with the edited line's text.
    try expectIncrementalHighlightMatchesColdParse("xml", "<r>\n<a/>\n<b/>\n</r>\n", 1, "x");
    // tree-sitter adds a zero-width MISSING "," at the newline of the edited line, or after the next line.
    try expectIncrementalHighlightMatchesColdParse("zig", "const a = 1;\n// c\nconst b = 2;\n", 1, "x");
    try expectIncrementalHighlightMatchesColdParse("zig", "const a = 1;\n\n/// doc\nconst b = 2;\n", 1, "x");
}

test "highlighter: renaming an identifier that a predicate reads re-highlights the whole match" {
    // `@doc` makes the string a documentation comment; `@dox` does not. The match spans several lines, and the
    // rename changes no syntax, so only a full query of the new tree sees the predicate flip.
    const call = "@doc(\n  \"hello\"\n)\nx = 1\n";
    const call_renamed = "@dox(\n  \"hello\"\n)\nx = 1\n";
    const sigil = "@doc ~S\"\"\"\nhello\n\"\"\"\nx = 1\n";
    const sigil_renamed = "@dox ~S\"\"\"\nhello\n\"\"\"\nx = 1\n";

    try expectEditHighlightsLikeColdParse("elixir", call, 3, 4, "x");
    try expectEditHighlightsLikeColdParse("elixir", call_renamed, 3, 4, "c");
    try expectEditHighlightsLikeColdParse("elixir", sigil, 3, 4, "x");
    try expectEditHighlightsLikeColdParse("elixir", sigil_renamed, 3, 4, "c");
}

/// Expects the injection regions `highlightWithInjections` finds in `source` to have these languages, in order.
fn expectInjectedLanguages(language: []const u8, source: []const u8, expected: []const []const u8) !void {
    var hl = try Highlighter.init(std.testing.allocator);
    defer hl.deinit();
    try std.testing.expect(hl.setLanguage(language));
    try hl.parse(source);
    var result = try hl.highlightWithInjections(null);
    defer result.deinit();

    try std.testing.expectEqual(expected.len, result.injection_ranges.len);
    for (expected, result.injection_ranges) |name, range| try std.testing.expectEqualStrings(name, range.language);
}

test "highlighter: injection query predicates choose which regions are injected" {
    // Elixir injects heex only into the ~H and ~LVN sigils.
    try expectInjectedLanguages("elixir", "x = ~s(abc)\n", &.{});
    try expectInjectedLanguages("elixir", "y = ~H\"<div/>\"\n", &.{"heex"});
    try expectInjectedLanguages("elixir", "x = ~s(abc)\ny = ~H\"<div/>\"\n", &.{"heex"});
    // Lua injects C only into the string passed to `cdef`.
    try expectInjectedLanguages("lua", "ffi.cdef(\"int x;\")\nprint(\"int y;\")\n", &.{"c"});
}

test "highlighter: a markdown fence still injects the language its info string names" {
    var hl = try Highlighter.init(std.testing.allocator);
    defer hl.deinit();
    try std.testing.expect(hl.setLanguage("markdown"));
    const source = "# T\n\n```json\n{}\n```\n";
    try hl.parse(source);
    var result = try hl.highlightWithInjections(null);
    defer result.deinit();

    try std.testing.expectEqualStrings("json", hl.languageAt(result.injection_ranges, @intCast(std.mem.indexOf(u8, source, "{}").?)).?);
}

test "highlighter: languageAt does not report a sigil that is not injected" {
    var hl = try Highlighter.init(std.testing.allocator);
    defer hl.deinit();
    try std.testing.expect(hl.setLanguage("elixir"));
    try hl.parse("x = ~s(abc)\ny = ~H\"<div/>\"\n");
    var result = try hl.highlightWithInjections(null);
    defer result.deinit();

    try std.testing.expectEqualStrings("elixir", hl.languageAt(result.injection_ranges, 8).?);
    try std.testing.expectEqualStrings("heex", hl.languageAt(result.injection_ranges, 20).?);
}

/// The layer of the span named `capture` that covers exactly `text` (its first occurrence at or after `from`), or
/// null if there is none.
fn layerOfSpan(result: *const HighlightResult, source: []const u8, text: []const u8, from: usize, capture: []const u8) ?u16 {
    const start = std.mem.indexOfPos(u8, source, from, text) orelse return null;
    for (result.spans) |span| {
        if (span.start_byte == start and span.end_byte == start + text.len and std.mem.eql(u8, result.capture_names[span.capture_id], capture)) return span.layer;
    }
    return null;
}

/// Whether a span named `capture` at `layer` covers byte `at`.
fn spanCovers(result: *const HighlightResult, at: usize, layer: u16, capture: []const u8) bool {
    for (result.spans) |span| {
        if (span.layer == layer and span.start_byte <= at and at < span.end_byte and std.mem.eql(u8, result.capture_names[span.capture_id], capture)) return true;
    }
    return false;
}

const nested_doc_source =
    \\defmodule A do
    \\  defmodule B do
    \\    @doc """
    \\    # Title
    \\
    \\    Text with `code` and \" escape.
    \\
    \\    ```elixir
    \\    x = "s"
    \\    ```
    \\    """
    \\    def f, do: 1
    \\  end
    \\end
    \\
;

test "highlighter: an Elixir doc string is Markdown, with its inline Markdown and fenced code, in a nested module too" {
    var hl = try Highlighter.init(std.testing.allocator);
    defer hl.deinit();
    try std.testing.expect(hl.setLanguage("elixir"));
    const source = nested_doc_source;
    try hl.parse(source);
    var result = try hl.highlightWithInjections(null);
    defer result.deinit();

    const doc = std.mem.indexOf(u8, source, "@doc").?;
    // Depth 1 is Markdown, 2 its inline Markdown and the fenced block's Elixir, 3 nothing here.
    try std.testing.expectEqual(@as(?u16, 2), layerOfSpan(&result, source, "`code`", doc, "markup.raw"));
    try std.testing.expectEqual(@as(?u16, 2), layerOfSpan(&result, source, "\"s\"", doc, "string"));
    try std.testing.expect(spanCovers(&result, std.mem.indexOf(u8, source, "# Title").?, 1, "markup.heading.1"));
    // The heredoc's four columns of indentation are not Markdown's: no line of the doc is an indented code block.
    const text = std.mem.indexOf(u8, source, "Text with").?;
    try std.testing.expect(!spanCovers(&result, text, 1, "markup.raw.block"));
    // The escape splits the string's content; the part after it is still in the same Markdown paragraph.
    try std.testing.expect(!spanCovers(&result, std.mem.indexOf(u8, source, " escape.").?, 1, "markup.raw.block"));
    // Text Markdown does not color keeps the documentation color.
    try std.testing.expect(spanCovers(&result, text, 0, "comment.documentation"));
    for (result.spans) |span| {
        if (span.layer > 0 and span.start_byte <= text and text < span.end_byte) {
            try std.testing.expect(std.mem.startsWith(u8, result.capture_names[span.capture_id], "_"));
        }
    }
    // The indentation between the doc's lines belongs to no Markdown span.
    const indent = std.mem.indexOf(u8, source, "\n    Text").? + 1;
    for (result.spans) |span| {
        if (span.layer > 0) try std.testing.expect(!(span.start_byte <= indent and indent < span.end_byte));
    }

    // The language at a position is the innermost one there.
    try std.testing.expectEqualStrings("elixir", hl.languageAt(result.injection_ranges, @intCast(std.mem.indexOf(u8, source, "x = ").?)).?);
    try std.testing.expectEqualStrings("markdown_inline", hl.languageAt(result.injection_ranges, @intCast(text)).?);
    try std.testing.expectEqualStrings("markdown", hl.languageAt(result.injection_ranges, @intCast(std.mem.indexOf(u8, source, "```elixir").?)).?);
    try std.testing.expectEqualStrings("elixir", hl.languageAt(result.injection_ranges, @intCast(std.mem.indexOf(u8, source, "def f").?)).?);
}

test "highlighter: an embedded language's embedded languages are highlighted, below the layer that holds them" {
    var hl = try Highlighter.init(std.testing.allocator);
    defer hl.deinit();
    try std.testing.expect(hl.setLanguage("markdown"));
    // The file's Markdown is layer 0, its inline Markdown 1 and an HTML tag in that 2.
    const source = "A <b class=\"x\">bold</b> word.\n\n```elixir\n@doc \"Has `code`.\"\ndef f, do: 1\n```\n";
    try hl.parse(source);
    var result = try hl.highlightWithInjections(null);
    defer result.deinit();

    try std.testing.expectEqual(@as(?u16, 2), layerOfSpan(&result, source, "b", 0, "tag"));
    // Fenced Elixir at depth 1, its doc string's Markdown at 2 and that Markdown's inline code at 3.
    try std.testing.expectEqual(@as(?u16, 3), layerOfSpan(&result, source, "`code`", 0, "markup.raw"));
    try std.testing.expectEqualStrings("markdown_inline", hl.languageAt(result.injection_ranges, @intCast(std.mem.indexOf(u8, source, "`code`").?)).?);
    try std.testing.expectEqualStrings("html", hl.languageAt(result.injection_ranges, @intCast(std.mem.indexOf(u8, source, "class").?)).?);
    try std.testing.expectEqualStrings("elixir", hl.languageAt(result.injection_ranges, @intCast(std.mem.indexOf(u8, source, "def f").?)).?);
}

/// Markdown at `levels` that alternates with Gleam: a `gleam` fence whose doc comment is the next level of Markdown,
/// down to a paragraph with emphasis. In a Markdown file, `levels` n puts that paragraph's Markdown at depth 2n and
/// its inline text at depth 2n + 1.
fn alternatingMarkdown(alloc: std.mem.Allocator, levels: usize) ![]u8 {
    var text = try alloc.dupe(u8, "Leaf *emphasis*.\n");
    for (0..levels) |_| {
        var next: std.ArrayListUnmanaged(u8) = .empty;
        errdefer next.deinit(alloc);
        try next.appendSlice(alloc, "```gleam\n");
        var lines = std.mem.splitScalar(u8, std.mem.trimEnd(u8, text, "\n"), '\n');
        while (lines.next()) |line| try next.print(alloc, "/// {s}\n", .{line});
        try next.appendSlice(alloc, "pub fn y() { 2 }\n```\n");
        alloc.free(text);
        text = try next.toOwnedSlice(alloc);
    }
    return text;
}

/// The result of highlighting `source` as `language`, with no previous layers.
fn highlightFresh(hl: *Highlighter, language: []const u8, source: []const u8) !HighlightResult {
    try std.testing.expect(hl.setLanguage(language));
    try hl.parse(source);
    return hl.highlightWithInjections(null);
}

/// How many injection ranges of `result` are in `language`.
fn countRanges(result: *const HighlightResult, language: []const u8) usize {
    var count: usize = 0;
    for (result.injection_ranges) |range| count += @intFromBool(std.mem.eql(u8, range.language, language));
    return count;
}

test "highlighter: no layer is built deeper than the depth limit" {
    const alloc = std.testing.allocator;
    var hl = try Highlighter.init(alloc);
    defer hl.deinit();

    // Within the limit, the leaf paragraph's inline text is depth 7 and its emphasis is highlighted there.
    {
        const source = try alternatingMarkdown(alloc, 3);
        defer alloc.free(source);
        var result = try highlightFresh(&hl, "markdown", source);
        defer result.deinit();
        try std.testing.expectEqual(@as(?u16, 7), layerOfSpan(&result, source, "*emphasis*", 0, "markup.italic"));
    }
    // One level more puts the leaf's Markdown at depth 8, the limit, and its inline text at depth 9, below it: the
    // Markdown at depth 8 injects nothing, so the leaf is Markdown there.
    const source = try alternatingMarkdown(alloc, 4);
    defer alloc.free(source);
    var result = try highlightFresh(&hl, "markdown", source);
    defer result.deinit();
    // The leaf's innermost language is the depth-8 Markdown, not the depth-7 Gleam it is embedded in: depth 8 is built,
    // and nothing below it.
    for (result.spans) |span| try std.testing.expect(span.layer <= max_injection_depth);
    try std.testing.expectEqual(@as(?u16, null), layerOfSpan(&result, source, "*emphasis*", 0, "markup.italic"));
    try std.testing.expectEqualStrings("markdown", hl.languageAt(result.injection_ranges, @intCast(std.mem.indexOf(u8, source, "emphasis").?)).?);
}

test "highlighter: a language injects itself once in a row, and every other language below that" {
    var hl = try Highlighter.init(std.testing.allocator);
    defer hl.deinit();

    // A Rust macro's token tree is Rust; a macro inside it is not injected again.
    {
        var result = try highlightFresh(&hl, "rust", "fn f() { println!(\"{}\", format!(\"{}\", vec![1])); }\n");
        defer result.deinit();
        try std.testing.expectEqual(@as(usize, 1), result.injection_ranges.len);
        try std.testing.expectEqualStrings("rust", result.injection_ranges[0].language);
    }
    // In Markdown, fenced Rust is not a self-injection, so its macros are injected, once.
    {
        var result = try highlightFresh(&hl, "markdown", "```rust\nfn f() { println!(\"{}\", format!(\"{}\", 1)); }\n```\n");
        defer result.deinit();
        try std.testing.expectEqual(@as(usize, 2), countRanges(&result, "rust"));
    }
    // A `markdown` fence inside a `markdown` fence of a Markdown file is plain fence content; the Elixir fence next to
    // it, and the outer fence's inline text, are highlighted.
    {
        const source = "`````markdown\nOuter *text*.\n\n````markdown\nInner *text*.\n````\n\n```elixir\nx = 1\n```\n`````\n";
        var result = try highlightFresh(&hl, "markdown", source);
        defer result.deinit();
        try std.testing.expectEqual(@as(usize, 1), countRanges(&result, "markdown"));
        try std.testing.expectEqual(@as(usize, 1), countRanges(&result, "elixir"));
        try std.testing.expectEqual(@as(?u16, 2), layerOfSpan(&result, source, "*text*", 0, "markup.italic"));
        try std.testing.expectEqual(@as(?u16, null), layerOfSpan(&result, source, "*text*", std.mem.indexOf(u8, source, "Inner").?, "markup.italic"));
    }
}

test "highlighter: at the nested-layer limit depth 1 stays whole and later nested regions are neither built nor reported" {
    const alloc = std.testing.allocator;
    const source = "One <b>a</b>.\n\nTwo <b>b</b>.\n\nThree <b>c</b>.\n\nFour <b>d</b>.\n";
    var hl = try Highlighter.init(alloc);
    defer hl.deinit();
    hl.nested_layer_limit = 2;
    try std.testing.expect(hl.setLanguage("markdown"));
    try hl.parse(source);
    var layers: InjectionLayers = .{};
    defer layers.deinit();
    var result = try hl.highlightWithInjections(&layers);
    defer result.deinit();

    // Every paragraph's inline layer, and the HTML of the first two paragraphs only: two tags, two ranges each.
    try std.testing.expectEqual(@as(usize, 4), countRanges(&result, "markdown_inline"));
    try std.testing.expectEqual(@as(usize, 4), countRanges(&result, "html"));
    try std.testing.expectEqual(@as(?u16, 2), layerOfSpan(&result, source, "b", std.mem.indexOf(u8, source, "Two").?, "tag"));
    try std.testing.expectEqual(@as(?u16, null), layerOfSpan(&result, source, "b", std.mem.indexOf(u8, source, "Three").?, "tag"));
    try std.testing.expectEqualStrings("markdown_inline", hl.languageAt(result.injection_ranges, @intCast(std.mem.indexOf(u8, source, "<b>c").? + 1)).?);

    // An edit at the limit highlights like a cold parse with the same limit: which layers are built depends on the
    // source alone.
    var cold = try Highlighter.init(alloc);
    defer cold.deinit();
    cold.nested_layer_limit = 2;
    try std.testing.expect(cold.setLanguage("markdown"));
    const at = std.mem.indexOf(u8, source, "One").?;
    const edited = try std.mem.concat(alloc, u8, &.{ source[0..at], "\n\n", source[at..] });
    defer alloc.free(edited);
    const delta: protocol.EditDelta = .{ .start_byte = @intCast(at), .old_end_byte = @intCast(at), .new_end_byte = @intCast(at + 2), .start_row = 0, .start_col = 0, .old_end_row = 0, .old_end_col = 0, .new_end_row = 2, .new_end_col = 0, .inserted_text = "\n\n" };
    try hl.parseIncremental(&.{delta}, edited, &layers);
    var incremental = try hl.highlightWithInjections(&layers);
    defer incremental.deinit();
    try cold.parse(edited);
    var expected = try cold.highlightWithInjections(null);
    defer expected.deinit();
    try std.testing.expectEqual(expected.spans.len, incremental.spans.len);
    for (expected.spans, incremental.spans) |e, a| try std.testing.expect(std.meta.eql(e, a));
    try std.testing.expectEqual(expected.injection_ranges.len, incremental.injection_ranges.len);
    // Lines typed at the start touch the first paragraph's inline layer; every other tree, both HTML layers
    // included, is moved and kept.
    try std.testing.expectEqual(LayerWork{ .kept = 5, .parsed = 1 }, layers.last);
}

/// How many injected layers in `layers` are in `language`. A combined layer counts once, however many ranges it has.
fn countLayers(layers: *const InjectionLayers, language: []const u8) usize {
    var count: usize = 0;
    for (layers.layers.items) |layer| count += @intFromBool(std.mem.eql(u8, layer.language, language));
    return count;
}

test "highlighter: HTML inside a Markdown paragraph is highlighted as HTML at depth 2, and is the language there" {
    var hl = try Highlighter.init(std.testing.allocator);
    defer hl.deinit();
    try std.testing.expect(hl.setLanguage("markdown"));
    const source = "A paragraph with <b>bold</b> text.\n\nAnother with <i>one</i>.\n";
    try hl.parse(source);
    var layers: InjectionLayers = .{};
    defer layers.deinit();
    var result = try hl.highlightWithInjections(&layers);
    defer result.deinit();

    // Each paragraph's inline tags are one HTML document, of that paragraph alone.
    try std.testing.expectEqual(@as(usize, 4), layers.count());
    try std.testing.expectEqual(@as(usize, 2), countLayers(&layers, "markdown_inline"));
    try std.testing.expectEqual(@as(usize, 2), countLayers(&layers, "html"));
    try std.testing.expectEqual(LayerWork{ .parsed = 4 }, layers.last);
    try std.testing.expectEqual(@as(?u16, 2), layerOfSpan(&result, source, "b", 0, "tag"));
    try std.testing.expectEqual(@as(?u16, 2), layerOfSpan(&result, source, "b", 22, "tag"));
    try std.testing.expectEqual(@as(?u16, 2), layerOfSpan(&result, source, "i", std.mem.indexOf(u8, source, "<i>").?, "tag"));

    // The deepest ranges come first, so the first range that contains a byte is the innermost language there.
    try std.testing.expectEqualStrings("html", result.injection_ranges[0].language);
    try std.testing.expectEqualStrings("markdown_inline", result.injection_ranges[result.injection_ranges.len - 1].language);
    const tag: u32 = @intCast(std.mem.indexOf(u8, source, "<b>").?);
    try std.testing.expectEqualStrings("html", hl.languageAt(result.injection_ranges, tag + 1).?);
    try std.testing.expectEqualStrings("markdown_inline", hl.languageAt(result.injection_ranges, tag + 4).?);
    try std.testing.expectEqualStrings("markdown", hl.languageAt(result.injection_ranges, @intCast(source.len - 1)).?);
}

test "highlighter: CSS in an HTML block's style element, and in an HTML template of fenced JavaScript, is highlighted at its depth" {
    var hl = try Highlighter.init(std.testing.allocator);
    defer hl.deinit();
    try std.testing.expect(hl.setLanguage("markdown"));
    const source =
        \\<div>
        \\<style>
        \\p { color: red; }
        \\</style>
        \\</div>
        \\
        \\```javascript
        \\const view = html`<p>hi</p><style>a { margin: 0; }</style>`;
        \\```
        \\
    ;
    try hl.parse(source);
    var layers: InjectionLayers = .{};
    defer layers.deinit();
    var result = try hl.highlightWithInjections(&layers);
    defer result.deinit();

    // The HTML block (depth 1) and its CSS (2); the fenced JavaScript (1), its HTML template (2) and that template's CSS (3).
    try std.testing.expectEqual(@as(usize, 5), layers.count());
    try std.testing.expectEqual(@as(usize, 2), countLayers(&layers, "html"));
    try std.testing.expectEqual(@as(usize, 2), countLayers(&layers, "css"));
    try std.testing.expectEqual(@as(usize, 1), countLayers(&layers, "javascript"));
    try std.testing.expectEqual(@as(?u16, 2), layerOfSpan(&result, source, "color", 0, "property"));
    try std.testing.expectEqual(@as(?u16, 3), layerOfSpan(&result, source, "margin", 0, "property"));
    try std.testing.expectEqual(@as(?u16, 2), layerOfSpan(&result, source, "p", std.mem.indexOf(u8, source, "html`").?, "tag"));
    const css: u32 = @intCast(std.mem.indexOf(u8, source, "margin").?);
    try std.testing.expectEqualStrings("css", hl.languageAt(result.injection_ranges, css).?);
}

test "highlighter: a fenced block inside a fenced Markdown block is highlighted in its own language" {
    var hl = try Highlighter.init(std.testing.allocator);
    defer hl.deinit();
    try std.testing.expect(hl.setLanguage("markdown"));
    const source = "````markdown\nInner *text*.\n\n```elixir\nx = :ok\n```\n````\n";
    try hl.parse(source);
    var layers: InjectionLayers = .{};
    defer layers.deinit();
    var result = try hl.highlightWithInjections(&layers);
    defer result.deinit();

    // The fenced Markdown at depth 1; its paragraph's inline Markdown and its fenced Elixir at depth 2.
    try std.testing.expectEqual(@as(usize, 3), layers.count());
    try std.testing.expectEqual(@as(usize, 1), countLayers(&layers, "markdown"));
    try std.testing.expectEqual(@as(usize, 1), countLayers(&layers, "markdown_inline"));
    try std.testing.expectEqual(@as(usize, 1), countLayers(&layers, "elixir"));
    try std.testing.expectEqual(@as(?u16, 2), layerOfSpan(&result, source, "*text*", 0, "markup.italic"));
    try std.testing.expectEqual(@as(?u16, 2), layerOfSpan(&result, source, ":ok", 0, "string.special.symbol"));
    try std.testing.expectEqualStrings("elixir", hl.languageAt(result.injection_ranges, @intCast(std.mem.indexOf(u8, source, ":ok").?)).?);
}

test "highlighter: an edit inside a multi-line string keeps one span for the string" {
    // The string span starts before the edited line and an escape span lies between them in start order.
    const elixir = "x = \"\"\"\na\\tb\nc\n\"\"\"\n";
    const heredoc = "defmodule A do\n  @doc \"\"\"\n  Hello \\t x\n  more\n  \"\"\"\n  def f, do: 1\nend\n";
    const rust = "fn f() {\n    let s = \"a\\tb\n    c\n    d\";\n}\n";

    try expectIncrementalHighlightMatchesColdParse("elixir", elixir, 2, "d");
    try expectIncrementalHighlightMatchesColdParse("elixir", heredoc, 3, "d");
    try expectIncrementalHighlightMatchesColdParse("rust", rust, 2, "d");
}

test "highlighter: an edit in one buffer highlights from that buffer's tree only" {
    const alloc = std.testing.allocator;
    const first = "defmodule A do\n  def f(x), do: x + 1\nend\n";
    const first_edited = "defmodule A do\ny  def f(x), do: x + 1\nend\n";
    const second = "x = 1\n";

    var hl = try Highlighter.init(alloc);
    defer hl.deinit();
    try std.testing.expect(hl.setLanguage("elixir"));

    // The parser process keeps one tree per buffer and installs it before each command.
    try hl.parse(first);
    var first_result = try hl.highlightWithInjections(null);
    first_result.deinit();
    const first_tree = hl.tree.?;
    hl.tree = null;

    try hl.parse(second);
    var second_result = try hl.highlightWithInjections(null);
    second_result.deinit();
    c.ts_tree_delete(hl.tree.?);

    hl.tree = first_tree;
    hl.current_source = first;
    const edit = protocol.EditDelta{
        .start_byte = 15,
        .old_end_byte = 15,
        .new_end_byte = 16,
        .start_row = 1,
        .start_col = 0,
        .old_end_row = 1,
        .old_end_col = 0,
        .new_end_row = 1,
        .new_end_col = 1,
        .inserted_text = "y",
    };
    try hl.parseIncremental(&.{edit}, first_edited, null);
    var after = try hl.highlightWithInjections(null);
    defer after.deinit();

    var cold = try Highlighter.init(alloc);
    defer cold.deinit();
    try std.testing.expect(cold.setLanguage("elixir"));
    try cold.parse(first_edited);
    var expected = try cold.highlightWithInjections(null);
    defer expected.deinit();

    try std.testing.expectEqualSlices(Span, expected.spans, after.spans);
}

test "highlighter: deeply nested markdown block quotes parse without overrunning the scanner state" {
    const alloc = std.testing.allocator;
    var hl = try Highlighter.init(alloc);
    defer hl.deinit();
    try std.testing.expect(hl.setLanguage("markdown"));

    // The scanner saves one entry per open block into a 1,024-byte buffer, which holds 254 block quotes.
    for ([_]usize{ 254, 255, 256, 4000 }) |depth| {
        var source: std.ArrayListUnmanaged(u8) = .empty;
        defer source.deinit(alloc);
        for (0..depth) |_| try source.appendSlice(alloc, "> ");
        try source.appendSlice(alloc, "x\n");

        try hl.parse(source.items);
        try std.testing.expect(hl.tree != null);
    }

    try hl.parse("# Title\n\n> quote\n\ntext\n");
    var result = try hl.highlightWithInjections(null);
    defer result.deinit();
    try std.testing.expect(result.spans.len > 0);
}

test "highlighter: highlightWithInjections falls back for non-injection language" {
    var hl = try Highlighter.init(std.testing.allocator);
    defer hl.deinit();

    // JSON has no injection query — should fall back to plain highlight
    try std.testing.expect(hl.setLanguage("json"));
    const source = "{\"key\": 42}";
    try hl.parse(source);

    var result = try hl.highlightWithInjections(null);
    defer result.deinit();

    // Should produce the same spans as regular highlight
    try std.testing.expect(result.spans.len > 0);
    // All spans should be layer 0
    for (result.spans) |span| {
        try std.testing.expectEqual(@as(u16, 0), span.layer);
    }
}

test "highlighter: markdown injection produces spans for fenced code block" {
    var hl = try Highlighter.init(std.testing.allocator);
    defer hl.deinit();

    try std.testing.expect(hl.setLanguage("markdown"));

    // Markdown with a fenced JSON code block
    const source =
        \\# Title
        \\
        \\```json
        \\{"key": 42}
        \\```
        \\
    ;
    try hl.parse(source);

    var result = try hl.highlightWithInjections(null);
    defer result.deinit();

    try std.testing.expect(result.spans.len > 0);

    // Should have at least one injection span (layer 1)
    var has_injection = false;
    for (result.spans) |span| {
        if (span.layer == 1) {
            has_injection = true;
            break;
        }
    }
    try std.testing.expect(has_injection);
}

test "highlighter: aliased fence labels produce injection spans" {
    // Regression for grammar-name aliasing: fences labeled with short or
    // alternate names (js, sh, c++, py3, rb) are what LLMs and docs emit in
    // chat replies. Each must resolve to a shipped grammar and highlight just
    // like its canonical label would.
    const Case = struct { label: []const u8, snippet: []const u8 };
    const cases = [_]Case{
        .{ .label = "js", .snippet = "const x = 42;" },
        .{ .label = "sh", .snippet = "echo hello" },
        .{ .label = "c++", .snippet = "int x = 42;" },
        .{ .label = "py3", .snippet = "x = 42" },
        .{ .label = "rb", .snippet = "x = 42" },
        .{ .label = "ts", .snippet = "const x: number = 42;" },
        .{ .label = "yml", .snippet = "key: value" },
    };

    for (cases) |case| {
        var hl = try Highlighter.init(std.testing.allocator);
        defer hl.deinit();

        try std.testing.expect(hl.setLanguage("markdown"));

        var buf: [256]u8 = undefined;
        const source = try std.fmt.bufPrint(
            &buf,
            "# Title\n\n```{s}\n{s}\n```\n",
            .{ case.label, case.snippet },
        );
        try hl.parse(source);

        var result = try hl.highlightWithInjections(null);
        defer result.deinit();

        var has_injection = false;
        for (result.spans) |span| {
            if (span.layer == 1) {
                has_injection = true;
                break;
            }
        }
        try std.testing.expect(has_injection);
    }
}

test "highlighter: mixed-case fence labels produce injection spans" {
    // Regression for case-sensitivity: the Elixir path lowercases the fence
    // label, so mixed-case labels (`JS`, `Bash`, `C++`) must resolve and
    // highlight on the zig markdown-injection path too. Covers both aliases
    // (`JS`->javascript, `Bash`->bash, `C++`->cpp) and an un-aliased canonical
    // name in mixed case (`Rust`->rust).
    const Case = struct { label: []const u8, snippet: []const u8 };
    const cases = [_]Case{
        .{ .label = "JS", .snippet = "const x = 42;" },
        .{ .label = "Bash", .snippet = "echo hello" },
        .{ .label = "C++", .snippet = "int x = 42;" },
        .{ .label = "Rust", .snippet = "let x = 42;" },
    };

    for (cases) |case| {
        var hl = try Highlighter.init(std.testing.allocator);
        defer hl.deinit();

        try std.testing.expect(hl.setLanguage("markdown"));

        var buf: [256]u8 = undefined;
        const source = try std.fmt.bufPrint(
            &buf,
            "# Title\n\n```{s}\n{s}\n```\n",
            .{ case.label, case.snippet },
        );
        try hl.parse(source);

        var result = try hl.highlightWithInjections(null);
        defer result.deinit();

        var has_injection = false;
        for (result.spans) |span| {
            if (span.layer == 1) {
                has_injection = true;
                break;
            }
        }
        try std.testing.expect(has_injection);
    }
}

test "highlighter: injection spans sort before outer spans at same position" {
    // Verify the sort puts layer 1 before layer 0 at same start_byte
    const spans = [_]Span{
        .{ .start_byte = 10, .end_byte = 20, .capture_id = 0, .pattern_index = 5, .layer = 0 },
        .{ .start_byte = 10, .end_byte = 15, .capture_id = 1, .pattern_index = 2, .layer = 1 },
    };

    var sorted: [2]Span = spans;
    sortSpans(&sorted);

    // Layer 1 should come first (higher layer wins)
    try std.testing.expectEqual(@as(u16, 1), sorted[0].layer);
    try std.testing.expectEqual(@as(u16, 0), sorted[1].layer);
}

test "highlighter: capture names are unified across injection boundaries" {
    var hl = try Highlighter.init(std.testing.allocator);
    defer hl.deinit();

    try std.testing.expect(hl.setLanguage("markdown"));

    // Markdown with a fenced JSON block
    const source =
        \\# Hello
        \\
        \\```json
        \\{"key": 42}
        \\```
        \\
    ;
    try hl.parse(source);

    var result = try hl.highlightWithInjections(null);
    defer result.deinit();

    // All capture IDs in spans should be valid indices into capture_names
    for (result.spans) |span| {
        try std.testing.expect(span.capture_id < result.capture_names.len);
    }

    // The capture names list should contain names from both markdown and JSON queries
    // (at minimum the outer markdown names)
    try std.testing.expect(result.capture_names.len > 0);
}

test "highlighter: getInjectionLanguagePredicate reads #set! predicates" {
    var hl = try Highlighter.init(std.testing.allocator);
    defer hl.deinit();

    try std.testing.expect(hl.setLanguage("markdown"));

    // The markdown injection query has patterns with #set! injection.language
    // (e.g. for html_block, yaml metadata). Verify we can read at least one.
    const inj_q = hl.injection_query orelse return error.NoInjectionQuery;

    const pattern_count = c.ts_query_pattern_count(inj_q);
    var found_set_predicate = false;
    for (0..pattern_count) |i| {
        if (getInjectionLanguagePredicate(inj_q, @intCast(i))) |lang| {
            // Should be a known language like "html", "yaml", "toml", or "markdown_inline"
            try std.testing.expect(lang.len > 0);
            found_set_predicate = true;
        }
    }
    try std.testing.expect(found_set_predicate);
}

test "highlighter: predicates filter #any-of? correctly in Elixir" {
    // Acid test: `defmodule` and `def` should be @keyword.function,
    // but `IO` and `puts` should NOT be @keyword.function.
    var hl = try Highlighter.init(std.testing.allocator);
    defer hl.deinit();

    try std.testing.expect(hl.setLanguage("elixir"));

    const source = "defmodule Foo do\n  def bar do\n    IO.puts(\"hello\")\n  end\nend\n";
    try hl.parse(source);

    var result = try hl.highlightWithInjections(null);
    defer result.deinit();

    // Find the capture index for "keyword.function" and "function.call"
    var keyword_fn_id: ?u16 = null;
    var function_call_id: ?u16 = null;
    for (result.capture_names, 0..) |name, i| {
        if (std.mem.eql(u8, name, "keyword.function")) keyword_fn_id = @intCast(i);
        if (std.mem.eql(u8, name, "function.call")) function_call_id = @intCast(i);
    }

    // keyword.function should exist (from defmodule/def patterns)
    try std.testing.expect(keyword_fn_id != null);

    // Check that "puts" (byte offset in source) is NOT tagged as keyword.function
    const puts_start = std.mem.indexOf(u8, source, "puts") orelse unreachable;
    const puts_end = puts_start + 4;

    for (result.spans) |span| {
        if (span.start_byte == puts_start and span.end_byte == puts_end) {
            // "puts" should NOT be keyword.function
            try std.testing.expect(span.capture_id != keyword_fn_id.?);
        }
    }

    // Check that "defmodule" IS tagged as keyword.function
    const defmod_start: u32 = 0;
    const defmod_end: u32 = 9; // "defmodule"
    var found_defmodule_keyword = false;
    for (result.spans) |span| {
        if (span.start_byte == defmod_start and span.end_byte == defmod_end) {
            if (keyword_fn_id) |kid| {
                if (span.capture_id == kid) found_defmodule_keyword = true;
            }
        }
    }
    try std.testing.expect(found_defmodule_keyword);
}

test "highlighter: prepareLanguage compiles color queries without taking the language" {
    var hl = try Highlighter.init(std.testing.allocator);
    defer hl.deinit();

    try std.testing.expect(hl.setLanguage("go"));
    try hl.parse("package main\n");
    const go_query = hl.query;
    const go_tree = hl.tree;

    try std.testing.expect(hl.prepareLanguage("elixir"));
    try std.testing.expectEqualStrings("go", hl.current_language_name.?);
    try std.testing.expectEqual(go_query, hl.query);
    try std.testing.expectEqual(go_tree, hl.tree);
    try std.testing.expect(hl.query_cache.get("elixir") != null);
    try std.testing.expect(hl.injection_query_cache.get("elixir") != null);
    try std.testing.expect(hl.fold_query_cache.get("elixir") != null);
    try std.testing.expect(hl.tags_query_cache.get("elixir") == null);

    // Taking the language afterwards uses the compiled queries.
    const prepared = hl.query_cache.get("elixir").?;
    try std.testing.expect(hl.setLanguage("elixir"));
    try std.testing.expectEqual(@as(?*c.TSQuery, prepared), hl.query);

    try std.testing.expect(!hl.prepareLanguage("no-such-language"));
}

test "highlighter: collectSymbols returns definitions from tags query" {
    var hl = try Highlighter.init(std.testing.allocator);
    defer hl.deinit();

    try std.testing.expect(hl.setLanguage("elixir"));
    // The tags query serves requests, so taking the language does not compile it; the first request does.
    try std.testing.expect(hl.tags_query == null);

    const source =
        \\defmodule Foo do
        \\  def bar do
        \\    IO.puts("hello")
        \\  end
        \\end
    ;
    try hl.parse(source);

    const symbols = hl.collectSymbols(std.testing.allocator);
    defer if (symbols.len > 0) std.testing.allocator.free(symbols);
    try std.testing.expect(hl.tags_query != null);

    try std.testing.expectEqual(@as(usize, 2), symbols.len);
    try std.testing.expectEqual(protocol.SYMBOL_MODULE, symbols[0].kind);
    try std.testing.expectEqualStrings("Foo", symbols[0].name);
    try std.testing.expectEqual(@as(u32, 0), symbols[0].start_row);
    try std.testing.expectEqual(protocol.SYMBOL_FUNCTION, symbols[1].kind);
    try std.testing.expectEqualStrings("bar", symbols[1].name);
    try std.testing.expectEqual(@as(u32, 1), symbols[1].start_row);
}

test "highlighter: collectSymbols honors tags query predicates" {
    var hl = try Highlighter.init(std.testing.allocator);
    defer hl.deinit();

    try std.testing.expect(hl.setLanguage("elixir"));
    const source =
        \\foo Bar
        \\defmodule Real do
        \\end
    ;
    try hl.parse(source);

    const symbols = hl.collectSymbols(std.testing.allocator);
    defer if (symbols.len > 0) std.testing.allocator.free(symbols);

    try std.testing.expectEqual(@as(usize, 1), symbols.len);
    try std.testing.expectEqualStrings("Real", symbols[0].name);
}

fn textobjectEntry(type_id: u8, row: u32, col: u32) Highlighter.TextobjectEntry {
    return .{ .type_id = type_id, .row = row, .col = col };
}

/// Every target of `kind`, found the way the editor finds them: one previous-target request at a time, starting past the end of the file.
/// Also checks that next-target requests from each target visit the same targets in order and stop after the last one.
fn textobjectTargetsByRequest(hl: *Highlighter, kind: u8, allocator: std.mem.Allocator) ![]Highlighter.TextobjectEntry {
    var targets: std.ArrayListUnmanaged(Highlighter.TextobjectEntry) = .empty;
    errdefer targets.deinit(allocator);

    var row: u32 = std.math.maxInt(u32);
    var col: u32 = std.math.maxInt(u32);
    while (hl.findTextobjectTarget(kind, .prev, row, col, 1)) |target| {
        try targets.append(allocator, .{ .type_id = kind, .row = target.row, .col = target.col });
        row = target.row;
        col = target.col;
    }
    std.mem.reverse(Highlighter.TextobjectEntry, targets.items);

    for (targets.items, 0..) |from, i| {
        const next = hl.findTextobjectTarget(kind, .next, from.row, from.col, 1);
        if (i + 1 == targets.items.len) {
            try std.testing.expectEqual(@as(?Highlighter.TextobjectTarget, null), next);
        } else {
            const expected = targets.items[i + 1];
            try std.testing.expectEqual(@as(?Highlighter.TextobjectTarget, .{ .row = expected.row, .col = expected.col }), next);
        }
    }
    return targets.toOwnedSlice(allocator);
}

/// The targets of every kind, found by requests, sorted by (row, col, type_id).
fn allTextobjectTargetsByRequest(hl: *Highlighter, allocator: std.mem.Allocator) ![]Highlighter.TextobjectEntry {
    var all: std.ArrayListUnmanaged(Highlighter.TextobjectEntry) = .empty;
    errdefer all.deinit(allocator);
    var kind: u8 = 0;
    while (kind < Highlighter.TEXTOBJ_TYPE_COUNT) : (kind += 1) {
        const targets = try textobjectTargetsByRequest(hl, kind, allocator);
        defer allocator.free(targets);
        try all.appendSlice(allocator, targets);
    }
    std.mem.sortUnstable(Highlighter.TextobjectEntry, all.items, {}, struct {
        fn lessThan(_: void, a: Highlighter.TextobjectEntry, b: Highlighter.TextobjectEntry) bool {
            if (a.row != b.row) return a.row < b.row;
            if (a.col != b.col) return a.col < b.col;
            return a.type_id < b.type_id;
        }
    }.lessThan);
    return all.toOwnedSlice(allocator);
}

fn expectTextobjectPositions(language: []const u8, source: []const u8, expected: []const Highlighter.TextobjectEntry) !void {
    var hl = try Highlighter.init(std.testing.allocator);
    defer hl.deinit();
    try std.testing.expect(hl.setLanguage(language));
    try hl.parse(source);

    const entries = try allTextobjectTargetsByRequest(&hl, std.testing.allocator);
    defer std.testing.allocator.free(entries);
    try std.testing.expectEqualSlices(Highlighter.TextobjectEntry, expected, entries);
}

/// The answer `findTextobjectTarget` would give from every target of the whole tree, with no point range.
fn unrangedTextobjectTarget(hl: *Highlighter, kind: u8, direction: protocol.TextobjectDirection, row: u32, col: u32, count: u16) ?Highlighter.TextobjectTarget {
    hl.ensureTextobjects();
    const queries = hl.textobjects orelse return null;
    const entries = hl.collectPositionsFrom(queries.positions, &queries.predicates, std.testing.allocator, null, kind, null);
    defer if (entries.len > 0) std.testing.allocator.free(entries);
    return Highlighter.selectTextobjectTarget(entries, direction, row, col, count);
}

test "highlighter: a text-object target request over its direction's range answers as the whole tree does, from every point" {
    const Case = struct { language: []const u8, source: []const u8 };
    const cases = [_]Case{
        .{ .language = "elixir", .source = elixir_definitions_and_calls },
        .{ .language = "elixir", .source = elixir_shapes_module },
        .{ .language = "go", .source = "package main\n\n// add adds\nfunc add(a int, b int) int {\n\treturn a + b\n}\n\ntype S struct {\n\tx int\n}\n\nfunc TestAdd(t *testing.T) {\n\t// hi\n}\n" },
        .{ .language = "typescript", .source = "class Foo {\n  bar(a: number, b: string) {\n    return a;\n  }\n}\n\nfunction baz(x) {\n  return () => x;\n}\n// note\nconst q = (y: number) => y;\n" },
        .{ .language = "python", .source = "def test_one():\n    pass\n\n# c\nclass K:\n    def m(self, a):\n        pass\n" },
        .{ .language = "ruby", .source = "Foo = Class.new do\n  def a(x); end\nend\n\n# c\nBar.each do\n  x\nend\n" },
        .{ .language = "rust", .source = "#[inline]\nfn u(a: i32) {}\n\n#[test]\nfn t() {}\n// c\nstruct S { x: i32 }\n" },
    };
    for (cases) |case| {
        var hl = try Highlighter.init(std.testing.allocator);
        defer hl.deinit();
        try std.testing.expect(hl.setLanguage(case.language));
        try hl.parse(case.source);

        var row: u32 = 0;
        var lines = std.mem.splitScalar(u8, case.source, '\n');
        while (lines.next()) |line| : (row += 1) {
            var col: u32 = 0;
            while (col <= line.len) : (col += 1) {
                var kind: u8 = 0;
                while (kind < Highlighter.TEXTOBJ_TYPE_COUNT) : (kind += 1) {
                    for ([_]protocol.TextobjectDirection{ .next, .prev }) |direction| {
                        for ([_]u16{ 1, 2 }) |count| {
                            const expected = unrangedTextobjectTarget(&hl, kind, direction, row, col, count);
                            const actual = hl.findTextobjectTarget(kind, direction, row, col, count);
                            errdefer std.debug.print("{s} kind {d} {s} from {d}:{d} count {d}\n", .{ case.language, kind, @tagName(direction), row, col, count });
                            try std.testing.expectEqual(expected, actual);
                        }
                    }
                }
            }
        }
    }
}

test "highlighter: a text-object target request counts targets and stops at the farthest one" {
    const entries = [_]Highlighter.TextobjectEntry{
        textobjectEntry(Highlighter.TEXTOBJ_FUNCTION, 1, 2),
        textobjectEntry(Highlighter.TEXTOBJ_FUNCTION, 4, 0),
        textobjectEntry(Highlighter.TEXTOBJ_FUNCTION, 4, 8),
        textobjectEntry(Highlighter.TEXTOBJ_FUNCTION, 9, 2),
    };
    const Case = struct { direction: protocol.TextobjectDirection, row: u32, col: u32, count: u16, expected: ?Highlighter.TextobjectTarget };
    const cases = [_]Case{
        .{ .direction = .next, .row = 0, .col = 0, .count = 1, .expected = .{ .row = 1, .col = 2 } },
        .{ .direction = .next, .row = 0, .col = 0, .count = 3, .expected = .{ .row = 4, .col = 8 } },
        // A target at the point is not after it, and fewer targets than the count stop at the last one.
        .{ .direction = .next, .row = 4, .col = 0, .count = 1, .expected = .{ .row = 4, .col = 8 } },
        .{ .direction = .next, .row = 4, .col = 0, .count = 9, .expected = .{ .row = 9, .col = 2 } },
        .{ .direction = .next, .row = 9, .col = 2, .count = 1, .expected = null },
        .{ .direction = .next, .row = 0, .col = 0, .count = 0, .expected = null },
        .{ .direction = .prev, .row = 9, .col = 2, .count = 1, .expected = .{ .row = 4, .col = 8 } },
        .{ .direction = .prev, .row = 9, .col = 2, .count = 2, .expected = .{ .row = 4, .col = 0 } },
        .{ .direction = .prev, .row = 20, .col = 0, .count = 9, .expected = .{ .row = 1, .col = 2 } },
        .{ .direction = .prev, .row = 1, .col = 2, .count = 1, .expected = null },
        .{ .direction = .prev, .row = 20, .col = 0, .count = 0, .expected = null },
    };
    for (cases) |case| {
        const actual = Highlighter.selectTextobjectTarget(&entries, case.direction, case.row, case.col, case.count);
        errdefer std.debug.print("target case failed: {any}\n", .{case});
        try std.testing.expectEqual(case.expected, actual);
    }
    try std.testing.expectEqual(@as(?Highlighter.TextobjectTarget, null), Highlighter.selectTextobjectTarget(&.{}, .next, 0, 0, 1));
}

test "highlighter: a text-object target request answers none without a text-object query or for an unknown kind" {
    var hl = try Highlighter.init(std.testing.allocator);
    defer hl.deinit();
    try std.testing.expect(hl.setLanguage("json"));
    try std.testing.expect(hl.textobjects == null);
    try hl.parse("{\"a\": 1}");
    try std.testing.expectEqual(@as(?Highlighter.TextobjectTarget, null), hl.findTextobjectTarget(Highlighter.TEXTOBJ_FUNCTION, .next, 0, 0, 1));

    try std.testing.expect(hl.setLanguage("elixir"));
    try hl.parse("def a, do: 1\ndef b, do: 2\n");
    try std.testing.expect(hl.findTextobjectTarget(Highlighter.TEXTOBJ_FUNCTION, .next, 0, 0, 1) != null);
    try std.testing.expectEqual(@as(?Highlighter.TextobjectTarget, null), hl.findTextobjectTarget(Highlighter.TEXTOBJ_TYPE_COUNT, .next, 0, 0, 1));
}

fn expectTextobjectRange(hl: *Highlighter, row: u32, col: u32, capture_name: []const u8, expected: ?Highlighter.TextobjectResult) !void {
    try std.testing.expectEqual(expected, hl.findTextobject(row, col, capture_name));
}

const elixir_definitions_and_calls =
    \\defmodule Outer do
    \\  def add(a, b) do
    \\    if a > b do
    \\      a
    \\    else
    \\      b
    \\    end
    \\  end
    \\
    \\  defp double(x), do: x * 2
    \\
    \\  def run(list) do
    \\    case list do
    \\      [] -> :empty
    \\      _ -> Enum.each(list, fn item -> IO.puts(item) end)
    \\    end
    \\  end
    \\
    \\  schema "users" do
    \\    field(:name)
    \\  end
    \\
    \\  defmodule Inner do
    \\    def inner_fun, do: :ok
    \\  end
    \\end
    \\
;

test "highlighter: Elixir textobject positions land only on definitions, anonymous functions and modules" {
    const function = Highlighter.TEXTOBJ_FUNCTION;
    const class = Highlighter.TEXTOBJ_CLASS;
    // `if`, `case`, `schema ... do`, `field(...)` and the call heads `add(a, b)` are not targets.
    try expectTextobjectPositions("elixir", elixir_definitions_and_calls, &.{
        textobjectEntry(class, 0, 0),
        textobjectEntry(function, 1, 2),
        textobjectEntry(function, 9, 2),
        textobjectEntry(function, 11, 2),
        textobjectEntry(function, 14, 27),
        textobjectEntry(class, 22, 2),
        textobjectEntry(function, 23, 4),
    });
}

const elixir_shapes_module =
    \\defmodule Shapes do
    \\  @moduledoc "Area helpers"
    \\
    \\  def area(w, h) do
    \\    product = w * h
    \\    product
    \\  end
    \\
    \\  defp half(x), do: x / 2
    \\
    \\  def unit, do: :ok
    \\end
    \\
;

test "highlighter: Elixir textobject selections keep their ranges for do block and do: bodies" {
    var hl = try Highlighter.init(std.testing.allocator);
    defer hl.deinit();
    try std.testing.expect(hl.setLanguage("elixir"));
    try hl.parse(elixir_shapes_module);

    // These ranges match the behavior before predicates were evaluated.
    try expectTextobjectRange(&hl, 4, 4, "function.inside", .{ .start_row = 4, .start_col = 4, .end_row = 4, .end_col = 19 });
    try expectTextobjectRange(&hl, 4, 4, "function.around", .{ .start_row = 3, .start_col = 2, .end_row = 6, .end_col = 5 });
    try expectTextobjectRange(&hl, 8, 22, "function.inside", .{ .start_row = 8, .start_col = 20, .end_row = 8, .end_col = 25 });
    try expectTextobjectRange(&hl, 8, 22, "function.around", .{ .start_row = 8, .start_col = 2, .end_row = 8, .end_col = 25 });
    try expectTextobjectRange(&hl, 1, 2, "class.inside", .{ .start_row = 1, .start_col = 2, .end_row = 1, .end_col = 27 });
    try expectTextobjectRange(&hl, 1, 2, "class.around", .{ .start_row = 0, .start_col = 0, .end_row = 11, .end_col = 3 });
}

test "highlighter: Elixir textobject selections treat a zero-arity do: value as the function body" {
    var hl = try Highlighter.init(std.testing.allocator);
    defer hl.deinit();
    try std.testing.expect(hl.setLanguage("elixir"));
    try hl.parse(elixir_shapes_module);

    try expectTextobjectRange(&hl, 10, 16, "function.inside", .{ .start_row = 10, .start_col = 16, .end_row = 10, .end_col = 19 });
    try expectTextobjectRange(&hl, 10, 16, "function.around", .{ .start_row = 10, .start_col = 2, .end_row = 10, .end_col = 19 });
}

test "highlighter: Elixir textobject class selections inside a def select the def and its module" {
    var hl = try Highlighter.init(std.testing.allocator);
    defer hl.deinit();
    try std.testing.expect(hl.setLanguage("elixir"));
    try hl.parse(elixir_shapes_module);

    // A `def` is not a class: inside a function body the class is the enclosing module.
    try expectTextobjectRange(&hl, 4, 4, "class.inside", .{ .start_row = 3, .start_col = 2, .end_row = 6, .end_col = 5 });
    try expectTextobjectRange(&hl, 4, 4, "class.around", .{ .start_row = 0, .start_col = 0, .end_row = 11, .end_col = 3 });
}

test "highlighter: Elixir textobject selections skip calls that are not definitions" {
    var hl = try Highlighter.init(std.testing.allocator);
    defer hl.deinit();
    try std.testing.expect(hl.setLanguage("elixir"));
    try hl.parse(elixir_definitions_and_calls);

    // Inside the `if` block the function is `def add`, not the `if` call.
    try expectTextobjectRange(&hl, 3, 6, "function.around", .{ .start_row = 1, .start_col = 2, .end_row = 7, .end_col = 5 });
    // `field(:name)` inside `schema ... do` belongs to no function, and its class is `Outer`.
    try expectTextobjectRange(&hl, 19, 4, "function.around", null);
    try expectTextobjectRange(&hl, 19, 4, "class.around", .{ .start_row = 0, .start_col = 0, .end_row = 25, .end_col = 3 });
}

test "highlighter: an Elixir parameter is selectable in a definition head and in any call" {
    var hl = try Highlighter.init(std.testing.allocator);
    defer hl.deinit();
    try std.testing.expect(hl.setLanguage("elixir"));
    try hl.parse(
        \\defmodule A do
        \\  def run(x, y) do
        \\    assert foo(x, y)
        \\    bar(y)
        \\  end
        \\end
        \\
    );

    try expectTextobjectRange(&hl, 1, 10, "parameter.inside", .{ .start_row = 1, .start_col = 10, .end_row = 1, .end_col = 11 });
    try expectTextobjectRange(&hl, 2, 15, "parameter.inside", .{ .start_row = 2, .start_col = 15, .end_row = 2, .end_col = 16 });
    try expectTextobjectRange(&hl, 3, 8, "parameter.inside", .{ .start_row = 3, .start_col = 8, .end_row = 3, .end_col = 9 });
}

fn elixirModuleWithDefinitions(allocator: std.mem.Allocator, definition_count: usize) ![]u8 {
    var source: std.ArrayListUnmanaged(u8) = .empty;
    errdefer source.deinit(allocator);
    try source.appendSlice(allocator, "defmodule Generated do\n");
    for (0..definition_count) |i| {
        try source.print(allocator, "  def f{d}(x) do\n    y = x + {d}\n    y\n  end\n\n", .{ i, i });
    }
    try source.appendSlice(allocator, "end\n");
    return source.toOwnedSlice(allocator);
}

fn textobjectPositionsWork(definition_count: usize, query_kind: enum { positions, selection }) !Highlighter.PositionsWork {
    const allocator = std.testing.allocator;
    const source = try elixirModuleWithDefinitions(allocator, definition_count);
    defer allocator.free(source);

    var hl = try Highlighter.init(allocator);
    defer hl.deinit();
    try std.testing.expect(hl.setLanguage("elixir"));
    try hl.parse(source);

    hl.ensureTextobjects();
    const queries = hl.textobjects orelse return error.NoTextobjectQueries;
    const query = switch (query_kind) {
        .positions => queries.positions,
        .selection => queries.selection,
    };
    var work: Highlighter.PositionsWork = .{};
    const entries = hl.collectPositionsFrom(query, &queries.predicates, allocator, &work, null, null);
    defer if (entries.len > 0) allocator.free(entries);
    // One target per definition plus the module.
    try std.testing.expectEqual(definition_count + 1, entries.len);
    return work;
}

test "highlighter: Elixir textobject positions work grows linearly with the number of definitions" {
    const half = try textobjectPositionsWork(500, .positions);
    const full = try textobjectPositionsWork(1000, .positions);
    // No match carries a capture list that grows with the module body.
    try std.testing.expectEqual(half.max_match_captures, full.max_match_captures);
    try std.testing.expect(full.capture_work * 2 <= half.capture_work * 5);

    // Control: the full selection query carries one `.inside` capture per module child, so the same gate fails on it.
    const half_selection = try textobjectPositionsWork(500, .selection);
    const full_selection = try textobjectPositionsWork(1000, .selection);
    try std.testing.expect(full_selection.max_match_captures > half_selection.max_match_captures);
    try std.testing.expect(full_selection.capture_work * 2 > half_selection.capture_work * 5);
}

test "highlighter: Go and TypeScript textobject positions cover functions, types, parameters, tests and comments" {
    const function = Highlighter.TEXTOBJ_FUNCTION;
    const class = Highlighter.TEXTOBJ_CLASS;
    const parameter = Highlighter.TEXTOBJ_PARAMETER;
    const comment = Highlighter.TEXTOBJ_COMMENT;
    const test_case = Highlighter.TEXTOBJ_TEST;

    // `func add` is no longer a test target: its name fails `#match? @_name "^Test"`.
    try expectTextobjectPositions("go", "package main\n\nfunc add(a int, b int) int {\n\treturn a + b\n}\n\ntype S struct {\n\tx int\n}\n\n" ++
        "func (s S) M() {}\n\nfunc TestAdd(t *testing.T) {\n\t// hi\n}\n", &.{
        textobjectEntry(function, 2, 0),
        textobjectEntry(parameter, 2, 9),
        textobjectEntry(parameter, 2, 14),
        textobjectEntry(parameter, 2, 16),
        textobjectEntry(class, 6, 0),
        textobjectEntry(function, 10, 0),
        textobjectEntry(parameter, 10, 6),
        textobjectEntry(function, 12, 0),
        textobjectEntry(test_case, 12, 0),
        textobjectEntry(parameter, 12, 13),
        textobjectEntry(comment, 13, 1),
    });

    try expectTextobjectPositions("typescript",
        \\class Foo {
        \\  bar(a: number, b: string) {
        \\    return a;
        \\  }
        \\}
        \\
        \\function baz(x) {
        \\  return () => x;
        \\}
        \\// note
        \\const q = (y: number) => y;
        \\
    , &.{
        textobjectEntry(class, 0, 0),
        textobjectEntry(function, 1, 2),
        textobjectEntry(parameter, 1, 6),
        textobjectEntry(parameter, 1, 15),
        textobjectEntry(parameter, 1, 17),
        textobjectEntry(function, 6, 0),
        textobjectEntry(parameter, 6, 13),
        textobjectEntry(function, 7, 9),
        textobjectEntry(comment, 9, 0),
        textobjectEntry(function, 10, 10),
        textobjectEntry(parameter, 10, 11),
    });
}

test "highlighter: textobject positions honor predicates in Python, Go, Dart, Ruby and Rust" {
    const Case = struct {
        language: []const u8,
        source: []const u8,
        kept: Highlighter.TextobjectEntry,
        dropped: Highlighter.TextobjectEntry,
    };
    const test_case = Highlighter.TEXTOBJ_TEST;
    const cases = [_]Case{
        .{
            .language = "python",
            .source = "def test_one():\n    pass\n\ndef helper():\n    pass\n",
            .kept = textobjectEntry(test_case, 0, 0),
            .dropped = textobjectEntry(test_case, 3, 0),
        },
        .{
            .language = "go",
            .source = "package p\n\nfunc TestA(t *testing.T) {}\n\nfunc Helper() {}\n",
            .kept = textobjectEntry(test_case, 2, 0),
            .dropped = textobjectEntry(test_case, 4, 0),
        },
        .{
            .language = "dart",
            .source = "void main() {\n  test('a', () {});\n  group('b', () {});\n}\n",
            .kept = textobjectEntry(test_case, 1, 2),
            .dropped = textobjectEntry(test_case, 2, 2),
        },
        .{
            .language = "ruby",
            .source = "Foo = Class.new do\n  def a; end\nend\n\nBar.each do\n  x\nend\n",
            .kept = textobjectEntry(Highlighter.TEXTOBJ_CLASS, 0, 6),
            .dropped = textobjectEntry(Highlighter.TEXTOBJ_CLASS, 4, 0),
        },
        .{
            .language = "rust",
            .source = "#[inline]\nfn u() {}\n\n#[test]\nfn t() {}\n",
            .kept = textobjectEntry(test_case, 4, 0),
            .dropped = textobjectEntry(test_case, 1, 0),
        },
    };

    for (cases) |case| {
        var hl = try Highlighter.init(std.testing.allocator);
        defer hl.deinit();
        try std.testing.expect(hl.setLanguage(case.language));
        try hl.parse(case.source);

        const entries = try allTextobjectTargetsByRequest(&hl, std.testing.allocator);
        defer std.testing.allocator.free(entries);
        var kept = false;
        var dropped = false;
        for (entries) |entry| {
            if (std.meta.eql(entry, case.kept)) kept = true;
            if (std.meta.eql(entry, case.dropped)) dropped = true;
        }
        if (!kept or dropped) std.debug.print("predicate case failed for {s}\n", .{case.language});
        try std.testing.expect(kept);
        try std.testing.expect(!dropped);
    }
}

test "highlighter: a user textobject query has its predicates evaluated and keeps its inside captures for selections" {
    var hl = try Highlighter.init(std.testing.allocator);
    defer hl.deinit();
    try std.testing.expect(hl.setLanguage("json"));
    try std.testing.expect(hl.textobjects == null);
    try hl.setTextobjectQuery(
        \\((pair key: (string) @_key value: (_) @function.inside) @function.around
        \\ (#match? @_key "keep"))
    );
    try hl.parse("{\"keep\": 1, \"drop\": 2}");

    const entries = try allTextobjectTargetsByRequest(&hl, std.testing.allocator);
    defer std.testing.allocator.free(entries);
    try std.testing.expectEqualSlices(Highlighter.TextobjectEntry, &.{textobjectEntry(Highlighter.TEXTOBJ_FUNCTION, 0, 1)}, entries);

    try expectTextobjectRange(&hl, 0, 9, "function.inside", .{ .start_row = 0, .start_col = 9, .end_row = 0, .end_col = 10 });
    try expectTextobjectRange(&hl, 0, 20, "function.around", null);
}

// ── Query/grammar compile guard ────────────────────────────────────────────
//
// CI guard: every shipped query must compile against its vendored grammar.
//
// tree-sitter's `ts_query_new` returns null (not an error code we surface) when
// a query references a node type that does not exist in the grammar. In the
// running editor this only logs a warning and yields no highlights for that
// language. A grammar bump that renames or removes a node therefore ships
// "silently broken" highlighting that no other test catches.
//
// This test compiles every `(grammar, query_type)` pair in `builtin_grammars`
// against the actual linked grammar and fails if any pair does not compile,
// printing the language, query type, byte offset, and tree-sitter error type.
// It runs as part of `zig build test`.

test "query guard: every shipped query compiles against its grammar" {
    const QueryKind = struct {
        label: []const u8,
        source: ?[]const u8,
    };

    var failures: usize = 0;

    inline for (builtin_grammars) |entry| {
        if (entry.func()) |lang| {
            const kinds = [_]QueryKind{
                .{ .label = "highlights", .source = entry.query },
                .{ .label = "injections", .source = entry.injection_query },
                .{ .label = "folds", .source = entry.fold_query },
                .{ .label = "indents", .source = entry.indent_query },
                .{ .label = "textobjects", .source = entry.textobject_query },
                .{ .label = "tags", .source = entry.tags_query },
            };

            for (kinds) |kind| {
                if (kind.source) |source| {
                    var err_off: u32 = 0;
                    var err_type: c.TSQueryError = c.TSQueryErrorNone;
                    const compiled = c.ts_query_new(
                        lang,
                        source.ptr,
                        @intCast(source.len),
                        &err_off,
                        &err_type,
                    );

                    if (compiled) |q| {
                        c.ts_query_delete(q);
                    } else {
                        failures += 1;
                        std.debug.print(
                            "QUERY GUARD FAIL: {s}/{s} did not compile (offset {d}, ts_query_error {d}). " ++
                                "Likely a renamed/removed grammar node; fix the query or quarantine it explicitly.\n",
                            .{ entry.name, kind.label, err_off, err_type },
                        );
                    }
                }
            }
        } else {
            failures += 1;
            std.debug.print(
                "QUERY GUARD: grammar '{s}' returned a null TSLanguage (link/ABI problem)\n",
                .{entry.name},
            );
        }
    }

    if (failures != 0) {
        std.debug.print("QUERY GUARD: {d} query/grammar compile failure(s)\n", .{failures});
    }
    try std.testing.expectEqual(@as(usize, 0), failures);
}
