/// Minga parser process — tree-sitter parsing and highlighting.
///
/// Runs as a BEAM Port (separate from the renderer):
///   stdin  ← highlight commands (4-byte big-endian length-prefixed binary)
///   stdout → highlight responses (4-byte big-endian length-prefixed binary)
///
/// This process handles only tree-sitter operations. It does not render
/// anything or interact with a terminal. All grammars are compiled in.
///
/// Supports multiple buffers simultaneously via buffer IDs in the protocol.
/// Each buffer maintains independent source content, parse tree, and language.
const std = @import("std");
const protocol = @import("protocol.zig");
const highlighter_mod = @import("highlighter.zig");
const c = highlighter_mod.c;

const max_inbound_frame_size = 64 * 1024 * 1024;

// ── Custom log function ───────────────────────────────────────────────────────
// Routes std.log calls over the port protocol to the BEAM instead of stderr.
// The parser uses a blocking writer since it has a simple stdin/stdout loop
// (no event loop like the renderer).

/// Module-level blocking writer for the port channel (stdout).
/// Set during main() init, before the event loop starts.
var g_port_writer: ?*std.Io.Writer = null;

fn parserLogFn(comptime message_level: std.log.Level, comptime scope: @TypeOf(.enum_literal), comptime format: []const u8, args: anytype) void {
    _ = scope;

    const level: u8 = switch (message_level) {
        .err => protocol.LOG_LEVEL_ERR,
        .warn => protocol.LOG_LEVEL_WARN,
        .info => protocol.LOG_LEVEL_INFO,
        .debug => protocol.LOG_LEVEL_DEBUG,
    };

    // Format the message into a stack buffer. Truncate if it doesn't fit.
    var msg_buf: [4096]u8 = undefined;
    const msg = std.fmt.bufPrint(&msg_buf, format, args) catch msg_buf[0..msg_buf.len];

    var payload_buf: [4096 + 4]u8 = undefined;
    const payload_len = protocol.encodeLogMessage(&payload_buf, level, msg) catch return;

    if (g_port_writer) |writer| {
        protocol.writeMessage(writer, payload_buf[0..payload_len]) catch return;
        writer.flush() catch {};
    }
}

pub const std_options = std.Options{
    .log_level = .info,
    .logFn = parserLogFn,
};

// ── Panic handler ─────────────────────────────────────────────────────────────
// Best-effort: write a log message over the protocol before aborting.
// The allocator may be corrupted, so we only use stack buffers.

fn panicImpl(msg: []const u8, ret_addr: ?usize) noreturn {
    // Try to send the panic message to the BEAM before dying.
    if (g_port_writer) |writer| {
        var payload_buf: [4096 + 4]u8 = undefined;
        const payload_len = protocol.encodeLogMessage(&payload_buf, protocol.LOG_LEVEL_ERR, msg) catch 0;
        if (payload_len > 0) {
            protocol.writeMessage(writer, payload_buf[0..payload_len]) catch {};
            writer.flush() catch {};
        }
    }
    std.debug.defaultPanic(msg, ret_addr);
}

pub const panic = std.debug.FullPanic(panicImpl);

pub fn main(init: std.process.Init) !void {
    const alloc = init.gpa;

    var hl = try highlighter_mod.Highlighter.init(alloc);
    defer hl.deinit();

    // Stdout (Port protocol channel).
    var stdout_buf: [4096]u8 = undefined;
    var stdout_writer_obj = std.Io.File.stdout().writer(init.io, &stdout_buf);
    const stdout: *std.Io.Writer = &stdout_writer_obj.interface;

    // Enable protocol-routed logging (and panic messages) now that stdout is ready.
    g_port_writer = stdout;
    // The writer lives in this frame. The start code logs an error that main returns after this frame is gone, so
    // main logs it here while the writer is valid, and clears the global before returning on every path.
    defer g_port_writer = null;
    run(&hl, stdout, alloc) catch |err| {
        std.log.err("{t}", .{err});
        return err;
    };
}

fn run(hl: *highlighter_mod.Highlighter, stdout: *std.Io.Writer, alloc: std.mem.Allocator) !void {
    const stdin_fd = std.posix.STDIN_FILENO;

    // Per-buffer state: each buffer_id maps to its own source mirror.
    var buffers = BufferMap{};
    defer {
        var it = buffers.iterator();
        while (it.next()) |entry| {
            entry.value_ptr.deinit(alloc);
        }
        buffers.deinit(alloc);
    }

    while (true) {
        // Read the 4-byte length header.
        var len_buf: [4]u8 = undefined;
        if (!try readExact(stdin_fd, &len_buf)) break;

        const msg_len: usize = std.mem.readInt(u32, &len_buf, .big);
        if (msg_len == 0) continue;
        if (msg_len > max_inbound_frame_size) {
            std.log.err("inbound parser frame exceeds {} byte limit: {}", .{
                max_inbound_frame_size,
                msg_len,
            });
            return error.FrameTooLarge;
        }

        const payload = try alloc.alloc(u8, msg_len);
        defer alloc.free(payload);
        if (!try readExact(stdin_fd, payload)) break;

        // A budget lasts until the end of the frame that set it, so a frame without set_budget runs without one.
        hl.budget.clear();

        // Dispatch commands within the payload.
        var offset: usize = 0;
        while (offset < msg_len) {
            const remaining = payload[offset..];
            const cmd_size = protocol.commandSize(remaining);

            // edit_buffer needs special handling: decode full edits from raw payload.
            if (remaining[0] == protocol.OP_EDIT_BUFFER) {
                handleEditBuffer(hl, remaining[1..cmd_size], stdout, alloc, &buffers) catch |err| {
                    std.log.err("edit_buffer command failed: {}", .{err});
                };
            } else if (remaining[0] == protocol.OP_CLOSE_BUFFER) {
                handleCloseBuffer(remaining[1..cmd_size], alloc, &buffers);
            } else {
                const cmd = protocol.decodeCommand(remaining) catch |err| {
                    std.log.err("parser command decode failed: {}", .{err});
                    break;
                };
                handleCommand(hl, cmd, stdout, alloc, &buffers) catch |err| {
                    std.log.err("parser command failed: {}", .{err});
                };
            }
            offset += cmd_size;
        }
    }
}

/// Map from buffer_id to per-buffer state.
const BufferMap = std.AutoHashMapUnmanaged(u32, BufferState);

/// Per-buffer state: keeps a mutable copy of the source, the parse tree, the injected-language trees, the language
/// name and the injection ranges. Each buffer owns its trees and ranges independently so parsing buffer A never
/// destroys buffer B's tree, reparses B's code blocks with A's trees, or answers a language query for B with A's
/// embedded languages.
const BufferState = struct {
    source: std.ArrayListUnmanaged(u8) = .empty,
    /// Owned copy of the language name (allocated from `alloc`).
    language_name: ?[]u8 = null,
    tree: ?*c.TSTree = null,
    /// Embedded-language regions from this buffer's last highlight, empty when it has none or its text changed
    /// without a highlight. Owned here and freed with `alloc`, the allocator the highlighter allocated them with.
    /// Each `language` is a registry key of the highlighter, which outlives every buffer.
    injection_ranges: []highlighter_mod.InjectionRange = &.{},
    /// Whether the last injection ranges sent to the BEAM for this buffer were non-empty. The BEAM keeps the last
    /// ranges it received per buffer, so ranges that become empty must be sent once to replace them.
    injection_ranges_reported: bool = false,
    /// The injected-language trees of this buffer's last highlight (#4487), in step with `tree`: every edit `tree`
    /// receives, they receive too, and they go whenever `tree` is parsed from nothing or the injection ranges are
    /// dropped. Unlike `tree`, they are never installed in the highlighter: every parse and highlight of this buffer
    /// passes them explicitly, so no command can pair them with another buffer's text.
    injections: highlighter_mod.InjectionLayers = .{},

    /// Replace the entire source (used by parse_buffer).
    fn setSource(self: *BufferState, alloc: std.mem.Allocator, content: []const u8) !void {
        self.source.clearRetainingCapacity();
        try self.source.appendSlice(alloc, content);
    }

    /// Apply edit deltas to the stored source, in order.
    /// Returns error.StaleEdit if any delta's byte range is inconsistent with
    /// the current source length, which indicates the BEAM and parser are out
    /// of sync (e.g., after system sleep/wake). Callers should fall back to a
    /// full reparse when this happens.
    fn applyEdits(self: *BufferState, alloc: std.mem.Allocator, edits: []const protocol.EditDelta) !void {
        for (edits) |edit| {
            const start: usize = @intCast(edit.start_byte);
            const old_end: usize = @intCast(edit.old_end_byte);

            // Stale delta: the byte range must fit the source mirror exactly.
            // This means the BEAM's view of the buffer doesn't match ours.
            if (old_end < start or start > self.source.items.len or old_end > self.source.items.len) return error.StaleEdit;

            // Replace [start..old_end) with inserted_text.
            try self.source.replaceRange(alloc, start, old_end - start, edit.inserted_text);
        }
    }

    /// Install the owned name only after Tree-sitter accepts the grammar.
    /// A different name drops the injection ranges and injected trees produced using the old name's queries.
    fn setLanguage(self: *BufferState, hl: *highlighter_mod.Highlighter, alloc: std.mem.Allocator, name: []const u8) !void {
        const changed = if (self.language_name) |old| !std.mem.eql(u8, old, name) else true;
        const copy = try alloc.dupe(u8, name);
        errdefer alloc.free(copy);
        if (!hl.setLanguage(name)) return error.LanguageRejected;
        if (self.language_name) |old| alloc.free(old);
        self.language_name = copy;
        if (changed) self.discardInjections(alloc);
        if (self.tree) |tree| {
            // The injected trees are in step with the outer tree, so they go with it.
            if (c.ts_tree_language(tree) != hl.current_language) self.discardTrees(alloc);
        }
    }

    /// Takes ownership of `ranges`, the injection ranges of this buffer's latest highlight, and frees the previous ones.
    fn replaceInjectionRanges(self: *BufferState, alloc: std.mem.Allocator, ranges: []highlighter_mod.InjectionRange) void {
        if (self.injection_ranges.len > 0) alloc.free(self.injection_ranges);
        self.injection_ranges = ranges;
    }

    /// Drops the injection ranges and the injected trees when the buffer's text or language changed and no highlight
    /// describes it. The next highlight parses every injected layer from nothing.
    fn discardInjections(self: *BufferState, alloc: std.mem.Allocator) void {
        self.replaceInjectionRanges(alloc, &.{});
        self.injections.discard();
    }

    /// Drops the outer tree with the injected trees and injection ranges once they no longer describe the source,
    /// as after an edit that could not be applied: nothing is reparsed from them, and the next parse starts from
    /// nothing.
    fn discardTrees(self: *BufferState, alloc: std.mem.Allocator) void {
        if (self.tree) |t| {
            c.ts_tree_delete(t);
            self.tree = null;
        }
        self.discardInjections(alloc);
    }

    fn deinit(self: *BufferState, alloc: std.mem.Allocator) void {
        if (self.tree) |t| c.ts_tree_delete(t);
        if (self.language_name) |name| alloc.free(name);
        self.discardInjections(alloc);
        self.injections.deinit();
        self.source.deinit(alloc);
    }
};

/// Get or create a BufferState for the given buffer_id.
fn getOrCreateBuffer(buffers: *BufferMap, alloc: std.mem.Allocator, buffer_id: u32) !*BufferState {
    const gop = try buffers.getOrPut(alloc, buffer_id);
    if (!gop.found_existing) {
        gop.value_ptr.* = .{};
    }
    return gop.value_ptr;
}

/// Switch the highlighter's active language to match a buffer's language
/// and install the buffer's tree (so incremental parsing works correctly).
/// Returns true if the highlighter is ready (language set), false otherwise.
fn activateBuffer(hl: *highlighter_mod.Highlighter, bs: *BufferState) bool {
    const lang_name = bs.language_name orelse return false;

    // Switch language if needed (this loads cached queries).
    const lang_changed = if (hl.current_language_name) |current|
        !std.mem.eql(u8, current, lang_name)
    else
        true;

    if (lang_changed) {
        // setLanguage deletes hl.tree, but we're about to replace it
        // with the buffer's tree anyway.
        if (!hl.setLanguage(lang_name)) return false;
    } else if (hl.current_language == null) {
        return false;
    }

    // Install this buffer's tree into the highlighter (may be null for first parse).
    // We transfer ownership: the highlighter holds it during the operation,
    // and we save it back to BufferState after.
    hl.tree = bs.tree;
    bs.tree = null;
    hl.current_source = if (bs.source.items.len > 0) bs.source.items else null;

    return hl.current_language != null;
}

/// Save the highlighter's tree back to the buffer state after a parse/query operation.
fn saveTreeToBuffer(hl: *highlighter_mod.Highlighter, bs: *BufferState) void {
    bs.tree = hl.tree;
    hl.tree = null;
}

