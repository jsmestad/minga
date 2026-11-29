//! Text-object queries for one language, compiled from one `textobjects.scm` source.
//!
//! Selections (`vif`, `vac`) need the `.inside` and `.around` captures. Jump positions (`]f`, `[t`) need only the `.around` captures.
//! A capture under a quantifier, such as `(do_block (_)* @function.inside)`, makes the tree-sitter cursor copy and compare a capture list that grows by one per child, which costs time quadratic in the number of children.
//! So positions run from a second compilation of the same source with every capture disabled that positions do not read.
//! Both queries share one predicate table, which keeps one source of truth for what counts as a function, a class, or a test.

const std = @import("std");
const c = @import("highlighter.zig").c;
const predicates_mod = @import("predicates.zig");

/// Returned when a text-object query source does not compile against its grammar.
pub const CompileError = error{QueryCompileFailed};

/// A compiled text-object query pair and the predicates that filter both.
pub const TextobjectQueries = struct {
    /// The query as written. Selections read its `.inside` and `.around` captures.
    selection: *c.TSQuery,
    /// The same source with every capture disabled except `.around` captures and predicate operands.
    /// Equal to `selection` when the second compilation failed, which keeps positions correct but slower.
    positions: *c.TSQuery,
    /// Predicates for both queries. One source gives both queries the same pattern indexes and capture ids.
    predicates: predicates_mod.PredicateTable,

    /// Compile `source` for `lang` into a selection query, a derived positions query, and their predicate table.
    ///
    /// Returns `error.QueryCompileFailed` when the source does not compile. The caller owns the result and must call `deinit`.
    pub fn compile(lang: *const c.TSLanguage, source: []const u8, allocator: std.mem.Allocator) CompileError!TextobjectQueries {
        var error_offset: u32 = 0;
        var error_type: c.TSQueryError = c.TSQueryErrorNone;
        const selection = c.ts_query_new(lang, source.ptr, @intCast(source.len), &error_offset, &error_type) orelse {
            std.log.warn("Textobject query compile error at offset {d}, type {d}", .{ error_offset, error_type });
            return error.QueryCompileFailed;
        };

        const positions = c.ts_query_new(lang, source.ptr, @intCast(source.len), &error_offset, &error_type) orelse positions: {
            // The source compiled once, so only resource exhaustion lands here. Positions still work from the full query.
            std.log.warn("Textobject positions query compile failed (type {d}); positions use the full query", .{error_type});
            break :positions selection;
        };
        if (positions != selection) disableCapturesPositionsDoNotRead(positions);

        return .{
            .selection = selection,
            .positions = positions,
            .predicates = predicates_mod.PredicateTable.init(selection, allocator),
        };
    }

    /// Free both queries and the predicate table.
    pub fn deinit(self: *TextobjectQueries) void {
        self.predicates.deinit();
        if (self.positions != self.selection) c.ts_query_delete(self.positions);
        c.ts_query_delete(self.selection);
    }
};

/// Disable every capture that is neither an `.around` capture nor an operand of a predicate.
///
/// Predicate operands stay enabled because a predicate reads its capture's text from the match.
fn disableCapturesPositionsDoNotRead(query: *c.TSQuery) void {
    const capture_count = c.ts_query_capture_count(query);
    var capture_id: u32 = 0;
    while (capture_id < capture_count) : (capture_id += 1) {
        var name_len: u32 = 0;
        const name_ptr = c.ts_query_capture_name_for_id(query, capture_id, &name_len);
        if (name_ptr == null) continue;
        if (std.mem.endsWith(u8, name_ptr[0..name_len], ".around")) continue;
        if (isPredicateOperand(query, capture_id)) continue;
        c.ts_query_disable_capture(query, name_ptr, name_len);
    }
}

fn isPredicateOperand(query: *c.TSQuery, capture_id: u32) bool {
    const pattern_count = c.ts_query_pattern_count(query);
    var pattern_index: u32 = 0;
    while (pattern_index < pattern_count) : (pattern_index += 1) {
        var step_count: u32 = 0;
        const steps = c.ts_query_predicates_for_pattern(query, pattern_index, &step_count);
        if (step_count == 0) continue;
        for (steps[0..step_count]) |step| {
            if (step.type == c.TSQueryPredicateStepTypeCapture and step.value_id == capture_id) return true;
        }
    }
    return false;
}
