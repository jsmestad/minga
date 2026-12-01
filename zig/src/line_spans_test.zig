//! Tests for the highlight_line_spans frame (#4475).
//!
//! The parser sends every highlight result twice: as absolute spans and as spans grouped by line, each clipped to the
//! line. The editor will compare and paint lines from the second form, so it must describe exactly the same spans.
//! These tests read the frame bytes back without the encoder's code: a brute-force oracle derives every line's
//! records from the spans, and an expansion of the records rebuilds the absolute spans. Both must match exactly, in
//! order. `highlight_equivalence_test.zig` applies the same check to every grammar's fixture after a cold parse and
//! after every generated edit.

const std = @import("std");
const highlighter_mod = @import("highlighter.zig");
const protocol = @import("protocol.zig");

const Span = protocol.Span;

const open_end: u32 = 0xFFFF_FFFF;
const continued_above: u8 = 0x01;
const continues_below: u8 = 0x02;
const record_size = 19;
const header_size = 13;

/// One record as the wire carries it.
pub const Record = struct {
    start_col: u32,
    end_col: u32,
    width: u32,
    capture_id: u16,
    pattern_index: u16,
    layer: u16,
    flags: u8,
};

/// A decoded frame: its identity and the records of every line. Owns its memory.
pub const Frame = struct {
    buffer_id: u32,
    version: u32,
    lines: [][]Record,

    pub fn deinit(self: *Frame, alloc: std.mem.Allocator) void {
        for (self.lines) |line| alloc.free(line);
        alloc.free(self.lines);
    }
};

/// Decodes a highlight_line_spans frame, rejecting a wrong opcode, a truncated frame and trailing bytes.
pub fn decodeFrame(alloc: std.mem.Allocator, frame: []const u8) !Frame {
    if (frame.len < header_size or frame[0] != protocol.OP_HIGHLIGHT_LINE_SPANS) return error.BadFrame;
    const line_count = std.mem.readInt(u32, frame[9..13], .big);
    const lines = try alloc.alloc([]Record, line_count);
    var decoded: usize = 0;
    errdefer {
        for (lines[0..decoded]) |line| alloc.free(line);
        alloc.free(lines);
    }

    var off: usize = header_size;
    while (decoded < line_count) : (decoded += 1) {
        if (frame.len - off < 4) return error.BadFrame;
        const count = std.mem.readInt(u32, frame[off..][0..4], .big);
        off += 4;
        if ((frame.len - off) / record_size < count) return error.BadFrame;
        const records = try alloc.alloc(Record, count);
        for (records) |*record| {
            const bytes = frame[off..][0..record_size];
            record.* = .{
                .start_col = std.mem.readInt(u32, bytes[0..4], .big),
                .end_col = std.mem.readInt(u32, bytes[4..8], .big),
                .width = std.mem.readInt(u32, bytes[8..12], .big),
                .capture_id = std.mem.readInt(u16, bytes[12..14], .big),
                .pattern_index = std.mem.readInt(u16, bytes[14..16], .big),
                .layer = std.mem.readInt(u16, bytes[16..18], .big),
                .flags = bytes[18],
            };
            off += record_size;
        }
        lines[decoded] = records;
    }
    if (off != frame.len) return error.BadFrame;

    return .{
        .buffer_id = std.mem.readInt(u32, frame[1..5], .big),
        .version = std.mem.readInt(u32, frame[5..9], .big),
        .lines = lines,
    };
}

/// The record bytes of every line of a highlight_line_spans frame, without the line's count. Each slice points into
/// `frame`; the caller owns only the outer slice. Expects a frame that `decodeFrame` accepts.
pub fn lineRecordBytes(alloc: std.mem.Allocator, frame: []const u8) ![][]const u8 {
    if (frame.len < header_size or frame[0] != protocol.OP_HIGHLIGHT_LINE_SPANS) return error.BadFrame;
    const line_count = std.mem.readInt(u32, frame[9..13], .big);
    const lines = try alloc.alloc([]const u8, line_count);
    errdefer alloc.free(lines);

    var off: usize = header_size;
    for (lines) |*line| {
        if (frame.len - off < 4) return error.BadFrame;
        const count = std.mem.readInt(u32, frame[off..][0..4], .big);
        off += 4;
        if ((frame.len - off) / record_size < count) return error.BadFrame;
        line.* = frame[off..][0 .. count * record_size];
        off += count * record_size;
    }
    if (off != frame.len) return error.BadFrame;
    return lines;
}

