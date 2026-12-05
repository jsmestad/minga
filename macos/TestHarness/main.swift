/// Headless Swift test harness for GUI protocol integration testing.
///
/// Reads {:packet, 4} framed protocol data from stdin, decodes all GUI
/// chrome opcodes, and reports decoded data on stdout as {:packet, 4}
/// framed JSON (one message per opcode received).
///
/// No Metal, SwiftUI, or UI framework needed. Purely a command-line tool
/// for CI-friendly protocol round-trip testing.

import Foundation

// MARK: - I/O helpers

let stdin = FileHandle.standardInput
let stdout = FileHandle.standardOutput
let lock = NSLock()

/// Writes a {:packet, 4} framed message to stdout.
func writeFramed(_ data: Data) {
    var header = Data(count: 4)
    let len = UInt32(data.count)
    header[0] = UInt8((len >> 24) & 0xFF)
    header[1] = UInt8((len >> 16) & 0xFF)
    header[2] = UInt8((len >> 8) & 0xFF)
    header[3] = UInt8(len & 0xFF)
    lock.lock()
    stdout.write(header)
    stdout.write(data)
    lock.unlock()
}

/// Writes a JSON object as a {:packet, 4} framed message.
func writeJSON(_ dict: [String: Any]) {
    if let data = try? JSONSerialization.data(withJSONObject: dict) {
        writeFramed(data)
    }
}

// MARK: - Command to JSON conversion

func jsonUInt64(_ value: UInt64) -> Any {
    if value <= UInt64(Int.max) {
        return Int(value)
    }
    return String(value)
}

func highlightSpanJSON(_ span: GUIHighlightSpan) -> [String: Any] {
    var result: [String: Any] = [:]
    result["start_col"] = Int(span.startCol)
    result["end_col"] = Int(span.endCol)
    result["fg"] = Int(span.fg)
    result["bg"] = Int(span.bg)
    result["attrs"] = Int(span.attrs)
    result["font_weight"] = Int(span.fontWeight)
    result["font_id"] = Int(span.fontId)
    return result
}

func visualRowJSON(_ row: GUIVisualRow) -> [String: Any] {
    let spans: [[String: Any]] = row.spans.map { span in
        highlightSpanJSON(span)
    }
    var result: [String: Any] = [:]
    result["row_type"] = Int(row.rowType.rawValue)
    result["row_id"] = jsonUInt64(row.rowId)
    result["buf_line"] = Int(row.bufLine)
    result["content_hash"] = Int(row.contentHash)
    result["source_lines"] = row.sourceLineCount
    result["text"] = row.text
    result["spans"] = spans
    return result
}

/// Section 0x0D as `[{"start_row", "row_count"}]`, store indices in ascending order.
func hiddenRowsJSON(_ hiddenRows: HiddenRowRanges) -> [[String: Any]] {
    hiddenRows.storeRanges.map { ["start_row": $0.lowerBound, "row_count": $0.count] }
}

func windowRowsDeltaResult(type: String, delta: GUIWindowRowsDelta) -> [String: Any] {
    func entryJSON(_ entry: GUIWindowRowDeltaEntry) -> [String: Any] {
        switch entry {
        case .reference(let rowId, let contentHash):
            return ["entry_type": "ref", "row_id": jsonUInt64(rowId), "content_hash": Int(contentHash)]
        case .full(let row):
            return ["entry_type": "full", "row_id": jsonUInt64(row.rowId), "content_hash": Int(row.contentHash), "text": row.text]
        }
    }

    var result: [String: Any] = [
        "type": type,
        "window_id": Int(delta.windowId),
        "content_epoch": Int(delta.contentEpoch),
        "cursor_visible": delta.cursorVisible,
        "cursor_row": Int(delta.cursorRow),
        "cursor_col": Int(delta.cursorCol),
        "scroll_left": Int(delta.scrollLeft),
        "rows": delta.rows.map(entryJSON)
    ]
    if let splices = delta.rowSplices, let base = delta.baseRowCount, let final = delta.resultRowCount {
        result["base_row_count"] = Int(base)
        result["result_row_count"] = Int(final)
        result["row_splices"] = splices.map { splice in
            ["start_index": Int(splice.startIndex),
             "delete_count": Int(splice.deleteCount),
             "insert_entries": splice.insertEntries.map(entryJSON)] as [String: Any]
        }
    }
    // Present only when the delta carried section 0x0D; an absent section means no hidden rows.
    if let hiddenRows = delta.hiddenRows {
        result["hidden_rows"] = hiddenRowsJSON(hiddenRows)
    }
    return result
}

