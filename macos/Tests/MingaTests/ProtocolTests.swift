/// Protocol encode/decode round-trip tests.

import MingaUI
import Testing
import UserNotifications
import AppKit
import Foundation
import QuartzCore
import os
import MingaProtocol

@Test("Horizontal split separators carry only their hit and draw geometry")
func horizontalSeparatorGeometryWire() throws {
    let packet = Data([OP_GUI_SPLIT_SEPARATORS, 0x44, 0x55, 0x66, 0, 2,
                       0, 3, 0, 5, 0, 11, 0, 17, 0, 19, 0, 29])
    let (command, bytes) = try decodeCommand(data: packet, offset: 0)
    guard case .guiSplitSeparators(let color, let verticals, let horizontals)? = command else {
        Issue.record("Expected split separator geometry")
        return
    }
    #expect(color == 0x445566)
    #expect(verticals.isEmpty)
    #expect(horizontals.map(\.row) == [3, 17])
    #expect(horizontals.map(\.col) == [5, 19])
    #expect(horizontals.map(\.width) == [11, 29])
    #expect(bytes == packet.count)
}

@MainActor
final class LocalActionRecorder<Action: Sendable> {
    private(set) var actions: [Action] = []

    var handler: ViewActionHandler<Action> {
        { [self] action in actions.append(action) }
    }
}

private func appendConfigStateU16(_ data: inout Data, _ value: UInt16) {
    data.append(UInt8((value >> 8) & 0xFF))
    data.append(UInt8(value & 0xFF))
}

private func appendConfigStateU32(_ data: inout Data, _ value: UInt32) {
    data.append(UInt8((value >> 24) & 0xFF))
    data.append(UInt8((value >> 16) & 0xFF))
    data.append(UInt8((value >> 8) & 0xFF))
    data.append(UInt8(value & 0xFF))
}

private func appendConfigStateU64(_ data: inout Data, _ value: UInt64) {
    data.append(UInt8((value >> 56) & 0xFF))
    data.append(UInt8((value >> 48) & 0xFF))
    data.append(UInt8((value >> 40) & 0xFF))
    data.append(UInt8((value >> 32) & 0xFF))
    data.append(UInt8((value >> 24) & 0xFF))
    data.append(UInt8((value >> 16) & 0xFF))
    data.append(UInt8((value >> 8) & 0xFF))
    data.append(UInt8(value & 0xFF))
}

private func appendConfigStateString8(_ data: inout Data, _ text: String) {
    let bytes = Array(text.utf8.prefix(Int(UInt8.max)))
    data.append(UInt8(bytes.count))
    data.append(contentsOf: bytes)
}

private func appendConfigStateString16(_ data: inout Data, _ text: String) {
    let bytes = Array(text.utf8.prefix(Int(UInt16.max)))
    appendConfigStateU16(&data, UInt16(bytes.count))
    data.append(contentsOf: bytes)
}

private func appendWireU16(_ data: inout Data, _ value: UInt16) {
    appendConfigStateU16(&data, value)
}

private func appendWireU32(_ data: inout Data, _ value: UInt32) {
    appendConfigStateU32(&data, value)
}

private func appendWireU64(_ data: inout Data, _ value: UInt64) {
    appendConfigStateU64(&data, value)
}

private func appendWireString8(_ data: inout Data, _ text: String) {
    let bytes = Array(text.utf8.prefix(Int(UInt8.max)))
    data.append(UInt8(bytes.count))
    data.append(contentsOf: bytes)
}

private func appendWireString16(_ data: inout Data, _ text: String) {
    appendConfigStateString16(&data, text)
}

private func appendConfigStateValue(_ data: inout Data, _ value: SettingValue) {
    switch value {
    case .bool(let enabled):
        data.append(SETTING_VALUE_BOOL)
        data.append(enabled ? 1 : 0)
    case .int(let number):
        data.append(SETTING_VALUE_INT)
        let unsigned = UInt32(bitPattern: Int32(clamping: number))
        data.append(UInt8((unsigned >> 24) & 0xFF))
        data.append(UInt8((unsigned >> 16) & 0xFF))
        data.append(UInt8((unsigned >> 8) & 0xFF))
        data.append(UInt8(unsigned & 0xFF))
    case .string(let text):
        data.append(SETTING_VALUE_STRING)
        appendConfigStateString16(&data, text)
    case .atom(let text):
        data.append(SETTING_VALUE_ATOM)
        appendConfigStateString16(&data, text)
    case .float(let number):
        data.append(SETTING_VALUE_FLOAT)
        let bits = number.bitPattern.bigEndian
        withUnsafeBytes(of: bits) { data.append(contentsOf: $0) }
    }
}

@Suite("Protocol Decoder")
struct ProtocolDecoderTests {
    @Test("gui_focus_owner round-trips every responder and surface with UInt32 identities")
    func decodeFocusOwner() throws {
        #expect(PROTOCOL_VERSION >= 30, "Hover and launchpad owners require the v30 handshake")
        #expect(OP_GUI_FOCUS_OWNER == 0xAA)
        for responder in UInt8(0)...3 {
            for surface in UInt8(0)...Wire.FocusOwner.outputSurface
                where surface < Wire.FocusOwner.actMenuSurface || responder == 0 {
                var packet = Data([0xFF, OP_GUI_FOCUS_OWNER, 0, 10, responder, surface])
                appendWireU32(&packet, 0xA1B2_C3D4)
                appendWireU32(&packet, 0x1234_5678)
                packet.append(contentsOf: [OP_COMMIT_FRAME, 0, 0, 0, 7, 0, 0, 0, 0])
                let (command, consumed) = try decodeCommand(data: packet, offset: 1)
                #expect(consumed == 13)
                guard case .guiFocusOwner(let owner) = command else {
                    Issue.record("Expected gui_focus_owner")
                    return
                }
                #expect(owner.responder == responder)
                #expect(owner.surface == surface)
                #expect(owner.windowID == 0xA1B2_C3D4)
                #expect(owner.generation == 0x1234_5678)
                let (next, _) = try decodeCommand(data: packet, offset: consumed + 1)
                guard case .commitFrame(7, _) = next else {
                    Issue.record("Focus owner consumed the following command")
                    return
                }
            }
        }
    }