/// Line starts of `source` as the editor counts lines: one line more than there are `\n` bytes.
fn lineStarts(alloc: std.mem.Allocator, source: []const u8) ![]usize {
    var starts: std.ArrayListUnmanaged(usize) = .empty;
    errdefer starts.deinit(alloc);
    try starts.append(alloc, 0);
    for (source, 0..) |byte, i| {
        if (byte == '\n') try starts.append(alloc, i + 1);
    }
    return starts.toOwnedSlice(alloc);
}

/// The records every line must carry, straight from the rule: a span is on its start line (the last line starting at
/// or before its start) and on every later line that starts before its end. O(lines × spans), for tests only.
fn oracleRecords(alloc: std.mem.Allocator, starts: []const usize, spans: []const Span, line: usize) ![]Record {
    var records: std.ArrayListUnmanaged(Record) = .empty;
    errdefer records.deinit(alloc);
    const line_start = starts[line];
    const next_start: ?usize = if (line + 1 < starts.len) starts[line + 1] else null;

    for (spans) |span| {
        var first: usize = 0;
        while (first + 1 < starts.len and starts[first + 1] <= span.start_byte) first += 1;
        const on_line = line == first or (line > first and span.end_byte > line_start);
        if (!on_line) continue;

        const below = if (next_start) |start| span.end_byte > start else false;
        var flags: u8 = 0;
        if (line > first) flags |= continued_above;
        if (below) flags |= continues_below;
        try records.append(alloc, .{
            .start_col = if (line == first) @intCast(span.start_byte - line_start) else 0,
            .end_col = if (below) open_end else @intCast(span.end_byte - line_start),
            .width = span.end_byte - span.start_byte,
            .capture_id = span.capture_id,
            .pattern_index = span.pattern_index,
            .layer = span.layer,
            .flags = flags,
        });
    }
    return records.toOwnedSlice(alloc);
}

/// Rebuilds the absolute spans from the records that start a span, line by line. Caller owns the result.
pub fn expand(alloc: std.mem.Allocator, frame: Frame, source: []const u8) ![]Span {
    const starts = try lineStarts(alloc, source);
    defer alloc.free(starts);
    if (starts.len != frame.lines.len) return error.LineCountMismatch;

    var spans: std.ArrayListUnmanaged(Span) = .empty;
    errdefer spans.deinit(alloc);
    for (frame.lines, starts) |records, line_start| {
        for (records) |record| {
            if (record.flags & continued_above != 0) continue;
            const start: u32 = @intCast(line_start + record.start_col);
            try spans.append(alloc, .{
                .start_byte = start,
                .end_byte = start + record.width,
                .capture_id = record.capture_id,
                .pattern_index = record.pattern_index,
                .layer = record.layer,
            });
        }
    }
    return spans.toOwnedSlice(alloc);
}

/// Fails unless `frame`, a highlight_line_spans frame for `source`, carries exactly the oracle's records on every line
/// and expands to exactly `spans`.
pub fn expectFrameMatchesSpans(alloc: std.mem.Allocator, frame_bytes: []const u8, source: []const u8, spans: []const Span) !void {
    var frame = try decodeFrame(alloc, frame_bytes);
    defer frame.deinit(alloc);

    const starts = try lineStarts(alloc, source);
    defer alloc.free(starts);
    try std.testing.expectEqual(starts.len, frame.lines.len);

    for (frame.lines, 0..) |records, line| {
        const expected = try oracleRecords(alloc, starts, spans, line);
        defer alloc.free(expected);
        errdefer std.debug.print("line {d} of {d}: expected {any}, got {any}\n", .{ line, starts.len, expected, records });
        try std.testing.expectEqual(expected.len, records.len);
        for (expected, records) |e, r| try std.testing.expect(std.meta.eql(e, r));
    }

    const expanded = try expand(alloc, frame, source);
    defer alloc.free(expanded);
    try std.testing.expectEqual(spans.len, expanded.len);
    for (spans, expanded, 0..) |e, a, i| {
        errdefer std.debug.print("span {d}: expected {any}, got {any}\n", .{ i, e, a });
        try std.testing.expect(std.meta.eql(e, a));
    }
}