/// Dispatch a highlight-related command to the Highlighter and send responses.
fn handleCommand(
    hl: *highlighter_mod.Highlighter,
    cmd: protocol.RenderCommand,
    stdout: *std.Io.Writer,
    alloc: std.mem.Allocator,
    buffers: *BufferMap,
) !void {
    switch (cmd) {
        .set_language => |sl| {
            const bs = try getOrCreateBuffer(buffers, alloc, sl.buffer_id);
            bs.setLanguage(hl, alloc, sl.name) catch return;
        },
        .parse_buffer => |pb| {
            const bs = try getOrCreateBuffer(buffers, alloc, pb.buffer_id);
            // Every path below sends highlight spans and then parse_complete, except a parse its budget stopped.
            bs.setSource(alloc, pb.source) catch |err| {
                std.log.err("parse_buffer: source update failed for buffer {d}: {}", .{ pb.buffer_id, err });
                sendEmptyHighlight(bs, pb.buffer_id, pb.version, stdout, alloc) catch {};
                return sendParseComplete(pb.buffer_id, pb.version, stdout);
            };

            // Activate this buffer (sets language, installs its tree).
            if (!activateBuffer(hl, bs)) {
                std.log.err("parse_buffer: activation failed for buffer {d}", .{pb.buffer_id});
                sendEmptyHighlight(bs, pb.buffer_id, pb.version, stdout, alloc) catch {};
                return sendParseComplete(pb.buffer_id, pb.version, stdout);
            }

            hl.parseFull(bs.source.items, &bs.injections) catch |err| {
                if (err == error.BudgetExceeded) return stopParse(hl, bs, pb.buffer_id, pb.version, stdout, alloc);
                std.log.err("parse_buffer: parse failed for buffer {d}: {}", .{ pb.buffer_id, err });
                saveTreeToBuffer(hl, bs);
                sendEmptyHighlight(bs, pb.buffer_id, pb.version, stdout, alloc) catch {};
                return sendParseComplete(pb.buffer_id, pb.version, stdout);
            };

            sendParseResults(hl, bs, pb.buffer_id, pb.version, stdout, alloc);

            // Save tree back to buffer state.
            saveTreeToBuffer(hl, bs);
        },
        .set_budget => |milliseconds| hl.budget.start(milliseconds),
        // Compiling ahead is only an optimization: a language this program lacks is compiled, or rejected, when a
        // buffer of it arrives, so the result is not reported.
        .prepare_language => |name| _ = hl.prepareLanguage(name),
        .edit_buffer => {
            // Handled at dispatch level via handleEditBuffer().
        },
        .set_highlight_query => |shq| {
            if (buffers.getPtr(shq.buffer_id)) |bs| {
                if (!activateBuffer(hl, bs)) return;
                hl.setHighlightQuery(shq.source) catch {};
                saveTreeToBuffer(hl, bs);
            } else {
                hl.setHighlightQuery(shq.source) catch {};
            }
        },
        .set_injection_query => |siq| {
            if (buffers.getPtr(siq.buffer_id)) |bs| {
                if (!activateBuffer(hl, bs)) return;
                hl.setInjectionQuery(siq.source) catch {};
                saveTreeToBuffer(hl, bs);
            } else {
                hl.setInjectionQuery(siq.source) catch {};
            }
        },
        .set_fold_query => |sfq| {
            if (buffers.getPtr(sfq.buffer_id)) |bs| {
                if (!activateBuffer(hl, bs)) return;
                hl.setFoldQuery(sfq.source) catch {};
                saveTreeToBuffer(hl, bs);
            } else {
                hl.setFoldQuery(sfq.source) catch {};
            }
        },
        .set_indent_query => |siq_cmd| {
            if (buffers.getPtr(siq_cmd.buffer_id)) |bs| {
                if (!activateBuffer(hl, bs)) return;
                hl.setIndentQuery(siq_cmd.source) catch {};
                saveTreeToBuffer(hl, bs);
            } else {
                hl.setIndentQuery(siq_cmd.source) catch {};
            }
        },
        .request_indent => |req| {
            const bs = buffers.getPtr(req.buffer_id) orelse return;
            if (!activateBuffer(hl, bs)) return;
            const level = hl.computeIndent(req.line);
            saveTreeToBuffer(hl, bs);
            if (hl.budget.exceeded) return sendBudgetExceeded(stdout, .request, req.buffer_id, req.request_id);
            var rbuf: [13]u8 = undefined;
            const rlen = protocol.encodeIndentResult(&rbuf, req.request_id, req.line, level);
            try protocol.writeMessage(stdout, rbuf[0..rlen]);
            try stdout.flush();
        },
        .set_textobject_query => |stq| {
            if (buffers.getPtr(stq.buffer_id)) |bs| {
                if (!activateBuffer(hl, bs)) return;
                hl.setTextobjectQuery(stq.source) catch {};
                saveTreeToBuffer(hl, bs);
            } else {
                hl.setTextobjectQuery(stq.source) catch {};
            }
        },
        .set_tags_query => |stq| {
            if (buffers.getPtr(stq.buffer_id)) |bs| {
                if (!activateBuffer(hl, bs)) return;
                hl.setTagsQuery(stq.source) catch {};
                saveTreeToBuffer(hl, bs);
            } else {
                hl.setTagsQuery(stq.source) catch {};
            }
        },
        .request_textobject => |req| {
            const bs = buffers.getPtr(req.buffer_id) orelse {
                try sendTextobjectResult(stdout, req.request_id, null);
                return;
            };
            if (!activateBuffer(hl, bs)) {
                try sendTextobjectResult(stdout, req.request_id, null);
                return;
            }
            const result = hl.findTextobject(req.row, req.col, req.capture_name);
            saveTreeToBuffer(hl, bs);
            if (hl.budget.exceeded) return sendBudgetExceeded(stdout, .request, req.buffer_id, req.request_id);
            try sendTextobjectResult(stdout, req.request_id, result);
        },
        .request_textobject_target => |req| {
            const bs = buffers.getPtr(req.buffer_id) orelse {
                try sendTextobjectTargetResult(stdout, req.request_id, null);
                return;
            };
            if (!activateBuffer(hl, bs)) {
                try sendTextobjectTargetResult(stdout, req.request_id, null);
                return;
            }
            const target = hl.findTextobjectTarget(req.kind, req.direction, req.row, req.col, req.count);
            saveTreeToBuffer(hl, bs);
            if (hl.budget.exceeded) return sendBudgetExceeded(stdout, .request, req.buffer_id, req.request_id);
            try sendTextobjectTargetResult(stdout, req.request_id, target);
        },
        .request_document_symbols => |req| {
            const bs = buffers.getPtr(req.buffer_id) orelse {
                try sendDocumentSymbolsResult(stdout, req.request_id, &.{}, alloc);
                return;
            };
            if (!activateBuffer(hl, bs)) {
                try sendDocumentSymbolsResult(stdout, req.request_id, &.{}, alloc);
                return;
            }
            const symbols = hl.collectSymbols(alloc);
            defer if (symbols.len > 0) alloc.free(symbols);
            saveTreeToBuffer(hl, bs);
            if (hl.budget.exceeded) return sendBudgetExceeded(stdout, .request, req.buffer_id, req.request_id);
            try sendDocumentSymbolsResult(stdout, req.request_id, symbols, alloc);
        },
        .request_match_item => |req| {
            const bs = buffers.getPtr(req.buffer_id) orelse {
                try sendMatchItemResult(stdout, req.request_id, null);
                return;
            };
            if (!activateBuffer(hl, bs)) {
                try sendMatchItemResult(stdout, req.request_id, null);
                return;
            }
            const result = hl.findMatchingItem(req.row, req.col);
            saveTreeToBuffer(hl, bs);
            try sendMatchItemResult(stdout, req.request_id, result);
        },
        .request_structural_nav => |req| {
            const bs = buffers.getPtr(req.buffer_id) orelse {
                try sendStructuralNavResult(stdout, req.request_id, null);
                return;
            };
            if (!activateBuffer(hl, bs)) {
                try sendStructuralNavResult(stdout, req.request_id, null);
                return;
            }
            const result = hl.structuralNav(req.row, req.col, req.action);
            saveTreeToBuffer(hl, bs);
            try sendStructuralNavResult(stdout, req.request_id, result);
        },
        .load_grammar => |lg| {
            hl.loadGrammar(lg.name, lg.path) catch {
                var rbuf: [260]u8 = undefined;
                const rlen = protocol.encodeGrammarLoaded(&rbuf, false, lg.name) catch return;
                try protocol.writeMessage(stdout, rbuf[0..rlen]);
                try stdout.flush();
                return;
            };
            var rbuf: [260]u8 = undefined;
            const rlen = try protocol.encodeGrammarLoaded(&rbuf, true, lg.name);
            try protocol.writeMessage(stdout, rbuf[0..rlen]);
            try stdout.flush();
        },
        .query_language_at => |q| {
            if (buffers.getPtr(q.buffer_id)) |bs| {
                if (!activateBuffer(hl, bs)) {
                    try sendLanguageAtResponse(stdout, q.request_id, null);
                    return;
                }
                const lang = hl.languageAt(bs.injection_ranges, q.byte_offset);
                saveTreeToBuffer(hl, bs);
                try sendLanguageAtResponse(stdout, q.request_id, lang);
            } else {
                try sendLanguageAtResponse(stdout, q.request_id, null);
            }
        },
        .close_buffer => {
            // Handled at dispatch level via handleCloseBuffer().
        },
        // Render commands are not handled by the parser process.
        else => {},
    }
}

/// Handle an edit_buffer command: decode edits, patch stored source,
/// incrementally reparse, send highlight results.
fn handleEditBuffer(
    hl: *highlighter_mod.Highlighter,
    data: []const u8,
    stdout: *std.Io.Writer,
    alloc: std.mem.Allocator,
    buffers: *BufferMap,
) !void {
    const decoded = protocol.decodeEditBuffer(data, alloc) catch return;
    defer alloc.free(decoded.edits);

    const bs = try getOrCreateBuffer(buffers, alloc, decoded.buffer_id);

    // Apply edits to stored source. If the deltas are stale (byte offsets
    // don't match our source), or an edit failed partway, discard the trees
    // and ask the BEAM to send a full parse_buffer. Attempting to parse with
    // mismatched source and tree causes memory corruption in tree-sitter.
    bs.applyEdits(alloc, decoded.edits) catch |err| {
        // Source and trees are out of sync. Delete the trees so the next
        // parse_buffer from the BEAM starts fresh.
        bs.discardTrees(alloc);
        bs.source.clearRetainingCapacity();
        std.log.warn("edit_buffer: {s} for buffer {d}, requesting full reparse", .{ if (err == error.StaleEdit) "stale deltas" else @errorName(err), decoded.buffer_id });

        // Tell the BEAM to resend the full buffer content.
        var reparse_buf: [5]u8 = undefined;
        const len = protocol.encodeRequestReparse(&reparse_buf, decoded.buffer_id) catch return;
        protocol.writeMessage(stdout, reparse_buf[0..len]) catch return;
        stdout.flush() catch {};
        return;
    };

    // Every path below sends highlight spans and then parse_complete, except a parse its budget stopped.

    // Activate this buffer (sets language, installs its tree for incremental parsing).
    if (!activateBuffer(hl, bs)) {
        std.log.err("edit_buffer: activation failed for buffer {d}", .{decoded.buffer_id});
        // The source took the edits and neither tree did, so neither describes the source any more.
        bs.discardTrees(alloc);
        sendEmptyHighlight(bs, decoded.buffer_id, decoded.version, stdout, alloc) catch {};
        return sendParseComplete(decoded.buffer_id, decoded.version, stdout);
    }

    // Incremental parse using the patched source. The buffer's injected trees take the same edits.
    hl.parseIncremental(decoded.edits, bs.source.items, &bs.injections) catch |incremental_err| {
        // A parse its budget stopped is not tried again from nothing: that would cost the budget twice.
        if (incremental_err == error.BudgetExceeded) return stopParse(hl, bs, decoded.buffer_id, decoded.version, stdout, alloc);
        // Fallback: full parse on the patched source, which discards the injected trees.
        hl.parseFull(bs.source.items, &bs.injections) catch |err| {
            if (err == error.BudgetExceeded) return stopParse(hl, bs, decoded.buffer_id, decoded.version, stdout, alloc);
            std.log.err("edit_buffer: incremental and full parse failed for buffer {d}: {}", .{ decoded.buffer_id, err });
            saveTreeToBuffer(hl, bs);
            sendEmptyHighlight(bs, decoded.buffer_id, decoded.version, stdout, alloc) catch {};
            return sendParseComplete(decoded.buffer_id, decoded.version, stdout);
        };
    };

    sendParseResults(hl, bs, decoded.buffer_id, decoded.version, stdout, alloc);

    // Save tree back to buffer state.
    saveTreeToBuffer(hl, bs);
}

/// Handle a close_buffer command: free the buffer's state, trees and injection ranges.
fn handleCloseBuffer(
    data: []const u8,
    alloc: std.mem.Allocator,
    buffers: *BufferMap,
) void {
    if (data.len < 4) return;
    const buffer_id = std.mem.readInt(u32, data[0..4], .big);

    if (buffers.fetchRemove(buffer_id)) |kv| {
        var bs = kv.value;
        // BufferState.deinit frees the tree (if any), the injected trees, injection ranges and source.
        bs.deinit(alloc);
    }
}

/// Send a language-at-position response to stdout.
fn sendLanguageAtResponse(stdout: *std.Io.Writer, request_id: u32, language: ?[]const u8) !void {
    var rbuf: [260]u8 = undefined;
    const rlen = protocol.encodeLanguageAtResponse(&rbuf, request_id, language) catch return;
    try protocol.writeMessage(stdout, rbuf[0..rlen]);
    try stdout.flush();
}

fn sendTextobjectResult(stdout: *std.Io.Writer, request_id: u32, result: ?protocol.TextobjectResult) !void {
    var rbuf: [22]u8 = undefined;
    const rlen = protocol.encodeTextobjectResult(&rbuf, request_id, result);
    try protocol.writeMessage(stdout, rbuf[0..rlen]);
    try stdout.flush();
}

fn sendMatchItemResult(stdout: *std.Io.Writer, request_id: u32, result: ?protocol.MatchItemResult) !void {
    var rbuf: [14]u8 = undefined;
    const rlen = protocol.encodeMatchItemResult(&rbuf, request_id, result);
    try protocol.writeMessage(stdout, rbuf[0..rlen]);
    try stdout.flush();
}

fn sendStructuralNavResult(stdout: *std.Io.Writer, request_id: u32, result: ?protocol.StructuralNavResult) !void {
    var rbuf: [280]u8 = undefined;
    const rlen = protocol.encodeNodeInfo(&rbuf, request_id, result);
    try protocol.writeMessage(stdout, rbuf[0..rlen]);
    try stdout.flush();
}