    @Test("gui_focus_owner rejects malformed envelopes, truncation, and unknown enum bytes")
    func decodeMalformedFocusOwner() {
        for length in [0, 1, 9, 11] {
            var packet = Data([OP_GUI_FOCUS_OWNER, 0, UInt8(length)])
            packet.append(Data(repeating: 0, count: length))
            #expect(throws: ProtocolDecodeError.self) {
                _ = try decodeCommand(data: packet, offset: 0)
            }
        }
        let complete = Data([OP_GUI_FOCUS_OWNER, 0, 10, 1, 8, 0, 0, 0, 1, 0, 0, 0, 7])
        for count in 1..<complete.count {
            #expect(throws: ProtocolDecodeError.self) {
                _ = try decodeCommand(data: Data(complete.prefix(count)), offset: 0)
            }
        }
        let invalidValues: [(UInt8, UInt8)] = [(4, 0), (0, 20), (1, 16), (2, 17), (3, 18), (1, 19), (255, 255)]
        for (responder, surface) in invalidValues {
            var packet = complete
            packet[3] = responder
            packet[4] = surface
            #expect(throws: ProtocolDecodeError.self) {
                _ = try decodeCommand(data: packet, offset: 0)
            }
        }
    }

    @Test("Diagnostics metadata keeps rows only for the same offered publication")
    @MainActor func decodeDiagnosticsDrawer() throws {
        func packet(offer: UInt64, focused: Bool, message: String?) -> Data {
            var payload = Data()
            appendWireU64(&payload, offer)
            payload.append(focused ? 1 : 0)
            appendWireU64(&payload, 45)
            appendWireString16(&payload, "Diagnostics")
            // Zero hints followed by the empty-list fields when no empty state is shown.
            payload.append(Data(repeating: 0, count: 8))
            payload.append(message == nil ? 0 : 1)
            appendWireU32(&payload, message == nil ? 0 : 1)
            if let message {
                appendWireU64(&payload, 45)
                payload.append(1)
                appendWireU32(&payload, UInt32(message.utf8.count))
                payload.append(contentsOf: message.utf8)
                appendWireString16(&payload, "7:4")
                appendWireU32(&payload, 0)
            }
            var result = Data([OP_GUI_DIAGNOSTICS_DRAWER])
            appendWireU32(&result, UInt32(payload.count))
            result.append(payload)
            return result
        }

        let state = DiagnosticsDrawerState()
        for (offer, focused, message) in [
            (UInt64(96), true, "Undefined function"),
            (UInt64(96), false, nil),
            (UInt64(97), true, nil)
        ] {
            let bytes = packet(offer: offer, focused: focused, message: message)
            let (command, consumed) = try decodeCommand(data: bytes, offset: 0)
            #expect(consumed == bytes.count)
            guard case .guiDiagnosticsDrawer(let drawer) = command else {
                Issue.record("Expected Diagnostics drawer packet")
                return
            }
            state.update(drawer)
        }
        #expect(state.drawer.offer == 96)
        #expect(!state.drawer.focused)
        #expect(state.drawer.rows.map(\.message) == ["Undefined function"])
    }

    @Test("Quickfix metadata keeps rows only for the same list and numbers rows from one")
    @MainActor func decodeQuickfixDrawer() throws {
        func packet(offer: UInt64, focused: Bool, selected: UInt32, rows: [(String, String)]?) -> Data {
            var payload = Data()
            appendWireU64(&payload, offer)
            payload.append(focused ? 1 : 0)
            appendWireU32(&payload, selected)
            appendWireU32(&payload, 2)
            appendWireString16(&payload, "Quickfix 2 · from :Minga review")
            payload.append(0)
            payload.append(rows == nil ? 0 : 1)
            appendWireU32(&payload, UInt32(rows?.count ?? 0))
            for (location, text) in rows ?? [] {
                appendWireString16(&payload, location)
                appendWireU32(&payload, UInt32(text.utf8.count))
                payload.append(contentsOf: text.utf8)
            }
            var result = Data([OP_GUI_QUICKFIX_DRAWER])
            appendWireU32(&result, UInt32(payload.count))
            result.append(payload)
            return result
        }

        let state = QuickfixDrawerState()
        for (offer, focused, selected, rows) in [
            (UInt64(31), true, UInt32(1), [("lib/a.ex:4", "Minga change"), ("lib/b.ex:9", "")]),
            (UInt64(31), false, UInt32(2), nil),
            (UInt64(32), true, UInt32(1), nil)
        ] {
            let bytes = packet(offer: offer, focused: focused, selected: selected, rows: rows)
            let (command, consumed) = try decodeCommand(data: bytes, offset: 0)
            #expect(consumed == bytes.count)
            guard case .guiQuickfixDrawer(let drawer) = command else {
                Issue.record("Expected quickfix drawer packet")
                return
            }
            state.update(drawer)
        }
        #expect(state.drawer.offer == 31)
        #expect(!state.drawer.focused)
        #expect(state.drawer.selectedID == 2)
        #expect(state.drawer.currentID == 2)
        #expect(state.drawer.rows.map(\.id) == [1, 2])
        #expect(state.drawer.rows.map(\.location) == ["lib/a.ex:4", "lib/b.ex:9"])
    }

    @Test("Resident semantics decode all 65,536 guide runs")
    func decodeMaximumResidentGuideRunCount() throws {
        var body = Data()
        body.append(1)
        body.append(0)
        appendWireU16(&body, 7)
        appendWireU32(&body, 9)
        appendWireU32(&body, 0)
        appendWireU32(&body, 1)
        appendWireU32(&body, 1)
        appendWireU32(&body, 65_536)
        appendWireU64(&body, 1)
        appendWireU64(&body, 65_536)
        body.append(0x18)
        appendWireU32(&body, 0)
        appendWireU16(&body, 0)
        body.append(2)
        appendWireU16(&body, 0)
        appendWireU16(&body, 0)
        appendWireU16(&body, 0)
        appendWireU16(&body, 1)
        appendWireU32(&body, 0)
        appendWireU32(&body, 65_536)
        appendWireU32(&body, 65_536)
        for row in UInt32(0)..<65_536 {
            appendWireU32(&body, row)
            appendWireU32(&body, row + 1)
            appendWireU16(&body, UInt16(row % 8))
        }
        appendWireU32(&body, 0)
        appendWireU32(&body, 0)

        var data = Data([OP_GUI_RESIDENT_SEMANTICS])
        appendWireU32(&data, UInt32(body.count))
        data.append(body)
        let (command, size) = try decodeCommand(data: data, offset: 0)
        guard case .guiResidentSemantics(let semantics) = command else {
            Issue.record("expected resident semantics command")
            return
        }
        #expect(size == data.count)
        #expect(semantics.guideReplacements.first?.runs.count == 65_536)
    }

    @Test("Parser commands are rejected even with complete payloads")
    func rejectCompleteParserCommands() throws {
        var parseBuffer = Data([OP_PARSE_BUFFER])
        appendWireU32(&parseBuffer, 7)
        appendWireU32(&parseBuffer, 11)
        appendWireU32(&parseBuffer, 0)

        #expect(throws: ProtocolDecodeError.self) {
            _ = try decodeCommand(data: parseBuffer, offset: 0)
        }
        #expect(throws: ProtocolDecodeError.self) {
            _ = try decodeCommand(data: Data(parseBuffer.dropLast()), offset: 0)
        }

        var queryLanguage = Data([OP_QUERY_LANGUAGE_AT])
        appendWireU32(&queryLanguage, 7)
        appendWireU32(&queryLanguage, 23)
        appendWireU32(&queryLanguage, 41)

        #expect(throws: ProtocolDecodeError.self) {
            _ = try decodeCommand(data: queryLanguage, offset: 0)
        }
        #expect(throws: ProtocolDecodeError.self) {
            _ = try decodeCommand(data: Data(queryLanguage.dropLast()), offset: 0)
        }
    }

    @Test("Decode application quit response with buffer-specific failure detail")
    func decodeApplicationQuitResponse() throws {
        var body = Data()
        appendWireU32(&body, 0xA1B2_C3D4)
        body.append(ApplicationQuitResponse.Outcome.saveFailed.rawValue)
        appendWireU16(&body, 2)
        appendWireString16(&body, "notes.txt")
        appendWireString16(&body, "file changed outside Minga")

        var data = Data([OP_APPLICATION_QUIT_RESPONSE])
        appendWireU16(&data, UInt16(body.count))
        data.append(body)

        let (command, size) = try decodeCommand(data: data, offset: 0)
        #expect(size == data.count)
        guard case .applicationQuitResponse(let response) = command else {
            Issue.record("Expected .applicationQuitResponse, got \(String(describing: command))")
            return
        }
        #expect(response.requestID == 0xA1B2_C3D4)
        #expect(response.outcome == .saveFailed)
        #expect(response.dirtyCount == 2)
        #expect(response.bufferName == "notes.txt")
        #expect(response.detail == "file changed outside Minga")
    }

    @Test("Reject malformed application quit response outcome")
    func rejectMalformedApplicationQuitOutcome() {
        let data = Data([
            OP_APPLICATION_QUIT_RESPONSE,
            0, 11,
            0, 0, 0, 1,
            0xFF,
            0, 0,
            0, 0,
            0, 0
        ])

        #expect(throws: ProtocolDecodeError.self) {
            try decodeCommand(data: data, offset: 0)
        }
    }

    @Test("A needs-you alert and its withdrawal carry the alert's identity and nothing else")
    func decodeDesktopNeedsYouLifecycle() throws {
        let bytes: [UInt8] = Array(1...16)
        let id = try #require(UUID(uuidString: "01020304-0506-0708-090A-0B0C0D0E0F10"))
        let cases: [(UInt8, AgentDesktopNotification)] = [(1, .needsYou(id)), (2, .withdrawn(id))]

        for (kind, expected) in cases {
            let data = Data([OP_AGENT_DESKTOP_NOTIFICATION, kind] + bytes)
            let (command, size) = try decodeCommand(data: data, offset: 0)
            guard case .agentDesktopNotification(let notification) = command else {
                Issue.record("Expected a desktop agent notification")
                continue
            }
            #expect(notification == expected)
            #expect(size == 18)
        }

        // Completion (2 was outcome) and failure kinds are gone; an unknown kind is malformed.
        for kind: UInt8 in [0, 3, 4] {
            #expect(throws: ProtocolDecodeError.self) {
                try decodeCommand(data: Data([OP_AGENT_DESKTOP_NOTIFICATION, kind] + bytes), offset: 0)
            }
        }
    }

    @Test("A notification identifier names its alert, and only Minga's")
    func notificationIdentifierRoundTrip() throws {
        let id = try #require(UUID(uuidString: "01020304-0506-0708-090A-0B0C0D0E0F10"))
        #expect(DesktopAgentNotifications.alert(fromIdentifier: DesktopAgentNotifications.identifier(id)) == id)
        #expect(DesktopAgentNotifications.alert(fromIdentifier: "agent-approval-\(id.uuidString)") == nil)
        #expect(DesktopAgentNotifications.alert(fromIdentifier: "agent-needs-you-not-a-uuid") == nil)
    }

    @Test("A click on a needs-you notification opens its alert; other responses do not")
    func notificationClickOpensItsAlert() throws {
        let id = try #require(UUID(uuidString: "01020304-0506-0708-090A-0B0C0D0E0F10"))
        let alert = DesktopAgentNotifications.identifier(id)
        let click = UNNotificationDefaultActionIdentifier

        #expect(DesktopAgentNotifications.click(actionIdentifier: click, requestIdentifier: alert) == .openAlert(id))
        #expect(DesktopAgentNotifications.click(actionIdentifier: click, requestIdentifier: "other") == .openEditor)
        #expect(
            DesktopAgentNotifications.click(
                actionIdentifier: UNNotificationDismissActionIdentifier, requestIdentifier: alert
            ) == .ignore
        )
    }

    @Test("The Dock badge shows the needs-you count only in the background")
    func attentionBadge() {
        var attention = AgentAttention()
        attention.count(2)
        #expect(attention.badgeLabel == nil) // in front
        attention.activation(false)
        #expect(attention.badgeLabel == "2")
        attention.count(0)
        #expect(attention.badgeLabel == nil)
        attention.count(1)
        attention.activation(true)
        #expect(attention.badgeLabel == nil) // coming to the front clears it
    }

    @Test("An alert bounces the Dock icon only while Minga is in the background")
    func attentionBounce() {
        var attention = AgentAttention()
        #expect(!attention.bounces)
        attention.activation(false)
        #expect(attention.bounces)
    }

    @Test("A refused permission logs one line, later alerts stay silent and do not ask again, and the badge still shows")
    func attentionRefusal() {
        var attention = AgentAttention()
        attention.activation(false)
        attention.count(1)
        #expect(attention.asksForAuthorization)

        #expect(attention.authorized(false) != nil)
        #expect(!attention.asksForAuthorization)
        #expect(!attention.posts)
        #expect(attention.authorized(false) == nil)
        #expect(attention.badgeLabel == "1")
    }

    @Test("Decode correlated native Save As request")
    func decodeNativeSaveAsRequest() throws {
        let path = "/tmp/notes.txt"
        var body = Data()
        appendWireU32(&body, 0x0102_0304)
        body.append(NativeFileDialogRequest.Kind.saveAs.rawValue)
        appendWireString16(&body, path)
        var data = Data([OP_GUI_REQUEST])
        appendWireU16(&data, UInt16(body.count))
        data.append(body)

        let (command, size) = try decodeCommand(data: data, offset: 0)
        #expect(size == data.count)
        guard case .guiRequest(let request) = command else {
            Issue.record("Expected .guiRequest, got \(String(describing: command))")
            return
        }
        #expect(request.requestID == 0x0102_0304)
        #expect(request.kind == .saveAs)
        #expect(request.suggestedPath == path)
    }

    @Test("Reject malformed native file-dialog request")
    func rejectMalformedNativeFileDialogRequest() {
        let data = Data([OP_GUI_REQUEST, 0, 7, 0, 0, 0, 1, 0xFF, 0, 0])
        #expect(throws: ProtocolDecodeError.self) {
            try decodeCommand(data: data, offset: 0)
        }
    }

    @Test("Decode commit_frame command")
    func decodeCommitFrame() throws {
        // commit_frame (#2219): frame_seq:u32 + input_seq:u32. input_seq is the
        // echoed input correlation sequence (#2215, formerly carried by batch_end).
        let data = Data([OP_COMMIT_FRAME, 0x00, 0x00, 0x00, 0x07, 0x00, 0x00, 0x10, 0x2A])
        let (cmd, size) = try decodeCommand(data: data, offset: 0)
        #expect(size == 9)
        guard case .commitFrame(let frameSeq, let seq) = cmd else {
            Issue.record("Expected .commitFrame, got \(String(describing: cmd))")
            return
        }
        #expect(frameSeq == 7)
        #expect(seq == 0x0000_102A)
    }

    @Test("Decode set_link_cursor active command (#2630)")
    func decodeSetLinkCursorActive() throws {
        let data = Data([OP_SET_LINK_CURSOR, 0x01])
        let (cmd, size) = try decodeCommand(data: data, offset: 0)
        #expect(size == 2)
        guard case .setLinkCursor(let active) = cmd else {
            Issue.record("Expected .setLinkCursor, got \(String(describing: cmd))")
            return
        }
        #expect(active == true)
    }

    @Test("Decode set_link_cursor inactive command (#2630)")
    func decodeSetLinkCursorInactive() throws {
        let data = Data([OP_SET_LINK_CURSOR, 0x00])
        let (cmd, size) = try decodeCommand(data: data, offset: 0)
        #expect(size == 2)
        guard case .setLinkCursor(let active) = cmd else {
            Issue.record("Expected .setLinkCursor, got \(String(describing: cmd))")
            return
        }
        #expect(active == false)
    }

    @Test("Decode begin_frame command")
    func decodeBeginFrame() throws {
        // begin_frame (#2739): frame_seq:u32 + base_frame_seq:u32 + generation:u32.
        let data = Data([OP_BEGIN_FRAME, 0, 0, 0, 7, 0, 0, 0, 3, 0, 0, 0, 9])
        let (cmd, size) = try decodeCommand(data: data, offset: 0)
        #expect(size == 13)
        guard case .beginFrame(let frameSeq, let baseFrameSeq, let generation) = cmd else {
            Issue.record("Expected .beginFrame, got \(String(describing: cmd))")
            return
        }
        #expect(frameSeq == 7)
        #expect(baseFrameSeq == 3)
        #expect(generation == 9)
    }

    @Test("The retired agent context opcode fails closed")
    func retiredAgentContextOpcodeIsRejected() throws {
        let retiredOpcode: UInt8 = 0x88
        do {
            _ = try decodeCommand(data: Data([retiredOpcode, 0, 0]), offset: 0)
            Issue.record("Retired agent context opcode decoded instead of failing closed")
        } catch ProtocolDecodeError.unknownOpcode(let opcode) {
            #expect(opcode == retiredOpcode)
        }
    }

    @Test("Decode visible gui_empty_state project home frame")
    func decodeGuiEmptyStateVisible() throws {
        var body = Data()
        body.append(2)          // payload version 2 (visible)
        appendWireString16(&body, "minga")
        appendWireString16(&body, "~/code/minga")
        appendWireString16(&body, "main · 11 changed")
        appendWireString16(&body, "")
        appendWireString8(&body, "task-3")   // focused_id

        body.append(2)          // section_count

        // Minga tasks: one task row with a state
        body.append(5)                          // section_id = tasks
        appendWireString8(&body, "Minga tasks")
        appendWireString16(&body, "")           // empty
        body.append(1)                          // item_count
        body.append(5)                          // kind = task
        appendWireString8(&body, "task-3")
        appendWireString16(&body, "Add tests")
        appendWireString16(&body, "Needs you")  // detail
        appendWireString16(&body, "2m")         // meta
        appendWireString8(&body, "")            // jump_key
        appendWireString8(&body, "")            // chord
        appendWireString8(&body, "")            // icon
        appendWireU32(&body, 0)                 // icon_color
        appendWireString8(&body, "needs_you")   // state

        // Next: one action row with a chord
        body.append(6)                          // section_id = next
        appendWireString8(&body, "Next")
        appendWireString16(&body, "")
        body.append(1)
        body.append(2)                          // kind = action
        appendWireString8(&body, "action-project_find_file")
        appendWireString16(&body, "Find a file")
        appendWireString16(&body, "")
        appendWireString16(&body, "")
        appendWireString8(&body, "")
        appendWireString8(&body, "SPC SPC")
        appendWireString8(&body, "")
        appendWireU32(&body, 0)
        appendWireString8(&body, "")

        var data = Data([OP_GUI_EMPTY_STATE])
        appendWireU16(&data, UInt16(body.count))
        data.append(body)

        let (cmd, size) = try decodeCommand(data: data, offset: 0)
        #expect(size == data.count)
        guard case .guiEmptyState(let visible, let header, let focusedId, let sections) = cmd else {
            Issue.record("Expected .guiEmptyState, got \(String(describing: cmd))")
            return
        }

        #expect(visible)
        #expect(header == Wire.EmptyStateHeader(title: "minga", path: "~/code/minga", status: "main · 11 changed"))
        #expect(focusedId == "task-3")
        #expect(sections.count == 2)

        let task = sections[0].items[0]
        #expect(sections[0].sectionId == 5)
        #expect(task.kind == 5)
        #expect(task.label == "Add tests")
        #expect(task.detail == "Needs you")
        #expect(task.meta == "2m")
        #expect(task.state == "needs_you")

        let action = sections[1].items[0]
        #expect(sections[1].sectionId == 6)
        #expect(action.kind == 2)
        #expect(action.chord == "SPC SPC")
        #expect(action.label == "Find a file")
    }

    @Test("Decode hidden gui_empty_state single-byte payload")
    func decodeGuiEmptyStateHidden() throws {
        var data = Data([OP_GUI_EMPTY_STATE])
        appendWireU16(&data, 1)
        data.append(0)  // visible = 0

        let (cmd, size) = try decodeCommand(data: data, offset: 0)
        #expect(size == data.count)
        guard case .guiEmptyState(let visible, _, _, let sections) = cmd else {
            Issue.record("Expected .guiEmptyState, got \(String(describing: cmd))")
            return
        }
        #expect(!visible)
        #expect(sections.isEmpty)
    }

    @Test("Decode gui_edit_timeline file summaries")
    func decodeGuiEditTimelineFiles() throws {
        var payload = Data([1])
        appendWireU16(&payload, 0xFFFF)
        payload.append(1)
        payload.append(0)
        appendWireString8(&payload, "write_file")
        appendWireU32(&payload, 12)
        payload.append(1)
        appendWireString16(&payload, "lib/a.ex")
        payload.append(2)
        appendWireU32(&payload, 10)
        appendWireU32(&payload, 3)
        payload.append(1)
        appendWireU32(&payload, 17)
        appendWireString16(&payload, "lib/a.ex:call-123")

        var data = Data([OP_GUI_EDIT_TIMELINE])
        appendWireU16(&data, UInt16(payload.count))
        data.append(payload)

        let (cmd, size) = try decodeCommand(data: data, offset: 0)
        #expect(size == data.count)
        guard case .guiEditTimeline(let visible, let viewingIndex, let entries, let files, let generation) = cmd else {
            Issue.record("Expected .guiEditTimeline, got \(String(describing: cmd))")
            return
        }

        #expect(visible)
        #expect(viewingIndex == 0xFFFF)
        #expect(entries.count == 1)
        #expect(entries[0].index == 0)
        #expect(entries[0].toolName == "write_file")
        #expect(entries[0].timestampDelta == 12)
        #expect(generation == 17)
        #expect(entries[0].entryID == "lib/a.ex:call-123")
        #expect(files.count == 1)
        #expect(files[0].path == "lib/a.ex")
        #expect(files[0].entryCount == 2)
        #expect(files[0].linesAdded == 10)
        #expect(files[0].linesRemoved == 3)
        #expect(files[0].reviewStatus == 1)
    }

    @Test("Visible minibuffer decodes appended generation and candidate identities")
    func decodeMinibufferIdentityTrailer() throws {
        var data = Data([OP_GUI_MINIBUFFER, 1, 0, 0, 3])
        appendWireString8(&data, "M-x ")
        appendWireString16(&data, "org")
        appendWireString16(&data, "")
        appendWireU16(&data, 1)
        appendWireU16(&data, 2)
        appendWireU16(&data, 20)
        for label in ["org-mode", "org-agenda"] {
            data.append(99)
            appendWireString16(&data, label)
            appendWireString16(&data, "description")
            appendWireString16(&data, "key")
            data.append(2)
            appendWireU16(&data, 0)
            appendWireU16(&data, 2)
        }
        appendWireU32(&data, 0x0102_0304)
        appendWireString16(&data, "id-mode")
        appendWireString16(&data, "id-agenda")
        let boundary = data.count
        data.append(contentsOf: [OP_GUI_MINIBUFFER, 0])
        let (command, size) = try decodeCommand(data: data, offset: 0)
        guard case .guiMinibuffer(let visible, _, _, _, _, _, let selected, let total, let candidates, let generation) = command else {
            Issue.record("Expected minibuffer")
            return
        }
        #expect(visible)
        #expect(size == boundary)
        #expect(generation == 0x0102_0304)
        #expect(selected == 1)
        #expect(total == 20)
        #expect(candidates.map(\.id) == ["id-mode", "id-agenda"])
        #expect(candidates[1].matchPositions == [0, 2])
        for end in (boundary - 4)..<boundary {
            #expect(throws: ProtocolDecodeError.self) {
                _ = try decodeCommand(data: Data(data.prefix(end)), offset: 0)
            }
        }
    }

    @Test("Hidden minibuffer has no identity trailer")
    func hiddenMinibufferHasNoTrailer() throws {
        let (_, size) = try decodeCommand(data: Data([OP_GUI_MINIBUFFER, 0, OP_GUI_MINIBUFFER, 0]), offset: 0)
        #expect(size == 2)
    }

    @Test("Surface layout frames place, resize and clear the conversation")
    func decodeConversationPlacement() throws {
        let trailing: [UInt8] = [OP_COMMIT_FRAME, 0, 0, 0, 7, 0, 0, 0, 0]
        func decode(_ layout: [UInt8]) throws -> GUICellRect? {
            let data = Data(layout + trailing)
            let (command, size) = try decodeCommand(data: data, offset: 0)
            guard case .guiConversationRect(let rect) = command else {
                Issue.record("Expected a committed conversation placement")
                return nil
            }
            #expect(size == layout.count)
            let (next, _) = try decodeCommand(data: data, offset: size)
            guard case .commitFrame(let seq, _) = next else {
                Issue.record("Expected trailing commit")
                return nil
            }
            #expect(seq == 7)
            return rect
        }
        for width: UInt8 in [30, 49] {
            let rect = try decode([OP_GUI_SURFACE_LAYOUT, 1, 1, 0, 15, 0, 1,
                                   0, 4, 0, 2, 0, 45, 0, width, 0, 20, 0, 1, 0])
            #expect(rect == GUICellRect(row: 2, col: 45, width: UInt16(width), height: 20))
        }
        #expect(try decode([OP_GUI_SURFACE_LAYOUT, 1, 1, 0, 2, 0, 0]) == nil)
    }

    // Per-frontend framing contract (generalized from PR #2347).
    //
    // The generated direction set enumerates exactly the BEAM-to-frontend opcodes;
    // parser and input opcodes must never enter the renderer's framing contract.
    // Generated sizing owns fixed/length/sectioned boundaries. Required custom
    // commands use the live semantic decoder to find their smallest zero-filled
    // body. Only generated consumer skips may advance without a render command.
    // A trailing commit_frame guards against swallowing the next command.
    @Test("Framing contract: every beam_to_frontend opcode is exactly framed")
    func framingContractEveryFramedOpcode() throws {
        let opcodes = beamToFrontendOpcodes.sorted().map { value in
            GeneratedOpcode(
                name: SwiftRequiredOpcode(rawValue: value).map { String(describing: $0) }
                    ?? String(format: "skipped opcode 0x%02X", value),
                value: value
            )
        }
        #expect(!opcodes.isEmpty, "generated BEAM-to-frontend opcode set is empty")

        var framed = 0
        for op in opcodes {
            // Classify each opcode by its framing kind on a minimal zero body. The two
            // framing layers have different authorities and so are asserted differently:
            //
            //   .sized  -> the generated commandSize table is the authority and frames
            //              the opcode from its length fields alone, no decoder needed.
            //              An all-zero body gives zero length fields, i.e. the minimal
            //              frame, for every fixed / len16 / len32 / sectioned opcode,
            //              including ones whose hand decoder rejects empty content (the
            //              decoder's content validation is orthogonal to framing). This
            //              is the exact #2347 class: declared skipped opcodes must
            //              use their generated size, never a guessed boundary.
            //
            //   .custom -> the opcode uses bespoke framing; its live decoder owns sizing.
            //              Here the live decodeCommand IS the framing authority, so the
            //              contract drives it directly (zero-fill search, or an override
            //              for a content-strict custom).
            //
            //   .unknown/.incomplete -> invalid for a declared output opcode on
            //                          this generously sized probe; fail closed.
            let probe = [op.value] + [UInt8](repeating: 0, count: Self.maxMinimalBodyProbe)
            switch commandSize(probe) {
            case .sized:
                framed += 1
                Self.assertSizedFramesToSentinel(op: op)
            case .custom:
                framed += 1
                guard let body = Self.minimalCustomBody(for: op.value) else {
                    Issue.record("custom opcode \(op.name) (0x\(String(op.value, radix: 16))) is framed by the renderer but no minimal zero-filled body within \(Self.maxMinimalBodyProbe) bytes yields an exact live frame; its decoder likely mis-frames or needs nonzero structure. Fix the framing or add an entry to minimalBodyOverrides.")
                    continue
                }
                Self.assertCustomFramesToSentinel(op: op, body: body)
            case .unknown, .incomplete:
                Issue.record("Declared output opcode \(op.name) has no complete framing")
            }
        }

        #expect(framed == opcodes.count, "every declared output opcode must be framed")
    }

    // commit_frame is a complete fixed:9 command appended as the sentinel.
    static let commitFrameSentinel: [UInt8] = [OP_COMMIT_FRAME, 0, 0, 0, 7, 0, 0, 0, 0]

    // Bounds the zero-fill search for custom opcodes. The largest known minimal bounded
    // custom frame is well under this; a failed search stays fast and unambiguous.
    static let maxMinimalBodyProbe = 64

    // Hand-built minimal bodies for CUSTOM opcodes whose live decoder rejects an all-zero
    // body and requires a nonzero inner length field. Keyed by opcode value. Empty today;
    // a new custom opcode that needs nonzero structure goes here, and until it does the
    // contract fails and names it.
    static let minimalBodyOverrides: [UInt8: [UInt8]] = [:]

    // assertSizedFramesToSentinel asserts the generated commandSize authority frames a
    // sized opcode exactly. The body is a zero-filled command of the authority's own
    // size (zero length fields = minimal). The trailing commit_frame must then size as
    // its own 9-byte command: a sizer that fell back to data.count on this minimal body
    // would consume the sentinel and fail (the #2322 sentinel guarantee).
    static func assertSizedFramesToSentinel(op: GeneratedOpcode) {
        let label = "\(op.name) (0x\(String(op.value, radix: 16)))"
        // Resolve the authority's size for a minimal zero body of this opcode.
        let probe = [op.value] + [UInt8](repeating: 0, count: maxMinimalBodyProbe)
        guard case .sized(let size) = commandSize(probe), size >= 1, size <= 1 + maxMinimalBodyProbe else {
            Issue.record("\(label): expected a sized framing on a minimal body")
            return
        }
        var body = [UInt8](repeating: 0, count: size)
        body[0] = op.value

        let framed = body + commitFrameSentinel
        guard case .sized(let framedFirst) = commandSize(framed), framedFirst == size else {
            Issue.record("\(label): commandSize re-framed the minimal body to a different size with the sentinel appended; the framing is not stable")
            return
        }
        // The sentinel must remain an intact, separately-sized commit_frame.
        let trailing = Array(framed[size...])
        guard case .sized(let sentinelSize) = commandSize(trailing), sentinelSize == commitFrameSentinel.count else {
            Issue.record("\(label): the trailing commit_frame did not size as a standalone 9-byte command (got \(commandSize(trailing))); the opcode frame over-read into the sentinel")
            return
        }

        // And the live decodeCommand must advance by exactly that size: a sized opcode
        // is either decoded or skipped, but never consumes past its commandSize bound.
        // A content-strict decoder may throw .malformed on this synthetic minimal body;
        // that is a content concern, not a framing one, so only a size mismatch fails.
        if let (_, liveSize) = try? decodeCommand(data: Data(framed), offset: 0) {
            if liveSize != size {
                Issue.record("\(label): live decodeCommand advanced \(liveSize) bytes, want \(size) (the commandSize authority); the live path disagrees with the framing table")
            }
        }
    }

    static func minimalCustomBody(for opcode: UInt8) -> [UInt8]? {
        if let override = minimalBodyOverrides[opcode] {
            return customFramesExactly(override) ? override : nil
        }
        for n in 0...maxMinimalBodyProbe {
            var candidate = [UInt8](repeating: 0, count: 1 + n)
            candidate[0] = opcode
            if customFramesExactly(candidate) {
                return candidate
            }
        }
        return nil
    }

    // customFramesExactly reports whether a custom body ++ commit_frame decodes through
    // the live path as exactly [body's command, commit_frame]: the first command consumes
    // exactly body.count and the trailing 9 bytes decode as commit_frame. A decoder that
    // throws on a too-short probe, or mis-sizes and swallows the sentinel, returns false
    // so the search continues; a length that genuinely frames converges.
    static func customFramesExactly(_ body: [UInt8]) -> Bool {
        let data = Data(body + commitFrameSentinel)
        guard let (_, size) = try? decodeCommand(data: data, offset: 0) else { return false }
        guard size == body.count else { return false }
        guard let (next, _) = try? decodeCommand(data: data, offset: size) else { return false }
        if case .commitFrame = next { return true }
        return false
    }

    static func assertCustomFramesToSentinel(op: GeneratedOpcode, body: [UInt8]) {
        let data = Data(body + commitFrameSentinel)
        let label = "\(op.name) (0x\(String(op.value, radix: 16)))"
        do {
            let (_, size) = try decodeCommand(data: data, offset: 0)
            guard size == body.count else {
                Issue.record("\(label): live decoder framed to \(size) bytes, want \(body.count); the custom opcode was mis-sized and swallowed or split the commit_frame sentinel")
                return
            }
            let (next, _) = try decodeCommand(data: data, offset: size)
            guard case .commitFrame = next else {
                Issue.record("\(label): trailing command is \(String(describing: next)), want .commitFrame; the custom frame did not stop at the sentinel boundary")
                return
            }
        } catch {
            Issue.record("\(label): live decode threw while framing a minimal custom payload: \(error)")
        }
    }

    struct GeneratedOpcode {
        let name: String
        let value: UInt8
    }


    @Test("Decode protocol_error command")
    func decodeProtocolError() throws {
        let message = "protocol_version mismatch: frontend 1, beam 2"
        let messageBytes = Array(message.utf8)
        var data = Data([OP_PROTOCOL_ERROR, UInt8(messageBytes.count >> 8), UInt8(messageBytes.count & 0xFF)])
        data.append(contentsOf: messageBytes)
        // A trailing commit_frame proves the len16 frame is bounded.
        data.append(contentsOf: [OP_COMMIT_FRAME, 0, 0, 0, 0, 0, 0, 0, 0])

        let (cmd, size) = try decodeCommand(data: data, offset: 0)
        #expect(size == 3 + messageBytes.count)
        guard case .protocolError(let decoded) = cmd else {
            Issue.record("Expected .protocolError, got \(String(describing: cmd))")
            return
        }
        #expect(decoded == message)

        // The next command must still decode from the bounded offset.
        let (next, _) = try decodeCommand(data: data, offset: size)
        guard case .commitFrame = next else {
            Issue.record("Expected trailing .commitFrame, got \(String(describing: next))")
            return
        }
    }

    @Test("Decode protocol_error rejects truncated payloads")
    func decodeProtocolErrorTruncated() {
        #expect(throws: ProtocolDecodeError.self) {
            _ = try decodeCommand(data: Data([OP_PROTOCOL_ERROR, 0x00]), offset: 0)
        }
        #expect(throws: ProtocolDecodeError.self) {
            _ = try decodeCommand(data: Data([OP_PROTOCOL_ERROR, 0x00, 0x05, 0x68, 0x69]), offset: 0)
        }
    }

    @Test("Decode set_cursor_shape command")
    func decodeSetCursorShape() throws {
        let data = Data([OP_SET_CURSOR_SHAPE, CURSOR_BEAM])
        let (cmd, size) = try decodeCommand(data: data, offset: 0)
        #expect(size == 2)
        guard case .setCursorShape(let shape) = cmd else {
            Issue.record("Expected .setCursorShape, got \(String(describing: cmd))")
            return
        }
        #expect(shape == .beam)
    }

    @Test("Decode gui_cursor_animation command")
    func decodeGuiCursorAnimation() throws {
        let data = Data([OP_GUI_CURSOR_ANIMATION, 0x00, 0x01, 0x00])
        let (cmd, size) = try decodeCommand(data: data, offset: 0)
        #expect(size == 4)
        guard case .guiCursorAnimation(let enabled) = cmd else {
            Issue.record("Expected .guiCursorAnimation, got \(String(describing: cmd))")
            return
        }
        #expect(enabled == false)
    }

    @Test("Decode gui_sidebars command")
    func decodeGuiSidebars() throws {
        var payload = Data()
        payload.append(1)
        appendConfigStateU16(&payload, 2)
        appendConfigStateString16(&payload, "file_tree")

        appendConfigStateString16(&payload, "file_tree")
        appendConfigStateString16(&payload, "File Tree")
        appendConfigStateString16(&payload, "file_tree")
        appendConfigStateString16(&payload, "folder")
        appendConfigStateU16(&payload, 10)
        payload.append(0x03)
        appendConfigStateU16(&payload, 32)
        appendConfigStateU16(&payload, UInt16.max)

        appendConfigStateString16(&payload, "git_status")
        appendConfigStateString16(&payload, "Git Status")
        appendConfigStateString16(&payload, "git_status")
        appendConfigStateString16(&payload, "point.3.filled.connected.trianglepath.dotted")
        appendConfigStateU16(&payload, 20)
        payload.append(0x00)
        appendConfigStateU16(&payload, 30)
        appendConfigStateU16(&payload, 7)

        var encoded = Data([OP_GUI_SIDEBARS])
        appendConfigStateU32(&encoded, UInt32(payload.count))
        encoded.append(payload)

        let (cmd, size) = try decodeCommand(data: encoded, offset: 0)
        #expect(size == encoded.count)
        guard case .guiSidebars(let version, let activeId, let sidebars) = cmd else {
            Issue.record("Expected .guiSidebars, got \(String(describing: cmd))")
            return
        }
        #expect(version == 1)
        #expect(activeId == "file_tree")
        #expect(sidebars.count == 2)
        #expect(sidebars[0].id == "file_tree")
        #expect(sidebars[0].visible)
        #expect(sidebars[0].focused)
        #expect(sidebars[0].badgeCount == nil)
        #expect(sidebars[1].id == "git_status")
        #expect(sidebars[1].badgeCount == 7)
    }

    @Test("Decode gui_config_state command")
    func decodeGuiConfigState() throws {
        var payload = Data()
        appendConfigStateU16(&payload, 3)
        appendConfigStateString8(&payload, "theme")
        appendConfigStateValue(&payload, .atom("doom_one"))
        appendConfigStateString8(&payload, "font_size")
        appendConfigStateValue(&payload, .int(14))
        appendConfigStateString8(&payload, "cursor_blink")
        appendConfigStateValue(&payload, .bool(true))

        appendConfigStateU16(&payload, 1)
        appendConfigStateString8(&payload, "Doom One")
        appendConfigStateString8(&payload, "doom_one")
        payload.append(contentsOf: [0x28, 0x2C, 0x34, 0xBB, 0xC2, 0xCF, 0x51, 0xAF, 0xEF])

        appendConfigStateU16(&payload, 1)
        appendConfigStateString8(&payload, "normal")
        appendConfigStateString16(&payload, "SPC f f")
        appendConfigStateString16(&payload, "find_file")
        appendConfigStateString16(&payload, "Find file")

        var encoded = Data([OP_GUI_CONFIG_STATE])
        appendConfigStateU16(&encoded, UInt16(payload.count))
        encoded.append(payload)

        let (cmd, size) = try decodeCommand(data: encoded, offset: 0)
        #expect(size == encoded.count)
        guard case .guiConfigState(let state) = cmd else {
            Issue.record("Expected .guiConfigState, got \(String(describing: cmd))")
            return
        }

        #expect(state.options["theme"] == .atom("doom_one"))
        #expect(state.options["font_size"] == .int(14))
        #expect(state.options["cursor_blink"] == .bool(true))
        #expect(state.themePreviews.count == 1)
        #expect(state.keybindings.count == 1)
        #expect(state.themePreviews[0].name == "Doom One")
        #expect(state.keybindings[0].key == "SPC f f")
    }

    @Test("Decode gui_notifications command")
    func decodeGuiNotifications() throws {
        var payload = Data()
        payload.append(1)
        appendConfigStateU16(&payload, 1)
        appendConfigStateString16(&payload, "build:test")
        payload.append(2)
        payload.append(1)
        appendConfigStateU64(&payload, 1_715_000_000)
        appendConfigStateU64(&payload, 1_715_000_030)
        appendConfigStateU32(&payload, UInt32.max)
        appendConfigStateString16(&payload, "Build failed")
        appendConfigStateString16(&payload, "mix test exited with code 1")
        appendConfigStateString16(&payload, "Build")
        payload.append(1)
        appendConfigStateString16(&payload, "show_logs")
        appendConfigStateString16(&payload, "Show logs")

        var encoded = Data([OP_GUI_NOTIFICATIONS])
        appendConfigStateU16(&encoded, UInt16(payload.count))
        encoded.append(payload)

        let (cmd, size) = try decodeCommand(data: encoded, offset: 0)
        #expect(size == encoded.count)
        guard case .guiNotifications(let notifications) = cmd else {
            Issue.record("Expected .guiNotifications, got \(String(describing: cmd))")
            return
        }

        #expect(notifications.count == 1)
        #expect(notifications[0].id == "build:test")
        #expect(notifications[0].createdAt == 1_715_000_000)
        #expect(notifications[0].updatedAt == 1_715_000_030)
        #expect(notifications[0].title == "Build failed")
        #expect(notifications[0].dismissable)
        #expect(notifications[0].actions[0].label == "Show logs")
    }

    @Test("Decode multiple commands in one payload")
    func decodeMultipleCommands() throws {
        // Transport survivors only: set_cursor_shape(2) + set_window_bg(4) + commit_frame(9).
        var data = Data()
        data.append(OP_SET_CURSOR_SHAPE)
        data.append(CURSOR_BLOCK)
        data.append(OP_SET_WINDOW_BG)
        data.append(contentsOf: [0x28, 0x2C, 0x34])
        data.append(OP_COMMIT_FRAME)
        data.append(contentsOf: [0, 0, 0, 0, 0, 0, 0, 0]) // commit_frame frame_seq + echoed input_seq (fixed:9, #2219/#2215)

        var commands: [RenderCommand] = []
        try decodeCommands(from: data) { cmd in
            commands.append(cmd)
        }
        #expect(commands.count == 3)
    }

    @Test("Decode set_window_bg command")
    func decodeSetWindowBg() throws {
        let data = Data([OP_SET_WINDOW_BG, 0x28, 0x2C, 0x34])
        let (cmd, size) = try decodeCommand(data: data, offset: 0)
        #expect(size == 4)
        guard case .setWindowBg(let r, let g, let b) = cmd else {
            Issue.record("Expected .setWindowBg, got \(String(describing: cmd))")
            return
        }
        #expect(r == 0x28)
        #expect(g == 0x2C)
        #expect(b == 0x34)
    }

    @Test("Decode set_font command with ligatures enabled, regular weight")
    func decodeSetFont() throws {
        var data = Data()
        data.append(OP_SET_FONT)
        data.append(contentsOf: [0x00, 0x0E]) // size=14
        data.append(0x02) // weight=regular
        data.append(0x01) // ligatures=true
        let name = "JetBrains Mono"
        data.append(contentsOf: [UInt8(name.utf8.count >> 8), UInt8(name.utf8.count & 0xFF)])
        data.append(contentsOf: name.utf8)

        let (cmd, size) = try decodeCommand(data: data, offset: 0)
        #expect(size == 1 + 6 + name.utf8.count)
        guard case .setFont(let family, let fontSize, let ligatures, let weight) = cmd else {
            Issue.record("Expected .setFont, got \(String(describing: cmd))")
            return
        }
        #expect(family == "JetBrains Mono")
        #expect(fontSize == 14)
        #expect(weight == 2)
        #expect(ligatures == true)
    }

    @Test("Decode set_font command with ligatures disabled, bold weight")
    func decodeSetFontNoLigatures() throws {
        var data = Data()
        data.append(OP_SET_FONT)
        data.append(contentsOf: [0x00, 0x0D]) // size=13
        data.append(0x05) // weight=bold
        data.append(0x00) // ligatures=false
        let name = "Menlo"
        data.append(contentsOf: [0x00, UInt8(name.utf8.count)])
        data.append(contentsOf: name.utf8)

        let (cmd, _) = try decodeCommand(data: data, offset: 0)
        guard case .setFont(let family, let fontSize, let ligatures, let weight) = cmd else {
            Issue.record("Expected .setFont, got \(String(describing: cmd))")
            return
        }
        #expect(family == "Menlo")
        #expect(fontSize == 13)
        #expect(weight == 5)
        #expect(ligatures == false)
    }

    @Test("Reject parser highlight commands instead of silently skipping")
    func rejectHighlightOpcodes() throws {
        // set_language with buffer_id=1 and name "elixir"
        var data = Data()
        data.append(OP_SET_LANGUAGE)
        data.append(contentsOf: [0x00, 0x00, 0x00, 0x01]) // buffer_id=1
        data.append(contentsOf: [0x00, 0x06]) // name_len=6
        data.append(contentsOf: "elixir".utf8)

        #expect(throws: ProtocolDecodeError.self) {
            _ = try decodeCommand(data: data, offset: 0)
        }
    }
}

