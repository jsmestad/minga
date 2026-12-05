# Semantic UI Protocol Specification

The file tree, pickers, status bar and agent conversation look and behave the same in the macOS app and in the terminal. That is because the editor core sends each frontend a description of what to show (which rows, what is selected), and the frontend draws it in its own native way. This page specifies those descriptions. It is for people building or debugging a frontend; you do not need it to use or configure Minga.

This document specifies Minga's structured Semantic UI protocol for frontend-visible chrome and editor surfaces. It covers the wire format historically named `GUI` chrome opcodes, the `gui_action` input opcode, theme color slots, and the behavioral contract a semantic frontend must satisfy.

The `GUI_*` opcode and module names are historical wire names from the Swift frontend. They are not a statement that only native GUI clients may consume the contract. GUI, terminal, web, and future clients should consume the same Semantic UI models when their capabilities say they support them.

For the cell-grid rendering protocol (draw_text, set_cursor, clear, etc.), see [PROTOCOL.md](PROTOCOL.md). Cell-grid commands are not the shared UI extension point. They remain only for legacy terminal rendering and explicitly tracked compatibility work. New shared UI must be added as Semantic UI.

## Architecture Overview

Minga's rendering pipeline produces two categories of output:

1. **Legacy cell-grid commands** (opcodes 0x10-0x1B): draw_text, set_cursor, clear, batch_end, etc. These paint terminal-shaped content for legacy paths and temporary compatibility boundaries. They must not be used for new shared chrome.

2. **Semantic UI commands** (opcodes 0x70+): structured data for chrome and editor surfaces (file tree sidebar, status bar, bottom panel, which-key popup, cursorline, gutter, buffer window content, agent surfaces, etc.). Semantic-capable frontends render these models using their own surface primitives.

Both categories may appear within the same render cycle while compatibility remains. New product UI should be represented by Semantic UI. Non-semantic shared UI frontend work is stale scope unless a ticket explicitly deletes old support or narrows a temporary compatibility boundary.

## Capability Negotiation

When a frontend sends the `ready` event (opcode 0x03), it includes a capabilities payload:

```
ready: opcode(1) + width(2) + height(2) + caps_version(1) + caps_len(1) + caps_data
caps_data: frontend_type(1) + color_depth(1) + unicode_width(1) + image_support(1) + float_support(1) + text_rendering(1)
```

`width`/`height` are **content cells at the current presentation metrics**, not pixels. A native GUI computes rows-that-fit with a single floor where the pixels live (`rows = floor(content_pixels / (cell_height × line_spacing))`) and reports that in `ready` and every `resize` (0x02). The BEAM lays out in exactly those rows and performs no line-spacing arithmetic of its own. See the `0x02 resize` section in `PROTOCOL.md` and `docs/adr/0001-frontend-owns-row-fit.md`.

The `frontend_type` byte describes the rendering surface, not the product implementation:

| Value | Type | Description |
|-------|------|-------------|
| 0x00 | TUI | Terminal frontend |
| 0x01 | native_gui | Native desktop GUI frontend (SwiftUI, GTK4) |
| 0x02 | web | Web frontend (future) |

The `semantic_ui` capability decides whether a non-GUI frontend can consume Semantic UI opcodes. Native GUI frontends are expected to consume Semantic UI. Product behavior should adapt through capability helpers such as semantic UI support, text measurement, color depth, float support, image support, and surface type. It should not branch on Swift, Go, GTK, or another implementation identity.

## Semantic UI Opcodes (BEAM → Frontend)

Semantic UI opcodes start at 0x70. Older positional commands live in 0x70-0x8F, and newer forward-compatible commands live in 0x90+. Semantic buffer rendering and overlay opcodes start at 0x80. Frontends can classify an opcode as Semantic UI by checking `opcode >= 0x70`; existing code may still call this range "GUI" for compatibility.

### Forward-Compatible Opcodes (0x90+)

Most opcodes at 0x90 and above use a 16-bit length-prefixed envelope:

```
opcode(1) + payload_length(2, big-endian) + payload(payload_length)
```

This allows old frontends to skip unknown opcodes without crashing. When a frontend encounters an unrecognized opcode >= 0x90, it reads the 2-byte length, advances past the payload, and continues decoding the rest of the batch.

For known opcodes, the generated `command_size` uses the framing declared in the schema. For example, `0x80 gui_window_content` and `0x86 gui_agent_transcript` use 32-bit lengths, while `0x87 gui_request` uses a 16-bit length. An unknown opcode below 0x90 has no reliable size; stop decoding the batch. Known opcodes at or above 0x90 may also declare a wider envelope for payloads larger than 64 KB, as `clipboard_write` and `gui_file_tree` do.

The BEAM-side encoder must use a documented length-prefixed envelope for all new opcodes (0x90+). Currently defined 0x90+ opcodes:

| Opcode | Name | Description |
|--------|------|-------------|
| 0x90 | clipboard_write | Write text to the system clipboard. Uses a 32-bit payload length for content beyond 64KB. |
| 0x91 | gui_indent_guides | Indent guide positions per window |
| 0x92 | gui_line_spacing | Line spacing multiplier for the renderer |
| 0x93 | gui_file_tree | Semantic file tree rows for the native sidebar view. Uses a 32-bit payload length because expanded project trees can exceed 64KB. |
| 0x94 | gui_file_tree_selection | Lightweight file tree selection and focus update. |
| 0x95 | gui_cursor_animation | Cursor movement animation preference for GUI renderers. |
| 0x96 | gui_hover_action | Optional action metadata for the hover popup |
| 0x9A | gui_observatory | BEAM Observatory process tree and metrics for native sidebars. Uses a 32-bit payload length because large supervision trees can exceed 64KB. |
| 0x9B | gui_edit_timeline | Persistent Agent changed-file timeline with per-file summaries appended after the per-entry list. Uses a 16-bit payload length. |
| 0x9F | gui_sidebars | Semantic sidebar host metadata. Uses a 32-bit payload length so future sidebar lists can grow without changing the envelope. |
| 0xA3 | gui_extension_runtime | Generic frontend-extension runtime envelope. Uses a 32-bit payload length so extension-owned payloads can grow without changing the shared envelope. |
| 0xA6 | gui_completion_selection | Narrow completion selection and documentation update. |
| 0xA7 | gui_picker_selection | Narrow picker item selection update. |
| 0xA9 | gui_resident_semantics | Atomic absolute-rank semantics for retained editor rows. |
| 0xAA | gui_focus_owner | Authoritative keyboard responder and owning surface, changed frames and every keyframe. |
| 0xAB | gui_agent_help | Independent Agent Help groups. Uses a 32-bit payload length and remains available while Chat is hidden. |
| 0xB1 | gui_act_menu | Shared menu offer and its current filter, selection, and rows. |
| 0xB2 | gui_file_location_action | macOS-only effect, outside frame transactions. Reveals a path in Finder or opens a directory in Terminal after validating the exact file-tree offer. |
| 0xB3 | gui_diagnostics_drawer | The Diagnostics drawer's offered rows, selection and recovery actions. |
| 0xB4 | gui_output_drawer | Messages or Warnings with matching retained rows and an exact source action. |
| 0xB5 | gui_quickfix_drawer | The shared quickfix list in the `*quickfix*` drawer: its rows, highlight and current entry. |
| 0xB6 | gui_task_review | The Review pane's structured task, file tree, actions and stable logical row mappings. |

### 0xA3 — gui_extension_runtime

Frontend extensions receive opaque runtime messages through a generic envelope. The shared protocol identifies the extension and channel; the payload bytes are owned by that extension's frontend adapter and must not require shared protocol structs or generated extension-specific frontend paths.

```
opcode(1) + payload_len(4) + payload(payload_len)

Payload:
  extension_id_len(2) + extension_id(extension_id_len) + channel_len(2) + channel(channel_len) + extension_payload
```

`extension_id` is the stable bundled or installed extension id, for example `minga_tasks`. `channel` is an extension-owned routing key, for example `tasks`. `extension_payload` is intentionally opaque to shared frontend code; a frontend that has a registered runtime decoder for the extension may decode it, and a frontend without one should ignore the message without crashing.

This envelope is for extension-owned runtime state. New shared chrome should still use a normal Semantic UI opcode instead of hiding shared product contracts inside extension payloads.

### 0x9F — gui_sidebars

Native frontends receive sidebar identity and placement separately from rich sidebar payloads. The BEAM remains the source of truth for which sidebars exist, which one is visible or focused, and how user actions should route back. The frontend selects a compiled-in native adapter by `semantic_kind`; it must not load arbitrary extension frontend code at runtime.

```
opcode(1) + payload_len(4) + payload(payload_len)

Payload v1:
  version(1) + sidebar_count(2) + active_id_len(2) + active_id(active_id_len) + sidebars...

Sidebar entry:
  id_len(2) + id(id_len) + display_name_len(2) + display_name(display_name_len) + semantic_kind_len(2) + semantic_kind(semantic_kind_len) + icon_len(2) + icon(icon_len) + order(2) + flags(1) + preferred_width(2) + badge_count(2)
```

Flag bits:
  bit 0: visible
  bit 1: focused

`badge_count == 0xFFFF` means no badge. Known semantic kinds in the macOS frontend are `file_tree`, `git_status`, and `observatory`. Unknown kinds must not crash the frontend. A frontend may ignore them or show a generic fallback and should log one concise warning.

Open a sidebar through the Sidebars picker. A click activates the selected picker item; the BEAM resolves its registered source and sidebar ID. File Tree, Git Status and Observatory keep their own content and input messages.

### 0x9A — gui_observatory

The BEAM Observatory receives a length-prefixed, sectioned process tree snapshot. The BEAM remains the source of truth for process identity, hierarchy, class, metrics, and message-queue history. Frontends render the tree or graph directly and send process inspection requests back through `observatory_inspect`.

```
opcode(1) + payload_len(4) + payload(payload_len)

Sections:
  0x01 header: visible(1) + node_count(2)
  0x02 nodes: node entries... (may repeat; concatenate entries in order)
  0x03 sparklines: sparkline entries... (may repeat; later entries for the same pid replace earlier ones)

Node entry:
  pid_len(1) + pid + parent_pid_len(1) + parent_pid + name_len(2) + name + class(1) + depth(1) + memory(4) + message_queue_len(2) + reductions(4)

Sparkline entry:
  pid_len(1) + pid + sample_count(1) + samples(sample_count * 2)
```

Process class values: `0 = supervisor`, `1 = buffer`, `2 = agent_session`, `3 = lsp`, `4 = service`, `5 = worker`. Sparkline samples are unsigned 16-bit normalized values in `[0, 65535]`, representing message queue pressure over recent samples.

When `visible == 0`, the frontend should hide the Observatory and clear selected process state.

### 0x93 — gui_file_tree

The native file tree receives the same semantic row model that the TUI renderer uses. The BEAM remains the source of truth for row identity, depth, expansion state, git status, diagnostics, guide columns, icons, labels, focus context, inline editing state, and committed file actions. Semantic frontends are not dumb terminals: they may own zero-latency local interaction state, such as transient row selection while the user navigates the already committed row model. On activation, toggle, rename, delete, drag/drop, or another committed intent, the frontend sends a semantic action with stable row identity and the BEAM validates it against the current model.

Legacy note: early GUI prototypes used the low 0x70 chrome range and inferred hidden state from an empty entry list. New frontends must ignore that sentinel behavior. `0x93` v4 is the canonical file-tree protocol, and `tree_state` is the only source of truth for hidden, loading, empty, ready, and error states.

```
opcode(1) + payload_len(4) + payload(payload_len)

Payload v4:
  version(1) + tree_flags(1) + tree_state(1) + generation(4) + selected_id_len(2) + selected_id(selected_id_len) + root_len(2) + root(root_len) + tree_width(2) + row_count(2) + error_reason_len(2) + error_reason(error_reason_len) + rows... + empty_list?

`empty_list` (see gui_picker) follows the rows only when `tree_state` is 2 (empty) and there are no rows. It says the folder is empty and offers its next steps in the tree's own keys: New file (`a`) and New folder (`A`). While the tree has focus, j/k move `selected` and ↩ runs it; a click sends `execute_command` (0x16) with the action's id.

Payload v3 omitted `generation`. Payload v2 also omitted the per-row `editing_token`. Payload v1 omitted `tree_state` and `error_reason`. Frontends should derive v1 state from `visible` and `empty`, but all new BEAM payloads use v4.

Per row:
  path_hash(4) + row_flags(2) + depth(1) + git_status(1) + diagnostic_error_count(2) + diagnostic_warning_count(2) + diagnostic_info_count(2) + diagnostic_hint_count(2) + guide_count(1) + guides(guide_count) + id_len(2) + id(id_len) + path_len(2) + path(path_len) + rel_path_len(2) + rel_path(rel_path_len) + name_len(2) + name(name_len) + icon_len(1) + icon(icon_len) + editing_type(1) + editing_token(4) + editing_text_len(2) + editing_text(editing_text_len) + icon_color(3) + heat_level(1)

`heat_level` is an extension-contributed familiarity or heat bucket. Values `0..4` represent cold to warm, and `0xFF` means no heat decoration.

Tree flag bits:
  bit 0: visible
  bit 1: focused
  bit 4: empty
  bit 5: frontend-local navigation eligible

Tree state values:
  0 = hidden
  1 = loading
  2 = empty
  3 = ready
  4 = error

Row flag bits:
  bit 0: is_dir
  bit 1: is_expanded
  bit 2: is_selected
  bit 3: is_focused
  bit 4: is_active
  bit 5: is_dirty
  bit 6: is_editing
  bit 7: is_last_child

Git status values:
  0 = none, 1 = modified, 2 = staged, 3 = untracked, 4 = conflict, 5 = renamed, 6 = deleted

Editing type values:
  0 = new_file, 1 = new_folder, 2 = rename, 255 = none
```

When `tree_state == 0`, the frontend should hide the file tree. Hidden payloads still include the root path when the BEAM knows it, so Swift can preserve context while clearing visible rows.

`row_count == 0` only means the payload contains no entry rows. It does not imply hidden. Use `tree_state` to distinguish hidden (`0`), loading (`1`), visible-empty (`2`), and error (`4`) states. The `empty` flag bit is retained for compatibility and is set only for `tree_state == 2`.

When `tree_state == 4`, `error_reason` contains a short user-displayable reason. For all other states, `error_reason` is an empty string.

When tree flag bit 5 is set, a semantic frontend may apply zero-latency local row navigation over the last committed row model while still forwarding the key to the BEAM. This is an **identity transform** in the local-presentation taxonomy (see ARCHITECTURE.md "Frontend-local interaction state"): the frontend stores the previewed `{generation, item_id}` in its local-presentation container and resolves the effective selection by stable ID. A same-generation full frame or selection echo preserves the preview when that ID remains in the model, even if the row moved. A generation change or retained-item miss discards it. The BEAM clears this bit for modes where row navigation is not safe to predict, such as inline editing, filtering, or help. Cursor motion and selection extension are out of bounds for local presentation; they are operands the BEAM hit-tests and encodes, not client-decided.

### 0x94 — gui_file_tree_selection

Selection and focus changes can still originate from the BEAM, for example after focus restoration, reveal-active-file, stale-row resync, or compatibility paths that still route navigation through the editor. The BEAM sends this small update when the row model itself has not changed, so the native sidebar can update selection without receiving or decoding the full tree payload again. This opcode is not a requirement that every transient navigation step round-trip through the BEAM.

```
opcode(1) + payload_len(2) + payload(payload_len)

Payload:
  flags(1) + generation(4) + selected_id_len(2) + selected_id(selected_id_len)
```

Flag bits:
  bit 0: focused

Frontends should apply this only when `generation` matches the current file-tree model. If no full `gui_file_tree` payload has been received yet, or the generation is stale, the update is safe to ignore.

### 0x72 — gui_which_key

The which-key panel: where the leader sequence is, and what each next key does. The BEAM decides the words, the order and the sections; the frontend decides how many columns a section takes to fit its window (`docs/design/surfaces.md`, `docs/design/anatomy.md`).

```
When visible:
  opcode(1) + 1(1)
  + path_len(2) + path(path_len)
  + crumb_count(1) + crumbs...
  + count_len(2) + count(count_len) + count_tone(1)
  + hint_count(1) + hints...
  + entry_count(2) + entries...

Per crumb:
  key_len(1) + key(key_len) + label_len(2) + label(label_len) + path_len(2) + path(path_len)

Per hint:
  key_len(1) + key(key_len) + label_len(2) + label(label_len)

Per entry:
  kind(1) + key_len(1) + key(key_len) + codepoint(4) + modifiers(1)
  + label_len(2) + label(label_len) + section_len(2) + section(section_len)
  + count_len(2) + count(count_len) + count_tone(1)
  + platform_key_len(1) + platform_key(platform_key_len)

Kind: 0 = command, 1 = group (prefix for more keys)
Count tone: 0 = muted, 1 = needs you, 2 = error

When hidden:
  opcode(1) + 0(1)
```

- `path` is the formatted prefix (`SPC a`) and the panel's identity. Each crumb carries the key, the group label it opened (empty for `SPC`) and the `path` a click on it returns to.
- `count` is the open group's live count, drawn after the breadcrumb. An entry's `count` is drawn after its label (`· 1 needs you`, `· 3`). Both are final display text. `count_tone` names the colour role: a needs-you count draws in the `needs_you` role and an error count in the `failure` role, as the modeline draws the same facts; a muted count draws in the secondary colour. A frontend reads an unknown tone as muted.
- `hints` are the panel's own keys (`⌫ back`, `esc close`).
- Entries arrive in display order. Consecutive entries with the same `section` form one section, headed by its name in the secondary colour; an empty `section` has no heading. A frontend may split a long section into several columns, filling each column top to bottom.
- `kind` alone says whether a row is a group; frontends never infer it from the text. A group's `label` is final display text: a Title Case label with a trailing chevron, such as `Session ›`, never a `+label`. Frontends render labels verbatim and draw group rows in the `group` colour role (`docs/design/keys.md`, "Groups read like leaves").
- `codepoint` and `modifiers` are the raw key the row stands for, in the `key_press` encoding.
- `platform_key` is the macOS ⌘ equivalent (`⌘S`), sent only to native GUI frontends; empty when there is none.

### 0x73 — gui_completion

Completion popup with LSP/buffer completion items.

```
When visible:
  opcode(1) + 1(1) + anchor_row(2) + anchor_col(2) + selected_offset(2) + item_count(2) + items... + documentation_len(2) + documentation(documentation_len) + selected_item_id_len(1) + selected_item_id(selected_item_id_len) + total_count(4) + matched_count(4) + incomplete(1) + generation(4)

Per item:
  kind(1) + label_len(2) + label(label_len) + detail_len(2) + detail(detail_len) + item_id_len(1) + item_id(item_id_len) + source_len(2) + source(source_len) + match_range_count(1) + match_ranges(match_range_count * 4)

Kind values:
  0 = unknown, 1 = function, 2 = method, 3 = variable, 4 = field,
  5 = module, 7 = keyword, 8 = snippet, 9 = constant, 11 = struct, 12 = enum

When hidden:
  opcode(1) + 0(1)
```

`anchor_row` and `anchor_col` are the screen coordinates of the cursor at the time of completion, for positioning the popup. `generation` and each opaque `item_id` are authored by the completion owner. Frontends keep local preview as `{generation, item_id}`, resolve it after same-generation reorder, and discard it on a generation change or retained-item miss. Activation uses `semantic_item_activate`; row offsets are not activation authority.

### 0xA6 — gui_completion_selection

Selection-only completion updates do not resend labels, details, sources, or match ranges.

```
opcode(1) + payload_len(2) + generation(4) + selected_item_id_len(1) + selected_item_id(selected_item_id_len) + documentation_len(2) + documentation(documentation_len)
```

Apply the update only to the matching completion generation. A frontend may retain a different local preview when its item ID remains in the committed same-generation item set.

### 0x74 — gui_theme

Theme color slots for styling native chrome views.

```
opcode(1) + count(1) + slots...

Per slot:
  slot_id(1) + r(1) + g(1) + b(1)
```

Sent when the theme changes. The frontend should apply these colors to all chrome views. See the "Theme Color Slots" section below for the full slot ID table.

### 0x75: retired file path bar

Protocol version 69 retires this BEAM-to-frontend command. Window section `0x0E` identifies files in the focused title and split labels. The Back control in which-key belongs to that menu, not to the retired file bar. The separate `gui_action` input namespace is unchanged.

### 0x76 — gui_status_bar (sectioned format)

Status bar data for the focused window. Uses a sectioned wire format where each field group is wrapped in a self-describing section. Unknown sections are skipped by the frontend, enabling forward/backward compatibility when new fields are added.

**Envelope:**
```
opcode(1) + section_count(1) + [section_id(1) + section_len(2) + payload(section_len)]*
```

**Sections:**