func commandToJSON(_ command: RenderCommand) -> [String: Any]? {
    switch command {
    case .guiTheme(let slots):
        let slotArray = slots.map { ["slot": Int($0.slotId), "r": Int($0.r), "g": Int($0.g), "b": Int($0.b)] }
        return ["type": "gui_theme", "slots": slotArray]

    case .guiFileTree(let version, let treeFlags, let treeState, let generation, let selectedId, let treeWidth, let rootPath, let errorReason, let entries, let empty):
        let entryArray = entries.map { e -> [String: Any] in
            ["id": e.id, "path": e.path, "name": e.name, "relative_path": e.relPath, "depth": Int(e.depth),
             "is_dir": e.isDir, "is_expanded": e.isExpanded, "is_selected": e.isSelected, "is_focused": e.isFocused,
             "is_active": e.isActive, "is_dirty": e.isDirty, "is_editing": e.isEditing,
             "editing_token": Int(e.editingToken), "git_status": Int(e.gitStatus), "icon": e.icon]
        }
        var result: [String: Any] = ["type": "gui_file_tree", "version": Int(version), "tree_flags": Int(treeFlags), "tree_state": Int(treeState), "generation": Int(generation), "selected_id": selectedId, "tree_width": Int(treeWidth), "root_path": rootPath, "error_reason": errorReason, "entries": entryArray]
        if let empty { result["empty"] = emptyListJSON(empty) }
        return result

    case .guiGitStatus(let repoState, _, let ahead, let behind, let branchName, let entries, _, _, _, _, _, let panelID, _, let empty):
        var result: [String: Any] = ["type": "gui_git_status", "repo_state": Int(repoState), "ahead": Int(ahead), "behind": Int(behind), "branch": branchName, "entry_count": entries.count, "panel_id": Int(panelID)]
        if let empty { result["empty"] = emptyListJSON(empty) }
        return result

    case .guiCompletion(let visible, let anchorRow, let anchorCol, let selectedIndex, let selectedItemID, let items, let documentation, let totalCount, let matchedCount, let incomplete, let generation):
        let itemArray = items.map { i -> [String: Any] in
            ["id": i.id, "source": i.source, "label": i.label, "detail": i.detail, "kind": Int(i.kind.rawValue), "match_ranges": i.matchRanges.map { ["start": Int($0.start), "length": Int($0.length)] }]
        }
        return ["type": "gui_completion", "visible": visible, "anchor_row": Int(anchorRow), "anchor_col": Int(anchorCol), "selected_index": Int(selectedIndex), "selected_item_id": selectedItemID, "items": itemArray, "documentation": documentation, "total_count": Int(totalCount), "matched_count": Int(matchedCount), "incomplete": incomplete, "generation": Int(generation)]

    case .guiMenuBar(let items):
        let decoded = items.map { item -> [String: Any] in
            ["path": item.path, "label": item.label, "section": item.section, "kind": Int(item.kind),
             "command": item.command, "platform_key": item.platformKey]
        }
        return ["type": "gui_menu_bar", "items": decoded]

    case .guiWhichKey(let model):
        let entries = model.entries.map { e -> [String: Any] in
            ["kind": Int(e.kind), "key": e.key, "codepoint": Int(e.codepoint), "modifiers": Int(e.modifiers), "label": e.label,
             "section": e.section, "count": e.count, "count_tone": Int(e.countTone.rawValue), "platform_key": e.platformKey]
        }
        let crumbs = model.breadcrumb.map { ["key": $0.key, "label": $0.label, "path": $0.path] }
        let hints = model.hints.map { ["key": $0.key, "label": $0.label] }
        return ["type": "gui_which_key", "visible": model.visible, "path": model.path, "breadcrumb": crumbs,
                "count": model.count, "count_tone": Int(model.countTone.rawValue), "hints": hints, "entries": entries]

    case .guiStatusBar(let update):
        var result: [String: Any] = [:]
        result["type"] = "gui_status_bar"
        result["content_kind"] = Int(update.contentKind.rawValue)
        result["mode"] = Int(update.mode.rawValue)
        result["cursor_line"] = Int(update.cursorLine)
        result["cursor_col"] = Int(update.cursorCol)
        result["line_count"] = Int(update.lineCount)
        result["flags"] = Int(update.flags.rawValue)
        result["safe_mode"] = update.safeMode
        result["lsp_status"] = Int(update.lspStatus)
        result["git_branch"] = update.gitBranch
        result["message"] = update.message
        result["message_actions"] = update.messageActions.map { ["id": $0.id, "key": $0.key, "label": $0.label] }
        result["filetype"] = update.filetype
        result["error_count"] = Int(update.errorCount)
        result["warning_count"] = Int(update.warningCount)
        result["model_name"] = update.modelName
        result["message_count"] = Int(update.messageCount)
        result["session_status"] = Int(update.sessionStatus.rawValue)
        result["info_count"] = Int(update.infoCount)
        result["hint_count"] = Int(update.hintCount)
        result["macro_recording"] = Int(update.macroRecording)
        result["parser_status"] = Int(update.parserStatus)
        result["agent_status"] = Int(update.agentStatus.rawValue)
        result["active_tool_name"] = update.activeToolName
        result["git_added"] = Int(update.gitAdded)
        result["git_modified"] = Int(update.gitModified)
        result["git_deleted"] = Int(update.gitDeleted)
        result["icon"] = update.icon
        result["icon_color_r"] = Int(update.iconColorR)
        result["icon_color_g"] = Int(update.iconColorG)
        result["icon_color_b"] = Int(update.iconColorB)
        result["filename"] = update.filename
        result["background_subagent_count"] = Int(update.backgroundSubagentCount)
        result["background_subagent_label"] = update.backgroundSubagentLabel
        result["indent_type"] = Int(update.indent.kind)
        result["indent_size"] = Int(update.indent.size)
        result["modeline_left_segments"] = statusBarSegmentsToJSON(update.modelineLeftSegments)
        result["modeline_right_segments"] = statusBarSegmentsToJSON(update.modelineRightSegments)
        result["selection_mode"] = Int(update.selection.mode)
        result["selection_size"] = Int(update.selection.size)
        if let review = update.review {
            result["review"] = [
                "path": review.path, "freshness": Int(review.freshness.rawValue),
                "generation": Int(review.generation), "item_id": review.itemID,
                "conflict_index": Int(review.conflictIndex ?? 0),
                "keep_mine_key": review.keepMineKey, "use_agent_key": review.useAgentKey
            ]
        }
        return result

    case .guiPicker(let visible, let selectedIndex, let filteredCount, let totalCount, let title, let query, let hasPreview, let items, let modePrefix, let loadStatus, let queryGeneration, let acknowledgedQueryEditSeq, let activationGeneration, let listRevision, let empty, let listKeys, let keys, let enterSelects, let hints, let presentation):
        let itemArray = items.map { i -> [String: Any] in
            ["label": i.label, "description": i.description, "icon_color": Int(i.iconColor), "annotation": i.annotation, "flags": Int(i.flags), "match_positions": i.matchPositions.map { Int($0) }, "activation_id": Int(i.activationID), "status": i.status, "status_tone": Int(i.statusTone.rawValue), "group": i.group, "subgroup": i.subgroup]
        }
        var result: [String: Any] = ["type": "gui_picker", "visible": visible]
        result["selected_index"] = Int(selectedIndex)
        result["filtered_count"] = Int(filteredCount)
        result["total_count"] = Int(totalCount)
        result["title"] = title
        result["query"] = query
        result["query_generation"] = Int(queryGeneration)
        result["acknowledged_query_edit_seq"] = Int(acknowledgedQueryEditSeq)
        result["activation_generation"] = Int(activationGeneration)
        result["list_revision"] = Int(listRevision)
        result["presentation"] = Int(presentation.rawValue)
        result["mode_prefix"] = modePrefix
        result["has_preview"] = hasPreview
        result["items"] = itemArray
        result["keys"] = keys.map { ["codepoint": Int($0.codepoint), "modifiers": Int($0.modifiers), "delta": $0.delta] }
        result["enter_selects"] = enterSelects
        switch loadStatus {
        case .ready: result["load_status"] = "ready"
        case .loading: result["load_status"] = "loading"
        case .error(let msg): result["load_status"] = "error"; result["load_status_error"] = msg
        }
        if let empty { result["empty"] = emptyListJSON(empty) }
        result["list_keys"] = listKeys
        result["hints"] = hints.map { ["keys": $0.keys, "word": $0.word] }
        return result

    case .guiActMenu(let menu):
        guard let menu else { return ["type": "gui_act_menu", "visible": false] }
        let anchor: (UInt16, UInt16) = switch menu.anchor {
        case .centered: (.max, .max)
        case .caret: (0xFFFE, 0xFFFE)
        case .grid(let row, let column): (row, column)
        }
        func row(_ row: Wire.ActMenu.Row) -> [String: Any] {
            ["id": Int(row.id), "key": row.key, "label": row.label, "hint": row.hint,
             "detail": row.detail, "section": row.section, "destructive": row.destructive]
        }
        return ["type": "gui_act_menu", "visible": true, "offer_id": jsonUInt64(menu.offerID),
                "bound_keys": menu.boundKeys,
                "role": Int(menu.role.rawValue), "anchor_row": Int(anchor.0), "anchor_column": Int(anchor.1),
                "selected": Int(menu.selectedID), "title": menu.title, "query": menu.query,
                "lead": menu.lead.map(row), "rows": menu.rows.map(row)]

    case .guiFileLocationAction(let action):
        return ["type": "gui_file_location_action", "kind": Int(action.kind.rawValue), "path": action.path]

    case .guiPickerPreview(let visible, let lines):
        let lineArray = lines.map { segments -> [[String: Any]] in
            segments.map { seg in
                ["text": seg.text, "fg_color": Int(seg.fgColor), "bold": seg.bold]
            }
        }
        return ["type": "gui_picker_preview", "visible": visible, "lines": lineArray]

    case .guiTaskReview(let review):
        return [
            "type": "gui_task_review", "window_id": review.windowID, "generation": review.generation,
            "offer": review.offer, "selected_line": review.selectedLine.map { $0 as Any } ?? NSNull(),
            "closed_groups": review.closedGroups.sorted(), "replace_nodes": review.replaceNodes,
            "nodes": review.nodes.map { node in
                ["id": node.id, "parent_id": node.parentID, "kind": node.kind.rawValue, "line": node.line,
                 "flags": node.flags, "fields": node.fields.map { field in
                    ["role": field.role.rawValue, "state": field.state, "action": field.action,
                     "first_byte": field.firstByte, "last_byte": field.lastByte, "text": field.text] as [String: Any]
                 }] as [String: Any]
            }
        ]
    case .guiTasksDrawer(let drawer):
        let hint = { (hint: Wire.TasksDrawer.Hint) -> [String: Any] in ["key": hint.key, "label": hint.label] }
        return [
            "type": "gui_tasks_drawer", "visible": drawer.visible, "focused": drawer.focused,
            "view": Int(drawer.view.rawValue), "view_title": drawer.viewTitle, "view_lines": drawer.viewLines,
            "view_offset": drawer.viewOffset, "prompt": drawer.prompt,
            "key_offer": drawer.keyOffer,
            "empty": drawer.empty.map { empty -> [String: Any] in
                [
                    "title": empty.title, "why": empty.why, "selected": Int(empty.selected),
                    "actions": empty.actions.map { ["id": $0.id, "key": $0.key, "label": $0.label] }
                ]
            } ?? NSNull(),
            "name": drawer.name, "title": drawer.title, "note": drawer.note,
            "counts": drawer.counts.map { ["state": $0.state.rawValue, "count": $0.count] },
            "hints": drawer.hints.map(hint),
            "rows": drawer.rows.map { row -> [String: Any] in
                [
                    "id": row.id, "depth": Int(row.depth), "last": row.isLastChild, "selected": row.isSelected,
                    "state": row.state?.rawValue ?? "", "title": row.title, "words": row.words, "age": row.age,
                    "detail": row.detail, "actions": row.actions.map(hint), "approval_offer": row.approvalOffer
                ]
            }
        ]

    case .guiAgentHelp(let visible, let groups):
        return [
            "type": "gui_agent_help", "visible": visible,
            "groups": groups.map { group -> [String: Any] in
                ["title": group.title, "bindings": group.bindings.map {
                    ["key": $0.key, "description": $0.description]
                }]
            }
        ]

    case .guiAgentQueue(let queue):
        guard let queue else { return ["type": "gui_agent_queue", "visible": false] }
        func rowJSON(_ row: Wire.AgentQueue.Row) -> [String: Any] {
            [
                "id": jsonUInt64(row.id), "revision": jsonUInt64(row.identity.revision),
                "kind": Int(row.kind.rawValue), "label": row.label, "preview": row.preview,
                "attachment_count": Int(row.attachmentCount)
            ]
        }
        var result: [String: Any] = [
            "type": "gui_agent_queue", "visible": true, "focused": queue.focused,
            "workspace_id": Int(queue.origin.workspaceID), "record_id": queue.origin.recordID,
            "title": queue.title, "summary": queue.summary, "removed_note": queue.removedNote,
            "selected_id": jsonUInt64(queue.selectedID ?? 0),
            "hints": queue.hints.map { ["action": Int($0.action.rawValue), "key": $0.key, "label": $0.label] },
            "pending": queue.pending.map(rowJSON), "removed": queue.removed.map(rowJSON)
        ]
        if let empty = queue.empty { result["empty"] = emptyListJSON(empty) }
        return result

    case .guiAgentChat(let visible, let status, let model, let thinkingLevel, let prompt, let promptLineCount, let promptCursorLine, let promptCursorCol, let promptVimMode, let promptVisibleRows, let promptCompletion, let pendingToolName, let pendingToolSummary, let draftAttachmentCount, let draftAttachmentOffer, let question, let stopTarget, let promptPresentation, _, let lifecycle, _, let continueTarget, let promptFocused, let title):
        let phase: String
        let reason: String
        var startRemedy: AgentStartRemedy? = nil
        switch lifecycle {
        case .conversation: (phase, reason) = ("conversation", "")
        case .starting: (phase, reason) = ("starting", "")
        case .failed(let message, let remedy, _): (phase, reason, startRemedy) = ("failed", message, remedy)
        case .unavailable: (phase, reason) = ("unavailable", "")
        }
        let result: [String: Any] = [
            "type": "gui_agent_chat",
            "visible": visible,
            "status": Int(status.rawValue),
            "lifecycle": phase,
            "lifecycle_reason": reason,
            "lifecycle_remedy": Int(startRemedy?.kind.rawValue ?? 0),
            "lifecycle_action_label": startRemedy?.label ?? "",
            "lifecycle_key_hint": startRemedy?.keyHint ?? "",
            "lifecycle_headline": lifecycle.notice?.headline ?? "",
            "lifecycle_note": lifecycle.notice?.note ?? "",
            "title": title,
            "model": model,
            "thinking_level": thinkingLevel,
            "prompt": prompt,
            "prompt_line_count": Int(promptLineCount),
            "prompt_cursor_line": Int(promptCursorLine),
            "prompt_cursor_col": Int(promptCursorCol),
            "prompt_vim_mode": Int(promptVimMode.rawValue),
            "prompt_focused": promptFocused,
            "prompt_visible_rows": Int(promptVisibleRows),
            "has_completion": promptCompletion != nil,
            "draft_attachment_count": Int(draftAttachmentCount),
            "draft_attachment_offer": draftAttachmentOffer,
            "prompt_presentation": promptPresentation,
            "question_offer": question?.offer ?? 0,
            "question_prompt": question?.prompt ?? "",
            "stop_session_id": stopTarget?.sessionID ?? "",
            "stop_request_id": stopTarget?.requestID ?? "",
            "continue_session_id": continueTarget?.sessionID ?? "",
            "continue_request_id": continueTarget?.requestID ?? "",
            "pending_tool_name": pendingToolName ?? "",
            "pending_tool_summary": pendingToolSummary
        ]
        return result

    case .guiSubagentPeek(let peek):
        return [
            "type": "gui_subagent_peek",
            "parent_window_id": peek.parentWindowID,
            "steps": peek.steps.map { ["entry_id": $0.entryID, "token": $0.token, "label": $0.label, "report": $0.report] },
            "pane_token": peek.pane?.token ?? "",
            "result": peek.pane?.result ?? "",
            "sibling_tokens": peek.pane?.siblings.map(\.token) ?? []
        ]
    case .guiSubagentPeekTranscript(let mode, let epoch, let truncated, let trimFront, let baseCount, let messages):
        return [
            "type": "gui_subagent_peek_transcript", "mode": Int(mode), "epoch": Int(epoch), "truncated": truncated,
            "trim_front": Int(trimFront), "base_count": Int(baseCount), "entry_ids": messages.map(\.beamId)
        ]

    case .guiAgentTranscript(let mode, let epoch, let truncated, let trimFront, let baseCount, let messages):
        let approvals = messages.compactMap { message -> [String: Any]? in
            guard case .approvalToolCall(let name, let summary, let toolCallId, let sessionId, let requestId, let previewKind, let previewLines) = message.content else {
                return nil
            }
            return [
                "beam_id": Int(message.beamId),
                "name": name,
                "summary": summary,
                "tool_call_id": toolCallId,
                "session_id": sessionId,
                "request_id": requestId,
                "preview_kind": Int(previewKind),
                "preview_lines": previewLines
            ]
        }
        let sourceLinks = messages.compactMap { message -> [String: Any]? in
            guard let source = message.sourceOffer else { return nil }
            let step: Wire.ToolStep
            let styled: Bool
            switch message.content {
            case .toolCall(_, _, _, _, _, _, _, _, _, _, let value):
                step = value
                styled = false
            case .styledToolCall(_, _, _, _, _, _, _, _, _, _, let value):
                step = value
                styled = true
            default:
                return nil
            }
            let retained: Any = message.retainedOutputOffer.map {
                String(format: "%016llx%016llx", $0.high, $0.low)
            } as Any? ?? NSNull()
            return [
                "beam_id": Int(message.beamId),
                "label": source.label,
                "offer": String(format: "%016llx%016llx", source.high, source.low),
                "retained_output_offer": retained,
                "step": step.text,
                "styled": styled
            ]
        }
        return [
            "type": "gui_agent_transcript",
            "mode": Int(mode),
            "epoch": Int(epoch),
            "truncated": truncated,
            "trim_front": Int(trimFront),
            "base_count": Int(baseCount),
            "message_ids": messages.map { Int($0.beamId) },
            "approvals": approvals,
            "source_links": sourceLinks
        ]

    case .guiGutterSeparator(let col, let r, let g, let b):
        return ["type": "gui_gutter_separator", "col": Int(col), "r": Int(r), "g": Int(g), "b": Int(b)]

    case .guiCursorline(let row, let r, let g, let b):
        return ["type": "gui_cursorline", "row": Int(row), "r": Int(r), "g": Int(g), "b": Int(b)]

    case .guiOutputDrawer(let drawer):
        return [
            "type": "gui_output_drawer", "visible": drawer.offer != 0,
            "offer": drawer.offer, "stream_instance": drawer.streamInstance,
            "focused": drawer.focused, "title": drawer.title, "level_mask": drawer.levelMask,
            "subsystem_mask": drawer.subsystemMask, "query": drawer.query, "selected_id": drawer.selectedID,
            "follow": drawer.follow, "height_percent": drawer.heightPercent, "replace_rows": drawer.replaceRows,
            "first_retained_id": drawer.firstRetainedID,
            "anchor_id": drawer.anchorID, "resume_generation": drawer.resumeGeneration,
            "scroll_sequence": drawer.scrollSequence,
            "rows": drawer.rows.map { row -> [String: Any] in
                ["id": row.id, "level": row.level.rawValue, "subsystem": row.subsystem.rawValue,
                 "ts_secs": row.tsSecs, "has_source": row.hasSource, "text": row.text]
            }
        ]

    case .beginFrame(let frameSeq, let baseFrameSeq, let generation):
        return ["type": "begin_frame", "frame_seq": Int(frameSeq), "base_frame_seq": Int(baseFrameSeq), "generation": Int(generation)]

    case .commitFrame(let frameSeq, let seq):
        return ["type": "commit_frame", "frame_seq": Int(frameSeq), "input_seq": Int(seq)]


    case .guiGutter(let data):
        let gutterEntries: [Wire.GutterEntry]
        let residentIdentity: Wire.ResidentGutterIdentity?
        let retainOverrides: Bool
        switch data.entryUpdate {
        case .replace(let replacement):
            residentIdentity = replacement.residentIdentity
            gutterEntries = replacement.residentOverrides ?? Array(replacement)
            retainOverrides = false
        case .retainResident(let identity):
            residentIdentity = identity
            gutterEntries = []
            retainOverrides = true
        }
        let entries = gutterEntries.map { e -> [String: Any] in
            ["buf_line": Int(e.bufLine),
             "display_type": Int(e.displayType.rawValue),
             "sign_type": Int(e.signType.rawValue),
             "fold_end_line": e.foldEndLine.map { Int($0) } ?? NSNull()]
        }
        var result: [String: Any] = [
            "type": "gui_gutter", "window_id": Int(data.windowId),
            "content_row": Int(data.contentRow), "content_col": Int(data.contentCol),
            "content_height": Int(data.contentHeight),
            "content_width": Int(data.contentWidth), "is_active": data.isActive,
            "cursor_line": Int(data.cursorLine),
            "line_number_style": Int(data.lineNumberStyle.rawValue),
            "line_number_width": Int(data.lineNumberWidth),
            "sign_col_width": Int(data.signColWidth),
            "entries": entries
        ]
        result["cursor_diagnostic"] = data.cursorDiagnostic
        result["review_marks"] = data.reviewMarks.sorted { $0.key < $1.key }.map {
            ["row_id": jsonUInt64($0.key), "kind": Int($0.value.rawValue)]
        }
        if let residentIdentity {
            result["content_epoch"] = Int(residentIdentity.contentEpoch)
            result["line_count"] = Int(residentIdentity.lineCount)
            result["retain_overrides"] = retainOverrides
        }
        return result

    case .guiWindowContent(let data):
        let decodedRows = data.rowStore.rows(in: 0..<data.rowStore.count).rows
        let rows: [[String: Any]] = decodedRows.map { row in
            visualRowJSON(row)
        }
        var result: [String: Any] = [
            "type": "gui_window_content", "window_id": Int(data.windowId),
            "full_refresh": data.fullRefresh,
            "cursor_row": Int(data.cursorRow), "cursor_col": Int(data.cursorCol),
            "cursor_shape": Int(data.cursorShape.rawValue),
            "rows": rows,
            "search_match_count": data.searchMatches.count,
            "diagnostic_count": data.diagnosticUnderlines.count,
            // An absent section and an empty one both mean no hidden rows, so a full snapshot always reports the list.
            "hidden_rows": hiddenRowsJSON(data.hiddenRows)
        ]
        if let sel = data.selection {
            result["selection"] = ["type": Int(sel.type.rawValue),
                                   "start_row": Int(sel.startRow), "start_col": Int(sel.startCol),
                                   "end_row": Int(sel.endRow), "end_col": Int(sel.endCol)]
        }
        return result

    case .guiFocusOwner(let owner):
        return [
            "type": "gui_focus_owner", "responder": Int(owner.responder),
            "surface": Int(owner.surface), "window_id": Int(owner.windowID),
            "generation": Int(owner.generation)
        ]

    case .guiResidentSemantics(let update):
        var result: [String: Any] = [
            "type": "gui_resident_semantics", "version": Int(update.version),
            "mode": Int(update.mode), "window_id": Int(update.windowId),
            "content_epoch": Int(update.contentEpoch), "base_revision": Int(update.baseRevision),
            "revision": Int(update.revision), "row_revision": Int(update.targetRowRevision),
            "row_count": Int(update.rowCount), "first_row_id": String(update.firstRowId),
            "last_row_id": String(update.lastRowId),
            "cursor": ["eligible": update.cursor.eligible, "row": Int(update.cursor.row), "col": Int(update.cursor.col)],
            "tab_width": Int(update.tabWidth), "active_guide_col": Int(update.activeGuideCol),
            "guide_cols": update.guideCols.map { Int($0) },
            "row_splices": update.rowSplices.map { ["start": Int($0.start), "delete": Int($0.deleteCount), "insert": Int($0.insertCount)] },
            "guide_replacements": update.guideReplacements.map { replacement in
                ["start": Int(replacement.start), "end": Int(replacement.end), "runs": replacement.runs.map { ["start": Int($0.start), "end": Int($0.end), "level": Int($0.level)] }] as [String: Any]
            }
        ]
        if let line = update.cursorline { result["cursorline"] = ["row": Int(line.row), "bg": Int(line.bg)] }
        if let selection = update.selection {
            result["selection"] = ["type": Int(selection.type.rawValue), "start_row": Int(selection.startRow), "start_col": Int(selection.startCol), "end_row": Int(selection.endRow), "end_col": Int(selection.endCol)]
        }
        switch update.diagnostics {
        case .retain: result["diagnostic_mode"] = "retain"
        case .replace(let values):
            result["diagnostic_mode"] = "replace"
            result["diagnostics"] = values.map { ["start_row": Int($0.startRow), "start_col": Int($0.startCol), "end_row": Int($0.endRow), "end_col": Int($0.endCol), "severity": Int($0.severity.rawValue)] }
        case .replaceRanges(let ranges):
            result["diagnostic_mode"] = "ranges"
            result["diagnostic_ranges"] = ranges.map { ["start": Int($0.start), "end": Int($0.end), "count": $0.diagnostics.count] }
        }
        switch update.annotations {
        case .retain: result["annotation_mode"] = "retain"
        case .replace(let values):
            result["annotation_mode"] = "replace"
            result["annotations"] = values.map { ["row": Int($0.row), "kind": Int($0.kind.rawValue), "fg": Int($0.fg), "bg": Int($0.bg), "text": $0.text] as [String: Any] }
        case .replaceRanges(let ranges):
            result["annotation_mode"] = "ranges"
            result["annotation_ranges"] = ranges.map { ["start": Int($0.start), "end": Int($0.end), "count": $0.annotations.count] }
        }
        return result

    case .guiWindowOverlayDelta(let delta):
        var result: [String: Any] = [
            "type": "gui_window_overlay_delta",
            "window_id": Int(delta.windowId),
            "content_epoch": Int(delta.contentEpoch),
            "cursor_visible": delta.cursorVisible,
            "cursor_row": Int(delta.cursorRow),
            "cursor_col": Int(delta.cursorCol),
            "cursor_shape": Int(delta.cursorShape.rawValue)
        ]
        if let cursorline = delta.cursorline {
            result["cursorline"] = ["row": Int(cursorline.row), "bg": Int(cursorline.bg)]
        }
        return result

    case .guiWindowViewportDelta(let delta):
        return windowRowsDeltaResult(type: "gui_window_viewport_delta", delta: delta)

    case .guiWindowRowsDelta(let delta):
        return windowRowsDeltaResult(type: "gui_window_rows_delta", delta: delta)

    case .guiMinibuffer(let visible, let mode, let cursorPos, let prompt,
                         let input, let context, let selectedIndex,
                         let totalCandidates, let candidates, let generation):
        var result: [String: Any] = [:]
        result["type"] = "gui_minibuffer"
        result["visible"] = visible
        result["mode"] = Int(mode.rawValue)
        result["cursor_pos"] = Int(cursorPos)
        result["prompt"] = prompt
        result["input"] = input
        result["context"] = context
        result["selected_index"] = Int(selectedIndex)
        result["total_candidates"] = Int(totalCandidates)
        result["generation"] = Int(generation)
        result["candidates"] = candidates.map { c in
            ["id": c.id, "match_score": Int(c.matchScore), "label": c.label, "description": c.description] as [String: Any]
        }
        return result

    case .guiEditTimeline(let visible, let viewingIndex, let entries, let files, let generation):
        return [
            "type": "gui_edit_timeline",
            "visible": visible,
            "viewing_index": Int(viewingIndex),
            "generation": Int(generation),
            "entries": entries.map { entry in
                [
                    "entry_id": entry.entryID,
                    "index": Int(entry.index),
                    "tool_name": entry.toolName,
                    "timestamp_delta": Int(entry.timestampDelta)
                ] as [String: Any]
            },
            "files": files.map { file in
                [
                    "path": file.path,
                    "entry_count": Int(file.entryCount),
                    "lines_added": Int(file.linesAdded),
                    "lines_removed": Int(file.linesRemoved),
                    "review_status": Int(file.reviewStatus)
                ] as [String: Any]
            }
        ]

    default:
        return nil
    }
}