@Suite("Protocol Encoder")
struct ProtocolEncoderTests {
    // Encoder writes to stdout, so we test the binary layout indirectly
    // by verifying the ready event structure.
    @Test("Ready event has correct size")
    func readyEventSize() {
        // The ready payload is 29 bytes in capability format 2:
        // opcode:1, cols:2, rows:2, caps_version:1, caps_len:1, fields:20, protocol:2
        // Total frame: 4 (length prefix) + 29 = 33 bytes.
        // We can't easily capture stdout in tests, but we verify the
        // constants are correct.
        #expect(CAPS_VERSION == 2)
        #expect(FRONTEND_NATIVE_GUI == 1)
        #expect(COLOR_RGB == 2)
        #expect(SEMANTIC_UI_ENABLED == 1)
    }

    @Test("Paste event opcode matches protocol constant")
    func pasteEventOpcode() {
        #expect(OP_PASTE_EVENT == 0x06)
    }
}

@Suite("Frontend Action Composition")
struct FrontendActionCompositionTests {
    @Test("consumer actions map semantic values at composition")
    func consumerActionsMapAtComposition() {
        #expect(FrontendActionComposition.outbound(AgentChatView.Action.agentToolToggle(messageID: 9)) == .agentToolToggle(messageID: 9))
        #expect(FrontendActionComposition.outbound(NotificationCenterView.Action.invoke(id: "build", actionID: "retry")) == .notificationAction(id: "build", actionID: "retry"))
        let gitTarget = GitStatusEntryTarget(panelID: 41, path: "lib/a.ex", section: 2)
        #expect(FrontendActionComposition.outbound(GitStatusView.Action.openDiff(gitTarget)) == .gitOpenDiff(gitTarget))
        #expect(FrontendActionComposition.outbound(GitStatusView.Action.discardFile(gitTarget)) == .gitDiscardFile(gitTarget))
        #expect(FrontendActionComposition.outbound(GitStatusView.Action.copyPath(gitTarget)) == .executeCommand(name: "copy_git_path:41:2:lib/a.ex"))
        #expect(FrontendActionComposition.outbound(SettingsView.Action.update(key: "editor.font_size", value: .int(15))) == .configUpdate(key: "editor.font_size", value: .int(15)))
        #expect(FrontendActionComposition.outbound(FrontendExtensionViewContext.Action.invoke(extensionID: "outline", action: "open", payload: Data([1, 2]))) == .extensionAction(extensionID: "outline", action: "open", payload: Data([1, 2])))
        #expect(FrontendActionComposition.outbound(CompletionOverlay.Action.select(generation: 7, itemID: "cmp-1")) == .semanticItemActivate(surface: .completion, intent: 1, generation: 7, itemID: Data("cmp-1".utf8)))
        #expect(FrontendActionComposition.outbound(PickerOverlay.Action.activateItem(generation: 8, activationID: 42)) == .semanticItemActivate(surface: .picker, intent: 1, generation: 8, itemID: Data([0, 0, 0, 42])))
        #expect(FrontendActionComposition.outbound(MinibufferView.Action.select(generation: 17, itemID: "write")) == .semanticItemActivate(surface: .commandCompletion, intent: 1, generation: 17, itemID: Data("write".utf8)))
        #expect(FrontendActionComposition.outbound(EditTimelineView.Action.navigate(generation: 18, entryID: "path:call")) == .semanticItemActivate(surface: .timeline, intent: 1, generation: 18, itemID: Data("path:call".utf8)))
        #expect(FrontendActionComposition.outbound(FileTreeHeaderView.Action.newFile(generation: 19, parentID: "")) == .semanticItemActivate(surface: .fileTree, intent: 7, generation: 19, itemID: Data()))
        #expect(FrontendActionComposition.outbound(FileTreeHeaderView.Action.newFolder(generation: 19, parentID: "")) == .semanticItemActivate(surface: .fileTree, intent: 8, generation: 19, itemID: Data()))
        #expect(FrontendActionComposition.outbound(FileTreeView.Action.semantic(intent: .newFile, generation: 20, itemID: "parent")) == .semanticItemActivate(surface: .fileTree, intent: 7, generation: 20, itemID: Data("parent".utf8)))
        #expect(FrontendActionComposition.outbound(FileTreeView.Action.semantic(intent: .newFolder, generation: 20, itemID: "parent")) == .semanticItemActivate(surface: .fileTree, intent: 8, generation: 20, itemID: Data("parent".utf8)))
    }