fn sendTextobjectTargetResult(stdout: *std.Io.Writer, request_id: u32, target: ?protocol.TextobjectTarget) !void {
    var rbuf: [14]u8 = undefined;
    const rlen = protocol.encodeTextobjectTargetResult(&rbuf, request_id, target);
    try protocol.writeMessage(stdout, rbuf[0..rlen]);
    try stdout.flush();
}

/// Answers a document symbols request. A failed encoding still answers, with no symbols, so the request never waits for its timeout.
fn sendDocumentSymbolsResult(
    stdout: *std.Io.Writer,
    request_id: u32,
    symbols: []const highlighter_mod.Highlighter.DocumentSymbol,
    alloc: std.mem.Allocator,
) !void {
    const buf = protocol.encodeDocumentSymbolsResult(alloc, request_id, symbols) catch {
        var empty: [9]u8 = undefined;
        const len = protocol.encodeEmptyDocumentSymbolsResult(&empty, request_id);
        try protocol.writeMessage(stdout, empty[0..len]);
        try stdout.flush();
        return;
    };
    defer alloc.free(buf);
    try protocol.writeMessage(stdout, buf);
    try stdout.flush();
}

/// Sends every result of the parse of `bs` that just finished, then parse_complete, in the order the editor needs them:
/// the highlight result is written as soon as the highlight queries finish, and the fold query runs after it, so
/// highlights never wait for folds (#4314, #4476). A budget that runs out before the highlight result is complete
/// sends `budget_exceeded` and nothing else. One that runs out in the fold query, after the highlights were written,
/// sends `budget_exceeded` in place of the fold ranges and parse_complete; the BEAM clears that parse's highlights.
fn sendParseResults(
    hl: *highlighter_mod.Highlighter,
    bs: *BufferState,
    buffer_id: u32,
    version: u32,
    stdout: *std.Io.Writer,
    alloc: std.mem.Allocator,
) void {
    sendHighlightCompletion(hl, bs, buffer_id, version, stdout, alloc) catch |err| {
        if (err == error.BudgetExceeded) return stopParse(hl, bs, buffer_id, version, stdout, alloc);
    };
    if (hl.fold_query != null) {
        const folds = hl.runFoldQuery(alloc) catch |err| switch (err) {
            error.BudgetExceeded => return stopParse(hl, bs, buffer_id, version, stdout, alloc),
            else => null,
        };
        if (folds) |ranges| {
            defer alloc.free(ranges);
            sendFoldRanges(ranges, buffer_id, version, stdout, alloc) catch {};
        }
    }
    sendParseComplete(buffer_id, version, stdout);
}

/// Ends a parse its budget stopped (#4476) with `budget_exceeded`, in place of its parse_complete. No fold ranges are
/// sent; highlights are sent only when the stop came after them, in the fold query. The buffer's tree, injected trees
/// and injection ranges are dropped: a stopped parse may not have finished them, and `edit_buffer` has already patched
/// the source, which keeps the text of the stopped command. `Minga.Parser.Manager` sends a full parse_buffer before
/// anything else for the buffer, so its next parse starts from nothing. Other buffers' trees are untouched.
fn stopParse(
    hl: *highlighter_mod.Highlighter,
    bs: *BufferState,
    buffer_id: u32,
    version: u32,
    stdout: *std.Io.Writer,
    alloc: std.mem.Allocator,
) void {
    saveTreeToBuffer(hl, bs);
    bs.discardTrees(alloc);
    sendBudgetExceeded(stdout, .parse, buffer_id, version);
}

/// Sends `budget_exceeded` for a parse (`id` is its version) or a request (`id` is its request ID).
fn sendBudgetExceeded(stdout: *std.Io.Writer, subject: protocol.BudgetSubject, buffer_id: u32, id: u32) void {
    var buf: [10]u8 = undefined;
    protocol.writeMessage(stdout, protocol.encodeBudgetExceeded(&buf, subject, buffer_id, id)) catch |err| {
        std.log.err("budget_exceeded failed for buffer {d}: {}", .{ buffer_id, err });
        return;
    };
    stdout.flush() catch {};
}

/// Send fold range results to stdout.
fn sendFoldRanges(
    ranges: []const highlighter_mod.Highlighter.FoldRange,
    buffer_id: u32,
    version: u32,
    stdout: *std.Io.Writer,
    alloc: std.mem.Allocator,
) !void {
    const buf = try protocol.encodeFoldRanges(alloc, buffer_id, version, ranges);
    defer alloc.free(buf);
    try protocol.writeMessage(stdout, buf);
    try stdout.flush();
}

/// Sends highlight results when configured, or an empty completion when highlighting is unavailable.
/// The highlighted buffer `bs` takes the injection ranges and injected trees of the result, or none when nothing was
/// highlighted.
fn sendHighlightCompletion(
    hl: *highlighter_mod.Highlighter,
    bs: *BufferState,
    buffer_id: u32,
    version: u32,
    stdout: *std.Io.Writer,
    alloc: std.mem.Allocator,
) !void {
    if (hl.query == null) return sendEmptyHighlight(bs, buffer_id, version, stdout, alloc);

    var result = hl.highlightWithInjections(&bs.injections) catch |err| {
        // Nothing has been sent for this parse; the caller sends budget_exceeded instead.
        if (err == error.BudgetExceeded) return err;
        std.log.err("highlight generation failed for buffer {d}: {}", .{ buffer_id, err });
        return sendEmptyHighlight(bs, buffer_id, version, stdout, alloc);
    };
    defer result.deinit();
    bs.replaceInjectionRanges(alloc, result.takeInjectionRanges());

    sendHighlightResults(&result, bs.source.items, buffer_id, version, stdout, alloc) catch |err| {
        std.log.err("highlight results failed for buffer {d}: {}", .{ buffer_id, err });
        try sendEmptyLineSpans(bs.source.items, buffer_id, version, stdout, alloc);
    };
    try sendInjectionRanges(bs, buffer_id, stdout, alloc);
}

/// Sends an empty highlight for a buffer whose text was not highlighted, and drops the buffer's injection ranges and
/// injected trees, which no longer describe its text.
fn sendEmptyHighlight(
    bs: *BufferState,
    buffer_id: u32,
    version: u32,
    stdout: *std.Io.Writer,
    alloc: std.mem.Allocator,
) !void {
    bs.discardInjections(alloc);
    try sendEmptyLineSpans(bs.source.items, buffer_id, version, stdout, alloc);
    try sendInjectionRanges(bs, buffer_id, stdout, alloc);
}

/// Sends the buffer's injection ranges when it has some, or an empty list once when its ranges became empty, so
/// the BEAM's copy for this buffer always matches the buffer's latest highlight.
fn sendInjectionRanges(bs: *BufferState, buffer_id: u32, stdout: *std.Io.Writer, alloc: std.mem.Allocator) !void {
    if (bs.injection_ranges.len == 0 and !bs.injection_ranges_reported) return;

    const inj_buf = protocol.encodeInjectionRanges(alloc, buffer_id, bs.injection_ranges) catch |err| switch (err) {
        error.OutOfMemory => return err,
        // Ranges that do not fit one frame are dropped, and the BEAM is sent an empty list, so its copy never
        // describes another text: the language at a position falls back to the buffer's own.
        error.FrameTooLarge => {
            std.log.err("injection ranges of buffer {d} do not fit one frame: {d} ranges", .{ buffer_id, bs.injection_ranges.len });
            bs.replaceInjectionRanges(alloc, &.{});
            return sendInjectionRanges(bs, buffer_id, stdout, alloc);
        },
    };
    defer alloc.free(inj_buf);
    try protocol.writeMessage(stdout, inj_buf);
    try stdout.flush();
    bs.injection_ranges_reported = bs.injection_ranges.len > 0;
}

/// Sends the last message of a parse. Highlights go first so they reach the screen as early as possible; folds
/// follow, and this message tells the BEAM that nothing more of the parse is coming (#4314).
/// Text-object targets and document symbols are not part of a parse; they answer requests (#4477).
fn sendParseComplete(buffer_id: u32, version: u32, stdout: *std.Io.Writer) void {
    var buf: [9]u8 = undefined;
    const msg = protocol.encodeParseComplete(&buf, buffer_id, version);
    protocol.writeMessage(stdout, msg) catch |err| {
        std.log.err("parse_complete failed for buffer {d}: {}", .{ buffer_id, err });
        return;
    };
    stdout.flush() catch {};
}

/// Sends an empty highlight response for a parse that produced no highlights: every line of `source` with no
/// records.
fn sendEmptyLineSpans(
    source: []const u8,
    buffer_id: u32,
    version: u32,
    stdout: *std.Io.Writer,
    alloc: std.mem.Allocator,
) !void {
    const line_spans_buf = try protocol.encodeHighlightLineSpans(alloc, buffer_id, version, source, &.{});
    defer alloc.free(line_spans_buf);
    try protocol.writeMessage(stdout, line_spans_buf);
    try stdout.flush();
}

/// Send highlight results (names, line spans, conceal spans) to stdout. `source` is the text the spans index.
/// The line spans are encoded before anything is written, so a failure to encode them sends nothing and the caller's
/// empty response is the only highlight of the parse.
fn sendHighlightResults(
    result: *const highlighter_mod.HighlightResult,
    source: []const u8,
    buffer_id: u32,
    version: u32,
    stdout: *std.Io.Writer,
    alloc: std.mem.Allocator,
) !void {
    const line_spans_buf = try protocol.encodeHighlightLineSpans(alloc, buffer_id, version, source, result.spans);
    defer alloc.free(line_spans_buf);

    const names_buf = try protocol.encodeHighlightNames(alloc, buffer_id, result.capture_names);
    defer alloc.free(names_buf);
    try protocol.writeMessage(stdout, names_buf);

    try protocol.writeMessage(stdout, line_spans_buf);

    if (result.conceal_spans.len > 0) {
        const conceal_buf = try protocol.encodeConcealSpans(alloc, buffer_id, version, result.conceal_spans);
        defer alloc.free(conceal_buf);
        try protocol.writeMessage(stdout, conceal_buf);
    }

    try stdout.flush();
}

/// Read exactly `buf.len` bytes from `fd`, blocking until done.
/// Returns `false` on EOF, `true` when all bytes are read.
fn readExact(fd: std.posix.fd_t, buf: []u8) !bool {
    var total: usize = 0;
    while (total < buf.len) {
        const n = try std.posix.read(fd, buf[total..]);
        if (n == 0) return false;
        total += n;
    }
    return true;
}

// ── BufferState.applyEdits tests ──────────────────────────────────────────────

const testing = std.testing;

test "set_language preserves the buffer and active grammar if allocating the new name fails" {
    var hl = try highlighter_mod.Highlighter.init(testing.allocator);
    defer hl.deinit();
    var backing: [3]u8 = undefined;
    var fba = std.heap.FixedBufferAllocator.init(&backing);
    const alloc = fba.allocator();

    var bs: BufferState = .{};
    defer bs.deinit(alloc);

    try bs.setLanguage(&hl, alloc, "zig");
    try testing.expectError(error.OutOfMemory, bs.setLanguage(&hl, alloc, "elixir"));
    try testing.expectEqualStrings("zig", bs.language_name.?);
    try testing.expectEqualStrings("zig", hl.current_language_name.?);
}

test "applyEdits: valid edit replaces text" {
    var bs: BufferState = .{};
    defer bs.deinit(testing.allocator);
    try bs.setSource(testing.allocator, "hello world");

    const edits = [_]protocol.EditDelta{.{
        .start_byte = 5,
        .old_end_byte = 11,
        .new_end_byte = 13,
        .start_row = 0,
        .start_col = 5,
        .old_end_row = 0,
        .old_end_col = 11,
        .new_end_row = 0,
        .new_end_col = 13,
        .inserted_text = " universe",
    }};

    try bs.applyEdits(testing.allocator, &edits);
    try testing.expectEqualStrings("hello universe", bs.source.items);
}

test "applyEdits: returns StaleEdit when old_end_byte < start_byte" {
    var bs: BufferState = .{};
    defer bs.deinit(testing.allocator);
    try bs.setSource(testing.allocator, "hello world");

    const edits = [_]protocol.EditDelta{.{
        .start_byte = 8,
        .old_end_byte = 3, // before start: stale/corrupted delta
        .new_end_byte = 8,
        .start_row = 0,
        .start_col = 8,
        .old_end_row = 0,
        .old_end_col = 3,
        .new_end_row = 0,
        .new_end_col = 8,
        .inserted_text = "",
    }};

    try testing.expectError(error.StaleEdit, bs.applyEdits(testing.allocator, &edits));
    // Source should be unchanged after the error.
    try testing.expectEqualStrings("hello world", bs.source.items);
}

test "applyEdits: returns StaleEdit when start_byte exceeds source length" {
    var bs: BufferState = .{};
    defer bs.deinit(testing.allocator);
    try bs.setSource(testing.allocator, "hi");

    const edits = [_]protocol.EditDelta{.{
        .start_byte = 100,
        .old_end_byte = 105,
        .new_end_byte = 103,
        .start_row = 5,
        .start_col = 0,
        .old_end_row = 5,
        .old_end_col = 5,
        .new_end_row = 5,
        .new_end_col = 3,
        .inserted_text = "abc",
    }};

    try testing.expectError(error.StaleEdit, bs.applyEdits(testing.allocator, &edits));
    try testing.expectEqualStrings("hi", bs.source.items);
}

test "applyEdits: returns StaleEdit on empty source with non-zero offsets" {
    var bs: BufferState = .{};
    defer bs.deinit(testing.allocator);
    // Source is empty (simulates a cleared buffer after previous StaleEdit).

    const edits = [_]protocol.EditDelta{.{
        .start_byte = 10,
        .old_end_byte = 15,
        .new_end_byte = 12,
        .start_row = 0,
        .start_col = 10,
        .old_end_row = 0,
        .old_end_col = 15,
        .new_end_row = 0,
        .new_end_col = 12,
        .inserted_text = "ab",
    }};

    try testing.expectError(error.StaleEdit, bs.applyEdits(testing.allocator, &edits));
}