/// An empty list as JSON: what happened, why, and the next steps.
func emptyListJSON(_ empty: Wire.EmptyList) -> [String: Any] {
    let actions: [[String: Any]] = empty.actions.map { ["id": $0.id, "key": $0.key, "label": $0.label] }
    return ["glyph": empty.glyph, "title": empty.title, "why": empty.why, "selected": Int(empty.selected), "actions": actions]
}

func statusBarSegmentsToJSON(_ segments: [Wire.StatusBarSegment]) -> [[String: Any]] {
    return segments.map { segment in
        [
            "name": segment.kind,
            "text": segment.text,
            "fg_color": Int(segment.fgColor),
            "bg_color": Int(segment.bgColor),
            "attrs": Int(segment.attrs),
            "command": segment.command,
            "drop": Int(segment.drop),
            "compact": segment.compact as Any? ?? NSNull(),
            "state": segment.state?.rawValue as Any? ?? NSNull(),
            "key": segment.key,
            "label": segment.label
        ]
    }
}


// MARK: - Main loop

/// Send a ready signal so the BEAM knows we're alive.
func sendReady() {
    writeJSON(["type": "ready"])
}

func makeDecodeBenchmarkPacket(size: Int) -> Data {
    // set_title is a real rendering command and forces construction of the
    // immutable String values published in DecodedFrame. Chunking at u16.max
    // keeps the packet protocol-compatible while exercising owned-copy metrics.
    var packet = Data(capacity: size)
    var remaining = size
    while remaining > 65_538 {
        let commandSize = remaining - 65_538 == 1 ? 65_537 : 65_538
        let textSize = commandSize - 3
        packet.append(OP_SET_TITLE)
        packet.append(UInt8((textSize >> 8) & 0xFF))
        packet.append(UInt8(textSize & 0xFF))
        packet.append(Data(repeating: 0x61, count: textSize))
        remaining -= commandSize
    }
    if remaining == 2 {
        packet.append(contentsOf: [OP_SET_CURSOR_SHAPE, CURSOR_BLOCK])
    } else if remaining >= 3 {
        let textSize = remaining - 3
        packet.append(OP_SET_TITLE)
        packet.append(UInt8((textSize >> 8) & 0xFF))
        packet.append(UInt8(textSize & 0xFF))
        packet.append(Data(repeating: 0x61, count: textSize))
    }
    return packet
}