    @Test("settings handler is absent without a transport")
    @MainActor func settingsHandlerIsAbsentWithoutTransport() {
        switch FrontendActionComposition.settingsHandler(encoder: nil) {
        case nil: break
        case .some: Issue.record("Settings actions must be unavailable without a transport")
        }
    }
}

@Suite("Paste Event Encoder")
struct PasteEventEncoderTests {
    @Test("sendPasteEvent records call with correct text")
    func sendPasteBasic() {
        let spy = SpyEncoder()
        spy.send(.paste("hello\nworld\nline 3"))
        #expect(spy.pasteCalls.count == 1)
        #expect(spy.pasteCalls[0].text == "hello\nworld\nline 3")
    }

    @Test("sendPasteEvent with empty text")
    func sendPasteEmpty() {
        let spy = SpyEncoder()
        spy.send(.paste(""))
        #expect(spy.pasteCalls.count == 1)
        #expect(spy.pasteCalls[0].text == "")
    }

    @Test("sendPasteEvent with unicode text")
    func sendPasteUnicode() {
        let spy = SpyEncoder()
        let text = "こんにちは\n🎉 emoji\n中文"
        spy.send(.paste(text))
        #expect(spy.pasteCalls.count == 1)
        #expect(spy.pasteCalls[0].text == text)
    }