test "applyEdits: valid insert at beginning of source" {
    var bs: BufferState = .{};
    defer bs.deinit(testing.allocator);
    try bs.setSource(testing.allocator, "world");

    const edits = [_]protocol.EditDelta{.{
        .start_byte = 0,
        .old_end_byte = 0,
        .new_end_byte = 6,
        .start_row = 0,
        .start_col = 0,
        .old_end_row = 0,
        .old_end_col = 0,
        .new_end_row = 0,
        .new_end_col = 6,
        .inserted_text = "hello ",
    }};

    try bs.applyEdits(testing.allocator, &edits);
    try testing.expectEqualStrings("hello world", bs.source.items);
}

test "applyEdits: returns StaleEdit when old_end_byte exceeds source length" {
    var bs: BufferState = .{};
    defer bs.deinit(testing.allocator);
    try bs.setSource(testing.allocator, "hello world");

    const edits = [_]protocol.EditDelta{.{
        .start_byte = 6,
        .old_end_byte = 50,
        .new_end_byte = 10,
        .start_row = 0,
        .start_col = 6,
        .old_end_row = 0,
        .old_end_col = 50,
        .new_end_row = 0,
        .new_end_col = 10,
        .inserted_text = "mars",
    }};

    try testing.expectError(error.StaleEdit, bs.applyEdits(testing.allocator, &edits));
    try testing.expectEqualStrings("hello world", bs.source.items);
}

// ── Per-buffer injection range tests ──────────────────────────────────────────

/// Drives the command handlers the way `main` does, with one highlighter for every buffer, and records what they send.
const TestParser = struct {
    hl: highlighter_mod.Highlighter,
    buffers: BufferMap = .{},
    out: std.Io.Writer.Allocating,

    fn init() !TestParser {
        return .{
            .hl = try highlighter_mod.Highlighter.init(testing.allocator),
            .out = std.Io.Writer.Allocating.init(testing.allocator),
        };
    }

    /// Frees the buffers before the highlighter, in the order `main` does.
    fn deinit(self: *TestParser) void {
        var it = self.buffers.iterator();
        while (it.next()) |entry| entry.value_ptr.deinit(testing.allocator);
        self.buffers.deinit(testing.allocator);
        self.out.deinit();
        self.hl.deinit();
    }

    fn command(self: *TestParser, cmd: protocol.RenderCommand) !void {
        try handleCommand(&self.hl, cmd, &self.out.writer, testing.allocator, &self.buffers);
    }

    /// Sends set_language and parse_buffer for a buffer, as the editor does when it opens a file.
    fn open(self: *TestParser, buffer_id: u32, language: []const u8, source: []const u8) !void {
        self.out.clearRetainingCapacity();
        try self.command(.{ .set_language = .{ .buffer_id = buffer_id, .name = language } });
        try self.command(.{ .parse_buffer = .{ .buffer_id = buffer_id, .version = 1, .source = source } });
    }

    /// Sends one edit_buffer delta that replaces `old_text` at `start_byte` of `source` with `new_text`.
    fn edit(self: *TestParser, buffer_id: u32, source: []const u8, start_byte: u32, old_text: []const u8, new_text: []const u8) !void {
        const old_end_byte: u32 = start_byte + @as(u32, @intCast(old_text.len));
        try testing.expectEqualStrings(old_text, source[start_byte..old_end_byte]);
        const start = pointAt(source, start_byte);
        const old_end = pointAt(source, old_end_byte);
        const new_end = pointAt(new_text, @intCast(new_text.len));
        const new_end_row = start[0] + new_end[0];
        const new_end_col = if (new_end[0] == 0) start[1] + new_end[1] else new_end[1];

        // buffer_id, version, delta count, then one delta: bytes, points and the inserted text.
        var data: std.ArrayListUnmanaged(u8) = .empty;
        defer data.deinit(testing.allocator);
        try appendBig(u32, &data, buffer_id);
        try appendBig(u32, &data, 2);
        try appendBig(u16, &data, 1);
        const delta = [_]u32{
            start_byte,
            old_end_byte,
            start_byte + @as(u32, @intCast(new_text.len)),
            start[0],
            start[1],
            old_end[0],
            old_end[1],
            new_end_row,
            new_end_col,
            @intCast(new_text.len),
        };
        for (delta) |field| try appendBig(u32, &data, field);
        try data.appendSlice(testing.allocator, new_text);

        self.out.clearRetainingCapacity();
        try handleEditBuffer(&self.hl, data.items, &self.out.writer, testing.allocator, &self.buffers);
    }

    /// Asks for the language at a byte offset of a buffer and returns the answer, valid until the next command.
    fn languageAt(self: *TestParser, buffer_id: u32, byte_offset: u32) ![]const u8 {
        self.out.clearRetainingCapacity();
        try self.command(.{ .query_language_at = .{ .buffer_id = buffer_id, .request_id = 7, .byte_offset = byte_offset } });
        var messages = MessageIterator{ .bytes = self.out.written() };
        while (messages.next()) |payload| {
            if (payload[0] != protocol.OP_LANGUAGE_AT_RESPONSE) continue;
            const name_len = std.mem.readInt(u16, payload[5..7], .big);
            return payload[7 .. 7 + name_len];
        }
        return error.NoLanguageAtResponse;
    }

    /// Asks for a text-object target and returns the answer.
    fn textobjectTarget(
        self: *TestParser,
        buffer_id: u32,
        kind: u8,
        direction: protocol.TextobjectDirection,
        row: u32,
        col: u32,
        count: u16,
    ) !?protocol.TextobjectTarget {
        self.out.clearRetainingCapacity();
        try self.command(.{ .request_textobject_target = .{
            .buffer_id = buffer_id,
            .request_id = 9,
            .row = row,
            .col = col,
            .kind = kind,
            .direction = direction,
            .count = count,
        } });
        var messages = MessageIterator{ .bytes = self.out.written() };
        const payload = messages.next() orelse return error.NoTextobjectTargetResult;
        try testing.expectEqual(protocol.OP_TEXTOBJECT_TARGET_RESULT, payload[0]);
        try testing.expectEqual(@as(u32, 9), std.mem.readInt(u32, payload[1..5], .big));
        try testing.expectEqual(@as(?[]const u8, null), messages.next());
        if (payload[5] == 0) return null;
        return .{ .row = std.mem.readInt(u32, payload[6..10], .big), .col = std.mem.readInt(u32, payload[10..14], .big) };
    }

    /// Asks for a buffer's document symbols and returns them; their names are valid until the next command.
    fn documentSymbols(self: *TestParser, buffer_id: u32) ![]protocol.DocumentSymbol {
        self.out.clearRetainingCapacity();
        try self.command(.{ .request_document_symbols = .{ .buffer_id = buffer_id, .request_id = 11 } });
        var messages = MessageIterator{ .bytes = self.out.written() };
        const payload = messages.next() orelse return error.NoDocumentSymbolsResult;
        try testing.expectEqual(protocol.OP_DOCUMENT_SYMBOLS_RESULT, payload[0]);
        try testing.expectEqual(@as(u32, 11), std.mem.readInt(u32, payload[1..5], .big));
        try testing.expectEqual(@as(?[]const u8, null), messages.next());

        const count = std.mem.readInt(u32, payload[5..9], .big);
        const symbols = try testing.allocator.alloc(protocol.DocumentSymbol, count);
        errdefer testing.allocator.free(symbols);
        var off: usize = 9;
        for (symbols) |*symbol| {
            const name_len = std.mem.readInt(u16, payload[off + 1 ..][0..2], .big);
            const name_end = off + 3 + name_len;
            symbol.* = .{
                .kind = payload[off],
                .name = payload[off + 3 .. name_end],
                .start_row = std.mem.readInt(u32, payload[name_end..][0..4], .big),
                .start_col = std.mem.readInt(u32, payload[name_end + 4 ..][0..4], .big),
                .end_row = std.mem.readInt(u32, payload[name_end + 8 ..][0..4], .big),
                .end_col = std.mem.readInt(u32, payload[name_end + 12 ..][0..4], .big),
            };
            off = name_end + 16;
        }
        try testing.expectEqual(payload.len, off);
        return symbols;
    }

    /// The opcodes of the messages the last operation sent, in order.
    fn sentOpcodes(self: *TestParser) ![]u8 {
        var opcodes: std.ArrayListUnmanaged(u8) = .empty;
        errdefer opcodes.deinit(testing.allocator);
        var messages = MessageIterator{ .bytes = self.out.written() };
        while (messages.next()) |payload| try opcodes.append(testing.allocator, payload[0]);
        return opcodes.toOwnedSlice(testing.allocator);
    }

    /// The number of ranges in the injection_ranges message the last operation sent for a buffer, or null if none.
    fn sentInjectionRangeCount(self: *TestParser, buffer_id: u32) ?u32 {
        var count: ?u32 = null;
        var messages = MessageIterator{ .bytes = self.out.written() };
        while (messages.next()) |payload| {
            if (payload[0] != protocol.OP_INJECTION_RANGES) continue;
            if (std.mem.readInt(u32, payload[1..5], .big) != buffer_id) continue;
            count = std.mem.readInt(u32, payload[5..9], .big);
        }
        return count;
    }
};

/// Walks the length-prefixed messages a handler wrote.
const MessageIterator = struct {
    bytes: []const u8,
    offset: usize = 0,

    fn next(self: *MessageIterator) ?[]const u8 {
        if (self.offset + 4 > self.bytes.len) return null;
        const len = std.mem.readInt(u32, self.bytes[self.offset..][0..4], .big);
        const payload = self.bytes[self.offset + 4 .. self.offset + 4 + len];
        self.offset += 4 + len;
        return payload;
    }
};

fn appendBig(comptime T: type, data: *std.ArrayListUnmanaged(u8), value: T) !void {
    var bytes: [@sizeOf(T)]u8 = undefined;
    std.mem.writeInt(T, &bytes, value, .big);
    try data.appendSlice(testing.allocator, &bytes);
}

/// Row and byte column of a byte offset, as tree-sitter counts them.
fn pointAt(source: []const u8, byte_offset: u32) [2]u32 {
    const before = source[0..byte_offset];
    const row: u32 = @intCast(std.mem.count(u8, before, "\n"));
    const line_start = if (std.mem.lastIndexOfScalar(u8, before, '\n')) |i| i + 1 else 0;
    return .{ row, @intCast(before.len - line_start) };
}

/// No heading or paragraph, so the code block is the only injected region.
const fenced_markdown = "\n\n```elixir\nx = 1\n```\n";
/// Blank lines cover the offsets of `fenced_markdown`'s code block, so no region is injected there.
const plain_markdown = "# B\n\n\n\n\n\n\n\n\n\n\n\n\n\n\n\n\n\n\n\n\n\n\n\nEnd.\n";

fn fenceContentOffset() u32 {
    return @intCast(std.mem.indexOf(u8, fenced_markdown, "x = 1").?);
}

test "parser: rejecting a language preserves the source grammar, tree and injected ranges" {
    var p = try TestParser.init();
    defer p.deinit();
    const offset = fenceContentOffset();
    try p.open(1, "markdown", fenced_markdown);
    const buffer = p.buffers.getPtr(1).?;
    const tree = buffer.tree.?;

    try p.command(.{ .set_language = .{ .buffer_id = 1, .name = "missing" } });
    try testing.expectEqualStrings("markdown", p.hl.current_language_name.?);
    try testing.expectEqual(tree, buffer.tree.?);
    try testing.expectEqualStrings("elixir", try p.languageAt(1, offset));

    try p.command(.{ .set_language = .{ .buffer_id = 1, .name = "markdown" } });
    try testing.expectEqual(tree, buffer.tree.?);
    try testing.expectEqualStrings("elixir", try p.languageAt(1, offset));

    try p.command(.{ .set_language = .{ .buffer_id = 1, .name = "python" } });
    try testing.expect(buffer.tree == null);
    try testing.expectEqualStrings("python", try p.languageAt(1, offset));
}

test "parser: a markdown buffer does not report the code block of another markdown buffer" {
    var p = try TestParser.init();
    defer p.deinit();
    const offset = fenceContentOffset();

    try p.open(2, "markdown", plain_markdown);
    try testing.expectEqualStrings("markdown", try p.languageAt(2, offset));

    try p.open(1, "markdown", fenced_markdown);
    try testing.expectEqualStrings("elixir", try p.languageAt(1, offset));
    try testing.expectEqualStrings("markdown", try p.languageAt(2, offset));
}

test "parser: a buffer of another language reports its own language, not an earlier buffer's code block" {
    var p = try TestParser.init();
    defer p.deinit();
    const offset = fenceContentOffset();
    const json = "{\"key\": \"value\", \"other\": [1, 2, 3]}\n";

    try p.open(1, "markdown", fenced_markdown);
    try testing.expectEqual(@as(?u32, 1), p.sentInjectionRangeCount(1));

    try p.open(2, "json", json);
    // JSON has no injection query, so its highlight takes the path without injections.
    try testing.expect(p.hl.injection_query == null);
    try testing.expectEqual(@as(?u32, null), p.sentInjectionRangeCount(2));
    try testing.expectEqual(@as(usize, 0), p.buffers.get(2).?.injection_ranges.len);
    try testing.expectEqualStrings("json", try p.languageAt(2, offset));
    try testing.expectEqualStrings("elixir", try p.languageAt(1, offset));
}