func decodeBenchmarkNanoseconds(_ duration: Duration) -> Double {
    let components = duration.components
    return Double(components.seconds) * 1_000_000_000 + Double(components.attoseconds) / 1_000_000_000
}

func runDecodeBenchmark() throws {
    let sizes = [64 * 1024, 1024 * 1024, 16 * 1024 * 1024, 64 * 1024 * 1024]
    var measurements: [[String: Any]] = []
    var baselineNanoseconds = 0.0

    // Keep one-time Swift/Foundation initialization out of the linear baseline.
    _ = try decodeFrame(from: makeDecodeBenchmarkPacket(size: sizes[0]))

    for size in sizes {
        let decodedFrame = try decodeFrame(from: makeDecodeBenchmarkPacket(size: size), collectOwnedMetrics: true)
        let handoff = ProtocolEventHandoff(consume: { _ in })
        let frame = handoff.deliver(decodedFrame)
        let nanoseconds = decodeBenchmarkNanoseconds(frame.metrics.decodeDuration)
        if baselineNanoseconds == 0 { baselineNanoseconds = max(nanoseconds, 1_000) }
        let linearBudget = max(1_000_000, baselineNanoseconds * Double(size / sizes[0]) * 4)
        let expectedOwnedBytes = size - frame.commands.count * 3
        let expectedOwnedAllocations = frame.commands.count + 1
        guard frame.metrics.bytesCopied == expectedOwnedBytes,
              frame.metrics.allocations == expectedOwnedAllocations,
              frame.metrics.actorHopCount == 1,
              nanoseconds <= linearBudget else {
            throw ProtocolDecodeError.malformed
        }
        measurements.append(["packet_bytes": size, "bytes_copied": frame.metrics.bytesCopied, "allocations": frame.metrics.allocations, "decode_nanoseconds": nanoseconds, "actor_hop_count": frame.metrics.actorHopCount, "linear_budget_nanoseconds": linearBudget])
    }

    let output = try JSONSerialization.data(withJSONObject: ["configuration": "release", "measurements": measurements], options: [.sortedKeys])
    stdout.write(output)
    stdout.write(Data([0x0A]))
}

if CommandLine.arguments.contains("--decode-benchmark") {
    do {
        try runDecodeBenchmark()
        exit(EXIT_SUCCESS)
    } catch {
        FileHandle.standardError.write(Data("decode benchmark failed: \(error)\n".utf8))
        exit(EXIT_FAILURE)
    }
}

sendReady()

// Read {:packet, 4} framed messages from stdin.
while true {
    // Read 4-byte length header.
    let headerData = stdin.readData(ofLength: 4)
    if headerData.count < 4 {
        break // stdin closed
    }

    let len = Int(headerData[0]) << 24
        | Int(headerData[1]) << 16
        | Int(headerData[2]) << 8
        | Int(headerData[3])

    if len == 0 { continue }

    // Read the payload.
    var payload = Data()
    while payload.count < len {
        let chunk = stdin.readData(ofLength: len - payload.count)
        if chunk.isEmpty { break }
        payload.append(chunk)
    }

    if payload.count < len { break }

    // Decode and report.
    do {
        try decodeCommands(from: payload) { command in
            if let json = commandToJSON(command) {
                writeJSON(json)
            }
        }
    } catch {
        writeJSON(["type": "error", "message": "\(error)"])
    }
}