| ID | Name | Payload |
|----|------|---------|
| 0x01 | Identity | content_kind(1) + mode(1) + flags(1) |
| 0x02 | Cursor | cursor_line(4) + cursor_col(4) + line_count(4) |
| 0x03 | Diagnostics | error_count(2) + warning_count(2) + info_count(2) + hint_count(2). The cursor-line message travels in `gui_gutter` instead. |
| 0x04 | Language | lsp_status(1) + parser_status(1) |
| 0x05 | Git | branch_len(1) + branch + added(2) + modified(2) + deleted(2) |
| 0x06 | File | icon_len(1) + icon + icon_r(1) + icon_g(1) + icon_b(1) + filename_len(2) + filename + filetype_len(1) + filetype |
| 0x07 | Message | msg_len(2) + msg |
| 0x08 | Recording | macro_recording(1) |
| 0x09 | Agent | custom: payload depends on `content_kind` (buffer variant: agent_status(1) + background_count(2) + background_label_len(2) + background_label + active_tool_name_len(1) + active_tool_name. Agent variant: model_name_len(1) + model_name + message_count(4) + session_status(1) + agent_status(1) + background_count(2) + background_label_len(2) + background_label + active_tool_name_len(1) + active_tool_name) |
| 0x0A | Indent | indent_type(1: 0=spaces, 1=tabs) + indent_size(1) |
| 0x0B | ModelineSegments | version(1, currently 2) + left_count(2) + right_count(2) + left segments + right segments. Each v2 segment is name_len(1) + name + fg(3) + bg(3) + attrs(1) + text_len(2) + text + target_len(2) + target. |
| 0x0C | Selection | selection_mode(1: 0=none, 1=chars, 2=lines) + selection_size(4) |
| 0x0E | PendingKeys | keys_len(2) + keys |
| 0x0F | Operation | operation_id(8) + kind(1) + status(1) + flags(1) + message_len(2) + message + queue_position(2) + queue_total(2) + progress_current(4) + progress_total(4) |
| 0x10 | Review | path_len(2) + path + freshness(1: 0=current, 1=stale) + generation(4) + item_id_len(2) + item_id |
| 0x11 | ReviewConflict | `conflict_index:u32` (one-based). Requires a Review section in the same update with a nonzero generation and nonempty item ID. |
| 0x12 | ReviewConflictKeys | `keep_mine_key:string16` + `use_agent_key:string16`. Sent with every ReviewConflict section. The BEAM-authored key hints for the two conflict decisions in the active editing model (`x`/`y` in Vim; `Cmd+Backspace`/`Cmd+Enter` in a native GUI and `Ctrl+Backspace`/`Ctrl+Enter` in a terminal in CUA). Frontends label the decisions with these strings and never author key hints. A frontend that predates the section skips it. |
| 0x13 | MessageActions | count(1) + `empty_list_action` entries (`id:string8` + `key:string16` + `label:string16`). Present only while the Message section shows a notice that names next steps, such as "No code actions at 3:7" with "SPC a ? ask Minga". Frontends draw each as `key label` after the message, and a click sends `execute_command` (0x16) with the action's `id`. A frontend that predates the section skips it. |
| 0x14 | NeedsYou | `needs_you_count:u16`. How many tasks need you, the same count as the modeline's needs-you segment and the tasks drawer. Present only while at least one does. The macOS app shows it on the Dock badge while it is in the background. A frontend that predates the section skips it. |

The Operation section is omitted when the Editor-global operation store is empty. It is independent of the Message section, so a structured-only payload remains discoverable. Operation selection prefers the newest active (`pending`, `queued`, or `running`) record and otherwise the newest retained terminal record. An older terminal outcome never displaces a newer active operation.

Operation kind values: 0=unknown, 1=external_format, 2=git_stage, 3=git_unstage, 4=git_discard, 5=git_stage_all, 6=git_unstage_all, 7=git_commit, 8=lsp_references, 9=lsp_rename.

Operation status values: 1=pending, 2=queued, 3=running, 4=success, 5=error, 6=timeout, 7=canceled, 8=stale. Flags: bit 0=cancelable, bit 1=queue values present, bit 2=progress values present. Queue and progress integer fields are zero placeholders when their presence flag is clear. Message punctuation has no semantic meaning; clients must use the generated status value.

The optional Review section identifies a read-only review, not an editable buffer. Omission clears the previous Review offer. Reserve Back to chat, Review latest and Help before optional path or ordinary status metadata. Keep the Refresh slot disabled while current, and keep all three controls in place when the review becomes stale. Back and Refresh activate the exact committed offer through `semantic_item_activate` surface 6; neither control derives a file from current selection.

When the conflict marker is present, show **Keep mine (x)** and **Use Agent version (y)** for the current conflict, before optional path metadata. Both controls echo the exact Review offer using surface 6, intent 3 or 4 respectively. The offer changes when a different conflict hunk is selected. On a stale conflict, disable both decisions and offer Review latest. Only the existing revision-checked conflict workflow can apply a decision.

Back resumes the retained draft without changing its text, cursor, selection or editing mode. It restores input focus through the BEAM owner; frontends do not infer draft focus from the displayed mode label.

`content_kind`: 0 = buffer window, 1 = agent chat window. When `content_kind == 1`, the standard sections (cursor, git, diagnostics, etc.) contain background buffer data and section 0x09 includes agent-specific fields. `background_count` is the number of currently running background sub-agents. `background_label` is the active background child label when focused, otherwise the first running child label. `active_tool_name` names the executing tool for `tool_executing` or the waiting invocation for `approval_waiting`; it is empty otherwise.

`cursor_line` and `cursor_col` are 1-indexed on the wire.

Mode values: 0=normal, 1=insert, 2=visual, 3=command, 4=operator_pending, 5=search, 6=replace

Flags bits: bit 0=has_lsp, bit 1=has_git, bit 2=is_dirty, bit 3=safe_mode

When bit 3 is set, the frontend should surface safe mode in the native status bar, for example with a small `[SAFE]` badge next to the mode indicator.

LSP status: 0=none, 1=ready, 2=initializing, 3=starting, 4=error

Parser status: 0=available, 1=unavailable, 2=restarting

Agent status: 0=idle, 1=thinking, 2=tool_executing, 3=error, 4=plan, 5=approval_waiting, 6=needs_you, 7=stopped, 8=needs_review, 9=done

The `[[agent_statuses]]` table in `docs/design_tokens.toml` maps these bytes to display states: thinking and tool_executing mean Working; approval_waiting, needs_you and needs_review mean Needs you; error means Failed; stopped means Stopped; done means Done. Idle and plan show no state because plan mode is reported independently of a running turn. Frontends use `SpineState(agentStatus:)` (Swift) and `generated.SpineStateForAgentStatus` (Go) so the conversation and modeline agree.

Session status (agent variant): the same Agent status bytes, 0=idle through 9=done. A failed Agent start reports `needs_you`, not `error`.

Macro recording: 0=not recording, 1-26=recording register a-z

`icon` is a UTF-8 encoded Nerd Font glyph for the filetype (e.g., "" for Elixir). `icon_color` is 24-bit RGB split into 3 bytes. `filename` is the display name of the active buffer (for accessibility/tooltip use). `git_added`, `git_modified`, `git_deleted` are line counts from the buffer's diff against HEAD.

`ModelineSegments` (format 3) is the modeline, segment by segment, in the order the frontend draws it: the left cluster, then the right cluster. Each segment carries `name`, `fg`, `bg`, `attrs`, `text` and `target` (as in format 2), then `drop` (u8), `flags` (u8), `state` (u8), `compact` (string16), `key` (string8) and `label` (string16).

