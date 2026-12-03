# Minga Port Protocol Specification

Minga's editor core and the window or terminal you look at are separate programs that exchange messages. For a user that means the macOS app and the terminal client behave the same, because both are told the same things. This page specifies those messages. It is for people building or debugging a frontend; you do not need it to use or configure Minga.

The BEAM editor core and rendering frontends communicate over a binary protocol on stdin/stdout of each frontend process. All frontends speak the same base transport, input, and diagnostic protocol. The tree-sitter parser process (`minga-parser`) uses the same framing on its own stdin/stdout for the highlight commands and responses. Shared visible UI is carried as Semantic UI opcodes documented in [GUI_PROTOCOL.md](GUI_PROTOCOL.md); the `GUI` name is historical wire terminology, not a product split between GUI and terminal clients. This document is the authoritative reference for implementing a Minga frontend. You should be able to build a working frontend by reading this file plus GUI_PROTOCOL.md for Semantic UI surfaces.

**Shared chrome is delivered as Semantic UI, not cells.** The structured opcodes in GUI_PROTOCOL.md are the canonical contract for shared visible chrome (status bar, file tree, picker, popups, agent surfaces, and so on). Each frontend decodes these semantic models and renders them with its own surface strategy: SwiftUI views, terminal widgets, GTK widgets, web components, or another future client. The cell-grid `draw_text`/`clear`/region commands were retired from the protocol in protocol_version 2; the surviving render-category opcodes carry transport framing, lifecycle control, and other out-of-band frontend state. New shared chrome must be modeled as a `Minga.RenderModel.UI.*` semantic model and encoded by `Minga.Frontend.Adapter.GUI`, never added as ad-hoc cell draws.

Frontend identity is opaque to Minga product behavior. The BEAM may adapt to declared capabilities such as terminal grid versus desktop window, text measurement, color depth, image support, float support, and Semantic UI support, but it must not special-case Swift, Go, GTK, or another implementation name for product features.

Stream identity is producer-assigned and carried on the wire, never inferred by the consumer.

## Required frontend consumers

A message with valid framing must not disappear because a frontend lacks a decoder. `docs/protocol_schema.toml` classifies every `beam_to_frontend` opcode for both live frontends. Each frontend appears exactly once: in `consumers`, or in `skip` with a non-empty, one-line reason. Generation rejects missing, duplicate, and unknown frontend names.

For example, font selection belongs to the native GUI, while a terminal controls its own font:

```toml
[[opcodes]]
category = "config"
name = "set_font"
value = 0x50
direction = "beam_to_frontend"
consumers = ["swift"]
skip = { go = "Terminal controls font selection" }
framing = "custom"
```

Run `mix codegen` after editing the schema and commit the refreshed checked-in sources. It also writes `macos/.generated/protocol/ProtocolConsumers.generated.swift` for local Swift builds. Swift dispatches through `SwiftRequiredOpcode` with an exhaustive switch, so a missing arm fails compilation. The Go guardrail probes every opcode and compares its result with `GoRequiredOpcodes` and `GoSkippedOpcodes`, so a missing arm or a decoded skip fails `go test ./...`.