test "parser: an edit that removes a code block's language makes its old offsets report markdown" {
    var p = try TestParser.init();
    defer p.deinit();
    const offset = fenceContentOffset();

    try p.open(1, "markdown", fenced_markdown);
    try testing.expectEqualStrings("elixir", try p.languageAt(1, offset));

    const info_string: u32 = @intCast(std.mem.indexOf(u8, fenced_markdown, "elixir").?);
    try p.edit(1, fenced_markdown, info_string, "elixir", "");
    // The BEAM holds the ranges it was sent last, so the edit sends the empty list that replaces them.
    try testing.expectEqual(@as(?u32, 0), p.sentInjectionRangeCount(1));
    try testing.expectEqualStrings("markdown", try p.languageAt(1, offset));

    // An empty list is sent once; later highlights without injections send nothing.
    try p.edit(1, "\n\n```\nx = 1\n```\n", 0, "", " ");
    try testing.expectEqual(@as(?u32, null), p.sentInjectionRangeCount(1));
}

test "parser: a buffer that changes language drops the injection ranges of its old language" {
    var p = try TestParser.init();
    defer p.deinit();
    const offset = fenceContentOffset();

    try p.open(1, "markdown", fenced_markdown);
    try p.command(.{ .set_language = .{ .buffer_id = 1, .name = "json" } });
    try testing.expectEqual(@as(usize, 0), p.buffers.get(1).?.injection_ranges.len);
    try testing.expectEqualStrings("json", try p.languageAt(1, offset));

    try p.open(1, "json", fenced_markdown);
    try testing.expectEqual(@as(?u32, 0), p.sentInjectionRangeCount(1));
}

test "parser: closing a buffer frees its injection ranges and keeps the other buffer's" {
    var p = try TestParser.init();
    defer p.deinit();
    const offset = fenceContentOffset();

    try p.open(1, "markdown", fenced_markdown);
    try p.open(2, "markdown", fenced_markdown);
    var id: [4]u8 = undefined;
    std.mem.writeInt(u32, &id, 1, .big);
    handleCloseBuffer(&id, testing.allocator, &p.buffers);

    try testing.expectEqualStrings("elixir", try p.languageAt(2, offset));
}

// ── Injected trees per buffer (#4487) ───────────────────────────────────────

const two_markdown_buffers_source =
    \\# Notes
    \\
    \\A paragraph with *emphasis* and `code`.
    \\
    \\```elixir
    \\x = "one"
    \\```
    \\
    \\Last paragraph.
    \\
;

/// Offsets in this text lie past the end of `two_markdown_buffers_source`, so deltas computed on it are stale there.
const longer_than_two_markdown_buffers_source = two_markdown_buffers_source ++ @as([200]u8, @splat('\n'));

/// Fails unless every live injected tree belongs to a buffer of `p`: no tree outlives the buffer state that held it.
fn expectInjectedTreesOwnedByBuffers(p: *TestParser) !void {
    var held: usize = 0;
    var it = p.buffers.valueIterator();
    while (it.next()) |bs| held += bs.injections.count();
    try testing.expectEqual(held, highlighter_mod.live_injected_trees);
}

/// The highlight the last operation sent for `buffer_id` must describe a cold parse of `source` in a separate
/// highlighter. A highlight builds its capture names from the source alone, so equal sources number them alike.
fn expectSentSpansLikeColdParse(p: *TestParser, buffer_id: u32, source: []const u8) !void {
    return expectSentSpansLikeColdParseOf(p, buffer_id, "markdown", source);
}

/// `expectSentSpansLikeColdParse` for a buffer of `language`.
fn expectSentSpansLikeColdParseOf(p: *TestParser, buffer_id: u32, language: []const u8, source: []const u8) !void {
    var cold = try highlighter_mod.Highlighter.init(testing.allocator);
    defer cold.deinit();
    try testing.expect(cold.setLanguage(language));
    try cold.parse(source);
    var expected = try cold.highlightWithInjections(null);
    defer expected.deinit();

    var messages = MessageIterator{ .bytes = p.out.written() };
    while (messages.next()) |payload| {
        if (payload[0] != protocol.OP_HIGHLIGHT_LINE_SPANS) continue;
        try testing.expectEqual(buffer_id, std.mem.readInt(u32, payload[1..5], .big));
        try line_spans_test.expectFrameMatchesSpans(testing.allocator, payload, source, expected.spans);
        return;
    }
    return error.NoLineSpans;
}

test "parser: two Markdown buffers edited alternately each keep their own injected trees" {
    var p = try TestParser.init();
    defer p.deinit();
    const alloc = testing.allocator;

    // The second buffer is the first with lines in front, so its regions sit at other offsets.
    var sources = [2][]u8{
        try alloc.dupe(u8, two_markdown_buffers_source),
        try std.mem.concat(alloc, u8, &.{ "Intro.\n\n", two_markdown_buffers_source }),
    };
    defer for (sources) |source| alloc.free(source);
    try p.open(1, "markdown", sources[0]);
    try p.open(2, "markdown", sources[1]);
    try testing.expectEqual(@as(usize, 4), p.buffers.getPtr(1).?.injections.count());
    try testing.expectEqual(@as(usize, 5), p.buffers.getPtr(2).?.injections.count());
    try expectInjectedTreesOwnedByBuffers(&p);

    // Each step types one character into a paragraph or the code block of one buffer, alternating buffers.
    const Step = struct { buffer: u32, at: []const u8 };
    const steps = [_]Step{
        .{ .buffer = 1, .at = "paragraph with" },
        .{ .buffer = 2, .at = "one\"" },
        .{ .buffer = 1, .at = "one\"" },
        .{ .buffer = 2, .at = "Last paragraph" },
        .{ .buffer = 1, .at = "Last paragraph" },
        .{ .buffer = 2, .at = "paragraph with" },
    };
    for (steps) |step| {
        const index = step.buffer - 1;
        const other = p.buffers.getPtr(if (step.buffer == 1) 2 else 1).?;
        // The other buffer's trees, which this edit must leave alone.
        var other_trees: [8]*c.TSTree = undefined;
        for (other.injections.layers.items, 0..) |layer, i| other_trees[i] = layer.tree;
        const other_count = other.injections.count();

        const source = sources[index];
        const at: u32 = @intCast(std.mem.indexOf(u8, source, step.at).?);
        try p.edit(step.buffer, source, at, "", "x");
        const edited = try std.mem.concat(alloc, u8, &.{ source[0..at], "x", source[at..] });
        alloc.free(source);
        sources[index] = edited;

        try expectSentSpansLikeColdParse(&p, step.buffer, edited);
        const bs = p.buffers.getPtr(step.buffer).?;
        // One layer took the edit and was parsed again from nothing; the others were kept.
        try testing.expectEqual(highlighter_mod.LayerWork{ .kept = @intCast(bs.injections.count() - 1), .parsed = 1 }, bs.injections.last);
        try testing.expectEqual(other_count, other.injections.count());
        for (other.injections.layers.items, 0..) |layer, i| try testing.expectEqual(other_trees[i], layer.tree);
        try expectInjectedTreesOwnedByBuffers(&p);
    }
}

const elixir_doc_buffer_source =
    \\defmodule Shop do
    \\  defmodule Cart do
    \\    @moduledoc """
    \\    Keeps the items of one *cart*.
    \\
    \\    Add one with `add/2`:
    \\
    \\    ```elixir
    \\    cart = Shop.Cart.add(cart, "item")
    \\    ```
    \\    """
    \\
    \\    @doc "Returns the `total`."
    \\    def total(cart), do: Enum.sum(cart.items)
    \\  end
    \\end
    \\
;

test "parser: edits in Elixir code, a doc paragraph and a doc's fenced block highlight like a cold parse and parse only what they touch" {
    var p = try TestParser.init();
    defer p.deinit();
    const alloc = testing.allocator;

    var source = try alloc.dupe(u8, elixir_doc_buffer_source);
    defer alloc.free(source);
    try p.open(1, "elixir", source);
    try expectSentSpansLikeColdParseOf(&p, 1, "elixir", source);
    const bs = p.buffers.getPtr(1).?;
    // Two Markdown doc strings; the module doc's two paragraphs and the other doc's one are inline Markdown; the
    // fence is Elixir.
    try testing.expectEqual(highlighter_mod.LayerWork{ .parsed = 6 }, bs.injections.last);

    const Step = struct { at: []const u8, parsed: u32 };
    const steps = [_]Step{
        // Code outside every doc string parses no injected layer.
        .{ .at = "Enum.sum", .parsed = 0 },
        // A doc paragraph parses its doc string's Markdown and the paragraph's inline Markdown.
        .{ .at = "Keeps the", .parsed = 2 },
        // The fenced block parses the doc string's Markdown and the fence's Elixir.
        .{ .at = "cart = Shop", .parsed = 2 },
        // The one-line doc string is its own Markdown layer.
        .{ .at = "Returns the", .parsed = 2 },
    };
    for (steps) |step| {
        const at: u32 = @intCast(std.mem.indexOf(u8, source, step.at).?);
        try p.edit(1, source, at, "", "x");
        const edited = try std.mem.concat(alloc, u8, &.{ source[0..at], "x", source[at..] });
        alloc.free(source);
        source = edited;

        try expectSentSpansLikeColdParseOf(&p, 1, "elixir", source);
        const work = p.buffers.getPtr(1).?.injections.last;
        try testing.expectEqual(step.parsed, work.parsed);
        try testing.expectEqual(@as(u32, 6), work.kept + work.parsed);
        try expectInjectedTreesOwnedByBuffers(&p);
    }
    // The language at a position is the innermost one: the fence's Elixir, then the doc's inline Markdown.
    try testing.expectEqualStrings("elixir", try p.languageAt(1, @intCast(std.mem.indexOf(u8, source, "Shop.Cart.add").?)));
    try testing.expectEqualStrings("markdown_inline", try p.languageAt(1, @intCast(std.mem.indexOf(u8, source, "one *cart*").?)));
}

test "parser: injected trees are freed on close, language change, full parse, lost regions, stale edits and exit" {
    {
        var p = try TestParser.init();
        defer p.deinit();
        try p.open(1, "markdown", two_markdown_buffers_source);
        try p.open(2, "markdown", two_markdown_buffers_source);
        try testing.expect(highlighter_mod.live_injected_trees == 8);

        // A full parse builds every layer again from nothing and frees the trees it replaces.
        try p.command(.{ .parse_buffer = .{ .buffer_id = 1, .version = 3, .source = two_markdown_buffers_source } });
        try testing.expectEqual(highlighter_mod.LayerWork{ .parsed = 4 }, p.buffers.getPtr(1).?.injections.last);
        try expectInjectedTreesOwnedByBuffers(&p);

        // An edit that turns the code block into a paragraph drops its layer.
        const fence: u32 = @intCast(std.mem.indexOf(u8, two_markdown_buffers_source, "```elixir").?);
        try p.edit(1, two_markdown_buffers_source, fence, "```", "");
        try testing.expect(p.buffers.getPtr(1).?.injections.count() < 4);
        try expectInjectedTreesOwnedByBuffers(&p);

        // Deltas that do not fit the source drop the buffer's trees.
        try p.edit(2, longer_than_two_markdown_buffers_source, 200, "", "x");
        try testing.expectEqual(@as(usize, 0), p.buffers.getPtr(2).?.injections.count());
        try expectInjectedTreesOwnedByBuffers(&p);
        try p.command(.{ .parse_buffer = .{ .buffer_id = 2, .version = 4, .source = two_markdown_buffers_source } });
        try testing.expectEqual(@as(usize, 4), p.buffers.getPtr(2).?.injections.count());

        // A buffer that changes language drops its injected trees with its injection ranges.
        try p.command(.{ .set_language = .{ .buffer_id = 2, .name = "json" } });
        try testing.expectEqual(@as(usize, 0), p.buffers.getPtr(2).?.injections.count());
        try expectInjectedTreesOwnedByBuffers(&p);

        // Closing a buffer frees its trees and leaves the other buffer's.
        try p.open(2, "markdown", two_markdown_buffers_source);
        const kept = p.buffers.getPtr(1).?.injections.count();
        var id: [4]u8 = undefined;
        std.mem.writeInt(u32, &id, 2, .big);
        handleCloseBuffer(&id, testing.allocator, &p.buffers);
        try testing.expectEqual(kept, highlighter_mod.live_injected_trees);
        try expectInjectedTreesOwnedByBuffers(&p);
    }
    // At exit, every buffer is freed, and every tree with it.
    try testing.expectEqual(@as(usize, 0), highlighter_mod.live_injected_trees);
}

// ── Injected layers at every depth (#4524) ──────────────────────────────────

const nested_markdown_source =
    \\Intro with <b>bold</b> HTML.
    \\
    \\````markdown
    \\Inner *text* with <i>tag</i>.
    \\
    \\```elixir
    \\x = :ok
    \\```
    \\````
    \\
;

/// Appends to `layers` the layer of every record that starts at byte `byte_offset` of `source`.
/// The records come from the last highlight_line_spans message the last operation sent for `buffer_id`.
fn sentRecordLayersAt(p: *TestParser, buffer_id: u32, source: []const u8, byte_offset: usize, layers: *std.ArrayListUnmanaged(u16)) !void {
    const line: usize = std.mem.count(u8, source[0..byte_offset], "\n");
    const line_start = if (std.mem.lastIndexOfScalar(u8, source[0..byte_offset], '\n')) |i| i + 1 else 0;
    var last: ?[]const u8 = null;
    var messages = MessageIterator{ .bytes = p.out.written() };
    while (messages.next()) |payload| {
        if (payload[0] == protocol.OP_HIGHLIGHT_LINE_SPANS and std.mem.readInt(u32, payload[1..5], .big) == buffer_id) last = payload;
    }
    var frame = try line_spans_test.decodeFrame(testing.allocator, last orelse return error.NoLineSpans);
    defer frame.deinit(testing.allocator);
    for (frame.lines[line]) |record| {
        if (record.start_col == byte_offset - line_start) try layers.append(testing.allocator, record.layer);
    }
}

/// How many injected layers buffer `buffer_id` holds in `language`.
fn bufferLayerCount(p: *TestParser, buffer_id: u32, language: []const u8) usize {
    var count: usize = 0;
    for (p.buffers.getPtr(buffer_id).?.injections.layers.items) |layer| count += @intFromBool(std.mem.eql(u8, layer.language, language));
    return count;
}