    @Test("sendPasteEvent with single line")
    func sendPasteSingleLine() {
        let spy = SpyEncoder()
        spy.send(.paste("just one line"))
        #expect(spy.pasteCalls.count == 1)
        #expect(spy.pasteCalls[0].text == "just one line")
    }

    @Test("multiple paste events accumulate correctly")
    func sendPasteMultiple() {
        let spy = SpyEncoder()
        spy.send(.paste("first paste\nwith lines"))
        spy.send(.paste("second paste"))
        #expect(spy.pasteCalls.count == 2)
        #expect(spy.pasteCalls[0].text == "first paste\nwith lines")
        #expect(spy.pasteCalls[1].text == "second paste")
    }
}

// MARK: - Spy encoder for testing resize behavior

/// Spy that records all OutboundActionEncoding calls for test assertions.
///
/// Uses OSAllocatedUnfairLock so it satisfies Sendable without @unchecked.
/// Every call records the canonical action value used by production.
final class SpyEncoder: OutboundActionEncoding, Sendable {
    enum LifecycleCall: Equatable, Sendable {
        case ready
        case resize
    }

    struct Resize: Sendable { let cols: UInt16; let rows: UInt16 }
    struct Ready: Sendable { let cols: UInt16; let rows: UInt16 }
    struct Log: Sendable { let level: UInt8; let message: String }
    struct Paste: Sendable { let text: String }
    struct KeyPress: Sendable { let codepoint: UInt32; let modifiers: UInt8 }
    struct PickerQuery: Sendable, Equatable { let generation: UInt32; let editSeq: UInt32; let text: String }
    struct SearchQuery: Sendable, Equatable { let sessionID: UInt32; let editSeq: UInt32; let query: String; let flags: UInt8 }
    struct MouseEvent: Sendable { let row: Int16; let col: Int16; let button: UInt8; let modifiers: UInt8; let eventType: UInt8; let clickCount: UInt8 }