/// Encodes `spans` for `source` and checks the frame against them.
pub fn expectLineSpansMatch(alloc: std.mem.Allocator, source: []const u8, spans: []const Span) !void {
    const frame = try protocol.encodeHighlightLineSpans(alloc, 1, 1, source, spans);
    defer alloc.free(frame);
    try expectFrameMatchesSpans(alloc, frame, source, spans);
}

fn spanAt(start: u32, end: u32) Span {
    return .{ .start_byte = start, .end_byte = end, .capture_id = 3, .pattern_index = 4, .layer = 0 };
}

fn rec(start_col: u32, end_col: u32, width: u32, flags: u8) Record {
    return .{ .start_col = start_col, .end_col = end_col, .width = width, .capture_id = 3, .pattern_index = 4, .layer = 0, .flags = flags };
}

const Case = struct {
    name: []const u8,
    source: []const u8,
    spans: []const Span,
    /// Every line's records, written out by hand.
    lines: []const []const Record,
};

const both = continued_above | continues_below;

const cases = [_]Case{
    .{ .name = "empty source", .source = "", .spans = &.{}, .lines = &.{&.{}} },
    .{ .name = "zero-width span in an empty source", .source = "", .spans = &.{spanAt(0, 0)}, .lines = &.{&.{rec(0, 0, 0, 0)}} },
    .{ .name = "no trailing newline", .source = "ab", .spans = &.{spanAt(0, 2)}, .lines = &.{&.{rec(0, 2, 2, 0)}} },
    .{ .name = "trailing newline adds an empty last line", .source = "ab\n", .spans = &.{spanAt(0, 2)}, .lines = &.{ &.{rec(0, 2, 2, 0)}, &.{} } },
    .{ .name = "only newlines", .source = "\n\n", .spans = &.{}, .lines = &.{ &.{}, &.{}, &.{} } },
    .{ .name = "span ending at the end of a line's content", .source = "ab\ncd", .spans = &.{spanAt(0, 2)}, .lines = &.{ &.{rec(0, 2, 2, 0)}, &.{} } },
    .{
        .name = "span ending at column 0 of the next line counts the newline and emits nothing there",
        .source = "ab\ncd",
        .spans = &.{spanAt(1, 3)},
        .lines = &.{ &.{rec(1, 3, 2, 0)}, &.{} },
    },
    .{
        .name = "zero-width spans at a line end and at a line start",
        .source = "ab\ncd",
        .spans = &.{ spanAt(2, 2), spanAt(3, 3) },
        .lines = &.{ &.{rec(2, 2, 0, 0)}, &.{rec(0, 0, 0, 0)} },
    },
    .{
        .name = "span covering three lines",
        .source = "a\nbb\nccc\nd",
        .spans = &.{spanAt(1, 7)},
        .lines = &.{ &.{rec(1, open_end, 6, continues_below)}, &.{rec(0, open_end, 6, both)}, &.{rec(0, 2, 6, continued_above)}, &.{} },
    },
    .{
        .name = "nested multi-line spans: the continuing span's record comes first",
        .source = "a\nbb\nccc\nd",
        .spans = &.{ spanAt(0, 9), spanAt(2, 6) },
        .lines = &.{
            &.{rec(0, open_end, 9, continues_below)},
            &.{ rec(0, open_end, 9, both), rec(0, open_end, 4, continues_below) },
            &.{ rec(0, 4, 9, continued_above), rec(0, 1, 4, continued_above) },
            &.{},
        },
    },
    .{
        .name = "span through the end of a source without a trailing newline",
        .source = "ab\ncd",
        .spans = &.{spanAt(1, 5)},
        .lines = &.{ &.{rec(1, open_end, 4, continues_below)}, &.{rec(0, 2, 4, continued_above)} },
    },
    .{
        .name = "span past the end of the source stays on the last line",
        .source = "a",
        .spans = &.{spanAt(0, 5)},
        .lines = &.{&.{rec(0, 5, 5, 0)}},
    },
    .{
        .name = "CRLF: the carriage return is a byte of the line",
        .source = "ab\r\ncd\r\n",
        .spans = &.{ spanAt(0, 4), spanAt(2, 3), spanAt(4, 8) },
        .lines = &.{ &.{ rec(0, 4, 4, 0), rec(2, 3, 1, 0) }, &.{rec(0, 4, 4, 0)}, &.{} },
    },
};

