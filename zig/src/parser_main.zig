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
    errdefer |err| std.log.err("{t}", .{err});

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

        // Dispatch commands within the payload.
        var offset: usize = 0;
        while (offset < msg_len) {
            const remaining = payload[offset..];
            const cmd_size = protocol.commandSize(remaining);

            // edit_buffer needs special handling: decode full edits from raw payload.
            if (remaining[0] == protocol.OP_EDIT_BUFFER) {
                handleEditBuffer(&hl, remaining[1..cmd_size], stdout, alloc, &buffers) catch |err| {
                    std.log.err("edit_buffer command failed: {}", .{err});
                };
            } else if (remaining[0] == protocol.OP_CLOSE_BUFFER) {
                handleCloseBuffer(remaining[1..cmd_size], alloc, &buffers);
            } else {
                const cmd = protocol.decodeCommand(remaining) catch |err| {
                    std.log.err("parser command decode failed: {}", .{err});
                    break;
                };
                handleCommand(&hl, cmd, stdout, alloc, &buffers) catch |err| {
                    std.log.err("parser command failed: {}", .{err});
                };
            }
            offset += cmd_size;
        }
    }
}

/// Map from buffer_id to per-buffer state.
const BufferMap = std.AutoHashMapUnmanaged(u32, BufferState);

/// Per-buffer state: keeps a mutable copy of the source, the parse tree,
/// and the language name. Each buffer owns its tree independently so
/// parsing buffer A never destroys buffer B's tree.
const BufferState = struct {
    source: std.ArrayListUnmanaged(u8) = .empty,
    /// Owned copy of the language name (allocated from `alloc`).
    language_name: ?[]u8 = null,
    tree: ?*c.TSTree = null,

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

    /// Set the language name, taking an owned copy.
    fn setLanguageName(self: *BufferState, alloc: std.mem.Allocator, name: []const u8) !void {
        const copy = try alloc.dupe(u8, name);
        if (self.language_name) |old| alloc.free(old);
        self.language_name = copy;
    }

    fn deinit(self: *BufferState, alloc: std.mem.Allocator) void {
        if (self.tree) |t| c.ts_tree_delete(t);
        if (self.language_name) |name| alloc.free(name);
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
            bs.setLanguageName(alloc, sl.name) catch return;
            // Set the highlighter's active language so queries get loaded.
            if (bs.language_name) |name| _ = hl.setLanguage(name);
        },
        .parse_buffer => |pb| {
            const bs = try getOrCreateBuffer(buffers, alloc, pb.buffer_id);
            // Every path below sends highlight spans; this closes the parse after all of its results.
            defer sendParseComplete(pb.buffer_id, pb.version, stdout);
            bs.setSource(alloc, pb.source) catch |err| {
                std.log.err("parse_buffer: source update failed for buffer {d}: {}", .{ pb.buffer_id, err });
                sendEmptyHighlightSpans(pb.buffer_id, pb.version, stdout, alloc) catch {};
                return;
            };

            // Activate this buffer (sets language, installs its tree).
            if (!activateBuffer(hl, bs)) {
                std.log.err("parse_buffer: activation failed for buffer {d}", .{pb.buffer_id});
                sendEmptyHighlightSpans(pb.buffer_id, pb.version, stdout, alloc) catch {};
                return;
            }

            hl.useHighlightCacheFor(pb.buffer_id);
            hl.parse(bs.source.items) catch |err| {
                std.log.err("parse_buffer: parse failed for buffer {d}: {}", .{ pb.buffer_id, err });
                saveTreeToBuffer(hl, bs);
                sendEmptyHighlightSpans(pb.buffer_id, pb.version, stdout, alloc) catch {};
                return;
            };

            sendHighlightCompletion(hl, pb.buffer_id, pb.version, stdout, alloc) catch {};
            if (hl.fold_query != null) {
                sendFoldResults(hl, pb.buffer_id, pb.version, stdout, alloc) catch {};
            }
            if (hl.textobjects != null) {
                sendTextobjectPositions(hl, pb.buffer_id, pb.version, stdout, alloc) catch {};
            }
            sendDocumentSymbols(hl, pb.buffer_id, pb.version, stdout, alloc) catch {};

            // Save tree back to buffer state.
            saveTreeToBuffer(hl, bs);
        },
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
            try sendTextobjectResult(stdout, req.request_id, result);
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
                const lang = hl.languageAt(q.byte_offset);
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
    // don't match our source), discard the tree and ask the BEAM to send
    // a full parse_buffer. Attempting to parse with mismatched source and
    // tree causes memory corruption in tree-sitter.
    bs.applyEdits(alloc, decoded.edits) catch |err| {
        if (err == error.StaleEdit) {
            // Source and tree are out of sync. Delete the tree so the next
            // parse_buffer from the BEAM starts fresh.
            if (bs.tree) |t| {
                c.ts_tree_delete(t);
                bs.tree = null;
            }
            bs.source.clearRetainingCapacity();
            std.log.warn("edit_buffer: stale deltas for buffer {d}, requesting full reparse", .{decoded.buffer_id});

            // Tell the BEAM to resend the full buffer content.
            var reparse_buf: [5]u8 = undefined;
            const len = protocol.encodeRequestReparse(&reparse_buf, decoded.buffer_id) catch return;
            protocol.writeMessage(stdout, reparse_buf[0..len]) catch return;
            stdout.flush() catch {};
        }
        return;
    };

    // Every path below sends highlight spans; this closes the parse after all of its results.
    defer sendParseComplete(decoded.buffer_id, decoded.version, stdout);

    // Activate this buffer (sets language, installs its tree for incremental parsing).
    if (!activateBuffer(hl, bs)) {
        std.log.err("edit_buffer: activation failed for buffer {d}", .{decoded.buffer_id});
        sendEmptyHighlightSpans(decoded.buffer_id, decoded.version, stdout, alloc) catch {};
        return;
    }

    hl.useHighlightCacheFor(decoded.buffer_id);

    // Incremental parse using the patched source.
    hl.parseIncremental(decoded.edits, bs.source.items) catch {
        // Fallback: full parse on the patched source.
        hl.parse(bs.source.items) catch |err| {
            std.log.err("edit_buffer: incremental and full parse failed for buffer {d}: {}", .{ decoded.buffer_id, err });
            saveTreeToBuffer(hl, bs);
            sendEmptyHighlightSpans(decoded.buffer_id, decoded.version, stdout, alloc) catch {};
            return;
        };
    };

    sendHighlightCompletion(hl, decoded.buffer_id, decoded.version, stdout, alloc) catch {};
    if (hl.fold_query != null) {
        sendFoldResults(hl, decoded.buffer_id, decoded.version, stdout, alloc) catch {};
    }
    if (hl.textobjects != null) {
        sendTextobjectPositions(hl, decoded.buffer_id, decoded.version, stdout, alloc) catch {};
    }
    sendDocumentSymbols(hl, decoded.buffer_id, decoded.version, stdout, alloc) catch {};

    // Save tree back to buffer state.
    saveTreeToBuffer(hl, bs);
}