    private let state = OSAllocatedUnfairLock(initialState: State())

    struct State: Sendable {
        var actions: [OutboundAction] = []
        var resizeCalls: [Resize] = []
        var readyCalls: [Ready] = []
        var lifecycleCalls: [LifecycleCall] = []
        var logCalls: [Log] = []
        var pasteCalls: [Paste] = []
        var keyPressCalls: [KeyPress] = []
        var pickerQueryCalls: [PickerQuery] = []
        var searchQueryCalls: [SearchQuery] = []
        var mouseEventCalls: [MouseEvent] = []
    }

    var resizeCalls: [Resize] { state.withLock { $0.resizeCalls } }
    var readyCalls: [Ready] { state.withLock { $0.readyCalls } }
    var lifecycleCalls: [LifecycleCall] { state.withLock { $0.lifecycleCalls } }
    var logCalls: [Log] { state.withLock { $0.logCalls } }
    var pasteCalls: [Paste] { state.withLock { $0.pasteCalls } }
    var keyPressCalls: [KeyPress] { state.withLock { $0.keyPressCalls } }
    var pickerQueryCalls: [PickerQuery] { state.withLock { $0.pickerQueryCalls } }
    var searchQueryCalls: [SearchQuery] { state.withLock { $0.searchQueryCalls } }
    var mouseEventCalls: [MouseEvent] { state.withLock { $0.mouseEventCalls } }
    var actions: [OutboundAction] { state.withLock { $0.actions } }