- `name` is the segment id: `mode`, `needs_you`, `filename`, `change`, `git`, `minga`, `errors`, `warnings`, `problem`, `filetype`, `position`, an optional built-in (`indent`, `percent`, `background_agent`, `plan_limit`, `merge_conflict`, `parser`) or a custom segment's name.
- `text` is the segment's words without padding; the frontend owns insets and gaps (`docs/design/anatomy.md`, Modeline segments). Errors and warnings send their count; the frontend draws the severity's mark before it (an SF Symbol on macOS, `E` and `W` in the TUI).
- `fg` and `bg` are colours the BEAM resolved from the segment's design-token role. `attrs` uses the same low bits as `draw_text`: bit 0 bold, bit 1 underline, bit 2 italic.
- `target` is empty for a segment without a click. The frontend echoes this string unchanged in the `execute_command` GUI action. The `change` segment's target includes the displayed window, buffer, text version, review revision, and cursor; the BEAM ignores the click if any of them changed. A valid click moves as `]h` would from that cursor.
- `drop` is the segment's rank when the window narrows. The frontend measures its own width (ADR-0001) and applies ranks in ascending order until the modeline fits: every segment at the current rank goes at once. `0` never drops.
- `flags` bit 0 marks a segment with a compact form: at its rank it collapses to its state mark and `compact` text instead of dropping (Minga's words become the mark and "2/3"; an empty `compact` leaves the mark alone).
- `state` is the byte of a design-token state (`[[states]]` in `docs/design_tokens.toml`; `0` means none). The frontend draws the state's mark before the words: the token shape on macOS, the token glyph in the TUI.
- `key` is the key that does what a click does (`SPC a a`), empty when there is none or the editing model cannot reach the leader. `label` says what the segment means in words ("1 task needs you"). macOS shows `label · key` as the tooltip and reads `label` to VoiceOver with the key as the hint; the TUI shows the same text in the echo line while the pointer rests on the segment.

Frontends ignore a modeline section in any other format.

The `plan_limit` built-in deliberately has no native control: frontends render it like any other segment. The BEAM decides whether it appears (80% or more of a subscription limit window, or a reached limit), its complete text (`Claude 82% · 5h`, `Claude limit · resets 3:40 PM`), and its color, and sets its target to `agent_pick_model` so a click opens the model picker. Frontends apply no threshold or formatting of their own.

Section `0x0B` is omitted when the BEAM has no GUI modeline data for this frame. A present section with zero left and right segments is explicit and tells the frontend not to synthesize fallback built-ins.

`PendingKeys` (`0x0E`) is vim's `showcmd`: the pending key sequence typed in normal/operator-pending mode that has not yet resolved into a command (an accumulated count, a register prefix like `"a`, an operator like `d`, or a pending single-key op like `f`/`r`/`m`). The frontend renders it as a dim, right-aligned status-bar segment so every keypress is acknowledged instantly, underneath the delayed which-key popup. The section is omitted when the string is empty, so it clears automatically when the sequence resolves or is aborted (Esc). It stays while which-key is open, so the modeline names the prefix the panel waits on (the BEAM derives an empty string once the sequence ends, and this section specifically omits empty payloads — unlike e.g. `Message` 0x07, which is always emitted). It renders purely from BEAM FSM state per frame with no frontend timers.

### 0x77 — gui_picker (sectioned format)

Fuzzy finder / command palette state. Uses sectioned envelope: `opcode(1) + section_count(1) + sections...`. Hidden picker: section_count=0.

| Section ID | Name | Content |
|-----------|------|--------|
| 0x01 | Header | visible, selected_index, filtered_count, total_count, has_preview, title, activation_generation, list_revision, presentation |
| 0x02 | Query | query string, native editing generation, acknowledged native edit sequence |
| 0x03 | Items | item_count + items (positional per item) |
| 0x04 | Reserved | Picker actions now use `gui_act_menu` (wire version 60). |
| 0x05 | ModePrefix | mode prefix string |
| 0x06 | LoadStatus | ready, loading, or an error message |
| 0x07 | Empty | the empty-state header (an `empty_list`), list_keys and the footer's key hints, present only while the picker offers next steps instead of results |
| 0x08 | Keys | resolved single-key commands and the local preview each permits |
| 0x09 | EnterSelection | permission for plain Enter to activate the locally previewed row |
| 0x0A | Hints | the switcher's resolved action hints when it has no Empty section |

```
When visible:
  opcode(1) + section_count(1) + sections...

Each section:
  section_id(1) + payload_len(4) + payload(payload_len)

Header section 0x01 payload:
  visible(1) + selected_index(2) + filtered_count(2) + total_count(2)
  + has_preview(1) + title_len(2) + title(title_len)
  + activation_generation(4) + list_revision(4) + presentation(1, optional)

Query section 0x02 payload:
  query_len(2) + query(query_len) + generation(4) + acknowledged_edit_seq(4)

Items section 0x03 payload:
  item_count(2) + items...

Per item:
  icon_color(3) + flags(1) + label_len(2) + label(label_len)
  + desc_len(2) + desc(desc_len) + annotation_len(2) + annotation(annotation_len)
  + match_pos_count(1) + match_positions(match_pos_count * 2) + activation_id(4)
  + status_len(2) + status(status_len) + status_tone(1)
  + group_len(2) + group(group_len)
  + subgroup_len(2) + subgroup(subgroup_len)

ModePrefix section 0x05 payload:
  mode_prefix_len(2) + mode_prefix(mode_prefix_len)

Empty section 0x07 payload (hint_count and key_hint since protocol_version 54):
  empty_list + list_keys(1) + hint_count(1) + key_hint * hint_count

key_hint:
  keys:string16 + word:string16

empty_list (shared by every surface that shows an empty state):
  glyph_len(1) + glyph + title_len(2) + title + why_len(2) + why
  + selected(1) + action_count(1) + actions...
  Per action: id_len(1) + id + key_len(2) + key + label_len(2) + label

Keys section 0x08 payload (keys added in protocol_version 63, query completion in 65):
  key_count(4) + keys...
  Per key: codepoint(4) + modifiers(1) + preview(1: 0 none, 1 next, 2 previous, 3 query completion)
  A native query field defers subsequent keys after a completion key until its committed `input_seq` is acknowledged, then adopts the resulting query before replay. The frontend never computes the completion.

EnterSelection section 0x09 payload (protocol_version 54):
  selects(1: 1 when unmodified Enter resolves to picker_select, otherwise 0)
  A frontend may activate a local preview with unmodified Enter only when this flag is set, the picker owns keyboard input, and the preview still resolves inside the offered window. For input that the frontend cannot predict, such as paging or a move beyond that window, forward raw keys until a committed frame's `input_seq` acknowledges the latest forwarded key. An older selection frame cannot resume local activation. A native query edit also waits for its query acknowledgment; terminal paste has no sequence, so use the next accepted key's receipt.

Hints section 0x0A payload (protocol_version 84):
  hint_count(1) + key_hint * hint_count

icon_color is a 24-bit RGB value for the item's icon.
flags bits:
  bit 0: reserved, written as 0 (was two_line before protocol_version 41)
  bit 1: reserved, written as 0 (was the multi-select mark)
  bit 2: reserved, written as 0 (was keep_description_start before protocol_version 41)
  bit 3: active (the item is the current value, such as the current model; frontends draw a current-value marker)
annotation is a right-aligned string (e.g., keybinding "SPC f s", or "★ favorite" on a model row).
status is a short status chip (at most 24 display columns), such as a model row's readiness and plan usage ("Ready · 45%", "Limit reached"). It is empty when the item has no chip. Frontends render the text verbatim and never parse it.
status_tone is the chip's tone: 0 none (no chip), 1 ready, 2 warn, 3 error, 4 checking, 5 neutral. Frontends map the tone to their own colors and also show it as text or a glyph, never by color alone.
Row layout: a row with a non-empty status always shows the chip. It keeps the start of its description (macOS stacks the description on a second line; the terminal shortens the description's end). A row without a status keeps today's inline layout and keeps the end of a long description, because paths matter most at their end.
group is the section the item belongs to, such as a model's route ("ChatGPT"). It is empty when the item has no section. A frontend draws a section header row before an item whose group is not empty and differs from the previous item's group, and before the first drawn item when its group is not empty (so a scrolled list still names the section at its top). Headers are presentation only: they are not items, they have no activation_id, and selection, keyboard movement, clicks, scroll-to-selection and the "N/M" count address items only. The BEAM sends the items of one group next to each other, so each group has one header; a group with no matching item has no header. Pickers whose items have no group render exactly as before.
subgroup is a sub-section inside the item's group, such as one Minga task's files under "Changed" in the `SPC ,` switcher (protocol_version 74). It is empty when the item has none. A frontend draws a quieter, non-selectable sub-header row (regular weight, indented under the section header) before an item whose subgroup is not empty and differs from the previous item's, or whose group changed, and before the first drawn item when its subgroup is not empty. Like section headers, sub-headers are presentation only and are never addressed by selection, movement, clicks or counts. The BEAM keeps a subgroup's items next to each other inside their group.
match_positions is a list of uint16 character indices for highlighting matched characters.
has_preview indicates whether the picker source supports preview (triggers split layout).
`presentation` is 0 for an ordinary popup, or 1 for the file switcher drawer. It defaults to 0 when absent or unrecognized. The switcher covers the existing drawer slot, has no code preview, and draws the BEAM's resolved action hints from section 0x0A or, when empty, section 0x07. No title or row labels determine placement. The same query, offered row identities and row-fit report apply to both presentations.
filtered_count and total_count enable "X/Y" display in the search field.
The shared act menu owns actions for the exact offered item. For a source with bulk actions, the menu also captures the full filtered set. The count in the action label can exceed the retained navigation window.
activation_generation and activation IDs form opaque source-owned identities. Retained semantic items keep their IDs across reorder and refilter within the same activation generation. Native frontends must return those values unchanged and must not derive authority from row positions, labels, paths, or source action names.
mode prefix badges show switched picker sources like command, buffer, or project search.
The empty section says what happened when nothing matches (docs/design/anatomy.md, "Empty state"): the title (with the state glyph if there is one) and one muted why line, drawn on the row labels' leading edge above the items. Its items are then the source's next steps ("Search ignored files too", annotation "-- -u"), selected, moved, run and clicked like any row; frontends draw no file icon on them. A picker sends an empty_list with no actions because its next steps are items. list_keys is 1 when the picker has nothing to filter: it takes no text, the BEAM moves keyboard focus to the editor view, frontends hide the query field, and plain keys go to the BEAM. With list_keys 0 the field stays live. The footer draws `hints` in order, each as "keys word" ("j k move", "↩ run", "q close" in a list; "⌃J ⌃K move", "↩ run", "esc close" in a prompt with the default keys). The BEAM resolves them from the live picker keymap, so a rebind shows; frontends hold no key literals.
An empty_list action's id is the registered command it runs; a surface that draws actions sends a click as the `execute_command` gui_action (0x16) with that id. `selected` is the preselected action.

The `keys` section lists every resolved single-key command in the active `:picker` scope, including user overrides. A text picker uses the insert scope and keeps ordinary text, system editing shortcuts and IME composition with the native query field. A list-only picker uses the normal scope, so `j` and `k` can move there. Each entry is the exact codepoint and modifiers from `key_press`. Its preview byte controls only the local highlight, not the command; an unknown value means no preview. A one-row move wraps only when the frontend holds the whole list.

`list_revision` changes when the offered rows are added, removed, reordered, or shown in a different result window. It also changes when matching rows outside the window appear or disappear and make local wrapping start or stop. It does not change when only selection moves within the window. Keep a local preview only under its original generation and list revision. Plain Enter may activate that exact preview only while the picker still has keyboard ownership and its Enter permission is set.

Native frontends may optimistically edit the query with a platform text control so caret movement, selection, paste, cut, copy, undo, and IME composition remain local and immediate. Query semantics remain BEAM-owned. The frontend sends each complete field value with the current `generation` and a monotonically increasing edit sequence. The BEAM echoes the accepted sequence as `acknowledged_edit_seq`; the frontend must not replace a newer unacknowledged local value with an older echo. A new generation replaces all pending local edits.

When hidden:
  opcode(1) + 0(1)
```

### 0xA7 — gui_picker_selection

Selection-only picker updates do not resend the result list.

```
opcode(1) + payload_len(2) + activation_generation(4) + selected_item_id(4) + reserved_zero(4)
```

Apply the update only to the matching activation generation. Resolve the selected item by opaque ID, not by its previous position.

### 0xB1 `gui_act_menu`

The BEAM commits one menu offer at a time. When it is visible, it owns keyboard events and pointer hit testing above its parent surface. Closing it restores the parent focus. Wire version 80 adds `bound_keys` for menus that can answer a task's request.

```
opcode(1) + payload_len(4) + visible(1)
When visible == 1:
  offer_id(8) + role(1) + bound_keys(1) + anchor_row(2) + anchor_column(2) + selected(2)
  + title(string16) + query(string16) + lead_count(1) + lead_rows
  + row_count(2) + rows
Per row:
  action_id(2) + key(string8) + label(string16) + direct_key(string16)
  + consequence(string16) + section(string16) + destructive(1)
```

`role` is 0 neutral, 1 Minga, or 2 failure. `selected` is zero when no row is selected. The anchor is a grid point from the click; `0xFFFE` in both fields follows the committed caret, and `0xFFFF` in both fields centers the menu. Row IDs belong to this offer only. On activation, return the offer ID and action ID exactly as displayed. The BEAM rejects an old offer or an action no longer in its filtered rows.

When `bound_keys` is 1, key and pointer choices must name the displayed menu's offer. They mark `target_visible` only if the complete request title was displayed; the BEAM permits filtering and navigation but does not answer the request without that mark. Composed or pasted text names the originating offer and filters without choosing an action.

### 0xB2 `gui_file_location_action`

`opcode(1) + payload_len(2) + kind(1) + path(string16)`. Kind 0 reveals the validated absolute path in Finder. Kind 1 opens Terminal at the validated absolute directory. This native effect does not update a committed frame. Go does not offer either action.

### 0x7D — gui_picker_preview

Preview content for the currently selected picker item. Sent alongside gui_picker when has_preview is true.

```
When visible:
  opcode(1) + 1(1) + line_count(2) + lines...

Per line:
  segment_count(1) + segments...

Per segment:
  fg_color(3) + flags(1) + text_len(2) + text(text_len)

flags bits:
  bit 0: bold

When hidden:
  opcode(1) + 0(1)
```

### 0x78 — gui_agent_chat (sectioned format)

Agent conversation view state. Uses sectioned envelope: `opcode(1) + section_count(1) + sections...`. Hidden frames use `section_count=0`.

Each section uses `section_id(1) + section_len(2) + payload(section_len)`. Section payloads must fit in 65,535 bytes.

| Section ID | Name | Content |
|-----------|------|--------|
| 0x01 | Header | `visible(1) + status(1)` |
| 0x02 | Model | `model_len(2) + model` |
| 0x03 | Prompt | `prompt_len(2) + prompt + line_count(1) + cursor_line(2) + cursor_col(2) + vim_mode(1) + visible_rows(1)` |
| 0x04 | Pending | legacy pending approval banner payload. Current BEAM frames send `0` and render approvals inline as transcript message type `0x09`. |
| 0x07 | Completion | prompt completion popup state |
| 0x08 | Thinking | `level_len(2) + level`, where level is `off`, `low`, `medium`, or `high` |
| 0x09 | InputFocused | `input_focused(1)` |
| 0x0A | DraftAttachments | `count(1) + offer(8)`. The offer is opaque and binds the exact composer and attachment set, including an empty set. Absence means no offer and zero attachments. |
| 0x0B | PendingQuestion | `offer(8) + prompt(string16)`. The offer is nonzero and identifies this exact clarification. Absence clears the control. The UTF-8 prompt is at most 4,096 bytes. |
| 0x0C | StopTarget | `session_id(string16) + request_id(string16)`. Both IDs are nonempty. Absence clears the target and disables the displayed Stop control. |
| 0x0D | PromptPresentation | `generation(8)`. The nonzero ID names the retained prompt displayed by both frontends and binds its workspace, saved conversation, source buffer and content revision. Absence means no pointer Send target. |
| 0x0E | QueueTarget | `session_id(string16) + request_id(string16) + sequence(8)`. The target names one insertion position of the active saved-session queue. Absence disables Steer and Queue Next. |
| 0x0F | ChatLifecycle | `kind(1) + reason(string16) + remedy(1) + action_label(string16) + key_hint(string16) + headline(string16) + note(string16)`. Omitted for a live conversation. `1` means starting, `2` means failed, and `3` means unavailable. A failed lifecycle's `reason` is one plain sentence about the cause. `remedy` is the one action a failed start offers: `0` none, `1` retry, `2` set up provider. `action_label` is the button text and `key_hint` the key that runs the same action; frontends render both exactly as sent and never author remedy copy. Activating the action sends `agent_start_remedy` with the same remedy byte. Starting and unavailable send an empty reason, remedy `0` and empty remedy strings. `headline` names what happened to the tab, for example "Agent could not start", "Agent session stopped" or "Starting Agent", and is sent for every lifecycle in this section. `note` is the draft note shown under the notice when the composer is visible, for example "Your draft is saved. SPC a S n starts a new session."; it names the new-session key bound for the current editing model, and an empty note means no note line. Frontends render `headline` and `note` exactly as sent. Neither frontend shows approval controls while the conversation is not live. A zero-row prompt means the composer is unavailable. |
| 0x10 | ComposerHints | `count(1)`, then per hint `keys(string16) + action(string16)`. The keys the focused composer answers to, most important first, for example `⌥↩` "queue" or `esc ↩` "send" in a terminal. The BEAM takes them from the Agent scope that binds them and sends the section only while the composer has focus; frontends render them exactly as sent, in the composer's border, and never author composer key hints. |
| 0x11 | ContinueTarget | `session_id(string16) + request_id(string16)`. Both IDs are nonempty. Presence enables Continue in place of Send, even for an empty composer. Absence clears the target. |

The Prompt section's `vim_mode` uses the status bar's mode values (0=normal, 1=insert, 2=visual, 3=command, 4=operator_pending, 5=search, 6=replace), because both indicators show the same editing mode. Frontends decode both bytes with one mapping.

Status values: the Agent status bytes of gui_status_bar section 0x09, 0 = idle through 9 = done

Needs you marks an Agent whose start failed and is waiting for the user's action. It is not an execution error and not an active turn: render it with the amber needs-you treatment, without an execution animation and without Stop.

Approval waiting is a presentation status, not a new execution or busy state. Render it without an execution animation, but keep Stop available because the turn is still active.

Pending approval payload:
```
0(1) — no pending approval
1(1) + name_len(2) + name(name_len) + summary_len(2) + summary(summary_len)
```

### 0xAB: gui_agent_help

Help must remain usable when the user is reviewing a file and Chat is hidden. This independent model replaces the former `gui_agent_chat` Help section 0x05; no Help state remains in Chat.

The envelope is `opcode(1) + payload_length(4, big-endian) + payload`. The payload starts with `version(1=1) + visible(1)`. Hidden payloads end there. Visible payloads continue with `group_count(1)`, then each group contains `title_len(2) + title + binding_count(1)` and each binding contains `key_len(1) + key + description_len(2) + description`. Lengths count UTF-8 bytes. Zero groups is valid. Reject unsupported versions, invalid visibility, truncated fields, count mismatches and trailing payload bytes.

Help overlays the existing body without reserving editor rows or changing the draft, selection, input method, mode or keyboard owner. The Go frontend uses the BEAM-authored `agent_help` surface placement, numeric ID 27, with the active pane's fitted content rectangle. Picker and completion retain higher precedence. Native frontends use their existing body allocation. Scrolling is discardable local presentation.

The Help button sends named command `agent_toggle_help`; Close Help sends directional command `agent_dismiss_help`. They do not synthesize question-mark or Escape typing. Covered editing input cannot change or submit the draft, and dismissal restores the same underlying context.


### 0xB3 `gui_diagnostics_drawer`

The Diagnostics drawer shows the current file's published diagnostics in document order. Treat the offer as the identity of that publication in its editor pane. A selection or focus update must not replace the rows or move the editor cursor.

The command is `len32` framed. Its payload is `offer(u64) + focused(u8) + selected_id(u64) + title(string16) + hints + empty_list + replace_rows(u8) + rows`. An offer of zero hides the drawer. A selected ID of zero means no diagnostic is selected. A blank empty-list title means no empty-state controls.

With `replace_rows = 1`, install all rows for the named offer. A keyframe always replaces them. With `replace_rows = 0`, the array is empty and the frontend retains only the rows it already has for the same offer. The array carries a `u32` count. Each row is `id(u64) + severity(u8) + message(string32) + location(string16) + producer(string32)`. IDs increase in document order. Severity values are 1 error, 2 warning, 3 info, and 4 hint.

Focus surface 17 uses the editor responder. The terminal placement has surface ID 29. The `diagnostics_drawer_action` GUI action (0x7B) carries `offer(u64) + kind(u8) + target(u64)`. Kind 0 closes, 1 visits the exact row ID, and 2, 3 and 4 choose Restart language server, Install a language server and Show what ran. Only a visit carries a nonzero target. The BEAM rejects stale offers and unavailable remedies.

### 0xB4 `gui_output_drawer`

Open Messages to see editor activity, or Warnings to see warnings and errors. Both commands focus the same drawer. Log traffic never opens it. Closing it returns to the surface it covered without changing the daemon's raw message history.

The first packet for an offer, a keyframe, or a filter change replaces the matching rows. Later packets remove IDs older than `first_retained_id` and append only newly matching rows. An offer of zero hides the drawer. A selection of zero means no row is selected.

`anchor_id` is the first visible retained row reported by the frontend, distinct from selection. The packet uses zero while following or when no visible anchor has been measured. A new offer restores a held anchor by ID. While an offer is visible, the frontend owns the actual viewport and reports its first visible row without changing follow or selection. When a row disappears, the viewport clamps to the next matching row, or the last if there is no next row.

`resume_generation` changes on each explicit resume, even if a hold and resume coalesce and the follow flag never appears to change. A following packet with a new generation releases a local hold only if `scroll_sequence` acknowledges the frontend's newest scroll-away intent. Sequences are per offer; earlier acknowledgements cannot clear a later hold. An observation from a previous resume generation cannot overwrite the new viewport.

The `len32` packet carries `offer`, `stream_instance`, keyboard focus, title, level and subsystem masks, query, selected ID, follow flag, height percent, replacement flag, first retained ID, rows, anchor ID, resume generation, and scroll sequence. [The schema](https://github.com/jsmestad/minga/blob/main/docs/protocol_schema.toml) specifies the order and widths. Each row supplies its ID, severity, subsystem, timestamp in seconds since midnight UTC, whether it offers a source, and text. It does not expose the source path as an activation target.

Focus surface 18 uses the editor responder. Placement ID 12 identifies the output drawer in the terminal grid. Every pointer action includes the displayed offer and stream. A source action adds the row ID. The editor checks that the row still belongs to the offered view and resolves its own source. If the row expired, nothing opens. The generic bottom-panel opcode and its dismiss/resize actions are retired.

The `output_drawer_action` GUI action (0x7C) starts with `offer(u64) + stream_instance(u32) + kind(u8)`. Close (0), reset filters (5), follow latest (7), open query (10), open level chooser (11), and open subsystem chooser (12) have no payload. Visit (1) and select (9) carry a row ID (`u32`). Scroll away (6) carries the first visible row ID and a positive scroll sequence (`u32` each). Observe viewport (13) carries the first visible row ID and the committed resume generation (`u32` each); it never changes follow state. Toggle level (2) and toggle subsystem (3) carry a zero-based index (`u8`). Set query (4) carries a `string16`. Resize (8) carries a height percentage (`u8`, 10 to 60).

### 0xB5 `gui_quickfix_drawer`

The quickfix drawer shows the editor's shared quickfix list, which `⌃Q` in a picker, **Send to quickfix** on result rows and `:Minga review` fill. The offer is the identity of one published list. A producer that replaces the list sends a new offer; stepping with `]q` / `[q`, moving the highlight, or a change of keyboard focus only updates metadata. The drawer stays on screen after a jump, without the keyboard, so its rows keep answering clicks.

The command is `len32` framed. Its payload is `offer(u64) + focused(u8) + selected_id(u32) + current_id(u32) + title(string16) + hints + replace_rows(u8) + rows`. An offer of zero hides the drawer. Rows carry no ID: a row's ID is its index plus one, and a selected or current ID of zero means none. The title names the count and the source ("Quickfix 4 · from :Minga review").

With `replace_rows = 1`, install all rows for the named offer. A keyframe always replaces them. With `replace_rows = 0`, the array is empty and the frontend keeps only the rows it already has for the same offer. The array carries a `u32` count. Each row is `location(string16) + text(string32)`: the location as `path:line`, relative to the project when it is inside it, and the text found there, which may be empty.

Focus surface 19 uses the editor responder. The terminal placement has surface ID 30. The `quickfix_drawer_action` GUI action (0x7D) carries `offer(u64) + kind(u8) + row(u32)`. Kind 0 closes the drawer and 1 visits the row with that ID; only a visit carries a nonzero row. The BEAM ignores an action whose offer is no longer the current list, so a click on a replaced list never visits another entry. Closing the drawer never clears the list.

### 0xB6 `gui_task_review`

Review is a special buffer with a native semantic pane on macOS and a tree on the terminal. The editor owns its document, cursor, folds, selection and decisions. The frontend uses the matching committed window for placement, scroll anchor, logical row visibility and input focus. The source pane remains an ordinary editor window.

This `len32` command carries `window_id(u16) + generation(u64) + offer(u64) + selected_line(u32) + closed_groups + replace_nodes(u8) + nodes`. Window and generation zero hide the mounted Review, with no offer, selection, groups or nodes. Selected line `0xFFFFFFFF` means no change is selected. A keyframe or new generation replaces the resident document; changes of selection or disclosure send the same generation with an empty node array. Closed groups are a `u32` count followed by their logical start lines (`u32` each). The independent decision offer changes when the exact eligible target changes.

Each node carries an opaque stable ID, optional parent ID (both `string16`), kind (`u8` enum), logical line (`u32`), flags (`u8`, bit 0 expandable, bit 1 new file), and a `u16`-counted field array. Fields carry role and state (`u8` each), action kind (`u8`), inclusive/exclusive UTF-8 byte bounds (`u32` each) and display text (`string32`). Stationary header and action nodes use reserved logical IDs starting at `0xFFFFFFF0`; these are semantic chrome, not duplicate buffer rows. Body lines start at zero and use the ordinary editor's logical range and fold mapping. The vocabulary is declared in `protocol_schema.toml`.

The `task_review_action` GUI action (`0x80`) carries `window_id(u16) + generation(u64) + offer(u64) + kind(u8)`. Kind 0 presses a displayed field (`line(u32) + field_index(u16)`, zero-based). Kinds 1, 2 and 3 invoke Keep, Reject and Keep All on the exact decision offer, with no trailing fields. Kind 4 supplies a positive measured column and body-row count (`u16` each) with offer zero. The editor rejects obsolete document identity or decision offers before any focus or data mutation. A fit report applies only to the mounted Review pane; it excludes stationary chrome and does not set scroll position.

### 0xAC: gui_tasks_drawer

`*minga-tasks*` lists every task Minga is working on, so one place can show and answer all of them. The BEAM decides every word, the order (needs-you first), the selection, each row's actions and the drawer's views; frontends lay it out by the "Drawer" and "List row" anatomy in `docs/design/anatomy.md` and draw the state marks from the design tokens.

The envelope is `opcode(1) + payload_length(4, big-endian) + payload`, with the fields generated from `docs/protocol_schema.toml`: `visible(1) + focused(1) + name(string8) + title(string16) + note(string16) + counts(u8 count of state(1) + count(2)) + hints(u8 count of key(string8) + label(string16)) + rows(u16 count of row) + view(1) + view_title(string16) + view_lines(u16 count of string16) + view_offset(2) + prompt(string16) + has_empty(u8) + empty(empty_list) + key_offer(u64)`. A row is `id(string8) + depth(1) + flags(1) + state(1) + title(string16) + words(string16) + age(string8) + detail(u8 count of string16) + actions(u8 count of key(string8) + label(string16)) + approval_offer(u64)`.

- `state` is the design-token state wire byte (`docs/design_tokens.toml`, `[[states]].wire`); `0` is no state.
- Row flags: bit 0 marks the last subagent of its task (draw `└─`), bit 1 the selected row.
- `note` names a drawer this one hid ("Messages hidden · q returns"); `prompt` is a question the drawer is asking (a stop to confirm). Both are empty when there is none.
- `view` is `0` for the list, `1` for the selected request's diff and `2` for a task's output; a diff or output shows `view_title` over `view_lines` from `view_offset`.
- A hidden drawer sends `visible = 0` and empty fields.
- `approval_offer` names the request shown by that row, not the row itself. `key_offer` names the request shown by the selection or open diff, or the separate Stop confirmation. Zero indicates no decision offer. A diff cannot show a replacement request.

The terminal reserves the drawer's rows: the Go frontend draws it in the `tasks_drawer` surface placement, numeric ID 28, a real split above the timeline and footer. Native frontends draw it as a view beneath the editor, so the reported grid shrinks. The frontend sends the hit row and its displayed offer for a click, or the raw key and the committed key offer when `gui_focus_owner` assigns Tasks the keyboard (surface 14). The BEAM resolves the key binding and rejects missing or stale offers for decisions.

### 0xAE: gui_agent_queue

The conversation queue sits above the composer. The BEAM ships all pending and recently removed messages, even if only a few rows fit. The frontend owns the block height and local scroll offset. Keyboard focus is the `gui_focus_owner` surface `15` with the editor-view responder, not the composer.

The envelope is `opcode(1) + payload_length(u32) + payload`. A hidden queue sends exactly `visible = 0` and nothing else. A visible queue sends these fields in order, with big-endian numbers:

| Field | Encoding |
|---|---|
| Visibility, focus | `visible(u8) = 1 + focused(u8)` |
| Conversation | `workspace_id(u32) + record_id(string16)` |
| Header | `title(string16) + summary(string16) + removed_note(string16)` |
| Selection | `selected_id(u64)`, `0` for no pending selection |
| Hints | `count(u8)` then `action(u8) + key(string8) + label(string16)` for each |
| Pending and removed lists | Each has its own `count(u8)`, then `id(u64) + revision(u64) + kind(u8) + label(string8) + preview(string16) + attachment_count(u16)` per row |
| Empty state | Shared `empty_list`; a blank title means absent |

Row kind is `0` for steering and `1` for a future turn. A row's label is display text, never an activation target. `agent_queue_action` carries the exact conversation, selected or clicked pending row, and the removed row to put back. Follow the selected pending row when its identity changes. Wheel movement within the block is local and does not scroll the transcript.

### 0xAF: gui_subagent_peek

The parent remains an ordinary Agent conversation. This `len32` command adds Started-row offers and at most one child pane. The full fields and lengths are in `docs/protocol_schema.toml`. The parent window ID and each step's transcript entry ID identify where the BEAM offered the action. The child token, not its title or sibling index, identifies the exact invocation.

The pane names both window rectangles and carries the immutable result separately from live activity. Flag bits `0` through `4` mean focused, composer editing, Brief open, send pending, and Result present. Cursor coordinates are a zero-based line and UTF-8 byte column.

### 0xB0: gui_subagent_peek_transcript

The child uses the `gui_agent_transcript` payload (0x86) with its own epoch and base. When a frame changes or closes the pane token, the frontend drops the previous child store. A new child may be visible with no transcript while its reader attaches. Its first transcript update must be a full replace, even if its epoch and message IDs match the previous child. The BEAM sends changed peek metadata before its child transcript update, and a rejected frame changes neither transcript.


### 0x79 — gui_gutter_separator

Gutter separator column position and color.

```
opcode(1) + col(2) + r(1) + g(1) + b(1)
```

`col` is the cell column at the right edge of the gutter (0 = no separator visible). Color is 24-bit RGB.

### 0x7A — gui_cursorline

Cursorline highlight row and background color for native rendering.

```
opcode(1) + row(2) + r(1) + g(1) + b(1)
```

`row` is the 0-indexed screen row where the cursorline should be drawn. `row = 0xFFFF` means no cursorline (disabled or inactive window). Color is 24-bit RGB.

The GUI frontend draws the cursorline as a full-width colored rectangle behind the text on this row. This replaces the TUI approach of prepending a full-width space fill draw to paint the background.

### 0x7B — gui_gutter (sectioned format)

Structured gutter data for line numbers, signs, and authorship. Each editor pane receives its own window ID and screen position. The sectioned envelope is `opcode(1) + section_count(1) + sections...`. Each section starts with `id:u8 + size:u16`.

| Section ID | Name | Content |
|-----------|------|--------|
| 0x01 | Window | window_id, content_row, content_col, content_height, is_active, content_width |
| 0x02 | Config | cursor_line, line_number_style, line_number_width, sign_col_width |
| 0x03 | Entries | entry_count + entries (positional per entry) |
| 0x04 | Resident | content_epoch:u32, line_count:u32, retain_overrides:u8 |
| 0x05 | Resident overrides | entry_count:u16 + gutter entries, repeated as needed |
| 0x06 | Authorship revision | kind:u8, base_revision:u64, revision:u64 |
| 0x07 | Authored regions added | region_count:u16 + authored regions, repeated as needed |
| 0x08 | Authored regions removed | region_count:u16 + authored regions, repeated as needed |
| 0x09 | Cursor diagnostic | message:string16, present only when the active window has a cursor-line diagnostic |
| 0x0A | Diagnostic overview | revision:u64, retain:u8; present only when the document has diagnostics (protocol_version 74) |
| 0x0B | Diagnostic overview marks | mark_count:u16 + marks, each line:u32 + severity:u8, repeated as needed |
| 0x0C | Selected Review row marks | mark_count:u16 + marks, each visual row_id:u64 + kind:u8 (1 removed, 2 added), repeated as needed |

```
opcode(1) + window_id(2) + content_row(2) + content_col(2) + content_height(2) + is_active(1) + content_width(2)
+ cursor_line(4) + line_number_style(1) + line_number_width(1)
+ sign_col_width(1) + line_count(2) + entries...

Per entry:
  buf_line(4) + display_type(1) + sign_type(1) + fold_end_line(4)
```

`window_id` identifies the corresponding `gui_window_content` (0x80). `content_row` and `content_col` give the zero-based screen origin of the window's content area; `content_height` and `content_width` are its size in rows and columns. The frontend clips gutter effects to that pane. `is_active` is 1 for the focused window. `cursor_line` is the zero-based source line. `line_number_width` reserves the line-number cells, including one spacing cell when numbers are shown. `sign_col_width` reserves 0 cells for no signs, 2 for signs, or 3 for signs and a dedicated fold control. Render the number first, then the fold control if present, then the sign and the authorship mark nearest the text. The dense `line_count` is the number of visible entries. `fold_end_line` is the inclusive zero-based source end line, or `0xFFFFFFFF` when there is no fold range.

Content header flags `0x04` and `0x08` mark a resident row store: the complete document in visual-row order. A row's current buffer line is the sum of the source-line counts of the rows before it (see [the resident source-line rule](#resident-source-lines)); embedded `buf_line` positions on retained payloads are historical after structural splices. Frontends validate splice bounds, identity, and counts and project current positions from the counts without rewriting retained rows. Windowed stores keep explicit buffer-line positions and ordering checks. Each full `0x80` snapshot replaces the row-store mode, including windowed-to-resident promotion within the same durable content epoch. `A1` and `A2` deltas inherit the committed mode and cannot change it. In a final resident store the source-line counts sum to `viewport.total_lines` and the row count equals `viewport.total_visual_rows`, even when the gutter is hidden. Flag `0x04` claims an unwrapped presentation, so a `wrap_continuation` row under it rejects the frame.

Resident gutters use sections `0x04` and `0x05` instead of dense section `0x03`. They require a complete resident row store and use its source-line extent, not its visual row count. For example, a three-line buffer that wraps to five visual rows still sends `line_count = 3`. Every source line below `line_count` has an implicit normal entry with no sign or fold. Overrides carry the complete set of exceptional entries, keyed by source line. Each section payload is limited to 65,535 bytes; producers split larger override sets into repeated `0x05` chunks without dropping entries.

`retain_overrides = 0` replaces the exceptions and requires at least one `0x05` section, including an explicit zero-count section to clear all exceptions. `retain_overrides = 1` carries no `0x05` section and retains the previously committed exceptions. Producers may retain only after the snapshot frame has been acknowledged. Frontends reject mixed dense/resident entries, malformed chunks, duplicate or out-of-range exception lines, and missing replacement sections.

The frame transaction checks the gutter's window, epoch, and source-line count against the final staged resident presentation. Retention additionally requires an exact match to the previously committed resident gutter and is invalid in a recovery keyframe. A rejected frame publishes neither its text nor its gutter. A new epoch, changed source-line count, or recovery sends a replacement snapshot. The sparse gutter is independent of text insertion payloads; an empty text delta never means an empty gutter.

Authorship has its own revision because Keep changes the gutter without changing file bytes. A snapshot (`kind = 0`) carries a nonzero revision, a zero base, and the complete region set in `0x07`. No `0x07` sections means the set is empty. Retain (`kind = 1`) requires equal nonzero base and revision and has no region sections. A patch (`kind = 2`) carries a nonzero base and a strictly newer revision, then exact removals and additions. Both reference the previous committed resident gutter with the same window and content epoch. An unacknowledged base or a recovery keyframe uses a snapshot. Invalid references reject the frame without replacing its text, signs, or authorship.

Each authored region is `role:u8 + unit:u64 + first_line:u32 + first_column:u32 + last_line:u32`. Lines are inclusive and zero-indexed. The first column is a zero-indexed source byte offset. Pending text (`role = 0`) and a pending deletion (`role = 1`) carry a nonzero whole-unit ID. A deletion spans one source line and marks an anchor, not visible text. Kept (`role = 2`), human (`role = 3`), and shared replacement (`role = 4`) strands carry unit zero and have no review action. A shared replacement draws both strands even when the human edit covers all pending text on its line. If a pending head is still present, it keeps its identity. Frontends use the current presentation transform to draw these facts, including a pinned head at the gutter top when the first visible code row continues an earlier region.

Review row marks are a complete sparse replacement scoped to the exact window's committed visual row IDs. The absence of section `0x0C` clears the marks. Removed virtual rows carry no source lines and show a minus glyph rather than a line number; added rows retain their source line numbers in the added colour. These marks do not create source positions, review offers, or clickable ribbon heads. Authorship remains independently revisioned as above.

The scrollbar uses pane viewport geometry plus the frontend's local scroll transform. Gutter entries identify document lines and must never supply viewport position.

The cursor diagnostic updates independently of retained signs and authorship. Its message is one line of UTF-8 (at most 4096 bytes, no control characters) and applies to `cursor_line` in the same active gutter command. In a resident gutter, that line must be below `line_count`. Omitting section `0x09` clears the message, even when `retain_overrides = 1`. The frontend draws it after the last text segment of that source line or its visible fold header, clipped to the pane. It does not put the message into the resident text or move the cursor.

The diagnostic overview is the whole document's diagnostics for the native scrollbar, in windowed and resident panes alike: one mark per source line where a diagnostic starts, with the most severe severity there (0 error, 1 warning, 2 info, 3 hint), in strictly ascending line order across all `0x0B` chunks. `revision` is the diagnostics publication the marks come from and is never zero. `retain = 0` replaces the window's committed overview and requires at least one `0x0B` section; `retain = 1` carries none and keeps the committed overview of the same window and revision, which producers send only after the frame that carried the snapshot was acknowledged. A retain that names another revision, or a window with no committed overview, rejects the frame. Omitting `0x0A` clears the overview. A mark's line can lie past the current line count when the publication predates an edit; the frontend places it on the last line. The Go TUI validates these sections and draws nothing from them: the terminal keeps underlines, `]e` / `[e` and the Diagnostics drawer instead.

Line number style values:
| Value | Style |
|-------|-------|
| 0 | hybrid (relative + absolute on cursor line) |
| 1 | absolute |
| 2 | relative |
| 3 | none (line numbers hidden) |

Display type values:
| Value | Type |
|-------|------|
| 0 | normal line |
| 1 | fold start |
| 2 | fold continuation |
| 3 | wrap continuation |
| 4 | fold open |
| 5 | blank gutter row |

Sign type values:
| Value | Sign |
|-------|------|
| 0 | none |
| 1 | git added |
| 2 | git modified |
| 3 | git deleted |
| 8 | annotation |
| 9 | git removed |

Values 4 to 7 and 10 were diagnostic signs; protocol_version 74 retired them, because diagnostics never take the sign column (`docs/design/marks.md`, "Diagnostics"). They are underlines in the text and marks on the native scrollbar (sections `0x0A` and `0x0B`). The GUI frontend renders line numbers natively using its font engine, computing relative/absolute display from `buf_line` and `cursor_line`. Git added, modified, and deleted signs are drawn as colored bars; git removed signs are rendered as `-` text for diff-view removed lines. Fold indicators render in the dedicated fold column: a solid `▸` on every `fold_start` entry, and a solid `▾` on a `fold_open` entry only when its `buf_line` is `cursor_line` (macOS also shows it while the pointer is over the gutter). A `fold_open` entry keeps its click target whether or not its mark shows. Both frontends order the gutter number, sign, fold column. On macOS the fold column is the last of the `sign_col_width` cells, after the line numbers and the sign, and it is the cell the window geometry's `fold_control` hit region names; the TUI spends the gutter's last cell on the padding before the text (where the authorship twist draws), so its fold column is one cell earlier, right after the sign, whose glyph keeps the same cell as on macOS. Blank gutter rows and wrap continuations do not render line numbers.

This opcode carries the authoritative semantic line-number, sign, and fold-entry path. The BEAM builds and encodes that model and retains shared gutter geometry helpers; the macOS GUI and Go TUI render the entries directly, with no gutter cell draws emitted.

### 0x7F — gui_minibuffer

Native minibuffer state with inline completion candidates. Replaces the cell-grid minibuffer row for GUI frontends. The input bar shows the prompt, typed text, and cursor; the candidate list (when present) expands above it.

```
When visible:
  opcode(1) + 1(1) + mode(1) + cursor_pos(2)
  + prompt_len(1) + prompt(prompt_len)
  + input_len(2) + input(input_len)
  + context_len(2) + context(context_len)
  + selected_index(2) + candidate_count(2) + total_candidates(2) + candidates...
  + generation(4) + candidate_ids...

Per candidate:
  match_score(1) + label_len(2) + label(label_len) + desc_len(2) + desc(desc_len)
  + annotation_len(2) + annotation(annotation_len)
  + match_position_count(1) + match_positions(match_position_count * 2)

Per candidate ID (same order as candidates):
  id_len(2) + id(id_len)

When hidden:
  opcode(1) + 0(1)
```

Mode values:

| Value | Mode | Prompt Example | Has Cursor | Context Example |
|-------|------|----------------|------------|-----------------|
| 0 | command | `:` | yes | (empty) |
| 1 | search_forward | `/` | yes | `"3 of 42"` |
| 2 | search_backward | `?` | yes | `"3 of 42"` |
| 3 | search_prompt | `"Search: "` | yes | (empty) |
| 4 | eval | `"Eval: "` | yes | (empty) |
| 5 | substitute_confirm | `"replace with foo?"` | no | `"y/n/a/q (2 of 15)"` |
| 6 | extension_confirm | (plugin prompt) | no | (empty) |
| 7 | describe_key | `"Press key: "` | no | (accumulated keys) |
| 8 | delete_confirm | `"Delete 'file.txt'? (y/n)"` | no | (empty) |
| 9 | reserved | | | |
| 10 | text_prompt | `"Add project: "` | yes | (empty) |

`cursor_pos` is the 0-indexed character position within `input` for the beam cursor. `0xFFFF` means no cursor (prompt-only modes 5-9). `context` is right-aligned supplementary text. `match_score` is 0-255 fuzzy match quality. `candidate_count == 0` naturally represents "input visible, no completions."

Command candidates use their complete candidate text as `id`. The owning command-completion overlay advances `generation` when input changes and when the overlay reopens. Activate a candidate with `semantic_item_activate` surface 4, intent 1, and the observed generation and ID. Do not derive a target from `selected_index`.

### 0x80 — gui_window_content (len32 sectioned format)

Semantic rendering data for a buffer window. Replaces draw_text commands for buffer content. The BEAM pre-resolves all layout (word wrap, folding, virtual text splicing, conceal ranges) and all styling (syntax highlighting colors). The frontend renders directly from this data via CoreText, with selection/search/diagnostics as overlay quads (not baked into text colors).

A full 0x80 message is sent for the first frame, epoch changes, full refreshes, and recovery frames. Cursor-only frames may use `gui_window_overlay_delta` (0xA0), while viewport and visible-row snapshots may use 0xA1 or 0xA2. Agent chat windows do not use this opcode. Uses len32 command framing and u32 section lengths: `opcode(1) + payload_len(4) + section_count(1) + sections...`. Each section is `section_id(1) + section_len(4) + payload(section_len)`.

| Section ID | Name | Content |
|-----------|------|--------|
| 0x01 | Header | window_id, flags, cursor_row, cursor_col, cursor_shape, scroll_left, content_epoch |
| 0x02 | Rows | row_count + rows (positional per row with spans) |
| 0x03 | Selection | selection_type + coordinates |
| 0x04 | SearchMatches | match_count + matches |
| 0x05 | Diagnostics | range_count + diagnostic ranges |
| 0x06 | DocumentHighlights | highlight_count + highlights |
| 0x07 | LineAnnotations | annotation_count + annotations |
| 0x08 | PaneGeometry | window-scoped pane geometry, viewport summary, gutter metrics, and hit regions |
| 0x09 | Cursorline | window-local cursorline row and background color |
| 0x0A | ScrollPresentation | metadata for safe client-local presentation scrolling and reconciliation |
| 0x0C | Accessibility | BEAM-owned pane generation, UTF-16 cursor and selection ranges, and label |
| 0x0D | HiddenRows | range_count + ranges of store rows closed folds hide, only in an unwrapped resident store (protocol_version 66; see [Resident source lines](#resident-source-lines)) |
| 0x0E | FileIdentity | Focus, modified state and display names for the pane title and split label (protocol version 69). |

```
opcode(1) + payload_len(4) + section_count(1) + sections...

Each section:
  section_id(1) + section_len(4) + payload(section_len)

Header section:
  window_id(2) + flags(1) + cursor_row(2) + cursor_col(2) + cursor_shape(1) + scroll_left(2) + content_epoch(4)

Flags:
  bit 0: full_refresh (1 = all rows changed, 0 = incremental)
  bit 2: resident rows (a row's source line is the sum of the source-line counts before it; full 0x80 replaces mode, A1/A2 inherit it)
  bit 1: cursor_visible (1 = show cursor, 0 = hide cursor)
  bit 3: resident rows with wrapped presentation (mutually exclusive with bit 2; same source-line rule; full 0x80 replaces mode, A1/A2 inherit it)

Cursor shape: 0 = block, 1 = beam, 2 = underline

scroll_left: horizontal scroll offset in display columns. When > 0, the frontend
shifts line textures and overlay quads left by scroll_left * cell_width so that
content past the viewport's left edge becomes visible. The gutter stays fixed.

content_epoch: BEAM-authored version for retained frontend resources owned by this window. A frontend must discard retained row state for a window when the epoch changes or when `full_refresh` is set.

Per visual row:
  row_type(1) + row_id(8) + buf_line(4) + content_hash(4) + source_lines(4) + text_len(4) + text(text_len) + span_count(2) + spans...

Row types:
  0 = normal, 1 = fold_start, 2 = virtual_line, 3 = block_decoration, 4 = wrap_continuation

source_lines (protocol_version 64): the number of buffer lines a row stands for. Every full row carries it, in every store mode.
  normal = 1; wrap_continuation, virtual_line and block_decoration = 0.
  fold_start in a windowed or wrapped resident store = at least 1 and at most 67,108,862: the header's own line plus the lines the closed fold hides. Lines hidden by the fold have no rows.
  fold_start in an unwrapped resident store (header flag 0x04, protocol_version 66) = exactly 1. Every hidden line keeps its own row, and section 0x0D hides it.
  A decoder rejects a row whose count does not fit its row type and store mode.

content_hash covers what a row reference (`row_id + content_hash`) leaves out and the row id does not fix: the text, the spans, and a fold_start row's source_lines. A row id never changes its row type, so two rows with the same row_id and content_hash are the same row.

Per highlight span:
  start_col(2) + end_col(2) + fg(3) + bg(3) + attrs(1) + font_weight(1) + font_id(1)

Attrs bits: 0=bold, 1=italic, 2=underline, 3=strikethrough, 4=curl_underline

Span columns are in display column coordinates (CJK/fullwidth = 2 columns).
Colors are pre-resolved 24-bit RGB from the BEAM's theme/highlight resolver.
A `bg` of 0 means no span background. A nonzero `bg` paints the span's whole column range, including columns past the end of the row text; foreground and attributes apply only to text. The staged Diff Review uses this to tint added, removed, and hunk-header rows to the pane edge while keeping syntax foreground colors.

Selection section:
  selection_type(1): 0=none, 1=char, 2=line, 3=block
  If type != 0: start_row(2) + start_col(2) + end_row(2) + end_col(2)
  All coordinates are display-relative (within the window's content area).

Search matches section:
  match_count(2)
  Per match: row(2) + start_col(2) + end_col(2) + is_current(1)

Diagnostic ranges section:
  diag_count(2)
  Per range: start_row(2) + start_col(2) + end_row(2) + end_col(2) + severity(1)
  Severity: 0=error, 1=warning, 2=info, 3=hint

Document highlights section:
  highlight_count(2)
  Per highlight: start_row(2) + start_col(2) + end_row(2) + end_col(2) + kind(1)
  Kind: 1=text, 2=read, 3=write, 4=hover source. Hover source segments follow reference highlights, are single-row and ordered by display row, and remain separate from resident text spans.

Line annotations section:
  annotation_count(2)
  Per annotation: row(2) + kind(1) + fg(3) + bg(3) + text_len(2) + text(text_len)
  Kind: 0=inline_pill, 1=inline_text, 2=gutter_icon
  fg/bg are 24-bit RGB. text is UTF-8, text_len is byte length.
  The frontend renders inline_pill as rounded-rect pills, inline_text as styled
  text after line content, and gutter_icon in the sign column.

Cursorline section:
  local_row(2) + r(1) + g(1) + b(1)

ScrollPresentation section:
  window_id(2) + flags(1) + anchor_top(4) + anchor_left(2) + anchor_visual_row_offset(2)
  + visible_start_line(4) + visible_end_line(4) + overscan_start_line(4) + overscan_end_line(4)
  + content_epoch(4) + layout_generation(4) + scroll_seq(4) + horizontal_pan_ack(4) + horizontal_pan_limit(2)

ScrollPresentation flags:
  bit 0: reset_required. The client must discard any local presentation offset, velocity, and reconciliation target before using this frame as a new anchor.
  bit 1: effective wrapping is active. If the store is windowed, whole-row vertical motion follows commits. Wrapped resident stores can present it locally.
  bit 2: the BEAM accepts horizontal pan intents for this pane. False for wrapped panes and non-buffer surfaces.

Pane geometry section:
  window_id(2)
  total_rect(8) + content_rect(8) + text_rect(8) + gutter_rect(8) + clip_rect(8)
  viewport_top(4) + viewport_left(2) + viewport_rows(2) + viewport_cols(2) + total_lines(4) + visual_row_offset(4) + total_visual_rows(4)
  line_number_width(2) + sign_col_width(2) + hit_region_count(1)
  Per hit region: kind(1) + rect(8) + window_id(2)

Rects are cell-space tuples encoded as row(2), col(2), width(2), height(2). Hit region kinds are 1=text, 2=gutter, 3=fold_control, 4=modeline, 5=divider, 6=status_bar and 7=pane_label. The label occupies one fitted row inside total_rect, outside content_rect. It does not scroll with the buffer. A click sends focus_window with the displayed window ID and accessibility generation, not a text event.

Accessibility label section:
  generation(8) + cursor_row(2) + cursor_utf16(4)
  selection_range_count(2)
  Per selection range: row(2) + start_utf16(4) + end_utf16(4)
  label_len(2) + label(label_len)
```

File identity section `0x0E` carries `flags:u8`, then three `string16` values: `basename`, `directory` and `qualifier`. The flags are `0x01` for focused, `0x02` for modified and `0x04` for a visible split label. A single window still carries its identity for the title. `directory` is the project-relative parent. `qualifier` is the shortest directory suffix needed to distinguish the open file from others with its basename. For `apps/api/config/config.exs` and `apps/web/config/config.exs`, a narrow label can use `api/config` and `web/config` without losing the distinction.

An `0x80` snapshot with no file identity clears the previous one. An `0xA1` or `0xA2` delta with no file identity retains it. To clear it in a delta, send zero flags and three empty strings. A focus or filename change must reach the frontend even when no document row changes; `0xA0` carries no file identity.

Review source section `0x0F` carries `ordinal:u32`, `total:u32` and the source file's exact absolute path (`string16`). Both counts are one-based in the task's pending review order, and the ordinal cannot exceed the total. It belongs only to the committed source pane. Zero counts and an empty path clear it; do not substitute `file_identity.qualifier` or infer an ordinal from the displayed text.

Terminal Review frame section `0x10` carries `flags:u8` followed by three `string16` values: `title`, `footer` and the compact `keys`. Flag `0x01` names a reserved frame, and `0x02` marks its focus. The outline uses the cells between `content_rect` and `total_rect`, never editable rows. Zero flags and empty strings clear the frame. Both Review sections clear when omitted from a full `0x80` snapshot, and retain when omitted from an `0xA1` or `0xA2` delta. `0xA0` carries neither.

Minibuffer mode `11` presents a Keep-all or Reject-all Review confirmation with the committed question and choices. The choice IDs and generation are the same semantic prompt activation contract as mode `10`; the new mode changes layout only.

The accessibility label names the pane's BEAM-owned buffer identity. It uses the buffer display name, a read-only suffix when applicable, and `[no file]` when the pane has no file identity. `generation` changes when a pane ID presents different content, so the BEAM can reject a queued native focus action for a stale pane lifetime. The cursor uses `0xFFFF` and `0xFFFFFFFF` when absent. Cursor and selection offsets are row-local UTF-16 boundaries resolved by the BEAM from the exact composed visual rows. This mapping covers zero-width tabs and does not ask native clients to reinterpret source positions. Native frontends expose one virtual text area for each visible pane. They derive its value, selection, bounds, and active-pane state from the exact visible presentation snapshot, never from a newer committed but unpresented frame. The editor container is an accessibility group and must not repeat the pane text.

For an unwrapped, windowed buffer, the source cursor position may also be present when only the committed horizontal clip hides the caret. It lets the frontend draw the caret if a local pan reveals it. The committed cursor-visibility flag remains unchanged.

The `ScrollPresentation` section is the shared contract for local scroll feel (an **offset transform** in the local-presentation taxonomy; see ARCHITECTURE.md "Frontend-local interaction state"). The BEAM commits an anchor (`anchor_top`, `anchor_left`, `anchor_visual_row_offset`) and identifies its basis with the frame transaction, `content_epoch`, row IDs/content hashes, and `layout_generation`. The frontend may keep discardable local offsets, velocity, or a pending reconciliation target. A changed content or layout basis invalidates those offsets. An anchor change on the same basis can instead acknowledge scroll intent, as described below. The visible and overscan line ranges are half-open: `start_line <= line < end_line`. Local scrolling must stay inside `clip_rect` and must not expose uncached rows outside `overscan_start_line..overscan_end_line`.

`scroll_seq` (#2661, #2652) is a monotonic scroll-authority sequence, additive to the reconciliation key above. It advances on either of two signals: (a) the BEAM commits a viewport top that differs from both the previous committed top and the frontend-reported free-scroll top (a genuine BEAM-initiated anchor move: a cursor-must-stay-visible re-attach, or a jump that moved the top); or (b) an authoritative viewport-jump command explicitly marked the window, which bumps even when the committed top is unchanged. Always-authoritative commands (view centering `zz`/`zt`/`zb`, line/page scrolls `ctrl-e`/`ctrl-y`/`ctrl-d`/`ctrl-u`/`ctrl-f`/`ctrl-b`, document jumps `gg`/`G`, goto-line, search cancel) mark at dispatch; failable jumps (search hits `n`/`N`/`/`/`?`, mark jumps `'`/`` ` ``, bracket match `%`, the LSP goto family) mark only in their success branch, so a no-op (failed search, no matching bracket, unset mark, LSP miss) never discards a local offset. The authoritative set lives in `MingaEditor.Commands` (`@authoritative_scroll_commands`) plus those success-branch marks — that code, not this paragraph, is the source of truth. A frontend must discard its local offset whenever `scroll_seq` increases, even if `anchorTop`/`anchorLeft`/`layoutGeneration`/`contentEpoch` happen to be unchanged. This resolves the race where a BEAM-initiated jump lands on the same top the frontend was showing under its local offset (a `zz` while already centered, a search hit already on screen): the anchor-key check alone cannot tell that apart from a routine echo, but the explicit sequence bump does. A jump that also moves the top bumps `scroll_seq` exactly once. `H`/`M`/`L` are pure cursor motion within the visible screen and deliberately do not mark; they bump only through signal (a) when they move the committed top.

The reconciliation rules in this section are model-checked by `specs/scroll/Scroll.tla`, which runs every order of wheel input, keyboard jumps, resizes, edits above the view and frames against both the Swift and the Go rule. Its `findings/` configs record the orders that still move the view somewhere the user didn't put it.

**Free-scroll zone (#2661).** For a window with full-document residence (#2653/#2658), the frontend applies wheel/trackpad input as an immediate local pixel offset over the resident row textures on the same frame the input arrives, with no BEAM round trip on the render path. It reports scroll intent promptly on the existing scroll-intent channel (the `scroll_batch` opcode) so the BEAM can track cursor position and resolve viewport-relative commands (`H`, `M`, `L`, `zt`, `zz`, `zb`) against the reported top; because scroll reports and key events share the same ordered input channel, later commands always resolve against the most recent report. Every wheel/trackpad report is an *echo*: the committed top matches the top the frontend already reported, so it never advances `scroll_seq`. Wheel/trackpad scrolling is VSCode-style (#2684): it moves only the viewport and never the cursor, at any distance or velocity. The cursor may scroll out of view; when it does, the caret and cursorline disappear (see the cursorline note below) and the next cursor-moving keypress re-anchors the view via the existing cursor-follow. Explicit scroll commands (`ctrl-e`/`ctrl-y`, `ctrl-d`/`ctrl-u`/`ctrl-f`/`ctrl-b`, `zz` family) keep their vim cursor semantics; only wheel/trackpad input is viewport-only. Because the committed top always equals the reported top, `scroll_seq` stays put — advancing it on every wheel frame would prescribe a frontend discard per frame during a long scroll gesture, i.e. a re-anchor storm. Only BEAM-initiated anchor moves (jumps, `ctrl-d`/`ctrl-u`, `zz`, cursor-must-stay-visible re-attach) advance `scroll_seq`. This is windowed-window- and residence-off-safe: the free-scroll zone activates only where the BEAM's overscan range already covers the motion (`overscan_start_line..overscan_end_line`), which the existing local-offset compositor already gates on, so windowed windows and residence-off configurations keep today's behavior unchanged.

Horizontal gestures send `horizontal_pan` (0x12) with a pane ID, signed display columns, and a nonzero intent sequence. The BEAM sets `anchor_left` and echoes the latest processed intent sequence in `horizontal_pan_ack` without moving the caret or advancing `scroll_seq`. Frontends keep the displayed position stable across intermediate echoes. They retire the offset when the latest sent intent is acknowledged, not merely when the echoed column matches the prediction. A BEAM re-anchor that changes either axis advances `scroll_seq` and discards the prediction.

The BEAM computes `horizontal_pan_limit` from the widest composed row in the visible pane, excluding overscan, and the usable viewport width. A terminal scrollbar leaves one fewer column for text. Both frontends use this limit for rightward prediction; the BEAM uses the same limit when committing a pan. If the limit shrinks below the current left column, a leftward gesture can still return progressively.

**Drag-defers rule (#2661).** During an active selection drag (left mouse button held down over buffer content, not a pane-divider or scrollbar-thumb drag), local presentation scrolling defers to BEAM-authoritative anchors: the frontend suppresses its local pixel offset and renders the plain committed frame instead. Drag-autoscroll (crossing the top/bottom edge while dragging a selection) is entirely BEAM-owned. Scroll-intent reports keep going out normally during a drag; only the local offset *presentation* is suppressed, so there is no visible conflict between the two scroll mechanisms. This means scrolling while dragging a selection intentionally feels heavier than free-scroll: it waits on the BEAM round trip rather than rendering locally on the same frame. That extra latency is by design (selection extent and autoscroll are BEAM-owned, so the frontend must not layer a local offset on top), not a bug to be "fixed" by re-enabling the local offset during a drag.

Pointer input during local scroll must be normalized through the current presentation transform before it is sent to the BEAM. If a frontend cannot normalize locally, it must carry enough frame and presentation-offset information in the input path before enabling local scroll. The BEAM continues to interpret input against its committed viewport and hit regions, so there is no undefined middle state for click, drag, wheel, or hover. This includes cursorline: the 0xA0 overlay delta's `local_row` is drawn through the same offset transform as text rows, so cursorline highlighting stays visually consistent with the live local scroll. When the cursor is scrolled outside the viewport, the BEAM encodes it as not-visible (the `cursor_visible` flag is clear and the `cursorline_present` flag is clear, so no `local_row` is sent); the caret and cursorline then simply disappear rather than clamping to an edge row, and reappear when the cursor's line scrolls back into view (#2684).

The scroll compositor state machine is: start with the last clean committed frame as the anchor, apply local presentation offsets only while the clip and overscan contract can cover the motion, send scroll intent to the BEAM (the `scroll_batch` opcode), reconcile toward the next committed anchor when a valid frame arrives, and reset immediately on `reset_required`, a newer `scroll_seq`, keyframe/base-frame mismatch, resize, file switch, edit/content epoch change, font or line-spacing change, wrapping/fold change, layout generation change, or any retained-row miss. Small drift may be smoothed by the frontend; structural invalidation must snap predictably to the committed BEAM frame.

The overscan range is BEAM-sized and never requested by the frontend. For a resident window (#2653/#2679) it spans the whole document, so a scroll can never outrun cached rows and the free-scroll zone always covers the motion. For the windowed remnant (wrapped buffers with folds or row decorations, buffers with block decorations, buffers over the residence budget, and the one pre-promotion arming frame) the BEAM emits the viewport plus a fixed overscan. There is no frontend-to-BEAM overscan-prefetch request and no velocity-adaptive refill: the `scroll_prefetch_hint` opcode (0x0A) and the velocity-aware overscan machinery were deleted in #2680 (epic #2652), because residence removes the runway-exhaustion problem and the surviving windowed cases either ignore overscan (wrapped with folds or decorations) or render a single idle first-paint frame (arming). A frontend that runs the windowed remnant out of cached rows still resets to the committed frame per the rules above; it just no longer asks for more overscan ahead of time. This scroll-path "no reconciliation, no prefetch" ruling is distinct from the content-addressed 0xA2 ref-miss recovery guard below, which stays in v1.

The frontend renders selection and search matches as Metal quads behind text (not baked into line textures). This enables zero re-rasterization when the selection changes. Diagnostic underlines are rendered as quads after text.

`row_id` is a BEAM-authored stable identity for the durable visual row, and each row ID must be unique within a window frame. `content_hash` is a per-row hash computed by the BEAM. The frontend keys retained CTLine textures by `window_id + content_epoch + row_id + content_hash`, so scrolling can reuse the same logical row even when its display row changes.

When `gui_window_content` is present for a window, the BEAM does not send draw_text commands for that window's buffer content. Overlays (hover popups, signature help) have dedicated GUI opcodes (0x81, 0x82) and are rendered natively by SwiftUI. Gutter data (0x7B) continues through its existing opcode, while cursor position and window-local cursorline are carried in gui_window_content section 0x09 or in overlay deltas (0xA0).

### 0xA0 - gui_window_overlay_delta

Retained update for a window's cursor, cursorline, and transient source highlight. The BEAM can send this without replacing durable rows. It may also send the same minimal payload as a liveness marker for an unchanged window, so the frontend does not prune retained content during clear-backed batches.

```
opcode(1) + window_id(2) + content_epoch(4) + flags(1) + cursor_row(2) + cursor_col(2) + cursor_shape(1) + optional_cursorline + accessibility_cursor_utf16(4) + optional_hover_source

Flags:
  bit 0: cursor_visible
  bit 1: cursorline_present
  bit 2: hover_source_present

Cursor shape: 0 = block, 1 = beam, 2 = underline

If cursorline_present:
  local_row(2) + r(1) + g(1) + b(1)

accessibility_cursor_utf16 is the BEAM-resolved row-local UTF-16 cursor offset. 0xFFFFFFFF means no accessible cursor.
```

The frontend applies the delta only when it already has `gui_window_content` for the same `window_id` and `content_epoch`. If the epoch is missing or stale, it ignores the delta and waits for the next full 0x80 refresh.

The accessibility cursor trailer is mandatory even for terminal consumers. Without hover source, A0 is exactly 17 bytes without cursorline and 22 bytes with cursorline. If bit 2 is set, the trailer is followed by the `0x06` document-highlight section payload (without its section header), containing the resident window's hover ranges. Each range is one committed viewport row. An absent payload clears the resident hover source. On windowed content the `0x06` section of the row update carries the source alongside any ordinary document highlights.

### 0xA1 - gui_window_viewport_delta and 0xA2 - gui_window_rows_delta

`gui_window_viewport_delta` (A1) remains a complete ordered row snapshot for viewport-only changes. `gui_window_rows_delta` (A2) evolves in protocol v11 to carry bounded structural splices. This is an evolution of A2, not a new opcode or semantic surface.

```
opcode(1) + section_count(1) + sections...

Each section is `section_id(1) + section_len(4) + payload(section_len)`. Decoders validate every declared section length before allocating or staging it.

Header section 0x01:
  window_id(2) + content_epoch(4) + flags(1) + cursor_row(2) + cursor_col(2) + cursor_shape(1) + scroll_left(2)

A1 Rows section 0x02 (complete snapshot):
  row_count(4) + row_entries...

Legacy protocol-v10 A2 Rows section 0x02 (complete snapshot, decode/replay only):
  row_count(4) + row_entries...

Protocol-v11 A2 RowSplices section 0x0B:
  base_row_count(4) + result_row_count(4) + splice_count(4) + splices...

Per splice:
  start_index(4) + delete_count(4) + insert_count(4) + insert_entries...

Per row or insert entry:
  entry_type(1)
  if entry_type == 0: row_id(8) + content_hash(4)
  if entry_type == 1: full row payload, same row encoding used by 0x80 section 0x02

Sections 0x03-0x0A and 0x0C:
  same selection, search, diagnostics, document highlights, annotations, geometry, cursorline, scroll-presentation, and accessibility sections used by 0x80

HiddenRows section 0x0D (protocol_version 66, unwrapped resident stores only):
  range_count(4) + ranges...
  Per range: start_row(4) + row_count(4)
```

Section 0x0D carries the same list on 0x80, A1 and A2: the store rows closed folds hide, as store indices in the store that results from the frame. Every row-carrying frame of an unwrapped resident window carries the whole list, and an absent section means no row is hidden. So a frame whose only change is the list is still an A2, with no splice if no row changed. The overlay delta (A0) never carries the list and leaves the retained one unchanged. A decoder rejects section 0x0D in a wrapped or windowed store. For example, one fold that hides store rows 11 to 30 is `0D 0000000C 00000001 0000000B 00000014`: section id, section length 12, one range, start row 11, row count 20.

A v11 producer emits section 0x0B for A2 and omits section 0x02. Decoders keep the v10 section 0x02 form for replay, but reject an A2 command that carries both forms. All splice coordinates address the same immutable base sequence. Splices must be strictly ascending and non-overlapping, each deletion must fit within `base_row_count`, and applying the exact arithmetic `base - deleted + inserted` must equal `result_row_count`. Empty or trailing bytes, duplicate row identities, invalid buffer-line ordering, and malformed entry tags reject the staged frame.

The frontend applies a delta only when it has retained content for the same `window_id` and `content_epoch`, and its retained row count equals `base_row_count`. It validates all splices and resolves every ref by `row_id + content_hash` against the immutable base before mutating a staged store. A missing ref retains the typed `window_ref_miss` outcome. Any malformed splice reports `invalid_row_splice`; neither failure partially publishes the frame. A1 and full 0x80 remain complete snapshots.

### 0xA5 — gui_empty_state

The project home, `*home*` (#4056): the resting view a window shows when there is nothing to restore or when you press `SPC p h`. The header says where you are; sections list recent files (or recent projects outside a project), Minga's tasks with their states, and the next actions with chords resolved from the user's live keymap. Both frontends lay it out as a left-aligned resting view in place of window content while it is visible. Activation is echoed back with the `empty_state_activate` gui_action (0x07 sub-opcode 0x5B, payload string8 item id) so semantics stay BEAM-side.

```
opcode(1) + payload_len(2) + payload

Payload:
  version(1): 0 = hidden (payload ends here), 2 = visible (version 1 was the retired launchpad)
  title: string16 (project or folder name, "Minga" outside a project)
  path: string16 (home-relative root; empty outside a project)
  status: string16 (branch and change count, or why there is no project; may be empty)
  note: string16 (optional muted second line)
  focused_id: string8 (empty = no focus)
  section_count(1), per section:
    section_id(1): 1 = recent files, 4 = recent projects, 5 = Minga tasks, 6 = next actions
    title: string8
    empty: string16 (muted line shown when the section has no rows)
    item_count(1), per item:
      kind(1): 1 = recent_file, 2 = action, 4 = project, 5 = task
      id: string8
      label: string16
      detail: string16 (muted: a directory, a path, a state word)
      meta: string16 (muted trailing text, such as an age)
      jump_key: string8 (the number key that opens the row; empty = none)
      chord: string8 (the leader sequence an action runs, e.g. "SPC SPC")
      icon: string8 (Nerd Font glyph for file rows, may be empty)
      icon_color: u32 (0xRRGGBB, 0 = theme default)
      state: string8 (design-token state name for a task row, e.g. "needs_you"; empty otherwise)
```

The key column shows the jump key, the chord, or a task's state mark, at one fixed width per section. `focused_id` is authoritative; frontends may locally echo focus movement between frames but reconcile to it.

### 0x81 — gui_hover_popup

Native hover tooltip popup for LSP hover content. Sends parsed markdown content as styled segments so the GUI frontend can render with native text layout. Positioned at the anchor token; the frontend handles above/below flip logic.

```
opcode(1) + visible(1) + anchor_row(2) + anchor_col(2) + focused(1) + scroll_offset(2) + line_count(2) + lines...

Per line:
  line_type(1) + segment_count(2) + segments...

Per segment:
  standard: style(1) + text_len(2) + text(text_len)
  syntaxHighlighted: style(1=13) + fg_r(1) + fg_g(1) + fg_b(1) + flags(1) + text_len(2) + text(text_len)

Line types: 0=text, 1=code, 2=code_header, 3=header, 4=blockquote, 5=list_item, 6=rule, 7=empty

Segment styles: 0=plain, 1=bold, 2=italic, 3=bold_italic, 4=code, 5=code_block, 6=code_content, 7=header1, 8=header2, 9=header3, 10=blockquote, 11=list_bullet, 12=rule, 13=syntaxHighlighted

`syntaxHighlighted` carries a BEAM-resolved foreground color from the active theme. Its flags byte uses bit 0 for bold, bit 1 for italic, and bit 2 for underline. Frontends should render it with the same monospaced font as code content.

When visible=0, no further fields are sent. The frontend hides the popup.
When focused=1, the popup border uses the accent color and scrolling is enabled.
```

### 0x82 — gui_signature_help

LSP signature help popup showing the active function signature with parameter highlighting. Positioned above the cursor. Supports multiple overloaded signatures with cycling.

```
opcode(1) + visible(1) + anchor_row(2) + anchor_col(2) + active_signature(1) + active_parameter(1) + signature_count(1) + signatures...

Per signature:
  label_len(2) + label(label_len) + doc_len(2) + doc(doc_len) + param_count(1) + params...

Per parameter:
  label_len(2) + label(label_len) + doc_len(2) + doc(doc_len)

When visible=0, no further fields are sent. The frontend hides the popup.
The frontend highlights the active parameter (identified by `active_parameter` index) within the active signature's label string by matching the parameter label as a substring.
```

### 0x83 — gui_float_popup

Centered float popup window for buffer content (e.g. `*Help*`). The BEAM reads the buffer content and sends it as plain text lines. The frontend renders as a centered panel with a title bar and scrollable content.

```
opcode(1) + visible(1) + width(2) + height(2) + title_len(2) + title(title_len) + line_count(2) + lines...

Per line:
  text_len(2) + text(text_len)

Width and height are in cell units. The frontend converts to points using cell dimensions.
When visible=0, no further fields are sent. The frontend hides the popup.
```

### 0x84 — gui_split_separators

Split pane separator lines for Metal rendering. Sent as a Metal-critical command bundled with gutter, cursorline, and gutter separator. One message per frame when splits are active.

Vertical and horizontal separators mark the boundary between panes. They carry geometry only. Each pane owns its name through window section `0x0E`, so changing focus does not move a name onto another pane's divider.

```
opcode(1) + border_color_rgb(3) + vertical_count(1) + verticals... + horizontal_count(1) + horizontals...

Per vertical:
  col(2) + start_row(2) + end_row(2)

Per horizontal:
  row(2) + col(2) + width(2)

border_color_rgb is 24-bit RGB from theme.editor.split_border_fg.
When no splits are active, the BEAM sends counts of 0 for both separator types.
```

### 0x85 — gui_git_status

Git status panel data for both sidebars, plus remote operation feedback used by the sidebar and status bar.

```
opcode(1) + repo_state(1) + syncing(1) + ahead(2) + behind(2) + branch_len(2) + branch(branch_len) + entry_count(2) + entries... + toast_present(1) + toast? + entry_base_path_len(2) + entry_base_path(entry_base_path_len) + last_commit_message_len(2) + last_commit_message(last_commit_message_len) + stash_count(2) + terminal_cursor(4) + terminal_collapsed(1) + panel_id(8) + commit_target_id(8) + empty_list

Per entry:
  path_hash(4) + section(1) + status(1) + path_len(2) + path(path_len)

Toast when toast_present == 1:
  level(1) + action(1) + msg_len(2) + msg(msg_len) + toast_id(8)
```

`repo_state`: 0 = normal, 1 = not_a_repo, 2 = loading.
`entry_base_path`: absolute base path for the displayed entry paths. This is usually the project root, and can differ from the repository root in monorepos.
`syncing`: 1 while a git remote operation is in flight, otherwise 0.
`section`: 0 = staged, 1 = changed, 2 = untracked, 3 = conflicted.
`status`: 0 = unknown, 1 = modified, 2 = added, 3 = deleted, 4 = renamed, 5 = copied, 6 = untracked, 7 = conflict.
`level`: 0 = success, 1 = error.
`action`: 0 = none, 1 = pull_and_retry.
`toast_id`: identifies the exact toast that offered the action. Send this identifier when activating Pull & Retry; the editor rejects an action from a replaced toast.
`stash_count`: number of stashes in the repository. It must fit the u16 carrier; an out-of-range value rejects the frame before any bytes reach the frontend. Frontends should show it only when greater than zero.
`terminal_cursor`: zero-based row in the terminal list, including section headers. The display order is Conflicts, Staged, Changes, Untracked, omitting empty sections.
`terminal_collapsed`: one bit per section ID. A collapsed section shows its header but not its entries. The native sidebar ignores these two terminal fields.
`panel_id`: identifies the installed panel's displayed status snapshot. Zero means no installed panel. A status refresh retires the previous ID. A frontend sends the ID from the frame that offered the action, including actions offered before a confirmation dialog opened.
`commit_target_id`: identifies the commit draft's repository and branch within the installed panel. It stays stable across status-only refreshes, but changes on branch changes or panel replacement. The frontend retains a local draft for this target and sends the current, displayed `panel_id` when submitting it. Zero means no installed panel.

`empty_list` (see gui_picker) is always present. A clean tree (normal repository, no entries) fills it: "Nothing to commit on main." with the Done glyph, a why line that counts the commits waiting on each side, and the next steps in the panel's own keys, the one that moves waiting commits first (Push `P`, Pull `l`, Fetch `f`). Any other state sends it with an empty title, and frontends draw nothing for it. j/k move `selected` and ↩ runs it; a click sends `execute_command` (0x16) with the action's id.

When the git status panel is closed, the BEAM sends `repo_state = not_a_repo`, no entries, and an empty `entry_base_path` as the hide signal. A non-git project opened in the Source Control tab also uses `repo_state = not_a_repo`, but includes the project root so the frontend can show the native "Not a git repository" empty state instead of hiding the panel. The frontend should still copy `syncing` and `toast` so remote operation feedback remains accurate while the panel is hidden.

### 0x86 — gui_agent_transcript

Resident agent-chat transcript stream (#2654). Carries the conversation as resident data so a frontend scrolls it from local state without a BEAM round-trip, decoupled from the `gui_agent_chat` (0x78) chrome model. Framing is `len32` (opcode + u32 payload length), so the payload can exceed 64KB and any frontend that recognizes the opcode sizes and skips it via the schema's generated `command_size`. Message bodies use the shared agent-chat message body codec.

The semantic-model builder scopes the resident set by `display_start_index` and bounds it with `agent_transcript_resident_max_bytes` as a contiguous most-recent suffix. It retains every selected message whole, and the `truncated` flag signals when older complete messages sit outside the window. The GUI adapter serializes that selected model exactly and never applies its own cap.

```
opcode(1) + payload_len(4) + payload

payload:
  version(1) = 1
  mode(1)              # 0 = full_replace, 1 = append
  epoch(4)
  truncated(1)         # 1 when older messages sit outside the resident window
  # full_replace (mode 0):
  count(4)
  # append (mode 1):
  trim_front(4)        # leading messages evicted from the store front this delta
  base_count(4)        # unchanged leading messages of the remainder to keep
  count(4)
  # both modes:
  count * message

message:
  id(4) + body_len(4) + body(body_len)   # body is the shared agent-chat message codec
```

Typed body payloads:
```
0x01 (user):      type(1) + text_len(4) + text
0x02 (assistant): type(1) + text_len(4) + text
0x03 (thinking):  type(1) + collapsed(1) + text_len(4) + text
0x04 (tool_call): type(1) + status(1) + error(1) + collapsed(1) + duration_ms(4) + name_len(2) + name + summary_len(2) + summary + state(1) + step_len(2) + step + result_len(4) + result + auto_approved(1) + optional tool_preview_payload
0x05 (system):    type(1) + level(1) + text_len(4) + text
0x06 (usage):     type(1) + input(4) + output(4) + cache_read(4) + cache_write(4) + cost_micros(4)
0x07 (styled_assistant): type(1) + line_count(2), per line: run_count(2), per run: text_len(2) + text + fg(3) + bg(3) + flags(1), and if flags bit 0x08 is set: url_len(2) + url. Link URLs are limited to http, https, and mailto.
0x08 (styled_tool_call): type(1) + status(1) + error(1) + collapsed(1) + duration_ms(4) + name_len(2) + name + summary_len(2) + summary + state(1) + step_len(2) + step + line_count(2), per line: run_count(2), per run: text_len(2) + text + fg(3) + bg(3) + flags(1), and if flags bit 0x08 is set: url_len(2) + url, auto_approved(1) + optional tool_preview_payload. The summary uses a UTF-8-safe preview budget so the styled payload and appended auto-approval/preview bytes still fit. Link URLs are limited to http, https, and mailto.
0x09 (approval_tool_call): type(1) + status(1) + name_len(2) + name + summary_len(2) + summary + tool_call_id_len(2) + tool_call_id + session_id_len(2) + session_id + request_id_len(2) + request_id + preview_kind(1) + preview_line_count(2), per line: line_len(2) + line
0x0A (assistant_markdown): type(1) + block_count(2) + blocks...
0x0B (tool_call_with_retained_output): type(1) + retained_output_offer(16) + fields from `0x04` after its type byte.
0x0C (styled_tool_call_with_retained_output): type(1) + retained_output_offer(16) + fields from `0x08` after its type byte.
0x0D (tool_call_with_folder_recovery): type(1) + folder_recovery_offer(16) + action_label(string16) + key_hint(string16) + fields from `0x04` after its type byte.
0x0E (tool_call_with_source): type(1) + source_offer(16) + source_label(string16) + retained_output_present(1: 0/1) + retained_output_offer(16 if present) + fields from `0x04` after its type byte.
0x0F (styled_tool_call_with_source): type(1) + source_offer(16) + source_label(string16) + retained_output_present(1: 0/1) + retained_output_offer(16 if present) + fields from `0x08` after its type byte.
```

For `0x0D`, draw the stopped step and the action even when the card is collapsed. The BEAM supplies the full reason in `step`. Keep the action readable when the pane narrows and omit an empty key hint. Activating the action sends the exact message ID and offer from the displayed row; the frontend does not choose or grant folder access.

For `0x0E` and `0x0F`, `step` contains the completed action's words without the filename. Draw the source label as an in-app file link beside it, including while collapsed. The label is the BEAM's verified local filename, not a Markdown URL or a line number. The stable nonzero message ID and source offer are echoed by `agent_open_transcript_source`; the two offers are independent if retained output is also present. The frontend never sends a pathname. A malformed or zero source offer, empty label, or invalid retained-output presence byte is rejected.

Folder review uses the text prompt's scrollable input for the canonical path. Return (without modifiers) and clicking Confirm send the same `semantic_item_activate` action with surface 4, intent 1, the presented minibuffer generation, and item ID `Confirm`. A bare Return cannot submit a value review: it can be in flight from the previous prompt. Ordinary text prompts continue to accept a bare Return.

For `approval_tool_call` (`0x09`), `summary` is the card's headline: the question the BEAM asks in the decision's own words ("Write notes.txt?", "Run `mix test`?"). Frontends draw it as the card's title, add no words of their own, and never show `name`, the tool's raw name.

In an approval card, a command preview (`preview_kind` 2) is the decision itself, not a sample (a finished tool call keeps a sample of at most 300 characters). Its first line is `$ ` followed by the whole command with the command's own line breaks, up to 16,000 bytes; when the command is longer, the next line says how many characters are left out. A `cwd:` line follows when the session has a working folder. Frontends draw every line of a command preview wrapped to the card and never cut one at the card's edge: a part that is not drawn is a part approved unread. Diff, target and args previews are samples under a question that already names the file, so a frontend may show only their first lines.

For `tool_call` (`0x04`) and `styled_tool_call` (`0x08`), `step` is the one line the conversation shows for the call, a plain sentence the BEAM writes ("Read native.ex", "Running `mix test`", "Stopped while editing chrome_state.ex"), and `state` is the shared state byte it is drawn in (`Minga.Design.Tokens.state_wire/1`: 1 working, 5 failed, 4 stopped, 6 done). Frontends draw the state's glyph in its colour role before the sentence and render the sentence exactly as sent; they never map `status` to words. `status` is authoritative: 0 = running, 1 = complete, 2 = error, 3 = denied, 4 = cancelled, 5 = approval_expired. The retained `error` flag does not override this outcome. Denial, known cancellation, and approval expiry carry no execution duration (`duration_ms = 0`); a human approval wait must not appear as tool execution time. An error known to have occurred without execution also carries no execution duration. An admitted effect with an unknown result is an error with its retained explanation and output, not a fabricated cancellation or completion.

Markdown block payloads are BEAM-authored semantic structure. Frontends must render these blocks directly and must not infer code cards from styled-run flags, decorative rails, or all-code lines. Each block starts with `block_id(4) + kind(1) + flags(1)` and then a kind-specific payload:

- `0x01 paragraph`: `line_count(2) + styled_lines`
- `0x02 heading`: `level(1) + line_count(2) + styled_lines`
- `0x03 list_item`: `indent(1) + ordered(1) + ordinal(4) + line_count(2) + styled_lines`
- `0x04 blockquote`: `line_count(2) + styled_lines`
- `0x05 rule`: no payload
- `0x06 spacer`: `height(1)`
- `0x07 code_block`: `language_len(2) + language + label_len(2) + label + target_path_len(2) + target_path + capability_flags(1) + line_count(2) + styled_lines`

For code blocks, block flag `0x01` means complete; absence means streaming or incomplete. Capability flags are `0x01=copy`, `0x02=open`, and `0x04=apply`; frontends should only expose actions they actually implement. `block_id` is stable for a message and block index so streaming updates preserve identity.

`auto_approved`: 0=not auto-approved, 1=session trust, 2=turn trust.

`tool_preview_payload` is appended to current `tool_call` and `styled_tool_call` messages after `auto_approved`: `preview_kind(1) + preview_line_count(2) + lines...`, with each line encoded as `line_len(2) + line`. Preview kinds match approval previews: 0=args, 1=diff, 2=command, 3=target. Tool-call previews are inline context only; `approval_tool_call` keeps the same preview payload fields as part of its required approval card shape.

Styled run flags: 0x01=bold, 0x02=italic, 0x04=underline, 0x08=link URL present, 0x10=code run (monospaced, preserve whitespace). The 0x10 bit is a run-level hint only and must not be used to infer fenced block boundaries, code-card containers, or language labels.

`epoch` is an opaque change token; a frontend that receives an `epoch` different from the one its store was built under must treat the frame as authoritative for that epoch. `mode`:

- **full_replace** — clear the store, then set it to the `count` messages in order. Emitted on first frame of an epoch, on epoch change, or on a non-prefix divergence (e.g. compaction).
- **append** — an incremental delta within the current epoch. Apply in this order: drop `trim_front` messages from the **front** of the store (cap eviction of older messages); of the remainder, keep the first `base_count` messages unchanged; then upsert each of the `count` messages by `id` (a new `id` appends; a matching `id` patches the streaming last message in place).

`base_count` is the count of unchanged leading messages **of the remainder** (after the `trim_front` drop), i.e. keep `[0, base_count)` and upsert from there. It is **not** the store's resident count, and is normally less than it on every streaming patch (the patched last message is part of the upserted suffix). A frontend desyncs (drops the delta and requests / awaits the next `full_replace`) only when its resident count is **less than** `trim_front + base_count`, meaning the delta cannot be applied against what the store holds. Because eviction rides `trim_front`, an over-cap session in steady streaming keeps emitting bounded appends rather than degrading to a full replace per frame.

### 0x87 — gui_request

Requests an AppKit-native Open or Save As panel. The BEAM owns the request lifecycle and the target buffer. The frontend owns only native panel presentation and returns the selected filesystem paths through `file_dialog_result`.

```
opcode(1) + payload_len(2) + request_id(4) + request_type(1) + suggested_path_len(2) + suggested_path
```

`request_type` is 0 for Open and 1 for Save As. Open uses an empty suggested path and permits multiple file selections. Save As carries the current full path when one exists, otherwise the buffer display name. The frontend must return the same `request_id`, including on cancel. A result for a stale request is ignored. Save As completion always applies to the originating buffer, even if the user changes tabs before the panel completes.

This command is an out-of-band lifecycle command. It is not retained or coalesced with render frames. The native frontend must suspend editor focus reclamation while the panel is open and restore the editor as first responder after acceptance or cancellation.

### 0x99 — gui_notifications

Structured notification center state for native frontends. The BEAM owns the model and sends full snapshots. Native frontends render the stack as bottom-right chrome and send dismiss or action clicks back through `gui_action`.

```
opcode(1) + payload_len(2) + payload(payload_len)

Payload:
  version(1) + notification_count(2) + notifications...

Per notification:
  id_len(2) + id + level(1) + flags(1) + created_at(8) + updated_at(8)
  + auto_dismiss_ms(4) + title_len(2) + title + body_len(2) + body
  + source_len(2) + source + action_count(1) + actions...

Per action:
  id_len(2) + id + label_len(2) + label
```

`version` is currently 1. `level`: 0 = info, 1 = warning, 2 = error, 3 = success, 4 = progress. Flags: bit 0 = dismissable. `created_at` and `updated_at` are Unix seconds. `auto_dismiss_ms` uses `0xFFFFFFFF` for no auto-dismiss. Errors and progress notifications should normally use no auto-dismiss. Informational and success notifications may auto-dismiss after a short delay.

The Go TUI renders this opcode at its registry placement, with each inline action as a clickable `[Label]` that sends the same `notification_action` as the macOS button. The BEAM should also log important notifications to `*Messages*` so the information survives after a notification is dismissed.

### 0x9B — gui_edit_timeline

Persistent Agent changed-file timeline data for both frontends. The BEAM sends the active entry list and aggregate changed-file summaries together so per-entry scrubbing and per-file Review use the same committed source.

```
opcode(1) + payload_len(2) + payload(payload_len)

Payload:
  visible(1) + viewing_index(2) + entry_count(1) + entries... + file_count(1) + files...
  + generation(4) + entry_ids...

Per entry:
  index(1) + tool_name_len(1) + tool_name(tool_name_len) + timestamp_delta(4)

Per file:
  path_len(2) + path(path_len) + entry_count(1) + lines_added(4) + lines_removed(4) + review_status(1)

Per entry ID (same order as entries):
  entry_id_len(2) + entry_id(entry_id_len)
```

`viewing_index` is `0xFFFF` when the timeline is live at the latest state. When `file_count` is greater than zero, frontends should show the aggregate changed-file view and use the per-file rows for navigation and review status.
`review_status`: 0 = pending, 1 = reviewing, 2 = pending with line counts unavailable, 3 = reviewing with line counts unavailable. Ignore both line count fields for statuses 2 and 3.

The opaque entry ID binds the entry to its file. The timeline owner advances `generation` when entries change or the timeline resets. Activate with `semantic_item_activate` surface 5, intent 1. Navigation uses the resolved file and entry, never the active buffer or a list offset. Hidden timelines retain the existing header and empty-list fields and omit the identity trailer.

An active Agent chat or Review body keeps the timeline visible even when both lists are empty. Surface 24 has its own persistent placement, outside the floating-overlay winner. The terminal receives a fixed three-row band above status and any visible minibuffer, with one locally scrollable file row; file count does not move the composer or footer actions. Native chrome keeps a fixed height outside its reported content grid. Outside Agent bodies the timeline is hidden without discarding retained changes.

The inline file list is bounded by this frame's row and byte limits. **All Changes** opens a searchable list of all attributed files, including files omitted from the inline strip. The picker binds each activation to the displayed conversation, Changes generation, and exact file path.

## GUI Action Input Opcode (Frontend → BEAM)

The frontend sends user interactions with native chrome back to the BEAM using the `gui_action` opcode (0x07). This opcode lives in the input event range, not the GUI chrome range.

```
opcode(1) + action_type(1) + payload...
```


### Retained multiline agent prompt

The editable draft lives only in the BEAM PromptBuffer. Window 65534 uses the existing styled window transport as a **windowed**, soft-wrapped row store, never a resident document. Logical positions are UTF-8 byte positions; `buf_line` is a logical line and `visual_index` is its continuation index. The viewport top names the logical source line, with `visual_row_offset` naming its continuation. Cursor and selection overlays are viewport-relative display cells. Source-backed `gui_text_presentation` identities support the ordinary retained text-input lifecycle.

Prompt accessibility section `0x0C` names the surface **Agent prompt** and uses its retained TextPresentation ID as the accessibility generation. Cursor and selection ranges use row-local composed UTF-16 offsets mapped from canonical source bytes, including wrapped rows and paste replacements. `focus_window` for the prompt validates that generation against the exact active lease and current prompt owner before focusing the real agent pane; it never creates a WindowTree buffer or replaces a draft from a stale accessibility observation.

Actions 0x66 and 0x67 must echo that exact committed TextPresentation generation (u64), not an accessibility generation or frontend counter. Physical fit admits an exact published, retained lease for the current prompt-buffer owner, including before the frontend's ordered text-activation event; it does not admit editing or scrolling. Scroll and text input still require the exact active lease. Unknown, discarded and replacement-owner observations are rejected. Fit dimensions must be positive u16 values. Capacity comes from the **maximum available** inner text allocation after controls/padding, not the collapsed composer height. The BEAM chooses `max(1, min(total_visual_rows, 8, max_rows))`, subject to advertised resource limits. Learned fit survives ordinary edits to the same owner, but not a replacement prompt.

Scrolling changes only the BEAM-owned logical/continuation viewport anchor, never draft content or cursor. Editing and cursor motion restore caret-follow. Frontends draw only committed wrapped rows, keep Send/Stop outside the scrolling aperture, and do not independently wrap the read-only `AgentChat.prompt` metadata. `AgentChat.prompt_visible_rows`, window geometry and rows are published atomically from the same projection. Obsolete active gutter ownership is retired with ordinary inactive gutter metadata, without weakening snapshot validation or forcing recovery keyframes.

| Action Type | Name | Payload | Description |
|-------------|------|---------|-------------|
| 0x07 | toggle_panel | panel(1) | User toggled a panel |
| 0x0C | open_file | path_len(2) + path(path_len) | Open or switch to a file |
| 0x0F | file_tree_collapse_all | (empty) | Collapse all directories in tree |
| 0x10 | file_tree_refresh | (empty) | Refresh file tree |
| 0x15 | agent_tool_toggle | message_id(4) | Toggle collapse/expand of the agent tool or thinking entry with the stable transcript message ID |
| 0x16 | execute_command | name_len(2) + name(name_len) | Execute a named command or editor-owned semantic input request |
| 0x18 | git_stage_file | panel_id(8) + path_len(2) + path(path_len) + section(1) | Stage the displayed file |
| 0x19 | git_unstage_file | panel_id(8) + path_len(2) + path(path_len) + section(1) | Unstage the displayed file |
| 0x1A | git_discard_file | panel_id(8) + path_len(2) + path(path_len) + section(1) | Discard the displayed working-tree changes |
| 0x1B | git_stage_all | panel_id(8) | Stage all changes in the offered Git Status panel's repository |
| 0x1C | git_unstage_all | panel_id(8) | Unstage all changes in the offered Git Status panel's repository |
| 0x1D | git_commit | panel_id(8) + amend(1) + msg_len(2) + msg(msg_len) | Commit with the draft message, or amend when `amend` is 1 |
| 0x1E | git_open_file | panel_id(8) + path_len(2) + path(path_len) + section(1) | Open the displayed file in the editor |
| 0x22 | space_leader_chord | codepoint(4) + modifiers(1) | Enter leader mode from a clean Space chord |
| 0x23 | space_leader_retract | codepoint(4) + modifiers(1) | Retract a literal Space and enter leader mode |
| 0x24 | find_pasteboard_search | direction(1) + text_len(2) + text(text_len) | Search from the macOS find pasteboard |
| 0x2D | file_tree_edit_confirm | edit_token(4) + text_len(2) + text(text_len) | Confirm the matching admitted file tree inline edit |
| 0x2E | file_tree_edit_cancel | (empty) | Cancel file tree inline edit |
| 0x2F | scroll_to_line | window_id(2) + generation(8) + line(4) | Scroll the named window without changing focus |
| 0x40 | file_tree_drop | target_index(2) + target_path_hash(4) + target_kind(1) + modifiers(1) + target_id_len(2) + target_id + target_path_len(2) + target_path + source_count(2) + sources... + generation(4) | Report an identity-bound drag/drop intent |
| 0x41 | fold_toggle_at_line | window_id(2) + generation(8) + buffer_line(4) | Toggle the fold in the named window without moving focus or cursor |
| 0x43 | config_update | key_len(1) + key + type_tag(1) + value_payload | Update a typed config option from the native Settings UI |
| 0x44 | config_query | (empty) | Request the current native Settings state |
| 0x45 | notification_dismiss | id_len(2) + id | Dismiss one notification |
| 0x46 | notification_action | id_len(2) + id + action_id_len(2) + action_id | Invoke one inline notification action |
| 0x47 | power_thermal_state | low_power(1) + thermal_state(1) | Report low power mode and thermal pressure changes. `thermal_state` is 0 nominal, 1 fair, 2 serious, 3 critical, 255 unknown. |
| 0x4D | observatory_inspect | pid_len(2) + pid | Inspect a BEAM Observatory process PID |
| 0x58 | extension_action | extension_id_len(2) + extension_id + action_len(2) + action + extension_payload | Invoke an extension-owned frontend action through the active shell; the trailing payload is opaque to shared GUI action decoding |
| 0x59 | float_popup_dismiss | (empty) | Dismiss the active float popup |
| 0x5A | system_will_unmount | path_len(2) + path | A volume is about to unmount; BEAM protects buffers under the mount path |
| 0x5C | chat_scrolled_away_from_bottom | (empty) | Reader left the transcript bottom; pauses BEAM-side auto-follow (pin flag only, no offset move) |
| 0x5D | chat_returned_to_bottom | (empty) | Reader returned to the transcript bottom; re-pins auto-follow (pin flag only, no offset move) |
| 0x5F | picker_query_changed | generation(4) + edit_seq(4) + query_len(2) + query | Replace the native picker's complete query when the edit belongs to the active generation and is newer than the last acknowledged edit |
| 0x60 | picker_item_activate | activation_generation(4) + activation_id(4) | Activate the exact picker item offered by the current BEAM-owned picker snapshot |
| 0x62 | search_focus | replace_mode(1) | Open or focus the native search toolbar |
| 0x63 | file_dialog_result | request_id(4) + outcome(1) + path_count(2) + paths | Complete a correlated native file-dialog request |
| 0x64 | focus_window | window_id(2) + generation(8) | Request semantic activation of the exact accessible pane; the BEAM ignores a stale pane generation |
| 0x65 | semantic_item_activate | surface(1) + intent(1) + generation(4) + item_id_len(2) + item_id | Activate an exact completion, picker, file-tree, command-completion, timeline or Review item |
| 0x66 | agent_prompt_fit | window_id(2) + generation(8) + columns(2) + max_rows(2) | Report the maximum physical inner text allocation for committed prompt window 65534 |
| 0x67 | agent_prompt_scroll | window_id(2) + generation(8) + delta_rows(4, signed) | Scroll the committed prompt by wrapped visual rows; positive is down |
| 0x68 | agent_tool_approval | session_id(string16) + request_id(string16) + tool_call_id(string16) + decision(1) | Resolve only the displayed session's admitted request and pending tool call |
| 0x69 | scroll_to_visual_rank | window_id(2) + presentation_id(8) + rank(4) | Scroll the named wrapped resident pane to a visual row without moving its cursor or focus. The BEAM ignores stale presentations. |
| 0x6A | agent_read_retained_output | message_id(4) + retained_output_offer(16) | Read the capture offered by this tool occurrence. Echo the opaque offer from its committed message. Unrelated transcript updates leave the offer valid. A changed result, workspace, or conversation makes it stale. |
| 0x6B | agent_composer_submit | prompt_generation(8) + attachment_offer(8) | Send the displayed draft now. Echo the committed prompt generation and attachment offer, or zero when no attachment offer was shown. A changed workspace, conversation, draft, attachment set or active turn refuses the action without clearing the draft or queuing it. |
| 0x6C | agent_open_question | offer(8) | Open the shared answer picker for the displayed clarification. The BEAM rejects a stale offer without answering a newer question. |
| 0x6D | agent_stop_turn | session_id(string16) + request_id(string16) | Stop only the active request identified by the committed Stop control. A stale or repeated action must not recall prompts from, or stop, a replacement turn. |
| 0x6E | agent_composer_queue | `prompt_generation(8) + attachment_offer(8) + kind(1) + session_id(string16) + request_id(string16) + sequence(8)` | Queue the displayed draft for the exact active turn. Kind `0` steers; kind `1` queues a follow-up. Echo the committed prompt, attachment, and queue identities from the same frame. A stale action does not send, queue, or clear the draft. |
| 0x6F | agent_start_remedy | `remedy(1)` | Run the remedy the displayed failed start offers: `1` retry, `2` set up provider. The BEAM runs it only while the active Agent tab still offers that remedy, so a click on a stale notice does nothing. |
| 0x70 | picker_fit | generation(4) + rows(2) | Report how many result rows the frontend's picker list shows. `generation` is the picker's `activation_generation`; `rows` is positive. The BEAM moves a picker page (PageDown, PageUp) by `rows`. |
| 0x71 | tasks_drawer_action | `flags(u8) + offer(u64) + payload` | Bit 0 clear: pointer `row_id(string8) + action(string8)`, with the row's `approval_offer`. `select` selects the row; `q` and `focus` use an empty row ID. Bit 0 set: key `codepoint(u32) + modifiers(u8)`, with `key_offer`. Bit 1 says the full request (or Stop prompt) was visible. The BEAM resolves keys. An exact offer permits revealing a request; decisions also require visibility. |
| 0x72 | agent_notification_open | `identity(16)` | A click on a "needs you" notification. `identity` is the `agent_desktop_notification` (`0x61`) identity of the clicked alert. The BEAM opens the tasks drawer with the keyboard on that alert's task, selected by identity, and answers nothing: the row shows the task as it is now, and single-letter keys are ignored for 300 ms. An identity the BEAM no longer knows opens the drawer on the first task that needs you. |
| 0x73 | which_key_press | `path(string16) + codepoint(4) + modifiers(1)` | Press a which-key row's key, as if typed. `path` is the open panel's path from `gui_which_key`; the BEAM presses the key only while that panel is still open, so a click on a stale panel does nothing. |
| 0x74 | which_key_back | `path(string16)` | Go back up to a breadcrumb crumb's `path`. The BEAM goes up only while the open panel is below that path. |
| 0x75 | agent_continue_turn | `session_id(string16) + request_id(string16)` | Continue the interrupted request shown by the stopped conversation. A stale action cannot continue a replacement turn. This action does not send or clear the draft or advance the queue. |
| 0x76 | agent_queue_action | `action(u8) + workspace_id(u32) + record_id(string16) + row_id(u64) + row_revision(u64) + removed_id(u64) + removed_revision(u64)` | `0` select, `1` remove, `2` put back after, `3` put back before, `4` edit, `5` close, `6` return to the composer from empty. Send the displayed pending pair for select, remove, edit and both placement actions. Placement also names the displayed removed pair. Close and empty use no pairs. An absent pair is two zeroes. A stale conversation or row leaves the queue unchanged. |
| 0x77 | subagent_peek_action | `kind(u8) + window_id(u16) + displayed(string16) + target(string16) + row(u32) + column(u32)` | `0` pointer Started and `7` keyboard Return: parent window and target token. Return opens the selection only while the parent transcript owns input. If the same conversation's composer took focus, Return goes to that composer with the attachment offer the frontend saw (`displayed`, decimal or empty). `1` sibling: child window, displayed token and target token. `2` Brief, `3` composer cursor, `4` send, `5` close and `6` inspect: child window and displayed token, no target token. Only `3` includes a nonzero cursor coordinate. `8` commits UTF-8 text from `target` to the exact focused composer: child window and displayed child token, or reserved window `65534` and the parent composer presentation in decimal. Stale windows or tokens cannot retarget an action. |
| 0x78 | act_menu_action | Pointer: `offer_id(u64) + action_id(u16) [ + target_visible(u8) ]`; bound key: `offer_id(u64) + codepoint(u32) + modifiers(u8) + target_visible(u8)`; bound text: `offer_id(u64) + 0xFF(u8) + size(u32) + utf8` | A bound menu sends target visibility (0 or 1) for pointer and key choices. Pointer action `0` dismisses; `0xFFFF` opens the filter. Nonempty bound text filters that menu only. |
| 0x79 | review_ribbon_act | `window(u16) + gutter_revision(u64) + kind(u8) + unit(u64) + source_line(u32) + byte_column(u32) + screen_row(u16) + screen_column(u16)` | Offer actions for the exact painted ribbon head (`kind`: 0 text, 1 deletion). A frontend uses the head it painted, including a sticky head. The BEAM validates the committed revision and exact review group. |
| 0x7A | act_menu_target | `kind(u8) + target` | Open a menu for an exact chrome target. Picker (0): generation(u32) + activation ID(u32). Fold (1): window(u16) + generation(u64) + source line(u32). File tree (2): generation(u64) + item ID(string16). Approval (3): session, request, and tool-call IDs (each string16). Tasks row (4): row ID(string16) + displayed approval offer(u64). |
| 0x34 | system_will_sleep | (empty) | System is about to sleep |
| 0x35 | system_did_wake | (empty) | System woke and BEAM should refresh external state |
| 0x36 | cmd_copy | (empty) | Execute mode-aware copy from the macOS menu |
| 0x37 | cmd_cut | (empty) | Execute mode-aware cut from the macOS menu |
| 0x38 | git_push | panel_id(8) | Push the offered Git Status panel's branch |
| 0x39 | git_pull | panel_id(8) | Pull from the offered Git Status panel's upstream branch |
| 0x3A | git_fetch | panel_id(8) | Fetch remote refs for the offered Git Status panel |
| 0x3B | git_commit_amend | panel_id(8) + msg_len(2) + msg(msg_len) | Scoped amend alias. Frontends use `git_commit` with `amend = 1`. |
| 0x3C | git_pull_and_retry | toast_id(8) | Pull, then retry the push for the repository captured by that toast |
| 0x3F | hover_open_action | offer_id(8) + action_id(2) | Activate an action from the presented hover offer |
| 0x42 | git_open_diff | panel_id(8) + path_len(2) + path(path_len) + section(1) | Open a diff for the displayed file and section |
| 0x7E | hover_focus | offer_id(8) | Focus the exact compact code hover the frontend presented (protocol version 76) |
| 0x7F | agent_folder_recovery | message_id(4) + folder_recovery_offer(16) | Choose a folder from the exact blocked step. Both fields must be nonzero (protocol version 79). |
| 0x81 | agent_open_transcript_source | message_id(4) + source_offer(16) | Open the exact verified local file offered by the displayed completed step; both fields must be nonzero (protocol version 83). |

Native Cmd+V and the Edit menu send `execute_command("paste_system_clipboard")` instead of sampling the general pasteboard in the frontend. The editor resolves the focused paste through its ordered system clipboard owner; later durable input, text-presentation lifecycle events and input barriers follow it in order. Native field editors keep their own Paste selector, and terminal and IME text still use their payload-bearing paste events.

Git Status Copy Path sends `execute_command("copy_git_path:<panel_id>:<section>:<path>")`. The first two fields are decimal integers and the remainder is the exact offered path, which may contain colons. The editor verifies the row against the installed panel before copying through the same general clipboard owner.

`hover_focus` requires a nonzero offer ID and no trailing bytes. The BEAM ignores it if the offer has been replaced or its source is no longer current. `hover_open_action` is unchanged: action `0` opens the target, `1` opens the Act menu, and `2` or higher activates the named documentation link.

`semantic_item_activate` surfaces are `1 = completion`, `2 = picker`, `3 = file_tree`, `4 = command_completion`, `5 = timeline`, and `6 = review`. Completion and command-completion intent `1` accepts the item. Picker intents are `1 = activate item`, `2 = activate action`, and `3 = dismiss`. Dismissal sends the visible picker's activation generation and an empty item ID. A stale dismissal cannot close a replacement picker. File-tree intents are `1 = primary`, `2 = toggle`, `3 = open in split`, `4 = delete`, `5 = rename`, `6 = duplicate`, `7 = new file`, and `8 = new folder`. Creation names the parent entry; an empty ID means the project root, not the cursor entry. Timeline intent `1` navigates to the named entry; intent `2` reviews the exact offered full file path. Review intents are `1 = back to chat` and `2 = review latest`. Review uses the opaque item ID and generation from status section 0x10, bound to the shell registration, workspace/session, tab, pane incarnation and selected source. Refresh is offered only while stale.

All targeted handling resolves the BEAM-issued identity before applying the action. A stale generation or missing target leaves editor semantics unchanged, logs a warning with the surface, generation, ID, and reason, and resets frontend render observations so the next frame is authoritative.

The BEAM decoder constructs `%MingaEditor.Target{surface: surface, intent: intent, generation: generation, item_id: item_id}` for semantic activations. Handlers pass this value through resolution and application; they do not replace it with an index or reselect the subject from active editor state. EX9015 enforces this source contract without changing the wire format.

Buffer-picker choices retain the buffer process identity, not its current list position. Removing an earlier buffer cannot redirect a queued selection or Kill action. Named file-tree mutations preserve the current selected path when their asynchronous refresh arrives, including a selection made while the refresh was pending.
Approval decisions use `1 = approve once`, `2 = trust for session`, `3 = trust for this turn`, and `4 = deny`; `0` and unknown values are rejected. The admitted `Request.request_id`, not a display turn counter, is the request identity. The Session validates all three IDs and caller authority in one serialized resolution. Stale or unauthorized actions leave the current approval and draft intact.


Picker row fit follows [ADR-0001](adr/0001-frontend-owns-row-fit.md): how many result rows fit is a presentation fact, so the frontend counts the rows it draws and reports them with `picker_fit`. It sends the action after it draws a picker and again when the count changes (a resize, a preview that takes rows, section headers). The BEAM accepts a report only for the open picker's generation, keeps the last accepted count across pickers so a key typed before the next report still pages by what the frontend last showed, and forgets it when a frontend attaches. Until a frontend reports, a page is one row: a page never passes a row the user has not seen. The BEAM never derives the page size from terminal rows.

Protocol version 28 retires `file_tree_click` (0x03), `file_tree_toggle` (0x04), `completion_select` (0x05), `breadcrumb_click` (0x06), `panel_switch_tab` (0x09), `file_tree_new_file` (0x0D), `file_tree_new_folder` (0x0E), `minibuffer_select` (0x17), `file_tree_delete` (0x30), `file_tree_rename` (0x31), `file_tree_duplicate` (0x32), `file_tree_move` (0x33), `file_tree_open_in_split` (0x3D), and `timeline_navigate` (0x4F). These sub-opcodes reject all payloads. Breadcrumb and panel-tab actions had no behavior and have no replacement.

Git Status panel and file actions echo the nonzero big-endian `u64` panel ID from the snapshot that offered the control or commit draft. The BEAM rejects the action before scheduling work or dispatching a remote event if that exact panel is no longer installed, even if the replacement shows the same repository. File actions also echo the path and section of the exact offered row. Unscoped payloads are invalid. Commit messages are UTF-8 bytes preceded by their big-endian `u16` byte length. For `git_commit`, `amend` is exactly `0` or `1`.

For `file_tree_drop`, `target_kind` is `1` for a directory and `0` for a file. Each source is encoded as `path_len(2) + path(path_len)`. The BEAM validates the generation and resolves the stable target ID before handling the drop. The retained target index is observation metadata, not an activation target. Drops onto files resolve to that named file's parent directory.

For `extension_action`, shared decoding stops after `extension_id` and `action`; the remaining bytes are passed unchanged to the active shell or extension adapter. Frontends should use this only for extension-owned actions, not for shared chrome interactions that need a durable cross-frontend contract.

For `file_dialog_result`, `outcome` is 0 for cancel, 1 for Open, and 2 for Save As. Cancel requires zero paths, Open requires one or more `string16` paths, and Save As requires exactly one `string16` path. The BEAM clears the matching request before applying the result. Cancel and write failure preserve buffer contents and dirty state.

## Settings State (0x97)

`gui_config_state` uses the standard 0x90+ envelope: `opcode(1) + payload_len(2) + payload`. The payload is `option_count(2) + options + theme_preview_count(2) + theme_previews + keybinding_count(2) + keybindings`.

Each option is `name_len(1) + name + type_tag(1) + value_payload`. Type tags are `0x01` boolean, `0x02` signed integer, `0x03` string, `0x04` atom encoded as a string, and `0x05` float64. Strings use a 16-bit byte length. Theme previews are `display_name_len(1) + display_name + atom_len(1) + atom + editor_bg(3) + editor_fg(3) + accent(3)`. Keybindings are `mode_len(1) + mode + key_len(2) + key + command_len(2) + command + description_len(2) + description`.

The frontend sends `config_query` when the Settings window appears. It sends `config_update` for each changed control. The BEAM applies the option immediately and persists GUI-originated changes to `~/.config/minga/gui_settings.exs`, loaded after `config.exs` and `.minga.exs` but before `after.exs`.

## Menu Bar (0xAD)

`gui_menu_bar` is the leader keymap the macOS menu bar mirrors (docs/design/surfaces.md, Mouse, pattern 2). It uses the standard envelope: `opcode(1) + payload_len(2) + payload`, and the payload is `item_count(2) + items`. Each item is `path(string16) + label(string16) + section(string16) + kind(1) + command(string16) + platform_key(string8)`.

- Items arrive in which-key order, a group before its contents. `path` is the formatted sequence after `SPC` (`a q f`); its key count is the item's depth. The menu shows `SPC` and the path dimmed after the label, because a native menu cannot draw a key sequence in its shortcut column.
- `kind` is `0` for a command and `1` for a group, whose contents become a submenu below the top level. `section` is the which-key section; a change of section starts a new menu section.
- `command` is the command a click runs through `execute_command`; it is empty for a group and for a command that takes arguments. `platform_key` is the ⌘ equivalent (`⌘S`) the menu puts in its shortcut column, or empty.

The BEAM sends it at connect and whenever the keymap changes (config reload), only when it changed. The TUI has no menu bar and does not consume it; the mode pill and which-key are its mouse path.

## Theme Color Slots

Theme colors are sent as `{slot_id, r, g, b}` tuples in the `gui_theme` opcode. The slot IDs are organized by UI domain:

The "Source" column shows which `Theme.t()` field each slot reads from (see `lib/minga_editor/ui/theme/slots.ex`). Slots that share a source will always have the same color value. Frontends that need fallback colors before the first `gui_theme` arrives can use the Doom One defaults listed below.

### Editor + Tree (0x01-0x0F)

| Slot | Name | Source | Usage |
|------|------|--------|-------|
| 0x01 | editor_bg | `editor.bg` | Editor content background |
| 0x02 | editor_fg | `editor.fg` | Editor content foreground |
| 0x03 | tree_bg | `tree.bg` | File tree sidebar background |
| 0x04 | tree_fg | `tree.fg` | File tree default text color |
| 0x05 | tree_selection_bg | `tree.cursor_bg` | Selected entry background |
| 0x06 | tree_dir_fg | `tree.dir_fg` | Directory name color |
| 0x07 | tree_active_fg | `tree.active_fg` | Currently open file highlight |
| 0x08 | tree_header_bg | `tree.header_bg` | Tree header background |
| 0x09 | tree_header_fg | `tree.header_fg` | Tree header text color |
| 0x0A | tree_separator_fg | `tree.separator_fg` | Tree border/separator color |
| 0x0B | tree_git_modified | `tree.git_modified_fg` | Modified file indicator |
| 0x0C | tree_git_staged | `tree.git_staged_fg` | Staged file indicator |
| 0x0D | tree_git_untracked | `tree.git_untracked_fg` | Untracked file indicator |
| 0x0E | tree_selection_fg | `editor.fg` | Selected entry foreground (same as editor fg) |
| 0x0F | tree_guide_fg | `tree.separator_fg` | Indentation guide (same as tree separator) |

### Tab Bar (0x10-0x17)

| Slot | Name | Source | Usage |
|------|------|--------|-------|
| 0x10 | tab_bg | `tab_bar.bg` | Tab bar background |
| 0x11 | tab_active_bg | `tab_bar.active_bg` | Active tab background |
| 0x12 | tab_active_fg | `tab_bar.active_fg` | Active tab text |
| 0x13 | tab_inactive_fg | `tab_bar.inactive_fg` | Inactive tab text |
| 0x14 | tab_modified_fg | `tab_bar.modified_fg` | Modified indicator color |
| 0x15 | tab_separator_fg | `tab_bar.separator_fg` | Tab separator color |
| 0x16 | tab_close_hover_fg | `tab_bar.close_hover_fg` | Close button hover color |
| 0x17 | tab_attention_fg | `tab_bar.attention_fg` | Attention indicator (agent activity) |

Tab bar slots are nil when the theme has no `tab_bar` section. Frontends should fall back to editor bg/fg.

### Popups and secondary surfaces (0x20-0x2A)

| Slot | Name | Source | Usage |
|------|------|--------|-------|
| 0x20 | popup_bg | `popup.bg` | Popup background |
| 0x21 | popup_fg | `popup.fg` | Popup text |
| 0x22 | popup_border | `popup.border_fg` | Popup border |
| 0x23 | popup_sel_bg | `popup.sel_bg` | Selected item background |
| 0x24 | popup_key_fg | `popup.key_fg` | Key binding text color |
| 0x25 | popup_group_fg | `popup.group_fg` | Group heading color |
| 0x26 | popup_desc_fg | `popup.fg` | Description text (same as popup fg) |
| 0x27 | surface_alt | `modeline.bar_bg` | Secondary terminal surface background |
| 0x2A | popup_sel_fg | `popup.sel_fg` | Selected item foreground |

### Modeline + Status Bar (0x30-0x3A)

| Slot | Name | Source | Usage |
|------|------|--------|-------|
| 0x30 | modeline_bar_bg | `modeline.bar_bg` | Status bar background |
| 0x31 | modeline_bar_fg | `modeline.bar_fg` | Status bar text |
| 0x32 | modeline_info_bg | `modeline.info_bg` | Info section background |
| 0x33 | modeline_info_fg | `modeline.info_fg` | Info section text |
| 0x34 | mode_normal_bg | `modeline.mode_colors[:normal]` bg | Normal mode indicator bg |
| 0x35 | mode_normal_fg | `modeline.mode_colors[:normal]` fg | Normal mode indicator fg |
| 0x36 | mode_insert_bg | `modeline.mode_colors[:insert]` bg | Insert mode indicator bg |
| 0x37 | mode_insert_fg | `modeline.mode_colors[:insert]` fg | Insert mode indicator fg |
| 0x38 | mode_visual_bg | `modeline.mode_colors[:visual]` bg | Visual mode indicator bg |
| 0x39 | mode_visual_fg | `modeline.mode_colors[:visual]` fg | Visual mode indicator fg |
| 0x3A | statusbar_accent_fg | `tree.active_fg` | Accent for status segments (same as tree active) |

Mode color slots fall back to `modeline.bar_fg` / `modeline.bar_bg` when a mode isn't defined in the theme's `mode_colors` map.

### Accent (0x40)

| Slot | Name | Source | Usage |
|------|------|--------|-------|
| 0x40 | accent | `tree.active_fg` | Global accent color (same as tree active) |

### Gutter + Git (0x50-0x58, 0x62)

| Slot | Name | Source | Usage |
|------|------|--------|-------|
| 0x50 | gutter_fg | `gutter.fg` | Line number foreground (non-current lines) |
| 0x51 | gutter_current_fg | `gutter.current_fg` | Current line number foreground |
| 0x52 | gutter_error_fg | `gutter.error_fg` | Diagnostic error sign color |
| 0x53 | gutter_warning_fg | `gutter.warning_fg` | Diagnostic warning sign color |
| 0x54 | gutter_info_fg | `gutter.info_fg` | Diagnostic info sign color |
| 0x55 | gutter_hint_fg | `gutter.hint_fg` | Diagnostic hint sign color |
| 0x56 | git_added_fg | `git.added_fg` | Git added sign color |
| 0x57 | git_modified_fg | `git.modified_fg` | Git modified sign color |
| 0x58 | git_deleted_fg | `git.deleted_fg` | Git deleted sign color |
| 0x59 | highlight_read_bg | `editor.highlight_read_bg` | Document highlight background for read references |
| 0x5A | highlight_write_bg | `editor.highlight_write_bg` | Document highlight background for write references |
| 0x5B | selection_bg | `editor.selection_bg` | Selection background and text highlight fallback |
| 0x62 | gutter_fold_fg | `gutter.fold_fg` | Fold indicator color |

### Agent status (0x5C-0x61)

Each agent status slot carries the colour of the design token state it shows, resolved through the state's colour role (see `docs/design_tokens.toml`).

| Slot | Name | Source | Usage |
|------|------|--------|-------|
| 0x5C | agent_status_idle | waiting state, `waiting` role | Idle status |
| 0x5D | agent_status_working | working state, `minga` role | Thinking and tool execution |
| 0x5E | agent_status_iterating | working state, `minga` role | Iterating |
| 0x5F | agent_status_needs_you | needs_you state, `needs_you` role | Approval, questions, failed start |
| 0x60 | agent_status_done | done state, `done` role | Completed |
| 0x61 | agent_status_errored | failed state, `failure` role | Errors |

### Design token colour roles (0x70-0x8F)

One slot per colour role in `docs/design_tokens.toml`. The slot IDs, role names and sources are generated: `Minga.Design.Tokens.color_role_slot/1` on the BEAM, `ColorRole` raw values in Swift, and `generated.ColorRole` in Go. Frontends draw a role through these slots instead of a colour literal. The Go TUI requires every role slot in each `gui_theme`.

| Slot | Role | Source |
|------|------|--------|
| 0x70 | you | `agent.user_label` |
| 0x71 | minga | `agent.minga_fg` |
| 0x72 | minga_shade | minga mixed over surface at 25% |
| 0x73 | needs_you | `agent.attention_fg` |
| 0x74 | failure | `gutter.error_fg` |
| 0x75 | done | `agent.status_done` |
| 0x76 | warning | `gutter.warning_fg` |
| 0x77 | waiting | `agent.status_idle` |
| 0x78 | info | `gutter.info_fg` |
| 0x79 | group | `popup.group_fg`, else `popup.fg` |
| 0x7A | text | `editor.fg` |
| 0x7B | text_muted | `gutter.fg` |
| 0x7C | surface | `editor.bg` |
| 0x7D | surface_raised | `popup.bg` |
| 0x7E | surface_bar | `modeline.bar_bg` |
| 0x7F | border | `popup.border_fg` |
| 0x80 | focus | `popup.title_fg`, else `modeline.filetype_fg` |
| 0x81 | you_shade | you mixed over surface at 23% |
| 0x82 | minga_kept | minga mixed over surface at 75% |

## Forward-Compatibility: Skip-Length for Unknown Opcodes

Standard new opcodes >= 0x90 use a 2-byte big-endian length prefix after the opcode byte:

```
<<opcode::8, payload_length::16-big, payload::binary-size(payload_length)>>
```

This allows older frontends to skip unknown standard-envelope opcodes gracefully without crashing. When a decoder encounters an opcode >= 0x90 that it doesn't recognize, it:

1. Reads the 2-byte length field
2. Skips `length` bytes forward
3. Continues decoding the next command

For opcodes < 0x90 that are unknown, the decoder must throw an error (it cannot determine the payload size). Known opcodes may document a wider envelope when the payload can exceed 64KB. `clipboard_write` (0x90) and `gui_file_tree` (0x93) are such exceptions and use a 4-byte length field.

**Example:** A BEAM running version 0.3.0 introduces a new `OP_GUI_NEW_FEATURE = 0x91`. A macOS frontend running 0.2.0 receives this opcode. Because 0x91 >= 0x90 and uses the standard envelope, it reads the length prefix, skips that many bytes, and continues. The frontend remains functional even though it doesn't render the new feature.

This convention is enforced on the BEAM side: all new opcodes >= 0x90 must use a documented length-prefixed encoding. See `lib/minga_editor/frontend/protocol/gui.ex` for the encoder implementation.

**Current 0x90+ opcodes:**
- `OP_CLIPBOARD_WRITE (0x90)` — clipboard write command (32-bit length-prefixed)
- `OP_GUI_INDENT_GUIDES (0x91)` — indent guide positions per window (16-bit length-prefixed)
- `OP_GUI_LINE_SPACING (0x92)` — renderer line spacing multiplier (16-bit length-prefixed)
- `OP_GUI_FILE_TREE (0x93)` — semantic file tree rows (32-bit length-prefixed)
- `OP_GUI_CURSOR_ANIMATION (0x95)` — cursor movement animation preference (16-bit length-prefixed)
- `OP_GUI_HOVER_ACTION (0x96)` — optional hover popup action metadata (16-bit length-prefixed)
- `OP_GUI_FOCUS_OWNER (0xAA)`: authoritative keyboard owner (16-bit length-prefixed).

### 0x95 — gui_cursor_animation

Sends whether GUI renderers should animate cursor movement. The frontend must still disable animation when the platform Reduce Motion accessibility setting is active.

```
opcode(1=0x95) + payload_length(2=0x0001) + enabled(1)
```

Fields:
- `enabled`: `1` enables smooth cursor movement, `0` snaps the cursor directly to the BEAM-reported position.

### 0x96 — gui_hover_action

Optional action metadata for the visible hover. The content stays in `gui_hover_popup` (0x81). This sidecar carries the exact offer identity and tells either frontend what to show in its footer.

```
opcode(1) + payload_len(2) + valid(1) + offer_id(8) + flags(1) + open_label(string16) + open_key(string16)
```

When `valid` is `0`, the payload is only `valid(1)` and the frontend clears the footer. When `valid` is `1`, flag `0x01` offers **Actions** (`g.`, opens the act menu), and flag `0x02` offers macOS **Focus** (`K`, reveals the rest of the documentation). The BEAM omits `0x02` if the hover is already focused or has no fuller document. Go ignores `0x02` and retains its existing document click.

`open_label` and `open_key` are the direct Open action's verb and shortcut, sent as empty strings when absent. Frontends display them as sent. Open, Actions, and links send the drawn offer ID and action ID: `0` for Open, `1` for Actions, or the link's ID. **Focus** sends only the drawn offer ID through `hover_focus` (0x7E). The BEAM refuses activations for a different offer, and resolves link IDs to validated URLs without sending the URLs to clients.

Hover segment styles `14` (link) and `15` (selected link) insert `link_action_id(2)` before the segment's text. Link IDs start at `2`.

### 0xAA: gui_focus_owner

This is keyboard focus inside the editor. Whether the frontend itself is in the foreground (the terminal window has the focus, or the macOS app is active) is a separate fact the frontend reports with `frontend_foreground`; see [`PROTOCOL.md`](PROTOCOL.md#0x13-frontend_foreground).

When a picker opens while Minga is in the background, bringing its window forward must focus the picker query, not the editor. The BEAM names the keyboard owner so native lifecycle events restore the right responder without guessing from the view hierarchy.

Protocol version 30 adds focused hover and the empty launchpad to the existing surface table below. Version 29 native clients reject values 12 and 13, so the exact `ready` version handshake rejects those clients before any frames are streamed. The opcode and ten-byte payload shape are unchanged.

```
opcode(1=0xAA) + payload_length(2=10) + responder(1) + surface(1) + window_id(4) + generation(4)
```

All integers use big-endian byte order. The payload is exactly 10 bytes; frontends reject other payload lengths.

| Field | Meaning |
|-------|---------|
| `responder` | `0` editor view, `1` picker query, `2` search query, `3` inline edit field |
| `surface` | `0` editor, `1` file tree, `2` agent, `3` Git status, `4` conflict, `5` inline edit, `6` inline ask, `7` prompt, `8` picker, `9` completion, `10` command completion, `11` search, `12` focused hover popup, `13` empty launchpad, `14` the tasks drawer |
| `window_id` | Active BEAM editor window ID, unsigned 32-bit |
| `generation` | Prompt activation, picker activation, insert completion, command-completion presentation, or admitted file-tree edit generation; zero for surfaces without a source generation, unsigned 32-bit |

The owner follows keyboard dispatch precedence: conflict, active inline edit, active inline ask, prompt, picker, populated insert-mode completion, command completion, active native search, focused hover, then the active keymap scope. A pending completion trigger without a populated popup does not claim input. A file-tree scope with an admitted edit token names the inline edit field; confirm and cancel restore the editor responder with file-tree surface. Other file-tree, agent, Git status, hover, launchpad, and editor input uses the editor view. Prompt, conflict, inline ask, completion, and command-completion keys also route through that view to the BEAM. Search keys remain in the native search field.

Every scope, including agent, yields command-line input (Escape included) to the command handler, so command completion names the command-completion surface in all scopes.

Normal-mode leader sequences name `editor_view / editor` when the underlying source yields to the leader FSM: the launchpad, file-tree browse, Git status, and agent chat or file viewer navigation. This decision comes from BEAM input admission, not which-key visibility. Native file-tree edits and focused hover keep their earlier handler priority. Focused agent composer input remains agent-owned.

The semantic UI encoder sends exactly one command when the owner changes and on every keyframe, before window content. It sends none when the owner is unchanged in a delta frame. The command belongs to the frame transaction: a rejected frame must not change focus. A recovery keyframe restores the authoritative owner even when the previous frontend state was lost.

Native frontends apply the named responder; they never choose a responder the frame did not name. If a field is not registered yet, they retain the owner and apply it when the field enters the hierarchy. Native modals and active native text editing, including input method composition, defer owner application until editing ends. Window activation, hierarchy rebuild, file drop, and native modal completion reapply the last committed owner.

The Go TUI retains the decoded owner in its committed chrome store and resolves its focused component from that fact, never from surface visibility. It has no native responder chain and continues sending keys to the BEAM. Agent input likewise uses the editor responder on macOS: `agent` is the BEAM-routed surface, not a separate native text field. Command input is `command_completion` or `prompt`, not a new minibuffer responder. Source generations are not a frontend-created counter; the enclosing frame identifies every committed change.

The Go keyboard dispatcher uses that resolved component to gate local navigation, retained-preview activation, agent shortcuts, and transcript-key scrolling. It checks responder and surface together: a native inline-edit owner cannot activate file-tree rows. Missing or invalid ownership falls through to BEAM input, never a visibility-derived fallback.

The generated `focus/` conformance family replays complete frame transactions on Swift, Go, and the BEAM oracle. Every step asserts `expect.focus_target = {surface, responder, window_id, generation}` derived from `MingaEditor.FocusOwner.derive/1`. Picker/search open-close, rename confirm-cancel, agent toggle, unchanged deltas, focused hover, launchpad, and reattach keyframes share the same bytes. Swift additionally hosts production `ContentView` and its registered native fields in `NSWindow`, asserting responder and focused accessibility identity. Activation-dependent AX checks require `NSApp.isActive && window.isKeyWindow`; first-responder checks are unconditional. See the [corpus format](https://github.com/getminga/minga/blob/main/test/conformance/corpus/README.md).

The reattach keyframe carries `reset_frontend: true` as corpus input. Shared runners replace their consumer before decoding it; the native replay also replaces the entire production window hierarchy. Assertions therefore cannot reuse the picker owner or responder established by the preceding frame. Responder waits are observational only, with no repeated focus-policy calls to repair the outcome.

### 0x91 — gui_indent_guides

Sends indent guide column positions and per-line indent levels for one window. Each guide is a vertical line the frontend draws at the given character column. The active guide (containing the cursor) is identified so the frontend can highlight it. Per-line indent levels let the frontend draw guide segments only in leading whitespace, preventing guides from bleeding through text content.

```
opcode(1=0x91) + payload_length(2) + window_id(2) + tab_width(1) + active_guide_col(2) + guide_count(1) + guide_cols... + line_count(2) + indent_levels...

Per guide:
  col(2)

Per line:
  indent_level(1)
```

Fields:
- `window_id`: which editor window these guides belong to
- `tab_width`: the tab width used for indent computation (for frontend reference)
- `active_guide_col`: the character column of the active guide (0xFFFF = no active guide)
- `guide_count`: number of guide columns that follow
- `col`: character column offset from content start (not screen left). The frontend converts to pixel position using `col * cellWidth + gutterPixelWidth`
- `line_count`: number of visible lines with indent level data that follow
- `indent_level`: effective indent level for this visible line (0-255, capped). A guide at column `col` should only be drawn on a line whose `indent_level > col / tab_width` (strict greater-than, so guides appear only in whitespace, not at the text-start column). Blank lines inherit the indent level of the next non-blank line below them so guides span through blank lines

The `line_count` + `indent_levels` section is optional for backward compatibility. If `payload_length` does not leave room for it after the guide columns, the frontend should fall back to drawing full-height guide columns (the pre-v0.4 behavior).

The BEAM sends this per frame as part of the atomic Metal command batch. Guides are gated by the `indent_guides` config option (default `true`). When disabled, no opcode is sent.

### 0x92 — gui_line_spacing

Sends the line spacing multiplier to the GUI frontend. Sent once during startup (alongside `set_font`) and again if the user changes the config at runtime.

```
opcode(1=0x92) + payload_length(2=0x0002) + spacing_x100(2)
```

Fields:
- `spacing_x100`: the spacing multiplier times 100 as a 16-bit unsigned integer. For example, 1.0 is 100, 1.2 is 120, 1.5 is 150.

The frontend uses this to compute `displayCellH = cellH * (spacing_x100 / 100.0)` for all row positioning. Line spacing is a **draw-time rendering hint only**: it has zero influence on BEAM-side layout, viewport, or scroll math. When the spacing changes at runtime the frontend recomputes its own rows-that-fit (`floor(content_pixels / (cell_height × line_spacing))`, one floor, where the pixels live) and sends an ordinary `resize` (0x02) carrying the new content row count. The BEAM lays out in exactly those rows and never divides by the multiplier itself. This resize does not re-trigger `0x92` (the emit is fingerprint-gated on the spacing value), so there is no feedback loop. See `docs/adr/0001-frontend-owns-row-fit.md`.

## Editor Text Presentation (0xA8)

`gui_text_presentation` binds a window's committed row store to an immutable input presentation. Fixed 11 bytes: `opcode:u8 = 0xA8, window_id:u16, presentation_id:u64`, all integers big endian. The command is staged inside a frame transaction after window data. Each frame supplies the current ID for every source-backed editor window; unchanged interaction data may reuse its ID.

A client reports text hits using that presentation ID, the row's store index, the row ID, and row-local composed UTF-16 offset. See `editor_text_event` and `text_presentation_state` in [PROTOCOL.md](PROTOCOL.md). Native drawing must publish its row hit geometry together with the exact snapshot that produced the displayed pixels. Committing a newer snapshot does not replace the input geometry of an older visible snapshot.

For a windowed wrapped payload, `ScrollPresentation.anchor_visual_row_offset` counts continuation rows retained before the visible anchor in that payload. Rows already trimmed from the payload are not counted again. The document viewport's visual-row offset can therefore differ from the payload-relative offset.

<a id="resident-source-lines"></a>
**Resident source lines (protocol_version 64, hidden rows in 66).** Both resident modes use one rule. Every row stands for the number of source lines in its `source_lines` field: 1 for a normal row, 0 for a wrap continuation, virtual line or block row, and for a `fold_start` row 1 in an unwrapped store or the fold's length in a wrapped store. A row that stands for at least one line starts a group, and the rows after it that stand for none (its wrap continuations, virtual lines and block rows) belong to that group. A row's current source line is the sum of the counts before its group's count-bearing row, so the embedded `buf_line` can be historical. The frontend never decides what a fold hides: it holds the rows it was sent, sums their counts, and in an unwrapped store hides the rows the frame names.

A resident store may begin with virtual or block rows that stand for no line (for example a virtual line above line 0). That leading run belongs to line 0's group, so line 0's group begins at row 0 and its count-bearing row is not its first row. A frontend draws a gutter entry and matches the cursor line on the count-bearing row of a group, never on the group's first row, and gives virtual and block rows neither.

**Hidden rows (protocol_version 66).** An unwrapped resident store keeps a row for every line, including the lines a closed fold hides, and every virtual row, including those on hidden lines. Store order is the order without folds: for each line, its rows above, its own row, its rows below. The first line of a closed fold shows a `fold_start` row in its own row's place, with the same row id a header has always had and a count of 1. Closing a fold is a one-row A2 splice that replaces the line's row with the header; opening it replaces the header with the line's row. The hidden lines' rows are never sent again for a toggle, so a toggle costs the same for a 20-line fold and a 10,000-line fold.

Section 0x0D names the rows the frame hides. For a closed fold over lines `first..last`, the hidden rows run from the first row after the header's group (the header and its rows below) up to, but not including, the first row of line `last + 1`'s rows above, or to the end of the store. So the rows above and below the header line stay visible, every row on a hidden line is hidden, and the rows above the first line after the fold stay visible. Those rows sit in the group of line `last`, a hidden line: a source line keeps its own group even when a fold hides it, and a pointer on such a row reports line `last`.

A resident store holds two coordinate spaces:

- A **store index** is a position in the retained store. A2 splices, A9 resident semantics (cursor row, cursorline, selection, guides, diagnostics, annotations) and every other field that names a row use store indices, exactly as before version 66.
- A **visible rank** is a store index less the hidden rows before it, and only a row that is not hidden has one. Every presentation quantity uses visible ranks: the committed anchor's position, a pending local scroll offset, scroll bounds and clamps, the scrollbar's extent and thumb, which rows a viewport draws, a row's y position, the row a pointer hits, and an absolute visual scroll target. The number of visible rows is the store row count less the sum of the hidden counts.

A frontend never draws, hit-tests or gives a gutter entry to a hidden row. Semantics that land on a hidden row are not drawn: a selection, diagnostic or annotation that crosses hidden rows shows only on the rows that show. A frontend converts between the two spaces from the sorted range list with prefix sums and a binary search, so a change to the list costs nothing per row. A wrapped resident store and a windowed payload hide no rows.

A final resident store must satisfy all of the following, or the frame is rejected without publishing any of it:

- every `fold_start` count is in range for the store mode (exactly 1 in an unwrapped store), and the sum of all counts equals `viewport.total_lines` (checked without integer overflow);
- the row count equals `viewport.total_visual_rows`, which counts every store row, hidden or not;
- a `wrap_continuation` row follows a normal, `fold_start` or `wrap_continuation` row;
- a leading run of rows that stand for no line contains only virtual and block rows, and a store with `total_lines > 0` has at least one count-bearing row;
- row ids are unique;
- the resident gutter's `line_count` equals the sum of the counts;
- the anchor line is below `total_lines`, and `anchor_visual_row_offset` is less than the row count of the anchor's group;
- the hidden ranges are strictly ascending with at least one visible row between two ranges, every `row_count` is at least 1, every `start_row` is at least 1, and every range ends within the store (`start_row + row_count <= row count`);
- the anchor's row (the first row of the anchor line's group plus `anchor_visual_row_offset`) is not hidden.

These are checks on the final store. A splice does not have to be aligned to a group boundary; the BEAM aligns its splices, and a frontend judges only the store that results. A fold opening or closing never changes the row-store mode.

A2 splices and A9 layers use store indices, while sparse gutter overrides use source lines. The viewport's logical top selects the first row of the line's group, and `anchor_visual_row_offset` advances within that full group, in store rows.

Every local presentation quantity in a resident store counts visible rows, never source lines and never hidden rows. The two differ as soon as a row stands for several lines or for none, or a fold hides rows. A frontend converts the committed anchor to a store index through its store and then to a visible rank, keeps a pending local offset relative to that rank across commits, and reports a pointer's line as the line of the store row at the resulting visible rank. Like Neovim, Zed and VS Code, a local scroll may bring the last visible row to the top, with wrap on or off, so its bound is `max(visible_rows - 1, 0)`; under the wrapped flag that is `max(total_visual_rows - 1, 0)`, because a wrapped store hides no rows. Elastic presentation must not add pending row motion beyond that bound. The BEAM stops a scroll at the same row, so its echo never moves the view.

## Resident Semantics (0xA9)

`gui_resident_semantics` publishes renderer-owned semantics beside a resident row store. It uses a u32 length envelope. All row coordinates are absolute u32 store indices in the retained store (see [Resident source lines](#resident-source-lines)); a semantic that lands on a hidden row is not drawn. Clients clip and rebase the committed model for the locally displayed slice; they do not recompute indentation, diagnostics, annotations, selection, or cursor policy.

Resident `gui_window_content` commands omit the viewport selection, search, diagnostics, document highlight, annotation, and cursorline sections, and resident frame metadata omits legacy `gui_cursorline` and `gui_indent_guides`. Their legacy cursor and accessibility cursor fields are absent or hidden; the client projects cursor and selection accessibility from the committed resident semantics and local text slice. Search and document highlight colors remain part of each retained row's composed spans. Windowed frames keep the legacy viewport sections and metadata.

Search span coverage uses the source-owned current search-index generation for GUI Find and line-local matching for classic Vim search. Initial residence, changed resident rows, and query-generation replacement therefore compose the correct search spans before any viewport acknowledgement. Document highlights were already retained correctly because their ranges are part of the source decoration snapshot used for resident composition.

```
opcode:u8 = 0xA9
payload_len:u32
version:u8 = 1
mode:u8                         # 0 keyframe, 1 delta
window_id:u16
content_epoch:u32
base_semantic_revision:u32      # 0 for keyframe
result_semantic_revision:u32
target_row_revision:u32          # positive current/final resident text revision
row_count:u32                   # maximum 65,536
first_row_id:u64                # 0 only when row_count is zero
last_row_id:u64                 # 0 only when row_count is zero
flags:u8
cursor_row:u32
cursor_col:u16
optional cursorline
optional selection
guide configuration
row-rank splices
guide range replacements
optional diagnostic replacement
optional annotation replacement
```

Flags are `0x01` cursor eligible, `0x02` cursorline present, `0x04` selection present, `0x08` diagnostics full replace, `0x10` annotations full replace, `0x20` annotation range replacements, and `0x40` diagnostic range replacements. Each layer's full and range replacement flags are mutually exclusive.

Cursorline is `row:u32, bg:u24`. Selection is `type:u8` (`1` character, `2` line), `start_row:u32, start_col:u16, end_row:u32, end_col:u16`. Cursor visibility is a query over the committed model: the cursor must be eligible and its absolute rank must fall inside the displayed local slice. Cursorline follows the same target rank, which prevents a committed viewport clip from creating a ghost line during local scrolling.

Guide configuration is `tab_width:u8, active_guide_col:u16, guide_col_count:u16, guide_cols:u16[]`. It is followed by `row_splice_count:u16` entries of `start_row:u32, delete_count:u32, insert_count:u32`. Splices use immutable-base coordinates, are strictly ordered, do not overlap, and must produce exactly `row_count`. Clients apply them to retained guide, diagnostic, and annotation ranks before replacements. A diagnostic whose start rank is deleted is removed. A diagnostic that starts before a splice keeps its start; its end rank shifts with an insertion or suffix deletion and maps to the nearest inserted rank when its old end is deleted. A transformed diagnostic with an endpoint outside the final resident extent is removed.

Guide replacements are `count:u16`, then `start_row:u32, end_row:u32, run_count:u32` and runs of `start_row:u32, end_row:u32, level:u16`. Ranges and runs are half-open. Runs must be ordered, non-overlapping, contained by their replacement, and completely cover the replacement. A keyframe has one replacement covering `[0, row_count)`. Compressed runs let a blank range inherit the next nonblank level without visiting or transmitting each blank row on an edit.

When flag `0x08` is set, diagnostics replace as `count:u32` followed by `start_row:u32, start_col:u16, end_row:u32, end_col:u16, severity:u8`. With flag `0x40`, the payload begins with `replace_count:u16`; each half-open start-rank replacement carries `start_row:u32, end_row:u32, diagnostic_count:u32` and its diagnostics. Producer revision changes use a full replacement. In-place edits use sparse replacements for diagnostic start groups whose start or end touches an edited row, including multiline diagnostics that start before the edit. Structural row splices shift retained diagnostics without traversing or retransmitting an unchanged suffix. Stale diagnostics outside the current resident extent are omitted.

When flag `0x10` is set, annotations replace as `count:u32` followed by `row:u32, kind:u8, fg:u24, bg:u24, text:string16`. With flag `0x20`, the payload begins with `replace_count:u16`; each half-open replacement carries `start_row:u32, end_row:u32, annotation_count:u32` and its annotations. Structural row splices shift retained annotation ranks, then bounded replacements reconcile the edited ranges.

The command is part of the existing frame transaction. The frontend stages text and semantics, validates the complete candidate, and publishes both in one commit. `base_semantic_revision` is zero for a keyframe, while `target_row_revision` names the positive revision of the staged or retained resident text store and can be greater than one during recovery. The frontend rejects the entire candidate and requests a keyframe for an unsupported version or mode, missing resident window, epoch or base revision mismatch, invalid row revision transition, row count or boundary row ID mismatch, malformed or overlapping splices, overflow, out-of-range sparse entry, or invalid guide coverage. Rejection preserves both previously committed stores. A semantic-only delta retains text row objects and hashes.

## Behavioral Contract

A GUI frontend must satisfy these requirements:

1. **Send `ready` with `frontend_type = 0x01`** (native_gui) in the capabilities payload. This tells the BEAM to send GUI chrome opcodes.

2. **Render cell-grid commands to a pixel surface** (Metal, OpenGL, Vulkan). The BEAM sends editor window content as cell-grid commands. The GUI frontend must maintain a cell grid and render it to a texture/surface.

3. **Render GUI chrome natively.** File tree, status bar, breadcrumb, which-key, completion, picker, agent chat, hover popup, and signature help should be rendered using native UI frameworks (SwiftUI, GTK4, Qt). Do not render them from the cell grid.

4. **Send `gui_action` events for user interactions with chrome.** When a user clicks a tab, selects a completion item, or toggles a panel, encode the action and send it to the BEAM on stdout.

5. **Handle missing opcodes gracefully.** New GUI opcodes may be added in the 0x70-0x8F range. Frontends should skip unknown opcodes rather than crashing. New opcodes in 0x90+ use a documented length-prefixed envelope so frontends can skip unknown standard-envelope opcodes by reading the length. See "Forward-Compatible Opcodes (0x90+)" above.

6. **Process `gui_theme` before rendering other chrome.** The theme command typically arrives early in the first frame. Apply colors before rendering chrome elements to avoid a flash of unstyled content.

## Sequencing

Within a single render cycle (one `{:packet, 4}` framed batch):

1. Cell-grid commands: `clear`, `define_region`, `draw_text` (multiple), `set_cursor`, `set_cursor_shape`, `batch_end`
2. GUI chrome commands: `gui_theme` (if changed), `gui_file_tree`, `gui_which_key`, `gui_completion`, `gui_status_bar`, `gui_picker`, `gui_agent_chat`, `gui_bottom_panel`, `gui_hover_popup`, `gui_signature_help`

Note: GUI chrome commands are sent after `batch_end`. They are separate from the cell-grid frame because they update native UI state, not the pixel surface. The frontend should process them after committing the cell-grid frame to the GPU.

## Implementation References

### Schema and generation

| Component | File | Language |
|-----------|------|----------|
| Opcode schema | `docs/protocol_schema.toml` | TOML |
| Opcode generator | `mix/protocol_generator.ex` and `mix/tasks/protocol.gen.ex` | Elixir |
| Generated Elixir opcodes | `generated/elixir/opcodes.ex` | Elixir |
| Generated Swift opcodes | `macos/.generated/protocol/ProtocolOpcodes.generated.swift` | Swift |
| Generated Zig opcodes | `zig/src/generated/protocol_opcodes.zig` | Zig |

`docs/protocol_schema.toml` is the source of truth. After editing it, run `mix codegen` and commit the refreshed Elixir, Go, and Zig files, including any changes to Zig's public `OP_*` and `GUI_ACTION_*` exports. Swift protocol build inputs remain ignored. A fresh checkout can run `(cd zig && zig build test)` without code generation. Review the schema, generator, tests, and consumer code instead of editing generated files by hand.

### BEAM GUI protocol implementation

| Component | File | Language |
|-----------|------|----------|
| Encoder | `lib/minga_editor/frontend/protocol/gui.ex` | Elixir |
| Theme slot mapping | `lib/minga_editor/ui/theme/slots.ex` | Elixir |
| Integration tests | `test/minga_editor/integration/gui_protocol_test.exs` | Elixir |

### macOS GUI

| Component | File | Language |
|-----------|------|----------|
| Decoder | `macos/Sources/Protocol/ProtocolDecoder.swift` | Swift |
| Generated opcode constants | `macos/.generated/protocol/ProtocolOpcodes.generated.swift` | Swift |
| Non-opcode constants | `macos/Sources/Protocol/ProtocolConstants.swift` | Swift |
| Test harness | `macos/TestHarness/main.swift` | Swift |

### Linux GUI (planned)

The GTK4 frontend will need its own protocol decoder implementing the same opcodes. When building it, use the BEAM encoder and integration tests as the reference, not the Swift decoder (which may have platform-specific assumptions).