test "parser: nested languages reach the editor as records at their depth, and the language at a byte is the innermost" {
    var p = try TestParser.init();
    defer p.deinit();
    const source = nested_markdown_source;
    try p.open(1, "markdown", source);
    try expectLineSpansLikeColdParse(&p, 1, "markdown", source);

    // `b` of the intro's tag is HTML at depth 2, `i` of the fenced Markdown's tag HTML at depth 3, and `:ok` Elixir at depth 2.
    const Probe = struct { text: []const u8, layer: u16, language: []const u8 };
    const probes = [_]Probe{
        .{ .text = "b>bold", .layer = 2, .language = "html" },
        .{ .text = "i>tag", .layer = 3, .language = "html" },
        .{ .text = ":ok", .layer = 2, .language = "elixir" },
        .{ .text = "*text*", .layer = 2, .language = "markdown_inline" },
    };
    for (probes) |probe| {
        const at = std.mem.indexOf(u8, source, probe.text).?;
        var layers: std.ArrayListUnmanaged(u16) = .empty;
        defer layers.deinit(testing.allocator);
        try sentRecordLayersAt(&p, 1, source, at, &layers);
        errdefer std.debug.print("records at \"{s}\": layers {any}\n", .{ probe.text, layers.items });
        try testing.expect(std.mem.indexOfScalar(u16, layers.items, probe.layer) != null);
    }
    // The language-at answers read the buffer's ranges, which the last operation replaced; ask after it.
    for (probes) |probe| {
        const at: u32 = @intCast(std.mem.indexOf(u8, source, probe.text).?);
        try testing.expectEqualStrings(probe.language, try p.languageAt(1, at));
    }
    try testing.expectEqualStrings("markdown", try p.languageAt(1, @intCast(std.mem.indexOf(u8, source, "````").?)));

    // An edit at the start of the intro reparses its inline layer alone: that layer's HTML, which the edit only moved, and every tree inside the fence are kept.
    const at: u32 = @intCast(std.mem.indexOf(u8, source, "Intro").?);
    try p.edit(1, source, at, "", "x");
    const edited = try std.mem.concat(testing.allocator, u8, &.{ source[0..at], "x", source[at..] });
    defer testing.allocator.free(edited);
    try expectLineSpansLikeColdParse(&p, 1, "markdown", edited);
    try testing.expectEqual(highlighter_mod.LayerWork{ .kept = 5, .parsed = 1 }, p.buffers.getPtr(1).?.injections.last);
    try testing.expectEqualStrings("elixir", try p.languageAt(1, @intCast(std.mem.indexOf(u8, edited, ":ok").?)));
    try expectInjectedTreesOwnedByBuffers(&p);
}

/// The ranges of the last injection_ranges message the last operation sent for `buffer_id`, decoded.
/// The caller owns the slice; its language names point into the sent bytes.
/// Fails unless the message's length matches its count.
fn sentInjectionRanges(p: *TestParser, buffer_id: u32) ![]protocol.InjectionRange {
    var last: ?[]const u8 = null;
    var messages = MessageIterator{ .bytes = p.out.written() };
    while (messages.next()) |payload| {
        if (payload[0] == protocol.OP_INJECTION_RANGES and std.mem.readInt(u32, payload[1..5], .big) == buffer_id) last = payload;
    }
    const payload = last orelse return error.NoInjectionRanges;
    const count = std.mem.readInt(u32, payload[5..9], .big);
    const ranges = try testing.allocator.alloc(protocol.InjectionRange, count);
    errdefer testing.allocator.free(ranges);
    var off: usize = protocol.injection_ranges_header_size;
    for (ranges) |*range| {
        const name_len = std.mem.readInt(u16, payload[off + 8 ..][0..2], .big);
        range.* = .{
            .start_byte = std.mem.readInt(u32, payload[off..][0..4], .big),
            .end_byte = std.mem.readInt(u32, payload[off + 4 ..][0..4], .big),
            .language = payload[off + 10 .. off + 10 + name_len],
        };
        off += 10 + name_len;
    }
    try testing.expectEqual(payload.len, off);
    return ranges;
}

test "parser: a Markdown file of 22,000 paragraphs with inline HTML sends its injection ranges, and nests no further than the layer limit" {
    // A build with nesting and a u16 count reported 66,000 ranges for this file and panicked the parser.
    // The count is a u32 now, and the nested-layer limit leaves the HTML of the last 12,000 paragraphs unbuilt.
    const alloc = testing.allocator;
    var text: std.ArrayListUnmanaged(u8) = .empty;
    defer text.deinit(alloc);
    for (0..22_000) |n| try text.print(alloc, "<a id=\"v{d}\"></a> Entry {d}.\n\n", .{ n, n });

    var p = try TestParser.init();
    defer p.deinit();
    try p.open(1, "markdown", text.items);
    const opcodes = try p.sentOpcodes();
    defer alloc.free(opcodes);
    try testing.expectEqual(protocol.OP_PARSE_COMPLETE, opcodes[opcodes.len - 1]);

    const ranges = try sentInjectionRanges(&p, 1);
    defer alloc.free(ranges);
    // Every paragraph's inline text, and the two tags of the first 10,000 paragraphs' HTML.
    var html: usize = 0;
    for (ranges) |range| html += @intFromBool(std.mem.eql(u8, range.language, "html"));
    try testing.expectEqual(@as(usize, 2 * highlighter_mod.max_nested_layers), html);
    try testing.expectEqual(@as(usize, 22_000), ranges.len - html);
    // The only layers at depth 2 are the paragraphs' HTML.
    try testing.expectEqual(highlighter_mod.max_nested_layers, bufferLayerCount(&p, 1, "html"));
    try testing.expectEqual(@as(usize, 22_000), bufferLayerCount(&p, 1, "markdown_inline"));
    try expectInjectedTreesOwnedByBuffers(&p);
}

test "parser: more injection ranges than a u16 counts reach the BEAM in one message" {
    // 3,300 paragraphs of twenty inline tags: 3,300 inline regions and 66,000 HTML ranges, within the layer limit.
    const alloc = testing.allocator;
    var text: std.ArrayListUnmanaged(u8) = .empty;
    defer text.deinit(alloc);
    for (0..3_300) |_| try text.appendSlice(alloc, "<b>1</b><b>2</b><b>3</b><b>4</b><b>5</b><b>6</b><b>7</b><b>8</b><b>9</b><b>0</b>\n\n");

    var p = try TestParser.init();
    defer p.deinit();
    try p.open(1, "markdown", text.items);
    const ranges = try sentInjectionRanges(&p, 1);
    defer alloc.free(ranges);
    try testing.expectEqual(@as(usize, 3_300 + 3_300 * 20), ranges.len);
    try testing.expect(ranges.len > std.math.maxInt(u16));
    try testing.expectEqualStrings("html", ranges[0].language);
    try testing.expectEqualStrings("markdown_inline", ranges[ranges.len - 1].language);
}

test "parser: nested injected trees are freed on close, language change, full parse and exit" {
    {
        var p = try TestParser.init();
        defer p.deinit();
        try p.open(1, "markdown", nested_markdown_source);
        try p.open(2, "markdown", nested_markdown_source);
        // Per buffer: the intro, its HTML, the fenced Markdown, its paragraph, that paragraph's HTML, the Elixir.
        try testing.expectEqual(@as(usize, 12), highlighter_mod.live_injected_trees);

        try p.command(.{ .parse_buffer = .{ .buffer_id = 1, .version = 3, .source = nested_markdown_source } });
        try testing.expectEqual(highlighter_mod.LayerWork{ .parsed = 6 }, p.buffers.getPtr(1).?.injections.last);
        try expectInjectedTreesOwnedByBuffers(&p);

        try p.command(.{ .set_language = .{ .buffer_id = 2, .name = "json" } });
        try testing.expectEqual(@as(usize, 0), p.buffers.getPtr(2).?.injections.count());
        try expectInjectedTreesOwnedByBuffers(&p);

        var id: [4]u8 = undefined;
        std.mem.writeInt(u32, &id, 1, .big);
        handleCloseBuffer(&id, testing.allocator, &p.buffers);
        try testing.expectEqual(@as(usize, 0), highlighter_mod.live_injected_trees);
        try p.open(1, "markdown", nested_markdown_source);
    }
    try testing.expectEqual(@as(usize, 0), highlighter_mod.live_injected_trees);
}

// ── highlight_line_spans, the one highlight message of a parse (#4475) ───────

const line_spans_test = @import("line_spans_test.zig");

/// Fails unless the last operation sent exactly one highlight_line_spans for the buffer, with its version, and that
/// frame describes `spans` over `source`. Returns the number of spans.
fn expectOneLineSpans(p: *TestParser, buffer_id: u32, version: u32, source: []const u8, spans: []const protocol.Span) !usize {
    var messages = MessageIterator{ .bytes = p.out.written() };
    var found = false;
    while (messages.next()) |payload| {
        if (payload[0] != protocol.OP_HIGHLIGHT_LINE_SPANS) continue;
        try testing.expect(!found);
        try testing.expectEqual(buffer_id, std.mem.readInt(u32, payload[1..5], .big));
        try testing.expectEqual(version, std.mem.readInt(u32, payload[5..9], .big));
        try line_spans_test.expectFrameMatchesSpans(testing.allocator, payload, source, spans);
        found = true;
    }
    if (!found) return error.NoLineSpans;
    return spans.len;
}

/// Highlights the buffer's current tree again, in memory, for the spans its last parse should have sent.
fn highlightAgain(p: *TestParser, buffer_id: u32) !highlighter_mod.HighlightResult {
    const bs = p.buffers.getPtr(buffer_id) orelse return error.NoBuffer;
    try testing.expect(activateBuffer(&p.hl, bs));
    return p.hl.highlightWithInjections(null);
}

test "parser: a parse and an edit each send one highlight_line_spans, matching the spans in memory" {
    var p = try TestParser.init();
    defer p.deinit();
    const source = "defmodule Foo do\n  @doc \"\"\"\n  Docs\n  \"\"\"\n  def bar, do: :ok\nend\n";

    try p.open(1, "elixir", source);
    var opened = try highlightAgain(&p, 1);
    defer opened.deinit();
    try testing.expect(try expectOneLineSpans(&p, 1, 1, source, opened.spans) > 0);

    const start: u32 = @intCast(std.mem.indexOf(u8, source, "Docs").?);
    try p.edit(1, source, start, "Docs", "More\ndocs");
    const edited = try std.mem.concat(testing.allocator, u8, &.{ source[0..start], "More\ndocs", source[start + 4 ..] });
    defer testing.allocator.free(edited);
    var after_edit = try highlightAgain(&p, 1);
    defer after_edit.deinit();
    try testing.expect(try expectOneLineSpans(&p, 1, 2, edited, after_edit.spans) > 0);
}

test "parser: a parse that highlights nothing sends every line of the source with no records" {
    var p = try TestParser.init();
    defer p.deinit();
    const source = "a\nb\n\nc";

    // Every path that cannot highlight a buffer (no language, a failed parse, no highlight query) sends this.
    var bs: BufferState = .{};
    defer bs.deinit(testing.allocator);
    try bs.setSource(testing.allocator, source);
    p.out.clearRetainingCapacity();
    try sendEmptyHighlight(&bs, 3, 1, &p.out.writer, testing.allocator);
    try testing.expectEqual(@as(usize, 0), try expectOneLineSpans(&p, 3, 1, source, &.{}));
}

// ── Text-object targets and document symbols on request (#4477) ──────────────

const Highlighter = highlighter_mod.Highlighter;

/// Definitions, calls with do blocks that are not definitions, an anonymous function and a nested module.
const elixir_targets =
    \\defmodule Outer do
    \\  def add(a, b) do
    \\    if a > b do
    \\      a
    \\    end
    \\  end
    \\
    \\  defp double(x), do: x * 2
    \\
    \\  def run(list) do
    \\    Enum.each(list, fn item -> item end)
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

fn expectTarget(expected: ?[2]u32, actual: ?protocol.TextobjectTarget) !void {
    const expected_target: ?protocol.TextobjectTarget = if (expected) |point| .{ .row = point[0], .col = point[1] } else null;
    try testing.expectEqual(expected_target, actual);
}

fn expectParseSendsNoTargetsOrSymbols(p: *TestParser) !void {
    const opcodes = try p.sentOpcodes();
    defer testing.allocator.free(opcodes);
    try testing.expect(std.mem.indexOfScalar(u8, opcodes, protocol.OP_TEXTOBJECT_TARGET_RESULT) == null);
    try testing.expect(std.mem.indexOfScalar(u8, opcodes, protocol.OP_DOCUMENT_SYMBOLS_RESULT) == null);
    try testing.expect(std.mem.indexOfScalar(u8, opcodes, protocol.OP_FOLD_RANGES) != null);
    try testing.expectEqual(protocol.OP_PARSE_COMPLETE, opcodes[opcodes.len - 1]);
}

test "parser: a parse and an edit send folds and parse_complete last, and no text-object targets or symbols" {
    var p = try TestParser.init();
    defer p.deinit();

    try p.open(1, "elixir", elixir_targets);
    try expectParseSendsNoTargetsOrSymbols(&p);

    const start: u32 = @intCast(std.mem.indexOf(u8, elixir_targets, "double").?);
    try p.edit(1, elixir_targets, start, "double", "twice");
    try expectParseSendsNoTargetsOrSymbols(&p);
}