/// Handle a close_buffer command: free the buffer's state and tree.
fn handleCloseBuffer(
    data: []const u8,
    alloc: std.mem.Allocator,
    buffers: *BufferMap,
) void {
    if (data.len < 4) return;
    const buffer_id = std.mem.readInt(u32, data[0..4], .big);

    if (buffers.fetchRemove(buffer_id)) |kv| {
        var bs = kv.value;
        // BufferState.deinit frees the tree (if any) and source.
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

/// Send textobject positions to stdout.
fn sendTextobjectPositions(
    hl: *highlighter_mod.Highlighter,
    buffer_id: u32,
    version: u32,
    stdout: *std.Io.Writer,
    alloc: std.mem.Allocator,
) !void {
    const entries = hl.collectTextobjectPositions(alloc);
    defer if (entries.len > 0) alloc.free(entries);

    const buf = try protocol.encodeTextobjectPositions(alloc, buffer_id, version, entries);
    defer alloc.free(buf);
    try protocol.writeMessage(stdout, buf);
    try stdout.flush();
}

/// Send document symbols to stdout.
fn sendDocumentSymbols(
    hl: *highlighter_mod.Highlighter,
    buffer_id: u32,
    version: u32,
    stdout: *std.Io.Writer,
    alloc: std.mem.Allocator,
) !void {
    const symbols = hl.collectSymbols(alloc);
    defer if (symbols.len > 0) alloc.free(symbols);

    const buf = try protocol.encodeDocumentSymbols(alloc, buffer_id, version, symbols);
    defer alloc.free(buf);
    try protocol.writeMessage(stdout, buf);
    try stdout.flush();
}

/// Send fold range results to stdout.
fn sendFoldResults(
    hl: *highlighter_mod.Highlighter,
    buffer_id: u32,
    version: u32,
    stdout: *std.Io.Writer,
    alloc: std.mem.Allocator,
) !void {
    const ranges = hl.runFoldQuery(alloc) catch return orelse return;
    defer alloc.free(ranges);

    const buf = try protocol.encodeFoldRanges(alloc, buffer_id, version, ranges);
    defer alloc.free(buf);
    try protocol.writeMessage(stdout, buf);
    try stdout.flush();
}

/// Sends highlight results when configured, or an empty completion when highlighting is unavailable.
fn sendHighlightCompletion(
    hl: *highlighter_mod.Highlighter,
    buffer_id: u32,
    version: u32,
    stdout: *std.Io.Writer,
    alloc: std.mem.Allocator,
) !void {
    if (hl.query != null) {
        sendHighlightResults(hl, buffer_id, version, stdout, alloc) catch |err| {
            std.log.err("highlight generation failed for buffer {d}: {}", .{ buffer_id, err });
            try sendEmptyHighlightSpans(buffer_id, version, stdout, alloc);
        };
    } else {
        try sendEmptyHighlightSpans(buffer_id, version, stdout, alloc);
    }
}

/// Sends the last message of a parse. Highlights go first so they reach the screen as early as possible; folds,
/// text objects and symbols follow, and this message tells the BEAM that nothing more of the parse is coming (#4314).
fn sendParseComplete(buffer_id: u32, version: u32, stdout: *std.Io.Writer) void {
    var buf: [9]u8 = undefined;
    const msg = protocol.encodeParseComplete(&buf, buffer_id, version);
    protocol.writeMessage(stdout, msg) catch |err| {
        std.log.err("parse_complete failed for buffer {d}: {}", .{ buffer_id, err });
        return;
    };
    stdout.flush() catch {};
}

/// Sends an empty highlight response for a parse that produced no highlights.
fn sendEmptyHighlightSpans(
    buffer_id: u32,
    version: u32,
    stdout: *std.Io.Writer,
    alloc: std.mem.Allocator,
) !void {
    const spans_buf = try protocol.encodeHighlightSpans(alloc, buffer_id, version, &.{});
    defer alloc.free(spans_buf);
    try protocol.writeMessage(stdout, spans_buf);
    try stdout.flush();
}

/// Send highlight results (names, spans, conceal spans, injection ranges) to stdout.
fn sendHighlightResults(
    hl: *highlighter_mod.Highlighter,
    buffer_id: u32,
    version: u32,
    stdout: *std.Io.Writer,
    alloc: std.mem.Allocator,
) !void {
    var result = try hl.highlightWithInjections();
    defer result.deinit();

    const names_buf = try protocol.encodeHighlightNames(alloc, buffer_id, result.capture_names);
    defer alloc.free(names_buf);
    try protocol.writeMessage(stdout, names_buf);

    const spans_buf = try protocol.encodeHighlightSpans(alloc, buffer_id, version, result.spans);
    defer alloc.free(spans_buf);
    try protocol.writeMessage(stdout, spans_buf);

    if (result.conceal_spans.len > 0) {
        const conceal_buf = try protocol.encodeConcealSpans(alloc, buffer_id, version, result.conceal_spans);
        defer alloc.free(conceal_buf);
        try protocol.writeMessage(stdout, conceal_buf);
    }

    if (hl.injection_ranges.len > 0) {
        const inj_buf = try protocol.encodeInjectionRanges(alloc, buffer_id, hl.injection_ranges);
        defer alloc.free(inj_buf);
        try protocol.writeMessage(stdout, inj_buf);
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

test "setLanguageName keeps old name if replacing allocation fails" {
    var backing: [3]u8 = undefined;
    var fba = std.heap.FixedBufferAllocator.init(&backing);
    const alloc = fba.allocator();

    var bs: BufferState = .{};
    defer bs.deinit(alloc);

    try bs.setLanguageName(alloc, "zig");
    try testing.expectError(error.OutOfMemory, bs.setLanguageName(alloc, "elixir"));
    try testing.expectEqualStrings("zig", bs.language_name.?);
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

// Pull in tests from imported modules for the parser test step.
comptime {
    _ = @import("highlighter.zig");
    _ = @import("highlight_equivalence_test.zig");
    _ = @import("predicates.zig");
    _ = @import("posix_regex.zig");
}