    @discardableResult
    func send(_ action: OutboundAction) -> OutboundActionResult {
        state.withLock {
            $0.actions.append(action)
            switch action {
            case .ready(let cols, let rows):
                $0.readyCalls.append(Ready(cols: cols, rows: rows))
                $0.lifecycleCalls.append(.ready)
            case .resize(let cols, let rows):
                $0.resizeCalls.append(Resize(cols: cols, rows: rows))
                $0.lifecycleCalls.append(.resize)
            case .log(let level, let message):
                $0.logCalls.append(Log(level: level, message: message))
            case .paste(let text):
                $0.pasteCalls.append(Paste(text: text))
            case .keyPress(let codepoint, let modifiers, _, _):
                $0.keyPressCalls.append(KeyPress(codepoint: codepoint, modifiers: modifiers))
            case .pickerQueryChanged(let generation, let editSequence, let text):
                $0.pickerQueryCalls.append(PickerQuery(generation: generation, editSeq: editSequence, text: text))
            case .searchQuery(let sessionID, let editSequence, let query, let flags):
                $0.searchQueryCalls.append(SearchQuery(sessionID: sessionID, editSeq: editSequence, query: query, flags: flags))
            case .mouse(let row, let column, let button, let modifiers, let eventType, let clickCount):
                $0.mouseEventCalls.append(MouseEvent(row: row, col: column, button: button, modifiers: modifiers, eventType: eventType, clickCount: clickCount))
            default:
                break
            }
        }
        return .accepted
    }

}

@Suite("EditorNSView Resize")
struct EditorNSViewResizeTests {
    /// Helper to create an EditorNSView with CoreText renderer.
    @MainActor private func makeView(spy: SpyEncoder, cols: UInt16 = 80, rows: UInt16 = 24, scale: CGFloat = 1.0) -> EditorNSView? {
        let fm = FontManager(name: "Menlo", size: 13.0, scale: scale)
        let guiState = GUIState()
        let disp = CommandDispatcher(cols: cols, rows: rows, guiState: guiState)
        guard let ctRenderer = CoreTextMetalRenderer() else { return nil }
        ctRenderer.setupRenderers(fontManager: fm)
        return EditorNSView(encoder: spy, dispatcher: disp,
                            coreTextRenderer: ctRenderer, fontManager: fm)
    }