test "parser: Elixir function targets are definitions and anonymous functions, not calls with do blocks" {
    var p = try TestParser.init();
    defer p.deinit();
    try p.open(1, "elixir", elixir_targets);
    const function = Highlighter.TEXTOBJ_FUNCTION;

    try expectTarget(.{ 1, 2 }, try p.textobjectTarget(1, function, .next, 0, 0, 1));
    // The `if` and `schema` blocks and `field(...)` are skipped; `fn` and the nested module's `def` are targets.
    try expectTarget(.{ 7, 2 }, try p.textobjectTarget(1, function, .next, 1, 2, 1));
    try expectTarget(.{ 9, 2 }, try p.textobjectTarget(1, function, .next, 7, 2, 1));
    try expectTarget(.{ 10, 20 }, try p.textobjectTarget(1, function, .next, 9, 2, 1));
    try expectTarget(.{ 18, 4 }, try p.textobjectTarget(1, function, .next, 10, 20, 1));
    try expectTarget(null, try p.textobjectTarget(1, function, .next, 18, 4, 1));
    try expectTarget(.{ 10, 20 }, try p.textobjectTarget(1, function, .prev, 18, 4, 1));
    try expectTarget(null, try p.textobjectTarget(1, function, .prev, 1, 2, 1));

    try expectTarget(.{ 17, 2 }, try p.textobjectTarget(1, Highlighter.TEXTOBJ_CLASS, .next, 0, 0, 1));
    try expectTarget(.{ 0, 0 }, try p.textobjectTarget(1, Highlighter.TEXTOBJ_CLASS, .prev, 17, 2, 1));
}

test "parser: a text-object target request takes a count and stops at the farthest target" {
    var p = try TestParser.init();
    defer p.deinit();
    try p.open(1, "elixir", elixir_targets);
    const function = Highlighter.TEXTOBJ_FUNCTION;

    try expectTarget(.{ 9, 2 }, try p.textobjectTarget(1, function, .next, 0, 0, 3));
    try expectTarget(.{ 18, 4 }, try p.textobjectTarget(1, function, .next, 0, 0, 100));
    try expectTarget(.{ 7, 2 }, try p.textobjectTarget(1, function, .prev, 10, 0, 2));
    try expectTarget(.{ 1, 2 }, try p.textobjectTarget(1, function, .prev, 20, 3, 100));
    // From inside a definition, the previous target is its own start.
    try expectTarget(.{ 1, 2 }, try p.textobjectTarget(1, function, .prev, 3, 6, 1));
    try expectTarget(null, try p.textobjectTarget(1, function, .next, 0, 0, 0));
}

test "parser: a text-object target request after an edit answers from the edited tree" {
    var p = try TestParser.init();
    defer p.deinit();
    try p.open(1, "elixir", elixir_targets);
    const function = Highlighter.TEXTOBJ_FUNCTION;
    try expectTarget(.{ 9, 2 }, try p.textobjectTarget(1, function, .next, 7, 2, 1));

    // A new definition typed between `double` and `run` is the next target at once.
    const start: u32 = @intCast(std.mem.indexOf(u8, elixir_targets, "\n\n  def run").?);
    try p.edit(1, elixir_targets, start, "", "\n  def new_one, do: 1");
    try expectTarget(.{ 8, 2 }, try p.textobjectTarget(1, function, .next, 7, 2, 1));
}

test "parser: target and symbol requests answer none for an unknown buffer or a language without the query" {
    var p = try TestParser.init();
    defer p.deinit();

    try expectTarget(null, try p.textobjectTarget(42, Highlighter.TEXTOBJ_FUNCTION, .next, 0, 0, 1));
    const unknown = try p.documentSymbols(42);
    defer testing.allocator.free(unknown);
    try testing.expectEqual(@as(usize, 0), unknown.len);

    try p.open(2, "json", "{\"a\": {\"b\": 1}}\n");
    try expectTarget(null, try p.textobjectTarget(2, Highlighter.TEXTOBJ_FUNCTION, .next, 0, 0, 1));
    const json = try p.documentSymbols(2);
    defer testing.allocator.free(json);
    try testing.expectEqual(@as(usize, 0), json.len);

    // A buffer with a language but no text yet has no tree.
    try p.command(.{ .set_language = .{ .buffer_id = 3, .name = "elixir" } });
    try expectTarget(null, try p.textobjectTarget(3, Highlighter.TEXTOBJ_FUNCTION, .next, 0, 0, 1));
}

test "parser: a document symbols request answers the buffer's definitions after an edit" {
    var p = try TestParser.init();
    defer p.deinit();
    try p.open(1, "elixir", elixir_targets);

    {
        const symbols = try p.documentSymbols(1);
        defer testing.allocator.free(symbols);
        try testing.expectEqual(protocol.SYMBOL_MODULE, symbols[0].kind);
        try testing.expectEqualStrings("Outer", symbols[0].name);
        try testing.expectEqual(@as(u32, 0), symbols[0].start_row);
        var found_double = false;
        for (symbols) |symbol| {
            if (std.mem.eql(u8, symbol.name, "double")) found_double = symbol.kind == protocol.SYMBOL_FUNCTION and symbol.start_row == 7;
        }
        try testing.expect(found_double);
    }

    const start: u32 = @intCast(std.mem.indexOf(u8, elixir_targets, "double").?);
    try p.edit(1, elixir_targets, start, "double", "twice");
    const symbols = try p.documentSymbols(1);
    defer testing.allocator.free(symbols);
    var names: usize = 0;
    for (symbols) |symbol| {
        try testing.expect(!std.mem.eql(u8, symbol.name, "double"));
        if (std.mem.eql(u8, symbol.name, "twice")) names += 1;
    }
    try testing.expectEqual(@as(usize, 1), names);
}

test "parser: Go and TypeScript target requests find functions, types, parameters, tests and comments" {
    var p = try TestParser.init();
    defer p.deinit();

    try p.open(1, "go", "package main\n\nfunc add(a int, b int) int {\n\treturn a + b\n}\n\ntype S struct {\n\tx int\n}\n\n" ++
        "func TestAdd(t *testing.T) {\n\t// hi\n}\n");
    try expectTarget(.{ 10, 0 }, try p.textobjectTarget(1, Highlighter.TEXTOBJ_FUNCTION, .next, 2, 0, 1));
    try expectTarget(.{ 6, 0 }, try p.textobjectTarget(1, Highlighter.TEXTOBJ_CLASS, .next, 0, 0, 1));
    try expectTarget(.{ 2, 16 }, try p.textobjectTarget(1, Highlighter.TEXTOBJ_PARAMETER, .next, 2, 0, 3));
    try expectTarget(.{ 10, 0 }, try p.textobjectTarget(1, Highlighter.TEXTOBJ_TEST, .next, 0, 0, 1));
    try expectTarget(.{ 11, 1 }, try p.textobjectTarget(1, Highlighter.TEXTOBJ_COMMENT, .prev, 20, 0, 1));

    try p.open(2, "typescript", "class Foo {\n  bar(a: number, b: string) {\n    return a;\n  }\n}\n\nfunction baz(x) {\n  return () => x;\n}\n");
    try expectTarget(.{ 1, 2 }, try p.textobjectTarget(2, Highlighter.TEXTOBJ_FUNCTION, .next, 0, 0, 1));
    try expectTarget(.{ 7, 9 }, try p.textobjectTarget(2, Highlighter.TEXTOBJ_FUNCTION, .next, 0, 0, 3));
    try expectTarget(.{ 0, 0 }, try p.textobjectTarget(2, Highlighter.TEXTOBJ_CLASS, .prev, 6, 0, 1));
}

// ── Time budgets (#4476) ─────────────────────────────────────────────────────

const Budget = highlighter_mod.Budget;

/// A flat JSON object of `members` members: valid, and long enough that its parse and queries reach many progress
/// callbacks.
fn bigJson(alloc: std.mem.Allocator, members: usize) ![]u8 {
    var out: std.ArrayListUnmanaged(u8) = .empty;
    errdefer out.deinit(alloc);
    try out.appendSlice(alloc, "{\n");
    for (0..members) |i| try out.print(alloc, "  \"key{d}\": [{d}, \"text\", null, {{\"b\": true}}],\n", .{ i, i });
    try out.appendSlice(alloc, "  \"last\": 0\n}\n");
    return out.toOwnedSlice(alloc);
}

/// An Elixir module of `definitions` functions.
fn bigElixir(alloc: std.mem.Allocator, definitions: usize) ![]u8 {
    var out: std.ArrayListUnmanaged(u8) = .empty;
    errdefer out.deinit(alloc);
    try out.appendSlice(alloc, "defmodule Big do\n");
    for (0..definitions) |i| try out.print(alloc, "  def f{d}(x) do\n    x + {d}\n  end\n\n", .{ i, i });
    try out.appendSlice(alloc, "end\n");
    return out.toOwnedSlice(alloc);
}

/// Markdown with paragraphs, a heading and one fenced Elixir block of `fence_lines` lines, so a parse runs every stage
/// a budget can stop: the outer parse, injected parses, the outer highlights, the injection query, the injected
/// highlights and the folds.
fn markdownWithBigFence(alloc: std.mem.Allocator, fence_lines: usize) ![]u8 {
    var out: std.ArrayListUnmanaged(u8) = .empty;
    errdefer out.deinit(alloc);
    try out.appendSlice(alloc, "# Notes\n\nA paragraph with *emphasis* and `code`.\n\n```elixir\n");
    for (0..fence_lines) |i| try out.print(alloc, "x{d} = Enum.map([1, 2, {d}], fn n -> n * 2 end)\n", .{ i, i });
    try out.appendSlice(alloc, "```\n\n## More\n\nLast paragraph with **strong** text.\n");
    return out.toOwnedSlice(alloc);
}

/// Fails unless the last operation sent exactly one message: `budget_exceeded` for `subject`, `buffer_id` and `id`.
fn expectOnlyBudgetExceeded(p: *TestParser, subject: protocol.BudgetSubject, buffer_id: u32, id: u32) !void {
    var expected: [10]u8 = undefined;
    var messages = MessageIterator{ .bytes = p.out.written() };
    const payload = messages.next() orelse return error.NothingSent;
    try testing.expectEqualSlices(u8, protocol.encodeBudgetExceeded(&expected, subject, buffer_id, id), payload);
    try testing.expectEqual(@as(?[]const u8, null), messages.next());
}

/// Fails unless the last operation sent the line spans of a cold parse of `source` for `buffer_id`, and ended with
/// parse_complete.
fn expectHighlightedLikeColdParse(p: *TestParser, buffer_id: u32, language: []const u8, source: []const u8) !void {
    try expectLineSpansLikeColdParse(p, buffer_id, language, source);
    const opcodes = try p.sentOpcodes();
    defer testing.allocator.free(opcodes);
    try testing.expectEqual(protocol.OP_PARSE_COMPLETE, opcodes[opcodes.len - 1]);
}

/// Fails unless the last operation sent the line spans of a cold parse of `source` for `buffer_id`.
fn expectLineSpansLikeColdParse(p: *TestParser, buffer_id: u32, language: []const u8, source: []const u8) !void {
    var cold = try Highlighter.init(testing.allocator);
    defer cold.deinit();
    try testing.expect(cold.setLanguage(language));
    try cold.parse(source);
    var expected = try cold.highlightWithInjections(null);
    defer expected.deinit();

    var found = false;
    var messages = MessageIterator{ .bytes = p.out.written() };
    while (messages.next()) |payload| {
        if (payload[0] != protocol.OP_HIGHLIGHT_LINE_SPANS) continue;
        try testing.expectEqual(buffer_id, std.mem.readInt(u32, payload[1..5], .big));
        try line_spans_test.expectFrameMatchesSpans(testing.allocator, payload, source, expected.spans);
        found = true;
    }
    try testing.expect(found);
}

fn monotonicMillis() u64 {
    var ts: std.c.timespec = undefined;
    _ = std.c.clock_gettime(std.c.CLOCK.MONOTONIC, &ts);
    return @as(u64, @intCast(ts.sec)) * std.time.ms_per_s + @as(u64, @intCast(ts.nsec)) / std.time.ns_per_ms;
}

test "parser: set_budget starts a deadline, and 0 runs without one" {
    var p = try TestParser.init();
    defer p.deinit();

    try p.command(.{ .set_budget = 0 });
    try testing.expect(!p.hl.budget.active());
    try p.command(.{ .set_budget = 250 });
    try testing.expect(p.hl.budget.active());
    try testing.expect(!p.hl.budget.exceeded);

    // Without a budget nothing is stopped, however long the work.
    p.hl.budget.clear();
    const big = try bigJson(testing.allocator, 300);
    defer testing.allocator.free(big);
    try p.open(1, "json", big);
    try expectHighlightedLikeColdParse(&p, 1, "json", big);
}

test "parser: a parse over its budget sends only budget_exceeded, and a buffer of the same language parses on" {
    var p = try TestParser.init();
    defer p.deinit();
    const alloc = testing.allocator;

    const small = "{\"a\": [1, 2, {\"b\": null}], \"c\": \"text\"}\n";
    try p.open(2, "json", small);
    const other_tree = p.buffers.getPtr(2).?.tree.?;

    const big = try bigJson(alloc, 300);
    defer alloc.free(big);
    try p.command(.{ .set_language = .{ .buffer_id = 1, .name = "json" } });
    p.out.clearRetainingCapacity();
    p.hl.budget = .{ .checks_left = 0 };
    try p.command(.{ .parse_buffer = .{ .buffer_id = 1, .version = 1, .source = big } });
    try expectOnlyBudgetExceeded(&p, .parse, 1, 1);
    try testing.expectEqual(Budget.Stage.parse, p.hl.budget.stopped_in.?);
    try testing.expect(p.buffers.getPtr(1).?.tree == null);
    try testing.expectEqual(other_tree, p.buffers.getPtr(2).?.tree.?);
    p.hl.budget.clear();

    // Both buffers are JSON, so no set_language resets the parser between them: had the stopped parse been left in
    // the parser, this edit would resume it on the other buffer's text.
    const at: u32 = @intCast(std.mem.indexOf(u8, small, "text").?);
    try p.edit(2, small, at, "", "more ");
    try expectHighlightedLikeColdParse(&p, 2, "json", "{\"a\": [1, 2, {\"b\": null}], \"c\": \"more text\"}\n");

    // The stopped buffer's next full parse, with room to finish, highlights it.
    p.out.clearRetainingCapacity();
    try p.command(.{ .parse_buffer = .{ .buffer_id = 1, .version = 2, .source = big } });
    try expectHighlightedLikeColdParse(&p, 1, "json", big);
}

