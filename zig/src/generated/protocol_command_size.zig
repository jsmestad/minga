//! Generated protocol command sizing.
//!
//! Generated from `docs/protocol_schema.toml` by `mix protocol.gen`. Do not edit by hand.

const opcodes = @import("protocol_opcodes.zig");

pub const Status = enum { sized, custom, incomplete, unknown };

pub const Result = struct { status: Status, size: usize = 0 };

/// Returns the on-wire byte length of the first command in `payload`,
/// derived from each opcode's schema framing.
pub fn commandSize(payload: []const u8) Result {
    if (payload.len == 0) return .{ .status = .incomplete };
    return switch (payload[0]) {
        opcodes.OP_RENDERER_SHUTDOWN => fixed(payload, 1),
        opcodes.OP_SET_CURSOR_SHAPE, opcodes.OP_SET_LINK_CURSOR => fixed(payload, 2),
        opcodes.OP_SET_WINDOW_BG => fixed(payload, 4),
        opcodes.OP_GUI_GUTTER_SEP, opcodes.OP_GUI_CURSORLINE => fixed(payload, 6),
        opcodes.OP_COMMIT_FRAME => fixed(payload, 9),
        opcodes.OP_GUI_TEXT_PRESENTATION => fixed(payload, 11),
        opcodes.OP_BEGIN_FRAME => fixed(payload, 13),
        opcodes.OP_PRESENTATION_TARGET => fixed(payload, 16),
        opcodes.OP_AGENT_DESKTOP_NOTIFICATION => fixed(payload, 18),
        opcodes.OP_PRESENTATION_OPERATION => fixed(payload, 24),
        opcodes.OP_SET_TITLE, opcodes.OP_PROTOCOL_ERROR, opcodes.OP_APPLICATION_QUIT_RESPONSE, opcodes.OP_GUI_REQUEST, opcodes.OP_GUI_INDENT_GUIDES, opcodes.OP_GUI_LINE_SPACING, opcodes.OP_GUI_FILE_TREE_SELECTION, opcodes.OP_GUI_CURSOR_ANIMATION, opcodes.OP_GUI_HOVER_ACTION, opcodes.OP_GUI_CONFIG_STATE, opcodes.OP_GUI_WORKSPACES, opcodes.OP_GUI_NOTIFICATIONS, opcodes.OP_GUI_EDIT_TIMELINE, opcodes.OP_GUI_EXTENSION_OVERLAY, opcodes.OP_GUI_EXTENSION_PANEL, opcodes.OP_GUI_SEARCH_STATE, opcodes.OP_GUI_EMPTY_STATE, opcodes.OP_GUI_COMPLETION_SELECTION, opcodes.OP_GUI_PICKER_SELECTION, opcodes.OP_GUI_FOCUS_OWNER, opcodes.OP_GUI_MENU_BAR, opcodes.OP_GUI_FILE_LOCATION_ACTION => len16(payload),
        opcodes.OP_GUI_WINDOW_CONTENT, opcodes.OP_GUI_AGENT_TRANSCRIPT, opcodes.OP_CLIPBOARD_WRITE, opcodes.OP_GUI_FILE_TREE, opcodes.OP_GUI_OBSERVATORY, opcodes.OP_GUI_SIDEBARS, opcodes.OP_GUI_EXTENSION_RUNTIME, opcodes.OP_GUI_RESIDENT_SEMANTICS, opcodes.OP_GUI_AGENT_HELP, opcodes.OP_GUI_TASKS_DRAWER, opcodes.OP_GUI_AGENT_QUEUE, opcodes.OP_GUI_SUBAGENT_PEEK, opcodes.OP_GUI_SUBAGENT_PEEK_TRANSCRIPT, opcodes.OP_GUI_ACT_MENU, opcodes.OP_GUI_DIAGNOSTICS_DRAWER => len32(payload),
        opcodes.OP_GUI_STATUS_BAR, opcodes.OP_GUI_GUTTER, opcodes.OP_GUI_SURFACE_LAYOUT => sectioned(payload),
        opcodes.OP_GUI_PICKER, opcodes.OP_GUI_WINDOW_VIEWPORT_DELTA, opcodes.OP_GUI_WINDOW_ROWS_DELTA => sectioned32(payload),
        opcodes.OP_SET_FONT, opcodes.OP_SET_FONT_FALLBACK, opcodes.OP_REGISTER_FONT, opcodes.OP_GUI_TAB_BAR, opcodes.OP_GUI_WHICH_KEY, opcodes.OP_GUI_COMPLETION, opcodes.OP_GUI_THEME, opcodes.OP_GUI_BREADCRUMB, opcodes.OP_GUI_AGENT_CHAT, opcodes.OP_GUI_BOTTOM_PANEL, opcodes.OP_GUI_PICKER_PREVIEW, opcodes.OP_GUI_MINIBUFFER, opcodes.OP_GUI_HOVER_POPUP, opcodes.OP_GUI_SIGNATURE_HELP, opcodes.OP_GUI_FLOAT_POPUP, opcodes.OP_GUI_SPLIT_SEPARATORS, opcodes.OP_GUI_GIT_STATUS, opcodes.OP_GUI_AGENT_CONTEXT, opcodes.OP_GUI_WINDOW_OVERLAY_DELTA => .{ .status = .custom },
        // Forward-compatibility: opcodes >= 0x90 carry a u16 length prefix.
        else => if (payload[0] >= 0x90) len16(payload) else .{ .status = .unknown },
    };
}

fn fixed(payload: []const u8, size: usize) Result {
    if (payload.len < size) return .{ .status = .incomplete };
    return .{ .status = .sized, .size = size };
}

fn len16(payload: []const u8) Result {
    if (payload.len < 3) return .{ .status = .incomplete };
    const size: usize = 3 + (@as(usize, payload[1]) << 8 | @as(usize, payload[2]));
    if (payload.len < size) return .{ .status = .incomplete };
    return .{ .status = .sized, .size = size };
}

fn len32(payload: []const u8) Result {
    if (payload.len < 5) return .{ .status = .incomplete };
    const size: usize = 5 + (@as(usize, payload[1]) << 24 | @as(usize, payload[2]) << 16 | @as(usize, payload[3]) << 8 | @as(usize, payload[4]));
    if (payload.len < size) return .{ .status = .incomplete };
    return .{ .status = .sized, .size = size };
}

fn sectioned32(payload: []const u8) Result {
    if (payload.len < 2) return .{ .status = .incomplete };
    var offset: usize = 2;
    const count: usize = payload[1];
    var i: usize = 0;
    while (i < count) : (i += 1) {
        if (payload.len < offset + 5) return .{ .status = .incomplete };
        offset += 5 + (@as(usize, payload[offset + 1]) << 24 | @as(usize, payload[offset + 2]) << 16 | @as(usize, payload[offset + 3]) << 8 | @as(usize, payload[offset + 4]));
        if (payload.len < offset) return .{ .status = .incomplete };
    }
    return .{ .status = .sized, .size = offset };
}

fn sectioned(payload: []const u8) Result {
    if (payload.len < 2) return .{ .status = .incomplete };
    var offset: usize = 2;
    const count: usize = payload[1];
    var i: usize = 0;
    while (i < count) : (i += 1) {
        if (payload.len < offset + 3) return .{ .status = .incomplete };
        offset += 3 + (@as(usize, payload[offset + 1]) << 8 | @as(usize, payload[offset + 2]));
        if (payload.len < offset) return .{ .status = .incomplete };
    }
    return .{ .status = .sized, .size = offset };
}