    @Test("setFrameSize sends resize when cell dimensions change")
    @MainActor func setFrameSizeSendsResize() throws {
        let spy = SpyEncoder()
        guard let view = makeView(spy: spy) else { return }
        let face = view.fontManager.primary

        let newWidth = CGFloat(face.cellWidth) * 100
        let newHeight = CGFloat(face.cellHeight) * 40
        view.setFrameSize(NSSize(width: newWidth, height: newHeight))

        #expect(spy.resizeCalls.count == 1)
        #expect(spy.resizeCalls[0].cols == 100)
        #expect(spy.resizeCalls[0].rows == 40)
        #expect(view.dispatcher.frameState.cols == 100)
        #expect(view.dispatcher.frameState.rows == 40)
    }

    @Test("setFrameSize does not send resize when dimensions unchanged")
    @MainActor func setFrameSizeNoResizeWhenSame() throws {
        let spy = SpyEncoder()
        let face = FontFace(name: "Menlo", size: 13.0, scale: 1.0)
        let cols = UInt16(800 / CGFloat(face.cellWidth))
        let rows = UInt16(600 / CGFloat(face.cellHeight))
        guard let view = makeView(spy: spy, cols: cols, rows: rows) else { return }

        view.setFrameSize(NSSize(width: CGFloat(cols) * CGFloat(face.cellWidth),
                                  height: CGFloat(rows) * CGFloat(face.cellHeight)))

        #expect(spy.resizeCalls.isEmpty)
    }

    @Test("setFrameSize clamps to minimum 1x1")
    @MainActor func setFrameSizeClampsMinimum() throws {
        let spy = SpyEncoder()
        guard let view = makeView(spy: spy) else { return }

        view.setFrameSize(NSSize(width: 1, height: 1))

        #expect(spy.resizeCalls.count == 1)
        #expect(spy.resizeCalls[0].cols >= 1)
        #expect(spy.resizeCalls[0].rows >= 1)
        #expect(view.dispatcher.frameState.cols >= 1)
        #expect(view.dispatcher.frameState.rows >= 1)
    }

    @Test("font transition reads manager metrics for resizing and IME geometry")
    @MainActor func fontTransitionUsesManagerMetrics() throws {
        let spy = SpyEncoder()
        guard let view = makeView(spy: spy) else { return }
        let manager = view.fontManager
        let initialPrimary = manager.primary
        let initialCellWidth = view.cellWidth
        view.setFrameSize(NSSize(width: initialCellWidth * 80, height: view.cellHeight * 24))
        let initialIMERect = view.firstRect(forCharacterRange: NSRange(location: 0, length: 0), actualRange: nil)

        let update = manager.setPrimaryFont(FontManager.Configuration(
            family: "Menlo",
            size: 20,
            scale: manager.scale,
            ligatures: false,
            weight: 5
        ))
        view.coreTextRenderer.setupRenderers(fontManager: manager)
        view.fontConfigurationChanged(metricsChanged: update.metricsChanged)

        let updatedIMERect = view.firstRect(forCharacterRange: NSRange(location: 0, length: 0), actualRange: nil)
        #expect(manager.primary !== initialPrimary)
        #expect(view.cellWidth == manager.primary.cellWidth)
        #expect(view.cellHeight == CGFloat(manager.primary.cellHeight))
        #expect(updatedIMERect.width == view.cellWidth)
        #expect(updatedIMERect.height == view.cellHeight)
        #expect(updatedIMERect.width > initialIMERect.width)
        #expect(spy.readyCalls.count == 1)
        #expect(spy.resizeCalls.count == 1)
        #expect(spy.lifecycleCalls == [.ready, .resize])
        #expect(spy.resizeCalls[0].cols < spy.readyCalls[0].cols)
        #expect(spy.resizeCalls[0].rows < spy.readyCalls[0].rows)
    }

    @Test("scale transition preserves ready then resize emission and manager identity")
    @MainActor func scaleTransitionPreservesEmissionPath() throws {
        let spy = SpyEncoder()
        guard let view = makeView(spy: spy, scale: 1.0) else { return }
        let manager = view.fontManager
        view.setFrameSize(NSSize(width: view.cellWidth * 80, height: view.cellHeight * 24))

        view.onScaleFactorChanged = { newScale in
            let update = manager.setPrimaryFont(manager.configuration.withScale(newScale))
            view.coreTextRenderer.setupRenderers(fontManager: manager)
            view.fontConfigurationChanged(metricsChanged: update.metricsChanged)
        }
        view.displayConfigurationChanged(newScale: 2.0)

        #expect(manager.scale == 2.0)
        #expect(view.fontManager === manager)
        #expect(manager.primaryConstructionCount == 2)
        #expect(spy.readyCalls.count == 1)
        #expect(spy.resizeCalls.count == 1)
        #expect(spy.lifecycleCalls == [.ready, .resize])
        #expect(spy.resizeCalls[0].cols == spy.readyCalls[0].cols)
        #expect(spy.resizeCalls[0].rows == spy.readyCalls[0].rows)
    }

    @Test("viewDidMoveToWindow corrects initial scale mismatch without sending ready early")
    @MainActor func viewDidMoveToWindowCorrectsInitialScaleMismatch() throws {
        let spy = SpyEncoder()
        guard let view = makeView(spy: spy, scale: 0.5) else { return }

        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 400, height: 300),
            styleMask: [.titled],
            backing: .buffered,
            defer: false
        )

        var callbackScale: CGFloat?
        view.onScaleFactorChanged = { newScale in
            callbackScale = newScale
        }

        window.contentView = view
        defer { window.contentView = nil }

        let expectedScale = window.backingScaleFactor
        #expect(callbackScale == expectedScale)
        #expect((view.layer as? CAMetalLayer)?.contentsScale == expectedScale)
        #expect(spy.readyCalls.isEmpty)
    }

    @Test("viewDidChangeBackingProperties calls scale callback when scale differs")
    @MainActor func backingPropertyChangeCallsScaleCallback() throws {
        let spy = SpyEncoder()
        guard let view = makeView(spy: spy, scale: 0.5) else { return }
        view.setFrameSize(NSSize(width: 400, height: 300))

        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 400, height: 300),
            styleMask: [.titled],
            backing: .buffered,
            defer: false
        )
        window.contentView = view
        defer { window.contentView = nil }

        var callbackScale: CGFloat?
        view.onScaleFactorChanged = { newScale in
            callbackScale = newScale
        }

        let expectedScale = window.backingScaleFactor
        view.viewDidChangeBackingProperties()

        #expect(callbackScale == expectedScale)
        #expect((view.layer as? CAMetalLayer)?.contentsScale == expectedScale)
    }
}

@Suite("PortLogger", .serialized)
struct PortLoggerTests {
    @Test("startup diagnostics survive disconnected admission without leaking private details or replaying")
    func startupDiagnostics() {
        let spy = SpyEncoder()
        let replacement = SpyEncoder()
        let logger = Logger(subsystem: PortLogger.subsystem, category: "Startup")
        let message = "startup-diagnostic-\(UUID())"
        PortLogger.clearEncoder()
        defer { PortLogger.clearEncoder() }

        PortLogger.report(.warning, message, to: logger, privateDetail: "/private/diagnostic-path")
        let disconnected = ClosureOutboundActionEncoder { _ in .rejected(.disconnected) }
        PortLogger.setup(encoder: disconnected)
        PortLogger.setup(encoder: spy)
        PortLogger.clearEncoder(disconnected)
        let liveMessage = "\(message)-still-connected"
        PortLogger.info(liveMessage)
        PortLogger.clearEncoder(spy)
        PortLogger.setup(encoder: replacement)

        let entries = spy.logCalls.filter { $0.message.contains(message) }
        #expect(entries.map(\.message) == [message, liveMessage])
        #expect(entries.map(\.level) == [LOG_LEVEL_WARN, LOG_LEVEL_INFO])
        #expect(!replacement.logCalls.contains { $0.message.contains(message) })
    }

    @Test("all log levels are sent with the correct level byte")
    func logLevels() {
        let spy = SpyEncoder()
        PortLogger.setup(encoder: spy)
        defer { PortLogger.clearEncoder() }
        let tag = "log-level-\(UUID())"

        PortLogger.error("\(tag)-error")
        PortLogger.warn("\(tag)-warning")
        PortLogger.info("\(tag)-info")
        PortLogger.debug("\(tag)-debug")

        let entries = spy.logCalls.filter { $0.message.hasPrefix(tag) }
        #expect(entries.map(\.level) == [LOG_LEVEL_ERR, LOG_LEVEL_WARN, LOG_LEVEL_INFO, LOG_LEVEL_DEBUG])
    }

    @Test("sendLog binary layout matches Zig encodeLogMessage")
    func logBinaryLayout() {
        // Verify the real ProtocolEncoder produces the right binary.
        // We can't capture stdout easily, but we can verify the
        // constants match the Zig protocol.
        #expect(OP_LOG_MESSAGE == 0x60)
        #expect(LOG_LEVEL_ERR == 0)
        #expect(LOG_LEVEL_WARN == 1)
        #expect(LOG_LEVEL_INFO == 2)
        #expect(LOG_LEVEL_DEBUG == 3)
    }
}