test "parser: an edit over its budget keeps the patched source, drops the buffer's trees, and is not parsed again" {
    var p = try TestParser.init();
    defer p.deinit();
    const alloc = testing.allocator;

    const source = try markdownWithBigFence(alloc, 200);
    defer alloc.free(source);
    try p.open(1, "markdown", source);
    try testing.expect(p.buffers.getPtr(1).?.injections.count() > 0);

    const at: u32 = @intCast(std.mem.indexOf(u8, source, "Last paragraph").?);
    p.hl.budget = .{ .checks_left = 0 };
    try p.edit(1, source, at, "", "x");
    // One stop, in the incremental parse: no full parse was tried after it.
    try expectOnlyBudgetExceeded(&p, .parse, 1, 2);
    try testing.expectEqual(Budget.Stage.parse, p.hl.budget.stopped_in.?);
    p.hl.budget.clear();

    const edited = try std.mem.concat(alloc, u8, &.{ source[0..at], "x", source[at..] });
    defer alloc.free(edited);
    const bs = p.buffers.getPtr(1).?;
    try testing.expectEqualStrings(edited, bs.source.items);
    try testing.expect(bs.tree == null);
    try testing.expectEqual(@as(usize, 0), bs.injections.count());
    try testing.expectEqual(@as(usize, 0), bs.injection_ranges.len);
    try expectInjectedTreesOwnedByBuffers(&p);

    p.out.clearRetainingCapacity();
    try p.command(.{ .parse_buffer = .{ .buffer_id = 1, .version = 3, .source = edited } });
    try expectHighlightedLikeColdParse(&p, 1, "markdown", edited);
}

/// Fails unless the last operation sent what a parse stopped in `stage` sends. A stop before the highlight result is
/// complete sends `budget_exceeded` alone. A stop in the fold query comes after the highlights were written: they are
/// a cold parse's highlights, and `budget_exceeded` follows them in place of the fold ranges and parse_complete.
fn expectStopShape(p: *TestParser, stage: Budget.Stage, buffer_id: u32, version: u32, language: []const u8, source: []const u8) !void {
    if (stage != .folds) return expectOnlyBudgetExceeded(p, .parse, buffer_id, version);

    const opcodes = try p.sentOpcodes();
    defer testing.allocator.free(opcodes);
    try testing.expectEqual(protocol.OP_HIGHLIGHT_NAMES, opcodes[0]);
    try testing.expect(std.mem.indexOfScalar(u8, opcodes, protocol.OP_FOLD_RANGES) == null);
    try testing.expect(std.mem.indexOfScalar(u8, opcodes, protocol.OP_PARSE_COMPLETE) == null);
    try testing.expectEqual(@as(usize, 1), std.mem.count(u8, opcodes, &.{protocol.OP_BUDGET_EXCEEDED}));
    try testing.expectEqual(protocol.OP_BUDGET_EXCEEDED, opcodes[opcodes.len - 1]);

    var last: []const u8 = &.{};
    var messages = MessageIterator{ .bytes = p.out.written() };
    while (messages.next()) |payload| last = payload;
    var expected: [10]u8 = undefined;
    try testing.expectEqualSlices(u8, protocol.encodeBudgetExceeded(&expected, .parse, buffer_id, version), last);
    try expectLineSpansLikeColdParse(p, buffer_id, language, source);
}

test "parser: a parse stopped in its fold query has sent its highlights, and ends with budget_exceeded" {
    var p = try TestParser.init();
    defer p.deinit();
    const source = try bigElixir(testing.allocator, 200);
    defer testing.allocator.free(source);
    try p.command(.{ .set_language = .{ .buffer_id = 1, .name = "elixir" } });

    p.hl.budget = .{ .checks_left = std.math.maxInt(u64) };
    try p.command(.{ .parse_buffer = .{ .buffer_id = 1, .version = 1, .source = source } });
    const checks = std.math.maxInt(u64) - p.hl.budget.checks_left.?;

    // The fold query runs last, so the last check is in it.
    p.out.clearRetainingCapacity();
    p.hl.budget = .{ .checks_left = checks - 1 };
    try p.command(.{ .parse_buffer = .{ .buffer_id = 1, .version = 2, .source = source } });
    try testing.expectEqual(Budget.Stage.folds, p.hl.budget.stopped_in.?);
    try expectStopShape(&p, .folds, 1, 2, "elixir", source);
    try testing.expect(p.buffers.getPtr(1).?.tree == null);
    p.hl.budget.clear();

    p.out.clearRetainingCapacity();
    try p.command(.{ .parse_buffer = .{ .buffer_id = 1, .version = 3, .source = source } });
    try expectHighlightedLikeColdParse(&p, 1, "elixir", source);
}

test "parser: a parse stopped in any stage sends only what that stage allows, and the next full parse is like a cold one" {
    var p = try TestParser.init();
    defer p.deinit();
    const alloc = testing.allocator;

    const source = try markdownWithBigFence(alloc, 120);
    defer alloc.free(source);
    try p.command(.{ .set_language = .{ .buffer_id = 1, .name = "markdown" } });

    // Count the checks a whole parse makes, then stop it at every one of them.
    p.hl.budget = .{ .checks_left = std.math.maxInt(u64) };
    try p.command(.{ .parse_buffer = .{ .buffer_id = 1, .version = 1, .source = source } });
    const checks = std.math.maxInt(u64) - p.hl.budget.checks_left.?;
    try testing.expect(!p.hl.budget.exceeded);

    var stages: std.EnumSet(Budget.Stage) = .empty;
    var version: u32 = 2;
    for (0..checks) |stop_at| {
        p.out.clearRetainingCapacity();
        p.hl.budget = .{ .checks_left = stop_at };
        try p.command(.{ .parse_buffer = .{ .buffer_id = 1, .version = version, .source = source } });
        const stage = p.hl.budget.stopped_in.?;
        try expectStopShape(&p, stage, 1, version, "markdown", source);
        stages.insert(stage);
        try testing.expect(p.buffers.getPtr(1).?.tree == null);
        try testing.expectEqual(@as(usize, 0), p.buffers.getPtr(1).?.injections.count());
        try expectInjectedTreesOwnedByBuffers(&p);
        version += 1;
    }
    // `injected_parse` is a stop inside the fence's own parse, not only between layers.
    const expected = [_]Budget.Stage{ .parse, .injected_layers, .injected_parse, .highlights, .injections, .injected_highlights, .folds };
    for (expected) |stage| {
        errdefer std.debug.print("no stop landed in {t} among {d} checks\n", .{ stage, checks });
        try testing.expect(stages.contains(stage));
    }

    p.hl.budget.clear();
    p.out.clearRetainingCapacity();
    try p.command(.{ .parse_buffer = .{ .buffer_id = 1, .version = version, .source = source } });
    try expectHighlightedLikeColdParse(&p, 1, "markdown", source);
}

/// Elixir whose module doc holds a fenced Elixir block of `fence_lines` lines, each with a doc string of its own, so
/// a parse runs every stage at every depth: the doc's Markdown, its inline Markdown and the fence's Elixir, then the
/// fence's doc strings and their inline Markdown.
fn elixirWithNestedDocs(alloc: std.mem.Allocator, fence_lines: usize) ![]u8 {
    var out: std.ArrayListUnmanaged(u8) = .empty;
    errdefer out.deinit(alloc);
    try out.appendSlice(alloc, "defmodule Docs do\n  @moduledoc \"\"\"\n  Docs with *emphasis*.\n\n  ```elixir\n");
    for (0..fence_lines) |i| try out.print(alloc, "  @doc \"Returns `f{d}`.\"\n  def f{d}(x), do: x + {d}\n", .{ i, i, i });
    try out.appendSlice(alloc, "  ```\n  \"\"\"\n\n");
    // Enough code that the outer parse and highlights reach a progress callback too.
    for (0..25) |i| try out.print(alloc, "  def g{d}(x) do\n    Enum.map([x, {d}], fn n -> n * 2 end)\n  end\n\n", .{ i, i });
    try out.appendSlice(alloc, "end\n");
    return out.toOwnedSlice(alloc);
}

test "parser: a parse stopped at any check in nested embedded layers sends only what its stage allows, and keeps no tree" {
    var p = try TestParser.init();
    defer p.deinit();
    const alloc = testing.allocator;

    const source = try elixirWithNestedDocs(alloc, 5);
    defer alloc.free(source);
    try p.command(.{ .set_language = .{ .buffer_id = 1, .name = "elixir" } });

    p.hl.budget = .{ .checks_left = std.math.maxInt(u64) };
    try p.command(.{ .parse_buffer = .{ .buffer_id = 1, .version = 1, .source = source } });
    const checks = std.math.maxInt(u64) - p.hl.budget.checks_left.?;
    try testing.expect(!p.hl.budget.exceeded);
    // The doc's Markdown, its paragraph's inline Markdown, the fence's Elixir, and a Markdown and an inline layer for
    // each doc string in the fence.
    try testing.expectEqual(@as(usize, 3 + 2 * 5), p.buffers.getPtr(1).?.injections.count());

    var stages: std.EnumSet(Budget.Stage) = .empty;
    var version: u32 = 2;
    for (0..checks) |stop_at| {
        p.out.clearRetainingCapacity();
        p.hl.budget = .{ .checks_left = stop_at };
        try p.command(.{ .parse_buffer = .{ .buffer_id = 1, .version = version, .source = source } });
        const stage = p.hl.budget.stopped_in.?;
        try expectStopShape(&p, stage, 1, version, "elixir", source);
        stages.insert(stage);
        try testing.expect(p.buffers.getPtr(1).?.tree == null);
        try testing.expectEqual(@as(usize, 0), p.buffers.getPtr(1).?.injections.count());
        try expectInjectedTreesOwnedByBuffers(&p);
        version += 1;
    }
    const expected = [_]Budget.Stage{ .parse, .injected_layers, .injected_parse, .highlights, .injections, .injected_highlights, .folds };
    for (expected) |stage| {
        errdefer std.debug.print("no stop landed in {t} among {d} checks\n", .{ stage, checks });
        try testing.expect(stages.contains(stage));
    }

    p.hl.budget.clear();
    p.out.clearRetainingCapacity();
    try p.command(.{ .parse_buffer = .{ .buffer_id = 1, .version = version, .source = source } });
    try expectHighlightedLikeColdParse(&p, 1, "elixir", source);
}

test "parser: a request over its budget sends only budget_exceeded and keeps the buffer's tree" {
    var p = try TestParser.init();
    defer p.deinit();
    const alloc = testing.allocator;

    const source = try bigElixir(alloc, 300);
    defer alloc.free(source);
    try p.open(1, "elixir", source);
    const tree = p.buffers.getPtr(1).?.tree.?;
    const function = Highlighter.TEXTOBJ_FUNCTION;

    const requests = [_]protocol.RenderCommand{
        .{ .request_textobject_target = .{ .buffer_id = 1, .request_id = 21, .row = 0, .col = 0, .kind = function, .direction = .next, .count = 1 } },
        .{ .request_document_symbols = .{ .buffer_id = 1, .request_id = 22 } },
        .{ .request_textobject = .{ .buffer_id = 1, .request_id = 23, .row = 600, .col = 4, .capture_name = "function.around" } },
    };
    for (requests, [_]u32{ 21, 22, 23 }) |request, request_id| {
        p.out.clearRetainingCapacity();
        p.hl.budget = .{ .checks_left = 0 };
        try p.command(request);
        // A stopped cursor ends its matches as a finished one does; the answer is not sent short.
        try expectOnlyBudgetExceeded(&p, .request, 1, request_id);
        try testing.expectEqual(tree, p.buffers.getPtr(1).?.tree.?);
    }

    p.hl.budget.clear();
    try expectTarget(.{ 1, 2 }, try p.textobjectTarget(1, function, .next, 0, 0, 1));
}

test "parser: the deep-nesting fault inputs are stopped within their budget and the callback interval" {
    var p = try TestParser.init();
    defer p.deinit();
    const alloc = testing.allocator;

    const json = try alloc.alloc(u8, 500_000);
    defer alloc.free(json);
    @memset(json, '[');
    const parens = try alloc.alloc(u8, 400_001);
    defer alloc.free(parens);
    @memset(parens[0..200_000], '(');
    parens[200_000] = '1';
    @memset(parens[200_001..], ')');

    const Case = struct { language: []const u8, source: []const u8 };
    const budget_ms = 300;
    for ([_]Case{ .{ .language = "json", .source = json }, .{ .language = "elixir", .source = parens } }, 1..) |case, id| {
        const buffer_id: u32 = @intCast(id);
        try p.command(.{ .set_language = .{ .buffer_id = buffer_id, .name = case.language } });
        p.out.clearRetainingCapacity();
        try p.command(.{ .set_budget = budget_ms });
        const started = monotonicMillis();
        try p.command(.{ .parse_buffer = .{ .buffer_id = buffer_id, .version = 1, .source = case.source } });
        const elapsed = monotonicMillis() - started;
        p.hl.budget.clear();

        try expectOnlyBudgetExceeded(&p, .parse, buffer_id, 1);
        // Measured at 0 to 45 ms past the budget in a ReleaseSafe build; the bound leaves room for a loaded machine
        // and for freeing the deep tree the stop drops.
        errdefer std.debug.print("{s}: stopped after {d} ms with a {d} ms budget\n", .{ case.language, elapsed, budget_ms });
        try testing.expect(elapsed < budget_ms + 5_000);
    }
}

// Pull in tests from imported modules for the parser test step.
comptime {
    _ = @import("highlighter.zig");
    _ = @import("highlight_equivalence_test.zig");
    _ = @import("line_spans_test.zig");
    _ = @import("predicates.zig");
    _ = @import("posix_regex.zig");
}