test "line spans: every edge case encodes to the records written out by hand and expands to its spans" {
    const alloc = std.testing.allocator;
    for (cases) |case| {
        errdefer std.debug.print("case: {s}\n", .{case.name});
        const frame_bytes = try protocol.encodeHighlightLineSpans(alloc, 9, 4, case.source, case.spans);
        defer alloc.free(frame_bytes);

        var frame = try decodeFrame(alloc, frame_bytes);
        defer frame.deinit(alloc);
        try std.testing.expectEqual(@as(u32, 9), frame.buffer_id);
        try std.testing.expectEqual(@as(u32, 4), frame.version);
        try std.testing.expectEqual(case.lines.len, frame.lines.len);
        for (case.lines, frame.lines) |expected, actual| {
            try std.testing.expectEqual(expected.len, actual.len);
            for (expected, actual) |e, a| try std.testing.expect(std.meta.eql(e, a));
        }

        try expectFrameMatchesSpans(alloc, frame_bytes, case.source, case.spans);
    }
}

test "line spans: identical ranges on different layers keep their order and their layers" {
    const alloc = std.testing.allocator;
    const spans = [_]Span{
        .{ .start_byte = 0, .end_byte = 5, .capture_id = 1, .pattern_index = 2, .layer = 1 },
        .{ .start_byte = 0, .end_byte = 5, .capture_id = 7, .pattern_index = 2, .layer = 0 },
    };
    const source = "ab\ncd";
    const frame_bytes = try protocol.encodeHighlightLineSpans(alloc, 1, 1, source, &spans);
    defer alloc.free(frame_bytes);

    var frame = try decodeFrame(alloc, frame_bytes);
    defer frame.deinit(alloc);
    for (frame.lines) |records| {
        try std.testing.expectEqual(@as(usize, 2), records.len);
        try std.testing.expectEqual(@as(u16, 1), records[0].layer);
        try std.testing.expectEqual(@as(u16, 0), records[1].layer);
    }
    try expectFrameMatchesSpans(alloc, frame_bytes, source, &spans);
}

test "line spans: a parse of CRLF text expands to its spans" {
    const alloc = std.testing.allocator;
    const source = "defmodule Foo do\r\n  @doc \"\"\"\r\n  Docs\r\n  \"\"\"\r\n  def bar, do: :ok\r\nend\r\n";
    var hl = try highlighter_mod.Highlighter.init(alloc);
    defer hl.deinit();
    try std.testing.expect(hl.setLanguage("elixir"));
    try hl.parse(source);
    var result = try hl.highlightWithInjections(null);
    defer result.deinit();

    try std.testing.expect(result.spans.len > 0);
    var multi_line = false;
    for (result.spans) |s| {
        if (std.mem.indexOfScalar(u8, source[s.start_byte..s.end_byte], '\n') != null) multi_line = true;
    }
    try std.testing.expect(multi_line);
    try expectLineSpansMatch(alloc, source, result.spans);
}

test "line spans: the decoder rejects truncated frames and trailing bytes" {
    const alloc = std.testing.allocator;
    const frame_bytes = try protocol.encodeHighlightLineSpans(alloc, 1, 1, "ab\ncd", &.{spanAt(1, 4)});
    defer alloc.free(frame_bytes);

    for (0..frame_bytes.len) |len| {
        try std.testing.expectError(error.BadFrame, decodeFrame(alloc, frame_bytes[0..len]));
    }
    const longer = try std.mem.concat(alloc, u8, &.{ frame_bytes, &.{0} });
    defer alloc.free(longer);
    try std.testing.expectError(error.BadFrame, decodeFrame(alloc, longer));
}