Only declared skips may use a sizing-only path. Unknown opcodes fail decoding instead of silently disappearing. Consumer declarations describe decoder obligations, not runtime capability negotiation. See [Add a render command](https://github.com/getminga/minga/blob/main/docs/recipes/new-render-command.md) for the change workflow.

## Transport

The frontend runs as a child process of the BEAM. Communication uses stdin (BEAM → Frontend) and stdout (Frontend → BEAM).

**Framing:** Every message is prefixed with a 4-byte big-endian unsigned integer indicating the payload length. The payload follows immediately. Erlang's `{:packet, 4}` Port option handles framing on the BEAM side; frontends must read/write the 4-byte length header explicitly.

```
┌──────────────┬────────────────────────┐
│ length (4B)  │ payload (length bytes)  │
│ big-endian   │ opcode (1B) + fields    │
└──────────────┴────────────────────────┘
```

**Batching:** The BEAM may concatenate multiple commands into a single length-prefixed message. The frontend must parse commands sequentially within a payload using `commandSize()` to determine where each command ends. The Elixir encoder typically batches an entire render frame into one message.

**Byte order:** All multi-byte integers are big-endian unless noted otherwise.

**Text encoding:** All text fields (titles, language names, query source, semantic content) are UTF-8 encoded.

**Protocol version:** The schema carries a `protocol_version` integer. The BEAM and every frontend compile against it and exchange it in the `ready` handshake. The BEAM rejects a frontend whose version does not match and sends an explicit `protocol_error` instead of streaming frames the frontend cannot decode. See [Protocol Version Negotiation](#protocol-version-negotiation) and [GUI_PROTOCOL.md](GUI_PROTOCOL.md).

---

## Quick Reference

### BEAM → Frontend (Render-Transport Commands)

The cell-paradigm render opcodes (`draw_text`, `set_cursor`, `clear`, and the region commands) were retired in protocol_version 2. All visible content now flows through Semantic UI opcodes (see GUI_PROTOCOL.md, `gui_window_content` 0x80). Only transport and lifecycle control survive in this category.

| Opcode | Name | Size | Description |
|--------|------|------|-------------|
| `0x10` | begin_frame | 13 | Open a generation-aware frame transaction (frame_seq + base_frame_seq + generation); see Frame Transactions |
| `0x11` | commit_frame | 9 | Close a frame transaction; promote staging and present (frame_seq + input_seq) |
| `0x14` | renderer_shutdown | 1 | Ask a spawned terminal renderer to restore the terminal and exit |
| `0x15` | set_cursor_shape | 2 | Change cursor appearance |
| `0x16` | set_title | 3 + title_len | Set the window/terminal title |
| `0x17` | set_window_bg | 4 | Set the default background color |
| `0x18` | protocol_error | 3 + msg_len | Version-mismatch error; frontend shows it and stops decoding |
| `0x1A` | application_quit_response | variable | Return the correlated BEAM quit-policy outcome |
| `0x27` | measure_text | 7 + text_len | Request display width of text |
| `0x61` | agent_desktop_notification | 18 | Alert that a task needs you, or withdraw that alert |
| `0xAE` | gui_agent_queue | variable | Commit the conversation's resident input queue; see [GUI protocol](GUI_PROTOCOL.md#0xae-gui_agent_queue) |
| `0xAF` | gui_subagent_peek | variable | Commit the parent tool-step offers and optional child split; see [GUI protocol](GUI_PROTOCOL.md#0xaf-gui_subagent_peek) |
| `0xB0` | gui_subagent_peek_transcript | variable | Commit the selected child's separate resident transcript; see [GUI protocol](GUI_PROTOCOL.md#0xb0-gui_subagent_peek_transcript) |
| `0xB1` | gui_act_menu | variable | Commit the shared action menu and its exact offer identity; see [GUI protocol](GUI_PROTOCOL.md#0xb1-gui_act_menu) |
| `0xB2` | gui_file_location_action | variable | Run a validated Finder or Terminal action on macOS; see [GUI protocol](GUI_PROTOCOL.md#0xb2-gui_file_location_action) |
| `0xB3` | gui_diagnostics_drawer | variable | Commit a Diagnostics drawer offer and its resident rows; see [GUI protocol](GUI_PROTOCOL.md#0xb3-gui_diagnostics_drawer) |
| `0xB5` | gui_quickfix_drawer | variable | Commit the shared quickfix list shown in the `*quickfix*` drawer; see [GUI protocol](GUI_PROTOCOL.md#0xb5-gui_quickfix_drawer) |

### BEAM → Frontend (Config Commands)

| Opcode | Name | Size | Description |
|--------|------|------|-------------|
| `0x50` | set_font | 7 + name_len | Set font family, size, weight, and ligatures |

### BEAM → Parser (Highlight Commands)

| Opcode | Name | Size | Description |
|--------|------|------|-------------|
| `0x20` | set_language | 7 + name_len | Set a buffer's tree-sitter language |
| `0x21` | parse_buffer | 13 + source_len | Parse a buffer's whole text for highlighting |
| `0x22` | set_highlight_query | 9 + query_len | Set a custom highlight query |
| `0x23` | load_grammar | 5 + name_len + path_len | Load a grammar from a shared library |
| `0x24` | set_injection_query | 9 + query_len | Set a custom injection query |
| `0x25` | query_language_at | 13 | Query the language at a byte offset; the Manager's barrier |
| `0x26` | edit_buffer | 11 + Σ(40 + text_len) | Incremental edit deltas, then a highlight of the whole buffer |
| `0x28` | set_fold_query | 9 + query_len | Set a custom fold query |
| `0x29` | set_indent_query | 9 + query_len | Set a custom indent query |
| `0x2A` | request_indent | 13 | Request indent level for a line |
| `0x2B` | set_textobject_query | 9 + query_len | Set a custom text object query |
| `0x2C` | request_textobject | variable | Request a text object range |
| `0x2D` | close_buffer | 5 | Free parser state for a buffer |
| `0x2E` | request_match_item | 17 | Request structural delimiter, keyword, quote, or tag match |
| `0x2F` | request_structural_nav | 18 | Request parent, child, or sibling AST navigation |
| `0x40` | set_tags_query | 9 + query_len | Set a custom tags query for document symbols |
| `0x42` | request_textobject_target | 21 | Request the next or previous text object start of one kind |
| `0x43` | request_document_symbols | 9 | Request the buffer's document symbols |
| `0x44` | set_budget | 5 | Time budget of the commands after it in the frame |
| `0x46` | prepare_language | 3 + name_len | Compile a language's color queries before a buffer of it arrives |

### Frontend → BEAM (Input Events)

| Opcode | Name | Size | Description |
|--------|------|------|-------------|
| `0x01` | key_press | 10 or 18 | A key was pressed with an input correlation sequence and optional composer offer |
| `0x02` | resize | 5 | Frontend content grid changed size |
| `0x03` | ready | 29 | Frontend is initialized and ready (capability format 2 plus exact protocol version) |
| `0x04` | mouse_event | 9 | Legacy non-text pointer events and wheel input |
| `0x1E` | editor_text_event | 39 | Pointer target in an immutable displayed text row |
| `0x1F` | text_presentation_state | 12 | Ordered active/discarded text presentation lifetime |
| `0x05` | capabilities_updated | 9 or 23 | Updated versioned capabilities after async detection |
| `0x13` | frontend_foreground | 2 | Whether the frontend is in the foreground: terminal window focus, or the macOS app's active state |
| `0x5E` | input_barrier | 5 | Ask for a frame that echoes this input correlation sequence once every earlier event is handled |
| `0x62` | terminal_report | 4 + 3 per feature | The terminal frontend's snapshot of its host terminal's features |
| `0x08` | request_keyframe | 9 | Ask the BEAM to start a fresh recovery generation (last_good_frame_seq + failed generation) |
| `0x09` | scroll_batch | 6 | Pane-targeted vertical wheel or trackpad displacement |
| `0x0A` | frame_applied | 9 | Report semantic publication of a complete frame |
| `0x0B` | frame_rejected | 15 | Reject a correlated frame with stable reason and disposition |
| `0x0C` | window_ref_miss | 15 | Reject a missing row/window reference and identify the affected window |
| `0x0D` | application_quit_request | 5 | Begin or repeat a correlated native application-quit attempt |
| `0x0E` | application_quit_decision | 6 | Send Save, Discard, or Cancel for the matching application-quit attempt |
| `0x12` | horizontal_pan | 9 | Pane-targeted horizontal displacement with an intent sequence |

### Parser → BEAM (Highlight Responses)

| Opcode | Name | Size | Description |
|--------|------|------|-------------|
| `0x31` | highlight_names | 7 + variable | Capture name list for spans |
| `0x32` | grammar_loaded | 4 + name_len | Grammar load success/failure |
| `0x33` | language_at_response | 7 + name_len | Language at a byte offset |
| `0x34` | injection_ranges | 9 + variable | Injection language regions |
| `0x35` | text_width | 7 | Display width of measured text |
| `0x36` | fold_ranges | 13 + count × 8 | Fold range results from tree-sitter |
| `0x37` | indent_result | 13 | Indent level result for a line |
| `0x38` | textobject_result | variable | Text object range result (or nil) |
| `0x39` | textobject_target_result | 6 or 14 | Text object target position result (or nil) |
| `0x3A` | conceal_spans | 13 + variable | Conceal byte ranges and replacement text |
| `0x3B` | request_reparse | 5 | Parser requests full reparse after stale edit deltas |
| `0x3C` | match_item_result | 6 or 14 | Structural match position result (or nil) |
| `0x3D` | node_info | 6 or 24 + type_len | Structural navigation target range and node type |
| `0x3E` | document_symbols_result | 9 + variable | Document symbols of a buffer |
| `0x3F` | parse_complete | 9 | The last message of a parse |
| `0x41` | highlight_line_spans | 13 + line_count × 4 + records × 19 | A highlight result's spans grouped by line, each clipped to its line |
| `0x45` | budget_exceeded | 10 | A parse or request stopped by its time budget; replaces `parse_complete` or the request's answer |

### Frontend → BEAM (Diagnostics)

| Opcode | Name | Size | Description |
|--------|------|------|-------------|
| `0x60` | log_message | 4 + msg_len | Log message from the frontend |

---

## Render-Transport Commands (BEAM → Frontend)

The cell-paradigm render opcodes (`draw_text` 0x10, `set_cursor` 0x11, `clear` 0x12, and the region commands 0x14/0x18-0x1A/0x1B and `draw_styled_text` 0x1C) were retired in protocol_version 2 along with the Zig cell-grid renderer (#2223). All visible content is now carried by Semantic UI opcodes (GUI_PROTOCOL.md, `gui_window_content` 0x80 and the `gui_*` chrome opcodes), which embed their own cursor position and shape per window. Only the transport-level opcodes below survive in the render category.

### `0x10` begin_frame / `0x11` commit_frame

Frame transaction markers. See the "Frame Transactions" section for the full wire shapes, invalidation rules, and keyframe semantics.

### `0x15` set_cursor_shape

Change the cursor's visual appearance.

```
opcode: u8 = 0x15
shape:  u8           cursor shape
```

Total size: 2 bytes.

**Shape values:**

| Value | Shape | Typical Use |
|-------|-------|-------------|
| `0x00` | Block | Normal mode |
| `0x01` | Beam (line) | Insert mode |
| `0x02` | Underline | Replace mode |

### `0x16` set_title

Set the window or terminal title.

```
opcode:    u8  = 0x16
title_len: u16           byte length of title
title:     [title_len]u8 UTF-8 encoded title string
```

Total size: 3 + title_len bytes.

**Behavior:** TUI frontends emit OSC 0 (`\x1b]0;{title}\x07`). GUI frontends set the window title.

### `0x17` set_window_bg

Set the default background color for the frontend surface.

```
opcode: u8 = 0x17
r:      u8
g:      u8
b:      u8
```

Total size: 4 bytes.

**Behavior:** The frontend uses this as the fallback background so content does not fall back to the terminal/window default, which may not match the editor theme.

### `0x18` protocol_error

Sent by the BEAM when a frontend's handshake `protocol_version` does not match the BEAM's. See "Protocol Version Negotiation".

```
opcode:  u8  = 0x18
msg_len: u16            UTF-8 byte length of the message
message: [msg_len]u8    human-readable reason
```

Total size: 3 + msg_len bytes.

**Behavior:** The frontend displays the message as a blocking error and stops decoding subsequent frames. The BEAM does not stream render frames to a version-mismatched frontend.

### `0x14` renderer_shutdown

Sent by the BEAM to a terminal renderer it spawned, when the renderer's owner (`MingaEditor.Frontend.Manager`) stops. Every orderly exit, including `:q`, `:qa`, `:qa!`, and `:wq`, passes through this path. This lifecycle command is sent outside render transactions.

```
opcode: u8 = 0x14
```

Total size: 1 byte.

**Behavior:** The renderer abandons any open frame transaction, restores the terminal (leaves the alternate screen, turns off mouse reporting, bracketed paste, and keyboard enhancements, and shows the cursor), and exits. The BEAM waits for the renderer process to exit before the VM can stop, bounded at 2 seconds. If the renderer does not exit in time, the BEAM closes the Port, and the renderer restores the terminal on stdin EOF. Without this wait, the VM can exit while the renderer is still writing the restore sequence: the shell prompt then appears on the alternate screen, or the restore is lost when the launcher was the terminal's session leader. The native GUI is the BEAM's parent, never a spawned child, so it never receives this command.

### `0x1A` application_quit_response

Correlates the BEAM-owned dirty-buffer and shutdown workflow with an AppKit termination attempt. This lifecycle command is sent outside render transactions.

```
opcode:          u8  = 0x1A
payload_len:     u16
request_id:      u32
outcome:         u8
dirty_count:     u16
buffer_name_len: u16
buffer_name:     [buffer_name_len]u8 UTF-8 buffer display name
detail_len:      u16
detail:          [detail_len]u8 UTF-8 failure detail
```

Outcome values are `0` needs decision, `1` proceeding, `2` cancelled, and `3` save failed. `needs_decision` carries the authoritative dirty-buffer count. `save_failed` identifies the buffer and failure. Each UTF-8 string is truncated at a valid byte boundary to at most 32,000 bytes, which keeps the complete payload within `u16`. The native frontend must not approve AppKit termination on `proceeding`; it approves only after the matching core process exits.

### `0x61` agent_desktop_notification

The BEAM sends one "a task needs you" alert, or its withdrawal, outside a render transaction. The packet contains no conversation text, tool arguments, paths, or provider errors.

```
opcode:      u8 = 0x61
kind:        u8    (1 = needs you, 2 = withdrawn)
identity:    [16]u8
```

The BEAM decides when to alert (`MingaEditor.Agent.TaskWorkflow`): a task has just started needing you, because an approval or a question became pending, while the frontend reports that Minga is in the background (`frontend_foreground`, `0x13`). A task that keeps needing you is not alerted again. When the task stops needing you, wherever it was answered, the BEAM withdraws the alert with the same identity, and it withdraws it too when the task's session stops. A frontend never checks whether it is active before it posts: the BEAM is the authority.

The macOS app posts a notification for kind `1` and removes it for kind `2`. A click on the notification sends the `agent_notification_open` gui_action (`0x72`) with the same identity, and the BEAM opens the tasks drawer on that task. The terminal frontend receives the alert only when the user set `:agent_notify_terminal` to ring the bell; it writes BEL to its terminal for kind `1` and ignores kind `2`.

---

## Render Frame Lifecycle

Visible content is carried by Semantic UI opcodes (GUI_PROTOCOL.md). A render frame is a single batched message of `gui_*` semantic commands (window content, chrome, overlays) bracketed by a `begin_frame`/`commit_frame` transaction (#2219):

```
begin_frame          (opens the transaction; frame_seq + base_frame_seq)
gui_window_content / gui_* chrome commands ...   (the semantic frame; see GUI_PROTOCOL.md)
set_cursor_shape     (optional; may be omitted if unchanged)
commit_frame         (triggers the actual present; carries frame_seq + the latency echo)
```

The BEAM sends the entire frame as a single batched message. The frontend processes commands in order and only presents on `commit_frame`. Cursor position and shape are embedded per window inside `gui_window_content`, not carried by standalone cell opcodes.

Between frames, the frontend must not mutate committed editor state or present new semantic content. The only exception is ephemeral presentation scroll driven by `gui_window_content` section 0x0A (`ScrollPresentation`): a frontend may transform already committed or retained rows inside the BEAM-provided clip rect and overscan bounds while waiting for the next committed frame. The BEAM still owns the committed viewport, cursor, selection, layout, row identity, and source mapping. The frontend resolves pointer locations against the transformed presentation and reports its immutable text target.

---

## Bounded length carriers

`clipboard_write` uses a u32 outer payload length and u32 text length. `gui_window_content` and its A1/A2 delta commands use u32 section lengths and u32 row counts. These carriers represent values from 0 through 4,294,967,295 bytes or rows, but both shipped frontends reject packets larger than 64 MiB before allocation. A producer must reject a value outside its carrier before writing any part of the command. Fields documented as u8 or u16 remain intentionally bounded and must likewise fail before emission when their value is out of range. The BEAM reports a rejected field as a structured encoding error with its command, field, actual value, and allowed range, sends no frame commands, then resets its adapter cache so the following valid frame is a base-0 keyframe.

## Frame Transactions

> Status: protocol_version 11 makes every transaction recovery-generation-aware. Frontends stage and validate the complete semantic transaction, publish it atomically on `commit_frame`, and then report whether it was applied, rejected, or missed a window reference. The BEAM grants one in-flight frame credit per frontend connection and uses only an applied frame from the current generation as a later delta base.

A frame transaction makes a frame atomic: the BEAM brackets a frame's semantic commands between `begin_frame` and `commit_frame`, and a frontend paints nothing until it sees the matching `commit_frame`. This replaces the single `batch_end` terminator with an explicit open/close pair so a truncated or out-of-order stream can never paint a partial frame.

### Wire shapes

`begin_frame` (0x10), fixed 13 bytes:

```
opcode:         u8  = 0x10
frame_seq:      u32           strictly monotonic frame sequence for this connection
base_frame_seq: u32           acknowledged frame these deltas assume; 0 = keyframe
generation:     u32           BEAM-owned recovery generation
```

`commit_frame` (0x11), fixed 9 bytes:

```
opcode:    u8  = 0x11
frame_seq: u32                must equal the open begin_frame's frame_seq
input_seq: u32                echoed input correlation sequence (#2215); 0 = no correlation
```

`request_keyframe` (0x08, Frontend → BEAM), fixed 9 bytes:

```
opcode:              u8  = 0x08
last_good_frame_seq: u32      last frame_seq the frontend applied cleanly; 0 if none
failed_generation:   u32      generation whose recovery is being retried
```

A frame is therefore: `begin_frame ++ gui_* semantic/chrome commands ++ gui_surface_layout ++ commit_frame`. The placement envelope (`gui_surface_layout` 0xA4) is sent inside the transaction; see GUI_PROTOCOL.md for its section layout.

### Sequence identifiers

`frame_seq` and `input_seq` are separate correlation IDs and must not be conflated:

- `frame_seq` is strictly monotonic (it reuses `Renderer.Server`'s existing seq). It orders frames for resync and multi-client attach. Idle re-renders still advance `frame_seq`.
- `input_seq` is the latency echo moved verbatim from `batch_end` (#2215). It is the latest processed `key_press` correlation sequence, so the frontend resolves a keystroke-to-present latency sample when the frame presents. An idle re-render advances `frame_seq` while echoing a stale (unchanged) `input_seq`.

### Keyframe as base 0

There is no separate keyframe opcode. A keyframe is just a transaction whose `base_frame_seq == 0`: it depends on no prior frame and carries full snapshots (full `gui_window_content`, fresh content epochs) rather than deltas. Because it assumes nothing, a keyframe also doubles as the multi-client attach mechanism: a newly attached client is brought current by a full keyframe.

`base_frame_seq` names the frame whose committed state this transaction's deltas build on. A frontend may only apply a delta transaction whose `base_frame_seq` is a frame it has committed; otherwise the base is unknown (see invalidation below).

### Invalidation rules

Four conditions invalidate the in-flight frame. In every case the frontend discards its staged (uncommitted) frame and sends `request_keyframe` with its `last_good_frame_seq`, then resumes only once a fresh keyframe arrives:

1. **Truncation.** The stream ends mid-transaction, or a new `begin_frame` arrives before the open transaction's `commit_frame`. The partial frame is never presented.
2. **Seq mismatch.** A `commit_frame` whose `frame_seq` does not match the open `begin_frame`'s `frame_seq`, or a `begin_frame` arriving while a transaction is already open.
3. **In-transaction sizing failure or unknown opcode.** An unsizable or unknown opcode encountered inside an open transaction. Byte boundaries are no longer trustworthy, so the frontend cannot safely continue. This deliberately tightens the reader's normal warn-and-continue policy: outside a transaction the reader may still skip an unknown opcode, but inside one it invalidates.
4. **Base mismatch.** A delta transaction whose `base_frame_seq` names a frame this client never committed.

### request_keyframe flow

After any invalidation the frontend emits a typed rejection status. `window_ref_miss` identifies the affected window so the BEAM can preserve the acknowledged surrounding frame and emit a full replacement only for that window. Transaction-level rejection starts a fresh generation and sends the latest coalesced render intent as a full keyframe (`base_frame_seq == 0`). A manual `request_keyframe` also starts a fresh generation; it never merely repeats the failed generation.

The BEAM keeps one frame credit **per frontend connection**. A Port write consumes the credit but does not advance the delta base. While status is outstanding, newer render requests replace the single pending intent. Only a matching `frame_applied` returns the credit and advances the acknowledged base. Rejected, duplicate, stale, out-of-order, wrong-generation, and inconsistent-last-applied statuses cannot advance the base or clear recovery. Recovery clears only when the requested base-zero keyframe is semantically published and its matching applied status reaches the BEAM. Metal/GPU presentation is deliberately outside this contract.

These promises, the frontend manager's output back-pressure, and the crashes and reconnects the supervision tree allows are model-checked by the TLA+ model in [`specs/frame-protocol/`](https://github.com/getminga/minga/blob/main/specs/frame-protocol/FrameProtocol.tla). Its header maps each action to the BEAM, Swift and Go code that performs it. Run it with `scripts/tlc frame-protocol`; see [protocol-models.md](https://github.com/getminga/minga/blob/main/docs/agents/protocol-models.md).

---

## Input Events (Frontend → BEAM)

### `0x01` key_press

A key was pressed.

```
opcode:    u8  = 0x01
codepoint: u32           Unicode codepoint of the key
modifiers: u8            modifier flags (see below)
seq:       u32           input correlation sequence echoed on commit_frame
offer:     u64 optional  nonzero offer from the committed Agent composer
```

Total size: 10 bytes, or 18 bytes with the optional offer. A key routed to Agent submission uses the offer to verify the displayed attachment set without changing keyboard routing.

**Codepoint values:** Standard Unicode codepoints for printable characters. For special keys, use the codepoint values defined by the frontend's input library (values above the Unicode range for function keys, arrows, etc.). The BEAM's key handling maps these to editor actions.

**Modifier flags:**

| Flag | Value |
|------|-------|
| SHIFT | `0x01` |
| CTRL | `0x02` |
| ALT | `0x04` |
| SUPER | `0x08` |

Combined with bitwise OR: Ctrl+Shift = `0x03`.

### `0x02` resize

The frontend's primary content grid changed size.

```
opcode: u8  = 0x02
width:  u16           content columns available at current presentation metrics
height: u16           content rows available at current presentation metrics
```

Total size: 5 bytes.

**Behavior:** Sent when the reported grid dimensions change. Besides window or terminal resizing, changes to font metrics, line spacing, or frontend-owned chrome can change these dimensions. The BEAM re-renders to the new dimensions.

`width` and `height` are **content cells**, not pixels. Each frontend owns the row-fit calculation. The BEAM performs no pixel or line-spacing arithmetic of its own. Line spacing reaches the GUI only as a draw-time hint (`gui_line_spacing`, 0x92). See [ADR-0001](adr/0001-frontend-owns-row-fit.md).

The TUI reports the columns beside its locally drawn sidebar and the rows below its local header (title, workspaces or tabs), with a minimum grid size of 1×1. Primary grid cell `(0, 0)` is the first editor cell beside and below that chrome. The grid includes the terminal status/minibuffer and timeline rows, which the BEAM reserves in semantic layout.

### `0x03` ready

The frontend has initialized and is ready to receive render commands.

The `width` and `height` fields use the same grid as `resize`. Before the first committed chrome arrives, the TUI measures with its one-row title header.

**Current format (29 bytes):**
```
opcode:           u8  = 0x03
width:            u16           initial content columns available at current presentation metrics
height:           u16           initial content rows available at current presentation metrics
caps_version:     u8            capability format version (currently 2)
caps_len:         u8            length of capability data (currently 20)
caps_data:        [caps_len]u8  capability fields (see "Capability Negotiation" section)
protocol_version: u16           exact wire-contract version the frontend was generated against
```

**Behavior:** Sent exactly once, during startup, after the frontend has set up its rendering surface. The BEAM waits for this event before sending render commands and admits the frontend only when `protocol_version` exactly equals the generated `Minga.Protocol.Opcodes.protocol_version()` value. Short ready packets and extended ready packets without the version tail are decoded only as `protocol_version 0` so the BEAM can send `protocol_error`; they never mark the frontend ready.

### `0x04` mouse_event

A legacy non-text mouse button, wheel, or motion event. Editor text click, drag, and hover use `editor_text_event`.

```
opcode:      u8  = 0x04
row:         i16           primary-grid row (signed; -1 = outside window)
col:         i16           primary-grid column (signed; -1 = outside window)
button:      u8            button identifier
modifiers:   u8            modifier flags (same as key_press)
event_type:  u8            type of mouse event
click_count: u8            1 = single, 2 = double, 3 = triple (clamped)
```

Total size: 9 bytes.

Unmodified motion with no button and both coordinates set to `-1` clears the Command-hover link without starting a new hover. macOS sends it when the pointer leaves the editor text.


**Button values:**

| Value | Button |
|-------|--------|
| `0x00` | Left |
| `0x01` | Middle |
| `0x02` | Right |
| `0x03` | None (motion without button) |
| `0x40` | Wheel up |
| `0x41` | Wheel down |
| `0x42` | Wheel right |
| `0x43` | Wheel left |

**Event type values:**

| Value | Type |
|-------|------|
| `0x00` | Press |
| `0x01` | Release |
| `0x02` | Motion (no button held) |
| `0x03` | Drag (button held during motion) |

### `0x1E` editor_text_event

A frontend-resolved position in an immutable displayed text row. All integers are big endian; size includes the opcode.

| Field | Type | Meaning |
|-------|------|---------|
| opcode | u8 | `0x1E` |
| window_id | u16 | Source editor window |
| presentation_id | u64 | ID received through `gui_text_presentation` |
| row_index | u32 | Absolute rank in that presentation's payload row store |
| row_id | u64 | Identity at the specified rank |
| utf16_offset | u32 | Boundary in the composed row text, including wrap indentation |
| button | u8 | Left, middle, right, or none, as above |
| modifiers | u8 | Modifier flags, as in `key_press` |
| event_type | u8 | Press, release, motion, or drag, as above |
| click_count | u8 | Native click count |
| scroll_x | i8 | Drag edge direction: -1, 0, or 1 |
| scroll_y | i8 | Drag edge direction: -1, 0, or 1 |
| anchor_row | u16 | Physical grid row for a motion popover, zero otherwise |
| anchor_col | u16 | Physical grid column for a motion popover, zero otherwise |
| terminal_caret_row | u16 | Displayed terminal caret row, or 65535 when absent or placed natively |

Total size: 39 bytes. The row index is not viewport-local. A wrapped windowed payload uses its retained payload rank; a resident document uses its store index, which counts hidden rows (version 66), so a frontend converts the visible rank it hit to a store index before it reports it. The renderer checks the row ID at that rank and resolves the offset through its retained source map. The anchor and displayed terminal caret position a popover only; they never select the document source. The editor checks the buffer version before acting. Stale or non-source-backed endpoints do not fall back to current screen geometry. Release always ends the gesture, including a release with zero presentation and row fields.

The frontend reports the exact composed boundary, including the exclusive row end for blank space after text. BEAM resolves current modal mouse gestures to characters: a nonempty row-end hit selects that row's final composed grapheme through the source map. This keeps soft-wrap clicks and inclusive drag selections on the displayed row; virtual text retains its source anchor. Exact insertion-boundary mapping remains a separate operation.

### `0x1F` text_presentation_state

Fixed 12 bytes: `opcode:u8, window_id:u16, presentation_id:u64, state:u8`. State 1 activates the presentation used for subsequent text input; state 0 discards a presentation that the frontend can no longer use. These messages are durable and ordered with pointer input. They are distinct from `frame_applied`, which acknowledges semantic publication before native drawing completes. A client must retain a presentation while its committed candidate, native drawing attempts, or visible input model can still use it.

### Frame recovery status (`0x08`, `0x0A`–`0x0C`)

`request_keyframe` has the 9-byte generation-aware shape documented under Frame Transactions. It is the manual/general retry control and causes the BEAM to advance generation.

`frame_applied` (0x0A), fixed 9 bytes: `generation:u32, frame_seq:u32`. Emit it only after the complete transaction has validated and its semantic state has been published atomically. Do not wait for Metal submission, terminal drawing, visibility, or vsync.

`frame_rejected` (0x0B), fixed 15 bytes: `generation:u32, frame_seq:u32, last_applied_frame_seq:u32, reason:u8, disposition:u8`. The retired 14-byte form without `disposition` is malformed.

`window_ref_miss` (0x0C), fixed 15 bytes: `generation:u32, frame_seq:u32, last_applied_frame_seq:u32, window_id:u16`. It is the targeted form for a missing retained row/window reference; sibling windows and chrome remain committed at `last_applied_frame_seq`.

Stable rejection reasons are: 1 truncation, 2 commit sequence mismatch, 3 non-increasing frame sequence, 4 base sequence mismatch, 5 missing theme, 6 incomplete theme, 7 missing window reference, 8 window epoch mismatch, 9 invalid retained rows, 10 missing font resource, 11 transcript desync, 12 decode failure, 13 out-of-transaction command, 14 invalid row splice, 15 resource policy, and 255 unknown.

Disposition values are generated from the shared schema: 1 retryable recovery, 2 targeted replacement, 3 adapted retry, and 4 terminal frontend failure. Ordinary lineage failures remain retryable. Missing retained references use `window_ref_miss` and stay scoped. Resource-policy rejection defaults terminal. An adapted retry is valid only when the producer has one-shot local evidence bound to the rejected generation and frame, a non-zero advertised dimension (`frame_bytes`, `frame_commands`, or `window_rows`), distinct rejected/adapted values, and a concrete adapted intent distinct from the rejected intent; the evidence is deliberately not sent because detailed resource usage belongs only in privacy-safe telemetry. Terminal failure preserves `last_applied_frame_seq`, cancels outstanding credit, and must not emit or request the unchanged frame again. Current macOS and TUI frontends enforce and advertise only the 64 MiB packet-byte ceiling; command-count and window-row dimensions remain zero (unadvertised) until their hard admission checks exist.

### Native application quit (`0x0D`, `0x0E`)

`application_quit_request` is `request_id:u32`. AppKit sends it once from `applicationShouldTerminate` and waits with `.terminateLater`. Repeating the same request ID reuses the pending attempt. A different ID cannot replace one in progress.

`application_quit_decision` is `request_id:u32, decision:u8`, where `0` is Save, `1` is Discard, and `2` is Cancel. The BEAM inventories every registered buffer, including inactive and untitled buffers, and the tasks Minga is working on. It owns saving, discard policy, wait-request cancellation, and orderly shutdown. Native quit does not use the `confirm_quit` option. When something is at stake, the BEAM answers Needs decision and asks in its own quit prompt, the same minibuffer prompt `SPC q q` shows (`s` save all and quit, `d` discard and quit, `esc` cancel). It holds the request until the prompt is answered and then answers Proceeding, Cancelled or Save failed. The frontend shows no decision UI of its own. On Needs decision it releases AppKit with a cancelled termination reply, because AppKit's `.terminateLater` loop keeps SwiftUI from drawing the prompt, and keeps waiting for the outcome; if the core then quits, the frontend quits the application itself. A repeated Quit while the prompt shows is cancelled at once. Because AppKit is released, a system logout or shutdown that reaches a Minga with something at stake is cancelled, as with any app that asks before quitting. A decision sent with `application_quit_decision` still resolves the pending attempt and closes the prompt.

Cancel and save failure return a matching `application_quit_response`, reject AppKit termination at most once (not again after Needs decision released it), and allow a later request. Proceeding is not approval. The native app waits for the matching core process to exit. If the core exits before the quit completes, whether before it answered or while its quit prompt shows, the app quits too: the unsaved text lived in the core, so nothing is left to protect. A stale response or a response from a replacement connection cannot resolve the current attempt.

### `0x09` scroll_batch and `0x12` horizontal_pan

Vertical scroll batches carry `window_id:u16, delta_rows:i16, direction:u8` after the opcode. Direction is `0` for down and `1` for up.

Horizontal pan carries `window_id:u16, delta_columns:i16, input_seq:u32` after the opcode. Positive deltas move right; negative deltas move left. The pane ID, delta, and sequence must be nonzero. The frontend sends this intent only for a pane that advertises horizontal panning. The BEAM commits the displacement without moving the caret and echoes the input sequence in that pane's next scroll presentation, even when the requested movement was clamped. It may combine multiple accepted intents in one frame. See the ScrollPresentation section of `gui_window_content` (0x80) in [GUI_PROTOCOL.md](GUI_PROTOCOL.md).

---

## Config Commands (BEAM → Frontend)

Config commands push editor configuration to the frontend. The TUI silently ignores these (terminal fonts are set by the terminal emulator, not the editor). The macOS GUI applies them immediately.

### `0x50` set_font

Set the font family, size, weight, and ligature preference. Sent once on ready and again when the user changes font config at runtime.

```
opcode:    u8  = 0x50
size:      u16           font size in points
weight:    u8            font weight (see table below)
ligatures: u8            1 = enable programming ligatures, 0 = disable
name_len:  u16           byte length of the font family name
name:      [name_len]u8  UTF-8 encoded font family name
```

Total size: 7 + name_len bytes.

**Weight values:**

| Value | Weight |
|-------|--------|
| 0 | thin |
| 1 | light |
| 2 | regular (default) |
| 3 | medium |
| 4 | semibold |
| 5 | bold |
| 6 | heavy |
| 7 | black |

**Font name resolution (macOS GUI):** The name is a user-friendly display name like "JetBrains Mono" or "Fira Code". The frontend resolves it to an installed font using NSFontManager. PostScript names ("JetBrainsMonoNF-Regular") also work. If the font isn't found, the frontend falls back to the system monospace font and logs a warning.

**Ligature behavior:** When ligatures are enabled and the font supports programming ligatures, the frontend shapes multi-character sequences (like `->`, `!=`, `=>`) using CoreText and renders them as single wide glyphs spanning the appropriate number of cells. When disabled, each character renders individually regardless of font support. Fonts without ligature tables (e.g., Menlo) are unaffected by this flag.

**Grid resize:** Changing the font size changes the cell dimensions, which changes how many cells fit in the window. The frontend sends a `0x02 resize` event back to the BEAM with the new grid dimensions after applying a font change.

---

## Highlight Commands (BEAM → Parser)

These commands control tree-sitter syntax highlighting. The BEAM sends them to the `minga-parser` process, not to a rendering frontend, and only `Minga.Parser.Manager` writes them (see Architecture Notes below). Every command about a buffer carries its `buffer_id`, and the parser keeps each buffer's text, trees and injection ranges apart from every other buffer's.

### `0x20` set_language

Set a buffer's tree-sitter grammar.

```
opcode:    u8  = 0x20
buffer_id: u32           the buffer
name_len:  u16           byte length of language name
name:      [name_len]u8  language name (e.g., "elixir", "json", "markdown")
```

Total size: 7 + name_len bytes.

**Behavior:** Set the grammar that later parses of this buffer use, and create the buffer's parser state if it has none. A different language drops the buffer's injected trees and injection ranges, and drops its tree when another grammar built it. A language the grammar registry does not know leaves the buffer as it was, without a log message. A buffer that never had a language answers its parses with an empty highlight.

### `0x21` parse_buffer

Parse a buffer's whole text and return its highlights, grouped by line (`highlight_line_spans`).

```
opcode:     u8  = 0x21
buffer_id:  u32           the buffer
version:    u32           the Manager's parse version for this buffer
source_len: u32           byte length of source text
source:     [source_len]u8  UTF-8 encoded buffer content
```

Total size: 13 + source_len bytes.

**Behavior:** Replace the buffer's stored text, drop its injected trees, and parse the text from nothing with the buffer's grammar. Run the full highlight query, and the injection query when the language has one, on the new tree. Then send, in this order:

1. `highlight_names`, the capture names that the result's records index.
2. `highlight_line_spans`, the result, with the request's version.
3. `conceal_spans`, when the result has at least one conceal span.
4. `injection_ranges`, when the result has embedded regions. When the buffer's last ranges were not empty and this result has none, the parser sends it once with no ranges.
5. `fold_ranges`, when the language has a fold query.
6. `parse_complete`, the last message of the parse.

A parse that produces no highlight (no language, no highlight query, or a failed parse or highlight query) sends `highlight_line_spans` with every line empty and no `highlight_names`. The other messages follow as above, except that fold ranges need a tree: a buffer with no language, or a parse that failed, sends none. A parse that its time budget stopped ends with `budget_exceeded` instead; see that section.

**Staleness.** `Minga.Parser.Manager` drops a `highlight_line_spans`, `conceal_spans` or `fold_ranges` for a version that is neither in flight nor the last one completed. `highlight_names` and `injection_ranges` carry no version, so the Manager gives them the version of the parse in flight, or of the last one completed. Every other event of a buffer's parse goes to the buffer process, which accepts it only for its current registration generation, a parse version no older than the last one it accepted, and a buffer change sequence no older than the one its records were parsed from. See [Following edits before the result arrives](ARCHITECTURE.md#highlighting-and-edits).

### `0x22` set_highlight_query

Override the built-in highlight query with custom `.scm` source.

```
opcode:    u8  = 0x22
buffer_id: u32           the buffer whose language the query is for
query_len: u32           byte length of query source
query:     [query_len]u8 tree-sitter query source (.scm format)
```

Total size: 9 + query_len bytes.

**Behavior:** Compile the query for the language of buffer `buffer_id` and use it for that language's highlighting. When the parser has no state for that buffer, the query is for the language it used last. If compilation fails, the parser logs a warning and keeps the previous query, or none. The parser keeps one compiled highlight query per language for its lifetime: when it already holds one for the language, it keeps that query and does not compile the new source. `set_language` compiles a built-in grammar's embedded query the first time it selects that language. The Manager sends this command for user queries from `~/.config/minga/queries/{lang}/highlights.scm`.

### `0x23` load_grammar

Dynamically load a grammar from a shared library.

```
opcode:   u8  = 0x23
name_len: u16           byte length of grammar name
name:     [name_len]u8  grammar name
path_len: u16           byte length of library path
path:     [path_len]u8  filesystem path to .so/.dylib
```

Total size: 5 + name_len + path_len bytes.

**Behavior:** Load the shared library at `path` and look up the symbol `tree_sitter_{name}`. Register the language in the grammar registry. Respond with `grammar_loaded` (opcode `0x32`) indicating success or failure.

### `0x24` set_injection_query

Override the built-in injection query for language embedding (e.g., Markdown fenced code blocks).

```
opcode:    u8  = 0x24
buffer_id: u32           the buffer whose language the query is for
query_len: u32           byte length of query source
query:     [query_len]u8 tree-sitter query source (.scm format)
```

Total size: 9 + query_len bytes.

**Behavior:** Same as `set_highlight_query` but for the injection query, with the same per-language cache. The injection query identifies embedded language regions (e.g., code blocks in Markdown) and their language names.

`set_fold_query` (`0x28`), `set_indent_query` (`0x29`), `set_textobject_query` (`0x2B`) and `set_tags_query` (`0x40`) have the same layout. The fold, indent and text object queries use the same per-language cache as the highlight query. `set_tags_query` always compiles its source and replaces the language's tags query.

### `0x25` query_language_at

Ask which language is active at a byte offset of a buffer.

```
opcode:      u8  = 0x25
buffer_id:   u32           the buffer
request_id:  u32           caller-provided correlation ID
byte_offset: u32           byte offset into the buffer's text
```

Total size: 13 bytes.

**Behavior:** Check the injection ranges from the most recent highlight of this buffer. Another buffer's regions never apply. If the byte offset falls within an injection region, return that region's language name. Otherwise, return the buffer's own language name. Respond with `language_at_response` (opcode `0x33`). A buffer the parser has no state for, or one with no language, gets an empty name.

**The Manager's barrier.** Today the only sender is `Minga.Parser.Manager`, and it uses the command as a barrier, not as a question. It writes every unit of work (a parse, a request, a snippet highlight, setup, a close) as its own frame, then a frame with one `query_language_at` for buffer `0xFFFFFFFF`, a buffer it never registers. The parser handles commands in the order it reads them and always answers this one, with an empty name, so the answer proves that every command written before it is finished (`Minga.Parser.InFlight`). Editor features that need the language at a position, such as comment toggling, ask the buffer process, which keeps its last `injection_ranges` and maps the position back through its edits since (`Minga.Buffer.language_at_line/2`), instead of asking the parser.

### `0x46` prepare_language

```
opcode:       u8  = 0x46
name_len:     u16
name:         [name_len]u8
```

**Why:** a parser program compiles a language's queries the first time a buffer of it reaches that program, which costs tens of milliseconds for a large grammar (65 ms for Elixir) in front of that buffer's first colors. Buffers are spread over the programs of the pool by their pid, so the next buffer of a language often reaches a program that has not compiled it yet.

**Behavior:** the parser compiles the language's highlight, injection and fold queries into its caches without taking the language: the current language, its queries and its tree stay as they are. A language the parser does not have, or one already compiled, does nothing. There is no answer. `Minga.Parser.Manager` sends it to every worker when a buffer registers; a worker sends it at most once per language and parser program, and not for a language one of its own buffers registered with.

### `0x44` set_budget

A file whose text makes tree-sitter slow should cost that file its highlighting, not hold the parser for every other buffer. This command gives the work after it a wall-clock deadline ([#4476](https://github.com/getminga/minga/issues/4476)).

```
opcode:       u8  = 0x44
milliseconds: u32          the budget; 0 means no limit
```

Total size: 5 bytes.

**Behavior:** The deadline starts when the parser reads the command and covers every command after it in the same frame. Each frame starts with no deadline, so a budget never reaches later work, and a frame without `set_budget` runs without a limit. `Minga.Parser.Manager` writes it right before the command it covers: the `parse_buffer` or `edit_buffer` of a buffer's parse (after any language and query setup in the same frame), the request command of a request, and the `parse_buffer` of a snippet highlight. The parser checks the deadline from tree-sitter's progress callbacks, every 100 parse actions and every 100 steps of a query cursor, and every 16th injected layer. The parses and queries it covers are the outer parse, each injected layer's parse, the highlight, injection, injected highlight and fold queries, and the indent, text object, text object target and document symbols requests. `request_match_item` and `request_structural_nav` walk the tree without a query and are not checked. No callback runs inside an external scanner, the lexing of one token, a grammar initializer, `set_language` or query compilation; the BEAM's stall timer covers those. When the deadline passes, the parser stops the work and sends `budget_exceeded` (`0x45`) in place of `parse_complete` or the request's answer; that section says which results of a stopped parse may precede it.

---

## Highlight Responses (Parser → BEAM)

The parser sends these on its stdout. `Minga.Parser.Manager` decodes them, attributes each to the buffer registration and parse version it belongs to, and forwards the ones the editor needs.

### `0x41` highlight_line_spans

A highlight result: the spans of one parse, grouped by the line they touch and clipped to that line ([#4475](https://github.com/getminga/minga/issues/4475)). It is the only highlight message of a parse. An absolute byte offset changes for every span below an edit, so two results of a large file would differ almost everywhere. Columns relative to a line do not: a line whose highlights did not change has the same bytes in both results, wherever it moved, so the editor finds the changed lines by comparing each line's bytes, and paints a line from its own records without reading the lines before it.

```
opcode:     u8  = 0x41
buffer_id:  u32          the buffer that was parsed
version:    u32          version from the parse request
line_count: u32          number of lines of the parsed text
lines:      [line_count] each line in order: count:u32, then count records
```

Each record:
```
start_col:     u32   byte column where the span starts on this line, 0 if it started on an earlier line
end_col:       u32   byte column where the span ends on this line, 0xFFFFFFFF if it continues past the line
width:         u32   the whole span's byte width (end_byte - start_byte), the same on every line
capture_id:    u16   index into the capture names list (highlight_names)
pattern_index: u16   index of the query pattern that matched (higher is more specific)
layer:         u16   0 for the outer language, else the depth of the injected language (1 for a region of the outer language, 2 for a region inside that, up to 8)
flags:         u8    bit 0: continued_above, the span started on an earlier line
                     bit 1: continues_below, the span continues on the next line
```

Total size: 13 + line_count × 4 + records × 19 bytes, where records is the sum of every line's count.

**Lines.** The parsed text is split at `\n` only, the way `Minga.Buffer.Document` counts lines: `line_count` is the number of `\n` bytes plus one. An empty text has one line, and a text ending in `\n` has an empty last line. A line runs from its start up to and including its `\n`. The `\r` of a `\r\n` ending is an ordinary byte of its line. Every line is present, including lines no span touches, which have `count = 0`. A parse that highlights nothing sends every line with `count = 0`.

**Which lines carry a span.** A span has a record on the line where it starts and on every later line that starts before the span's end. So:

- On its first line, `start_col` is the span's start column. On later lines `start_col` is 0 and `continued_above` is set.
- On its last line, `end_col` is the span's end column. On every other line it is `0xFFFFFFFF` and `continues_below` is set.
- A span that ends exactly at the start of a line has no record on that line. Its record on the line before ends at that line's full length, `\n` included, so `line start + end_col` is the span's end byte.
- A zero-width span has one record, on its start line, with `start_col == end_col`.

**Order.** The parser sorts a result's spans by `(start_byte ASC, layer DESC, pattern_index DESC, end_byte ASC)`. Spans equal in all four keep the order in which the query cursor yields them within their match: parent node before child, and a node's names in the order the pattern lists them, so one node captured as `(comment) @comment @spell` lists `comment` first in every result. Within a line, records keep that order. So the records of spans that started on earlier lines come first, then the spans that start on this line, and the k-th record continued from above on a line belongs to the same span as the k-th record that continues below on the line before.

**Precedence.** Where spans overlap, the editor paints the one with the higher layer (an injected language over the language it is embedded in, at every depth), then the narrower span (`width`), then the higher `pattern_index`, and among equals the span that comes first.

**Expanding back to spans.** Each span has exactly one record with `continued_above` clear. Reading those line by line, each gives `start_byte = line start + start_col` and `end_byte = start_byte + width`, and the list they make is the parser's spans, in order. `Minga.Language.Highlight.LineSpans.expand/2` does this for tests. The parser's tests compare every frame with the highlighter's spans in memory for every vendored grammar, after a cold parse and after generated edits.

**Decoding.** `Minga.Parser.Protocol` checks the framing (`line_count`, every `count`, and an exact total length; a truncated frame or trailing bytes is malformed) and returns `{:highlight_line_spans, buffer_id, version, lines}`, where `lines` is a tuple with one binary per line holding that line's records. It does not decode records. `Minga.Language.Highlight.LineSpans` owns the record format. Snippet highlights (`highlight_source`) end with this message too: the BEAM replies to the caller with the snippet's capture names and its lines, then closes the temporary buffer, and drops anything that arrives for it later by buffer id. A result with every line empty clears a buffer's highlights.

### `0x31` highlight_names

Capture name list for interpreting span capture IDs.

```
opcode:    u8  = 0x31
buffer_id: u32           the buffer that was parsed
count:     u16           number of names
names:     [variable]    array of length-prefixed strings
```

Each name:
```
name_len: u16           byte length of name
name:     [name_len]u8  capture name (e.g., "keyword", "string", "comment")
```

Total size: 7 bytes plus the names.

**Behavior:** Sent right before every `highlight_line_spans` that carries a highlight result, whether or not the names changed. The list holds the outer language's capture names, then the new names of each injected language in the order the result met them, so a result that brings a new injected language has a longer list. An empty highlight (see `parse_buffer`) sends no names. The BEAM maps capture names to theme colors. The `capture_id` in each record is an index into this list.

### `0x32` grammar_loaded

Response to `load_grammar`.

```
opcode:   u8  = 0x32
success:  u8            1 = success, 0 = failure
name_len: u16           byte length of grammar name
name:     [name_len]u8  grammar name
```

Total size: 4 + name_len bytes.

### `0x33` language_at_response

Response to `query_language_at`.

```
opcode:     u8  = 0x33
request_id: u32           correlation ID from the request
name_len:   u16           byte length of language name (0 if no language set)
name:       [name_len]u8  language name
```

Total size: 7 + name_len bytes.

### `0x34` injection_ranges

Language injection regions found during parsing.

```
opcode:    u8  = 0x34
buffer_id: u32           the buffer that was parsed
count:     u32           number of ranges
ranges:    [variable]    array of injection ranges
```

Each range:
```
start_byte: u32           start byte offset
end_byte:   u32           end byte offset (exclusive)
name_len:   u16           byte length of language name
name:       [name_len]u8  language name for this region
```

Total size: 9 bytes plus the ranges.

The count is a u32 because nested regions are all reported: a Markdown file of 3,300 paragraphs with 20 inline HTML tags each reports one range per paragraph and one per tag, 69,300 in all, more than a u16 counts. The parser never wraps a count or a length into a field too small for it: a response whose value would not fit is not sent in that form, and the handler sends a smaller correct answer instead (an empty `injection_ranges`, or an empty highlight). The BEAM rejects a frame whose ranges do not match its count as malformed.

**Behavior:** Sent after `highlight_line_spans` and any `conceal_spans` when the parse found embedded language regions (e.g., JSON inside a Markdown fenced code block). The BEAM can use these ranges for injection-aware features like line comment toggling. Regions nest (Markdown in an Elixir doc string, Elixir in that Markdown's fenced block), and the ranges come innermost first: every region before the regions it is embedded in, so the first range that holds a position names the innermost language there. A range is a region's extent; a region can leave bytes inside it out, such as a doc string's heredoc indentation. The ranges describe only the buffer that was parsed. When a buffer's regions disappear (an edit, a language change, or a parse that produced no highlight), the parser sends `count = 0` once, so the BEAM replaces its copy for that buffer.

### `0x36` fold_ranges

The ranges of lines a buffer can fold, from the language's fold query (`folds.scm`).

```
opcode:    u8  = 0x36
buffer_id: u32           the buffer that was parsed
version:   u32           version from the parse request
count:     u32           number of ranges
ranges:    [count]       start_line:u32, end_line:u32 for each range
```

Total size: 13 + count × 8 bytes.

**Behavior:** The parser runs the fold query after it has written the highlight result, so folds never delay highlights, and sends this message before `parse_complete`. Each range covers a captured node that spans at least two lines: `start_line` and `end_line` are the node's first and last line, 0-indexed and inclusive. A language without a fold query sends no fold ranges. Because the ranges are line numbers in the text the parse read, the buffer process takes them only from the parse whose records it holds, and publishes them with the parse's completion; the editor carries them through the edits since to the text it has, and every window that shows the buffer folds by them. A parse its budget stopped in the fold query sends no fold ranges.

### `0x3A` conceal_spans

The parts of a buffer that the highlight query hides or replaces, such as the markup around a Markdown link.

```
opcode:    u8  = 0x3A
buffer_id: u32           the buffer that was parsed
version:   u32           version from the parse request
count:     u32           number of spans
spans:     [count]       one conceal span each
```

Each span:
```
start_byte:      u32              start byte offset in the parsed text
end_byte:        u32              end byte offset (exclusive)
replacement_len: u16              byte length of the replacement text
replacement:     [replacement_len]u8  text shown in place of the range; empty hides it
```

Total size: 13 bytes plus 10 + replacement_len for each span.

**Behavior:** A conceal span comes from a `@conceal` capture of the outer language's highlight query whose pattern sets `#set! conceal "X"`; that capture makes no highlight span. The parser sends this message after `highlight_line_spans`, and only when the result has at least one conceal span. The buffer process replaces its tree-sitter conceals with the new ones, carried through the edits made since the parse read the text (see [Injected regions, conceals and fold ranges come from the buffer](ARCHITECTURE.md#highlighting-and-edits)). A result with no conceal spans sends nothing, so the buffer takes a `parse_complete` without them as a parse with no conceals and removes the earlier ones.

### `0x42` request_textobject_target

Ask for the start of the next or previous text object of one kind, such as the next function. The structural motions (`]f`, `[f`, `]t`, `[t`, `]a`, `[a`) send it when a key is pressed. Until [#4477](https://github.com/getminga/minga/issues/4477) the parser computed every target of every kind after each edit and pushed them all, which was about 35 of the 85 ms of an edit's parser work on a 7,000-line Elixir file, for results that were rarely read.

```
opcode:     u8  = 0x42
buffer_id:  u32           parser buffer id
request_id: u32           caller-chosen correlation id
row:        u32           0-indexed line number of the position
col:        u32           0-indexed byte column of the position
kind:       u8            text object kind (see table below)
direction:  u8            0 = next (after the position), 1 = previous (before it)
count:      u16           which target in that direction: 1 is the nearest
```

Total size: 21 bytes.

**Kind values:**

| Value | Kind |
|-------|------|
| `0x00` | function |
| `0x01` | class |
| `0x02` | parameter |
| `0x03` | block |
| `0x04` | comment |
| `0x05` | test |

**Behavior:** The targets of a kind are the start positions of its `.around` captures in `textobjects.scm` (for example `@function.around`) whose query predicates pass, with duplicates removed. The parser runs the query only over the part of the tree in the requested direction and answers from the buffer's current tree with the `count`-th target that starts strictly after (next) or strictly before (previous) the position, or the farthest one when fewer exist. It answers `found = 0` when no target lies in that direction, when `count` is 0, for an unknown kind, for an unknown buffer or a buffer with no tree, and for a language without a text-object query. A direction byte other than 0 or 1 is a malformed command.

The BEAM sends the request through `Minga.Parser.Manager`, which holds it until the parser has every buffer change made before the request. The parser handles commands in order, so the answer reflects an edit typed just before the motion.

### `0x39` textobject_target_result

Response to `request_textobject_target`.

```
opcode:     u8  = 0x39
request_id: u32           correlation ID from the request
found:      u8            1 if a target was found, 0 otherwise
row:        u32           present only when found = 1
col:        u32           present only when found = 1
```

Total size: 6 bytes when not found, 14 bytes when found.

### `0x43` request_document_symbols

Ask for a buffer's document symbols. The symbol picker (`SPC s i`) sends it when it opens. Until [#4477](https://github.com/getminga/minga/issues/4477) the parser pushed the symbols after every edit.

```
opcode:     u8  = 0x43
buffer_id:  u32           parser buffer id
request_id: u32           caller-chosen correlation id
```

Total size: 9 bytes.

**Behavior:** The parser runs the language's `tags.scm` query on the buffer's current tree and answers with every `@definition.*` capture whose predicates pass, named by the `@name` capture of the same match and sorted by position. An unknown buffer, a buffer with no tree, or a language without a tags query gets an empty list. The request is held for earlier buffer changes in the same way as `request_textobject_target`.

### `0x3E` document_symbols_result

Response to `request_document_symbols`.

```
opcode:     u8  = 0x3E
request_id: u32           correlation ID from the request
count:      u32           number of symbols
symbols:    [variable]    array of symbols
```

Each symbol:
```
kind:       u8            0=function, 1=module, 2=method, 3=interface, 4=test
name_len:   u16           byte length of the name
name:       [name_len]u8  the symbol's name
start_row:  u32           0-indexed start line of the definition
start_col:  u32           0-indexed start byte column
end_row:    u32           0-indexed end line
end_col:    u32           0-indexed end byte column
```

Total size: 9 bytes plus the symbols.

### `0x2F` request_structural_nav

Request Helix-style structural AST navigation from the parser. The parser starts from the deepest named tree-sitter node at the cursor and returns the requested named relative.

```
opcode:     u8  = 0x2F
buffer_id:  u32           parser buffer id
request_id: u32           caller-chosen correlation id
row:        u32           0-indexed line number
col:        u32           0-indexed byte column
action:     u8            0=parent, 1=first child, 2=next sibling, 3=previous sibling,
                          16+n=the n-th named ancestor (16 is the node itself)
```

Total size: 18 bytes.

**Behavior:** Anonymous and punctuation nodes are skipped by starting with `ts_node_named_descendant_for_point_range` and moving through named parents, children, or siblings. If the parser has no buffer, no grammar, or no target node, it responds with `node_info` and `found = 0`. Actions 16 to 255 return the deepest named node itself (16) or its n-th meaningful named parent (16 + n), stopping below the root; smart selection (`SPC c v` / `SPC c V`) walks them outward when no language server serves the buffer. Action bytes 4 to 15 are malformed protocol commands.

### `0x3C` match_item_result

Response to `request_match_item`. The parser returns one cursor position for the matching structural item, or `found = 0` when the cursor is not on a matchable item or the buffer has no grammar.

```
opcode:     u8  = 0x3C
request_id: u32           correlation ID from the request
found:      u8            1 if a match was found, 0 otherwise
row:        u32           present only when found = 1
col:        u32           present only when found = 1
```

Total size: 6 bytes when not found, 14 bytes when found.

**Behavior:** Used by `%` in normal, visual, and operator-pending modes. The Zig parser walks the tree-sitter AST to match structural brackets, block keywords such as `def`/`end`, string delimiters, and HTML/XML tags without falling back to text scanning.

### `0x3D` node_info

Response to `request_structural_nav`. The parser returns the target node range and tree-sitter node type, or `found = 0` when no target exists.

```
opcode:     u8  = 0x3D
request_id: u32           correlation ID from the request
found:      u8            1 if a node was found, 0 otherwise
start_row:  u32           present only when found = 1
start_col:  u32           present only when found = 1
end_row:    u32           present only when found = 1
end_col:    u32           present only when found = 1
type_len:   u16           present only when found = 1, capped at 255 bytes by the Zig encoder
type:       [type_len]u8  UTF-8 tree-sitter node type name
```

Total size: 6 bytes when not found, 24 + type_len bytes when found.

**Behavior:** The BEAM moves the cursor to `(start_row, start_col)` and can display `type` to help users learn the file's AST structure. The Zig encoder uses a fixed 280-byte stack buffer and truncates type names to 255 bytes. Current tree-sitter node type names are far shorter than this cap, but frontend and parser implementations should treat the cap as part of the wire contract.

### `0x3B` request_reparse

Sent by the parser when it receives an `edit_buffer` command with stale edit deltas (byte offsets that don't match the parser's stored source for that buffer). This typically happens after system sleep/wake, when the BEAM's view of the buffer has drifted from the parser's. The parser discards the buffer's tree and source and asks the BEAM to resend the full content via `parse_buffer`.

```
opcode:     u8  = 0x3B
buffer_id:  u32          the buffer that needs a full reparse
```

Total size: 5 bytes.

**Behavior:** The BEAM receives this event, looks up the buffer PID for the given `buffer_id`, and sends a full `set_language` + `parse_buffer` sequence for that buffer. This is the same path used when setting up a buffer for the first time, so custom user queries are replayed correctly.

### `0x3F` parse_complete

The last message of every parse that sent `highlight_line_spans`, from `parse_buffer` and from `edit_buffer`, including a parse that failed and sent every line empty.

```
opcode:     u8  = 0x3F
buffer_id:  u32          the buffer that was parsed
version:    u32          version from the parse request
```

Total size: 9 bytes.

**Behavior:** A parse sends `highlight_names` and `highlight_line_spans` first, so highlights reach the screen as early as possible. Its conceal spans and injection ranges follow; the fold query runs only after they are written, and its fold ranges follow them. `parse_complete` comes last. Text object targets and document symbols are not part of a parse: the BEAM asks for them with `request_textobject_target` and `request_document_symbols`. The BEAM admits the buffer's next parse only after `parse_complete`, and the buffer process records the parse as complete, so it knows no more results of that version are on their way. Before this message existed, the highlights ended a parse and the fold ranges that followed could miss the frame the highlights scheduled ([#4314](https://github.com/getminga/minga/issues/4314)). A parse stopped by its time budget ends with `budget_exceeded` instead of `parse_complete`.

### `0x45` budget_exceeded

The parser stopped a parse or a request because it ran past the budget `set_budget` gave it ([#4476](https://github.com/getminga/minga/issues/4476)). It replaces `parse_complete` for a parse and the answer for a request.

```
opcode:     u8  = 0x45
subject:    u8           0 = parse, 1 = request
buffer_id:  u32          the buffer of the parse or request
id:         u32          the parse's version, or the request's request_id
```

Total size: 10 bytes.

**What may precede it.** A parse stopped before its highlight result was complete (in the parse itself, an injected layer, or a highlight or injection query) sends `budget_exceeded` and nothing else. A parse stopped after its highlights were written, in the fold query, has already sent `highlight_names`, `highlight_line_spans`, its conceal spans and its injection ranges; it sends no fold ranges and no `parse_complete`, only `budget_exceeded`. Highlights are never held back for the fold query, because time to highlights is what the editor waits on. A stopped request sends no answer, only `budget_exceeded`.

**Behavior:** After a stopped parse the parser holds no tree, injected trees or injection ranges for the buffer. Its source keeps the text of the stopped command, which for `edit_buffer` is the patched text, so the BEAM must send `parse_buffer` before any `edit_buffer` for that buffer. Every other buffer's state is untouched, and the parser answers the next command as usual. A stopped request leaves the buffer's tree as it was. `Minga.Parser.Manager` turns syntax off for a buffer whose parse was stopped, so it is not parsed again until it is registered again or `:parser-restart` runs, and tells the buffer its syntax is off for the registration's generation, which reaches it after any highlight events of the stopped parse and clears them. It answers a stopped request `nil` and remembers nothing, so the next request is sent as usual; see "When the parser fails" in [ARCHITECTURE.md](ARCHITECTURE.md#when-the-parser-fails).

---

## Log Messages (Frontend → BEAM)

### `0x60` log_message

A log message from the frontend process.

```
opcode:  u8  = 0x60
level:   u8            log level
msg_len: u16           byte length of message
msg:     [msg_len]u8   UTF-8 encoded log text
```

Total size: 4 + msg_len bytes.

**Log level values:**

| Value | Level |
|-------|-------|
| `0x00` | Error |
| `0x01` | Warning |
| `0x02` | Info |
| `0x03` | Debug |

**Behavior:** The BEAM routes these to the `*Messages*` buffer, prefixed with the log level (e.g., `[ZIG/WARN] message text`). Frontends should use this for diagnostic messages that help the user understand what the rendering layer is doing.

---

## Error Handling

**Unknown opcodes:** The receiver should log a warning and skip the command. For batched messages, use `commandSize()` to advance past the unknown command.

**Malformed payloads:** If a payload is too short for its opcode's expected format, the receiver should log a warning and discard the message.

**Stale highlight results:** The buffer process checks a parser event's registration generation, the buffer change sequence the parse read and its parse version, so a result for text the buffer has left never replaces current highlights. See `parse_buffer` and [Following edits before the result arrives](ARCHITECTURE.md#highlighting-and-edits).

**Protocol version mismatches:** If a frontend's handshake `protocol_version` does not match the BEAM's compiled-in version, the BEAM does not mark the frontend ready and sends a single `protocol_error` (0x18) instead of streaming render frames. See "Protocol Version Negotiation".

**Frontend crash:** The BEAM's supervisor detects the Port exit and can restart the frontend. Buffer state, undo history, and cursor positions are preserved in the BEAM. The restarted frontend receives a full re-render on its first frame.

---

## Protocol Version Negotiation

The schema (`docs/protocol_schema.toml`) carries a `protocol_version` integer. `mix protocol.gen` emits it as a constant on every side: `Minga.Protocol.Opcodes.protocol_version()` (Elixir), `generated.ProtocolVersion` (Go), `PROTOCOL_VERSION` (Swift), `PROTOCOL_VERSION` (Zig parser). Bump it whenever the wire contract changes incompatibly.

Version 74 takes diagnostics out of the gutter: `gui_gutter` sign types 4 to 7 and 10 are retired, and sections 0x0A and 0x0B carry the document's diagnostic overview for the native scrollbar (see [gui_gutter](GUI_PROTOCOL.md#0x7b-gui_gutter-sectioned-format)). Version 66 keeps the rows a closed fold hides in an unwrapped resident store: every line keeps its row, a fold header counts one line, and section 0x0D on `gui_window_content`, A1 and A2 names the hidden rows (see [Resident source lines](GUI_PROTOCOL.md#resident-source-lines)). Version 59 requires the shared You shade and kept Minga ink slots in `gui_theme`. Version 58 adds independent authored-region revisions to `gui_gutter`.

Version 40 binds Git Status actions to the offered panel and file actions to the offered row. It also adds terminal Git Status presentation fields. Version 39 adds `renderer_shutdown`. Version 38 adds native agent desktop alerts. Version 37 adds horizontal directions to `scroll_batch`. Version 36 binds absolute visual scroll targets to the displayed text presentation. Version 35 adds grouped soft-wrapped resident rows and a u32 pane geometry continuation offset. Version 34 adds approval-wait presentation and distinct tool denial, cancellation, and expiry outcomes. Version 33 adds request-bound approval actions and the session/request fields in approval transcript rows. Version 32 moves Agent Help from Chat into independent opcode 0xAB and adds Review status section 0x10 with source-bound activations. Version 31 added source-presentation-targeted prompt fit and wrapped visual-row scroll; version 30 extended committed focus ownership to focused hover and the empty launchpad. The schema's version comments record earlier changes. A frontend built against an older protocol receives the `protocol_error` blocking surface instead of a desynced stream.

**Handshake.** A frontend appends its compiled-in `protocol_version` as a u16 tail on the extended `ready` event (after `caps_data`). A frontend that omits the tail (short ready, or extended ready without the tail) is treated as protocol_version 0 and rejected.

**Enforcement.** The BEAM compares the handshake version against its own `Opcodes.protocol_version()` in `MingaEditor.Frontend.Manager`. On an exact match it marks the frontend ready and streams normally. On any mismatch (including 0, a frontend built before this mechanism) it does **not** mark the frontend ready and sends one `protocol_error` (0x18) carrying a human-readable reason, then drives nothing further. This converts a silent desync (a stale frontend decoding opcodes that moved or vanished) into an explicit, debuggable error.

**`0x18` protocol_error.**
```
opcode:  u8  = 0x18
msg_len: u16            UTF-8 byte length of the message
message: [msg_len]u8    human-readable reason
```
A frontend that receives `protocol_error` should display the message as a blocking error (not attempt to decode subsequent frames) and the operator should rebuild the frontend with `mix protocol.gen` so its constants match the editor.

---

## Architecture Notes

### Current design

Tree-sitter parsing runs in a dedicated `minga-parser` Zig process, separate from the rendering frontend. The rendering frontend handles the surviving render-transport and lifecycle commands (`begin_frame`, `commit_frame`, `set_cursor_shape`, `set_title`, `set_window_bg`, `protocol_error`, `renderer_shutdown`, `application_quit_response`, `gui_request`) plus GUI chrome (`0x70+`). The parser process handles highlight commands (`0x20`-`0x2F`, `0x40` and `0x42`-`0x44`) and sends highlight responses (`0x31`-`0x3F`, `0x41` and `0x45`). Both use the same `{:packet, 4}` framing on their respective stdin/stdout pipes. The BEAM manages both Port processes, routing commands to the appropriate one. Zig is parser infrastructure only; the legacy Zig terminal renderer was removed in #2223.

This separation means rendering frontends (Swift/Metal, GTK4, Go/Bubble Tea) only need to implement render commands. Tree-sitter parsing is handled by the shared parser process regardless of which frontend is active.

---

## Capability Negotiation

The `ready` event supports an extended format with capability fields. This lets the BEAM adapt rendering strategy based on what the frontend supports.

### Extended Ready Format

```
0x03 ready (extended):
  width:          u16
  height:         u16
  caps_version:   u8    (currently 2)
  caps_len:       u8    (length of remaining fields)
  frontend_type:  u8    (0=tui, 1=native_gui, 2=web)
  color_depth:    u8    (0=mono, 1=256color, 2=rgb)
  unicode_width:  u8    (0=wcwidth, 1=unicode_15)
  image_support:  u8    (0=none, 1=kitty, 2=sixel, 3=native)
  float_support:  u8    (0=emulated, 1=native)
  text_rendering: u8    (0=monospace, 1=proportional)
  semantic_ui:    u8    (0=disabled, 1=enabled)
  resource_policy_version: u8
  max_frame_bytes:        u32
  max_frame_commands:     u32
  max_window_rows:        u32
```

Capability format 2 carries 20 capability bytes and the complete ready event is 29 bytes including the protocol-version tail. Format 1's original fields remain in the same positions.

Short 5-byte `ready` packets are unversioned and rejected during Manager admission; they are not a capability fallback path.

### `0x05` capabilities_updated

Sent after the initial `ready` event when the frontend detects additional capabilities asynchronously (e.g., a TUI terminal responds to capability queries like DA1 after startup).

```
opcode:         u8  = 0x05
caps_version:   u8    (currently 2)
caps_len:       u8    (length of remaining fields)
frontend_type:  u8
color_depth:    u8
unicode_width:  u8
image_support:  u8
float_support:  u8
text_rendering: u8
semantic_ui:    u8
resource_policy_version: u8
max_frame_bytes:        u32
max_frame_commands:     u32
max_window_rows:        u32
```

Capability format 2 has 20 payload bytes (23 bytes including opcode/version/length).

**Behavior:** The BEAM updates its stored capabilities for this frontend. No re-render is triggered; the updated caps take effect on the next frame.


### `0x13` frontend_foreground

Whether the frontend is in the foreground. The slot was `batch_end` until protocol_version 3 and was free for reuse after that version.

```
opcode:      u8  = 0x13
foreground:  u8    (1 = in the foreground, 0 = in the background)
```

The terminal frontend turns on focus reporting (mode 1004) and sends the event when the terminal reports that its window got or lost the focus. macOS sends it once after `ready` and whenever the app becomes active or resigns. This is not keyboard focus inside the editor, which is `gui_focus_owner`.

The BEAM keeps `:foreground`, `:background` or `:unknown` (`MingaEditor.State.Frontend.foreground/1`). It is `:unknown` until a frontend reports and again after every `ready`, and a terminal without focus reporting never reports. A reader matches all three values. For anything that would interrupt the user, `:unknown` counts as the foreground: a notification that is not sent is the safe side. The "needs you" alert (`0x61`) follows this rule. The Editor broadcasts `:frontend_foreground_changed` (`Minga.Events.FrontendForegroundChangedEvent`) on every change, so code below the editor layer subscribes instead of asking the Editor.

### `0x5E` input_barrier

Asks the BEAM to say when it has handled everything the frontend sent before. A frontend that drives itself, such as the macOS debug driver (`scripts/minga-drive`, #4656), sends it after a batch of input and waits for the frame it asks for.

```
opcode:     u8  = 0x5E
input_seq:  u32   (nonzero input correlation sequence, from the same counter as key_press)
```

Frontend events reach the Editor in the order the frontend wrote them, so the Editor handles the barrier after every earlier event. It correlates `input_seq` as a key press does and renders, so the next `commit_frame` echoes `input_seq`, even when nothing changed on screen. A frame that echoes the sequence is the first frame that reflects all of the earlier input. The barrier changes no editor state.

Holding input behind this barrier is not enough to keep keys that wait for the parser in order once those waits stop blocking the Editor, because macro replay and dot-repeat run inside the Editor and never pass through the frontend. The TLA+ model in `specs/parser-key-order/` shows the trace (#4723, for #4497).

### `0x62` terminal_report

The terminal frontend's report of its host terminal's features. A frontend without a host terminal never sends it.

```
opcode:    u8  = 0x62
body_len:  u16
count:     u8
count x:
  feature: u8    (terminal_feature: 1 true_color, 2 styled_underlines, 3 underline_color, 4 hyperlinks,
                  5 kitty_keyboard, 6 desktop_notifications, 7 tab_title, 8 tab_progress, 9 kitty_graphics,
                  10 synchronized_output, 11 focus_reporting, 12 clipboard_osc52)
  status:  u8    (terminal_feature_status: 0 unknown, 1 pending, 2 detected, 3 missing, 4 fallback)
  source:  u8    (terminal_feature_source: 0 unsettled, 1 answered, 2 known_terminal, 3 timeout, 4 user)
```

`source` says how the frontend settled the status, so `:checkhealth terminal` can say why: the terminal answered a query or showed the feature by using it (`answered`), the terminal is in the frontend's table of known terminals (`known_terminal`), the terminal did not answer in time (`timeout`), or the user forced the feature with the `:terminal_features` option (`user`). A feature that is still `pending` is `unsettled`. A source the BEAM does not know reads as `unsettled`.

Every event is a complete snapshot and replaces the BEAM's copy (`MingaEditor.Frontend.TerminalReport`). The frontend sends it right after `ready`, with `pending` for every feature it has asked the terminal about, then once more when the terminal has answered or two seconds have passed, and again if a later answer changes an entry's status or its source. After the two seconds no entry is `pending`: a feature the terminal did not answer for is `fallback` when Minga has a replacement and `missing` when it has none. A feature the frontend does not list is `unknown` on the BEAM, as is a feature id this BEAM does not know, which it skips.

The frontend builds one value from the terminal's answers and uses it for its own choices and for this report, so what the BEAM lists is what the frontend does. The capability bytes of `ready` are unchanged: they describe what the BEAM adapts its rendering to, and it adapts to none of these features.

### Capability Fields

| Field | Values | Description |
|-------|--------|-------------|
| `frontend_type` | 0=tui, 1=native_gui, 2=web | Type of rendering surface |
| `color_depth` | 0=mono, 1=256color, 2=rgb | Color support level |
| `unicode_width` | 0=wcwidth, 1=unicode_15 | Character width calculation method |
| `image_support` | 0=none, 1=kitty, 2=sixel, 3=native | Inline image protocol |
| `float_support` | 0=emulated, 1=native | Floating window support |
| `text_rendering` | 0=monospace, 1=proportional | Font rendering model |
| `semantic_ui` | 0=disabled, 1=enabled | Semantic render-model support |
| `resource_policy_version` | 0=unadvertised, 1=current | Version of hard-dimension policy |
| `max_frame_bytes` | u32; 0=unadvertised | Maximum admitted encoded frame bytes |
| `max_frame_commands` | u32; 0=unadvertised | Maximum admitted commands in one frame |
| `max_window_rows` | u32; 0=unadvertised | Maximum admitted rows for one semantic window |

## Text Measurement

For proportional-font frontends, the BEAM cannot compute display widths on its own. A request/response pair lets the BEAM query the frontend for rendered text width.

### `0x27` measure_text (BEAM → Frontend)

Request the display width of a text segment.

```
opcode:     u8  = 0x27
request_id: u32           unique request identifier
text_len:   u16           byte length of text
text:       [text_len]u8  UTF-8 encoded text to measure
```

Total size: 7 + text_len bytes.

### `0x35` text_width (Frontend → BEAM)

Response with the measured display width.

```
opcode:     u8  = 0x35
request_id: u32           matches the measure_text request
width:      u16           display width in columns (monospace) or pixels (GUI)
```

Total size: 7 bytes.

### Strategy

The BEAM uses a two-tier approach based on the frontend's `text_rendering` capability:

- **Monospace frontends** (TUI, monospace GUI): The BEAM uses its own UAX #11 width tables. `measure_text` is available for spot-checking alignment on startup but is not used per-keystroke.
- **Proportional frontends** (native GUI): The BEAM queries the frontend via `measure_text` for layout-critical computations (cursor placement, column alignment, menu truncation). Results are cached keyed by text content. The cache is flushed when the frontend sends `capabilities_updated` (e.g., after a font size change).

## Incremental Content Sync

### `0x26` edit_buffer

Send compact edit deltas instead of full file content. The parser reparses its tree incrementally, reusing the subtrees no edit touched, and then highlights the whole buffer again.

```
opcode:     u8  = 0x26
buffer_id:  u32           the buffer
version:    u32           the Manager's parse version for this buffer
edit_count: u16           number of edits

per edit:
  start_byte:     u32     byte offset where the edit begins
  old_end_byte:   u32     byte offset where the old text ends
  new_end_byte:   u32     byte offset where the new text ends
  start_row:      u32     row at start_byte
  start_col:      u32     column at start_byte
  old_end_row:    u32     row at old_end_byte
  old_end_col:    u32     column at old_end_byte
  new_end_row:    u32     row at new_end_byte
  new_end_col:    u32     column at new_end_byte
  text_len:       u32     byte length of inserted text
  text:           [text_len]u8  the inserted text (empty for deletions)
```

Total size: 11 + (40 + text_len) per edit.

**Behavior:** The parser applies each edit to its stored copy of the buffer's text, calls `ts_tree_edit()` on the buffer's tree and on each of its injected-language trees, then reparses the outer tree incrementally. Then it runs the full highlight query, and the injection query, on the new tree, exactly as `parse_buffer` does, and sends the same messages in the same order, ending with `parse_complete`. No highlight result of an earlier parse is reused: an edit costs an incremental reparse of the outer tree plus a full query, never a query of the changed lines alone. An injected region that no edit touched keeps its tree when the tree has no syntax error. Every other injected region is parsed from nothing, never from its old tree. See [Highlighting and edits](ARCHITECTURE.md#highlighting-and-edits).

**When an edit cannot be applied.** The parser checks each delta against its stored text. A delta whose byte range does not fit that text is stale: the BEAM's view of the buffer and the parser's differ. For a stale delta, or an edit that fails partway, the parser drops the buffer's text, tree, injected trees and injection ranges, and sends `request_reparse` (`0x3B`) and nothing else: no highlight and no `parse_complete`. The Manager answers with the buffer's setup commands and a `parse_buffer` of a full snapshot. An `edit_buffer` that the parser cannot decode changes nothing and sends nothing. The Manager sees the unit's barrier answered with the parse still open, abandons that parse and sends a `parse_buffer` of a full snapshot; two abandoned parses in a row turn the buffer's syntax off until it is registered again (see [When the parser fails](ARCHITECTURE.md#when-the-parser-fails)). An incremental reparse that fails for another reason falls back to a parse from nothing of the patched text, which drops the injected trees. A reparse that its time budget stopped is not tried again from nothing; the parser sends `budget_exceeded`.

**Fallback:** `parse_buffer` (opcode `0x21`) remains available for the first parse of a buffer, a language change, and recovery.

**Edit semantics:** Each edit replaces the byte range `[start_byte, old_end_byte)` with the inserted text. For insertions, `old_end_byte == start_byte`. For deletions, `text_len == 0`. The row/col positions are needed by tree-sitter's `TSInputEdit` for invalidating the correct tree nodes.


---

## Semantic UI Protocol

Semantic-capable frontends receive additional structured data opcodes for chrome elements like file trees, status bars, and popups. These opcodes start at 0x70. Many opcode and module names still use `GUI` because the Swift frontend was the first semantic client; treat that as historical naming. The product contract is Semantic UI for every capable frontend, including terminal clients. Capability negotiation decides whether a frontend receives and renders these models.

See [GUI_PROTOCOL.md](GUI_PROTOCOL.md) for the complete specification of Semantic UI opcodes, `gui_action` input events, theme color slots, and the behavioral contract for semantic frontends. The sectioned `gui_status_bar` opcode (`0x76`) includes identity flags (with safe mode), indent section `0x0A`, named modeline segments `0x0B`, selection `0x0C`, Editor-authored operation feedback `0x0F` and optional read-only Review controls `0x10`. Operation feedback is independent of ordinary status messages and uses generated kind/status values, not message punctuation. Independent Agent Help uses len32 opcode `0xAB`, including when Chat is hidden.

---

## Future: Buffer Fork UI

When [buffer forking](BUFFER-AWARE-AGENTS.md#phase-2-buffer-forking-with-three-way-merge) lands, the protocol may need new opcodes for fork-related UI elements: fork status indicators in the modeline, merge conflict region rendering, or a fork branch picker. These will be additive (new opcodes, no changes to existing ones). Each new opcode must declare its frontend consumers or intentional skips in the schema.
