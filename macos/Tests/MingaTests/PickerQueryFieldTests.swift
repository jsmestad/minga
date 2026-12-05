import AppKit
import Foundation
import SwiftUI
import Testing
@testable import MingaUI

@Suite("Picker Native Query Editing")
@MainActor
struct PickerQueryFieldTests {
    @Test("stale BEAM echoes do not overwrite a newer local edit")
    func staleEchoReconciliation() {
        var reconciler = PickerQueryReconciler()

        #expect(reconciler.reconcile(generation: 7, acknowledgedSequence: 0, authoritativeText: "") == "")
        let edit = reconciler.recordLocalEdit("café")
        #expect(edit == PickerQueryReconciler.Edit(generation: 7, sequence: 1, text: "café"))
        #expect(reconciler.reconcile(generation: 7, acknowledgedSequence: 0, authoritativeText: "") == nil)
        #expect(reconciler.reconcile(generation: 7, acknowledgedSequence: 1, authoritativeText: "café") == "café")
    }

    @Test("a new picker generation supersedes unacknowledged local text")
    func generationReplacement() {
        var reconciler = PickerQueryReconciler()

        _ = reconciler.reconcile(generation: 7, acknowledgedSequence: 0, authoritativeText: "old")
        _ = reconciler.recordLocalEdit("local")

        #expect(reconciler.reconcile(generation: 8, acknowledgedSequence: 0, authoritativeText: "new") == "new")
        #expect(reconciler.recordLocalEdit("next") == PickerQueryReconciler.Edit(generation: 8, sequence: 1, text: "next"))
    }

    @Test("the AppKit coordinator sends complete correlated edits and rejects stale echoes")
    @MainActor func coordinatorEditingPath() {
        let recorder = LocalActionRecorder<PickerQueryField.Action>()
        let style = InlineEditFieldStyle(textColor: .primary, selectionBackgroundColor: .accentColor, selectionForegroundColor: .primary, insertionPointColor: .accentColor)
        let coordinator = PickerQueryField.Coordinator(sendAction: recorder.handler, style: style)
        let field = PickerNSTextField()
        let editor = NSTextView()
        field.isEditable = true
        let path = "/tmp/Folder Name/résumé.txt"

        coordinator.reconcile(field: field, editor: editor, generation: 7, acknowledgedSequence: 0, authoritativeText: "")
        field.stringValue = path
        editor.string = path
        coordinator.handleTextChange(field: field, editor: editor)

        #expect(recorder.actions == [.queryChanged(generation: 7, editSequence: 1, text: path)])

        editor.setSelectedRange(NSRange(location: 1, length: 2))
        coordinator.reconcile(field: field, editor: editor, generation: 7, acknowledgedSequence: 0, authoritativeText: "")
        #expect(field.stringValue == path)
        #expect(editor.string == path)
        #expect(editor.selectedRange() == NSRange(location: 1, length: 2))
    }

    @Test("the picker field sends Control-Q before Cocoa can consume it")
    func forwardsBoundControlQ() throws {
        let recorder = LocalActionRecorder<PickerQueryField.Action>()
        let quickfix = KeyPressIdentity(codepoint: 113, modifiers: 0x02)
        let style = InlineEditFieldStyle(textColor: .primary, selectionBackgroundColor: .accentColor, selectionForegroundColor: .primary, insertionPointColor: .accentColor)
        let coordinator = PickerQueryField.Coordinator(sendAction: recorder.handler, style: style, binds: { $0 == quickfix })
        let field = PickerNSTextField()
        field.delegate = coordinator
        let editor = try #require(field.cell?.fieldEditor(for: field))
        editor.string = "trial"
        editor.setSelectedRange(NSRange(location: 1, length: 2))
        let event = try #require(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: .control, timestamp: 1,
                                                 windowNumber: 0, context: nil, characters: "\u{11}", charactersIgnoringModifiers: "q",
                                                 isARepeat: false, keyCode: 12))

        editor.keyDown(with: event)

        #expect(recorder.actions == [.keyPress(codepoint: 113, modifiers: 0x02)])
        #expect(editor.string == "trial")
        #expect(editor.selectedRange() == NSRange(location: 1, length: 2))
    }

    @Test("the native field adopts a BEAM-completed query with the caret at its end")
    @MainActor func adoptsCompletedQuery() {
        let recorder = LocalActionRecorder<PickerQueryField.Action>()
        let style = InlineEditFieldStyle(textColor: .primary, selectionBackgroundColor: .accentColor, selectionForegroundColor: .primary, insertionPointColor: .accentColor)
        let coordinator = PickerQueryField.Coordinator(sendAction: recorder.handler, style: style)
        let field = PickerNSTextField()
        let editor = NSTextView()
        field.isEditable = true

        coordinator.reconcile(field: field, editor: editor, generation: 7, acknowledgedSequence: 0, authoritativeText: "")
        field.stringValue = "~/pro"
        editor.string = "~/pro"
        editor.setSelectedRange(NSRange(location: 5, length: 0))
        coordinator.handleTextChange(field: field, editor: editor)
        coordinator.reconcile(field: field, editor: editor, generation: 7, acknowledgedSequence: 1, authoritativeText: "~/pro")

        // Tab is a key press, not a query edit, so the completed query arrives with the same acknowledgement.
        coordinator.reconcile(field: field, editor: editor, generation: 7, acknowledgedSequence: 1, authoritativeText: "~/projects/")

        #expect(field.stringValue == "~/projects/")
        #expect(editor.string == "~/projects/")
        #expect(editor.selectedRange() == NSRange(location: 11, length: 0))
        #expect(recorder.actions == [.queryChanged(generation: 7, editSequence: 1, text: "~/pro")])
    }

    @Test("adopted text keeps a caret at the end and clamps any other selection")
    func adoptedSelection() {
        #expect(PickerQueryReconciler.adoptedSelection(NSRange(location: 5, length: 0), previousText: "~/pro", adoptedText: "~/projects/") == NSRange(location: 11, length: 0))
        #expect(PickerQueryReconciler.adoptedSelection(NSRange(location: 2, length: 0), previousText: "~/pro", adoptedText: "~/projects/") == NSRange(location: 2, length: 0))
        #expect(PickerQueryReconciler.adoptedSelection(NSRange(location: 1, length: 4), previousText: "~/pro", adoptedText: "~/p") == NSRange(location: 1, length: 2))
    }

    @Test("native text command routing covers standard editing operations")
    @MainActor func nativeTextCommands() {
        let editor = NSTextView()
        var routed: [String] = []

        for command in NativeTextCommandRouter.Command.allCases {
            let handled = NativeTextCommandRouter.route(command, to: editor) { selector, target in
                #expect(target === editor)
                routed.append(NSStringFromSelector(selector))
                return true
            }
            #expect(handled)
        }

        #expect(routed == ["undo:", "redo:", "cut:", "copy:", "paste:", "selectAll:"])
        #expect(!NativeTextCommandRouter.route(.copy, to: NSTextField()) { _, _ in true })
    }

    @Test("standard Edit actions use exactly one editor fallback outside native fields")
    @MainActor func menuEditorFallback() {
        let encoder = SpyEncoder()
        let editorResponder = NSView()
        var fallbacks: [NativeTextCommandRouter.Command] = []

        for command in NativeTextCommandRouter.Command.allCases {
            NativeMenuTextRouter.route(command, encoder: encoder, responder: editorResponder) { _, _ in
                Issue.record("The editor surface must not use native text actions")
                return true
            } fallback: { _ in
                fallbacks.append(command)
            }
        }

        #expect(fallbacks == NativeTextCommandRouter.Command.allCases)
    }

    @Test("editor Select All sends the semantic document command")
    @MainActor func editorSelectAll() {
        let encoder = SpyEncoder()

        NativeMenuTextRouter.route(.selectAll, encoder: encoder, responder: NSView()) { _, _ in
            Issue.record("The editor surface must not use native text actions")
            return true
        } fallback: { fallbackEncoder in
            fallbackEncoder.send(.executeCommand(name: "select_all"))
        }

        #expect(encoder.actions == [.executeCommand(name: "select_all")])
    }

    @Test("Paste requests the ordered editor clipboard only outside native text fields")
    @MainActor func menuPasteOwnership() {
        let encoder = SpyEncoder()

        NativeMenuTextRouter.route(.paste, encoder: encoder, responder: NSView()) { _, _ in
            Issue.record("The editor surface must not use native text actions")
            return false
        } fallback: {
            $0.send(.pasteSystemClipboard)
        }
        #expect(encoder.actions == [.executeCommand(name: "paste_system_clipboard")])

        let field = NSTextView()
        NativeMenuTextRouter.route(.paste, encoder: encoder, responder: field) { selector, target in
            #expect(NSStringFromSelector(selector) == "paste:")
            #expect(target === field)
            return true
        } fallback: { _ in
            Issue.record("A native field owns its own paste")
        }
        #expect(encoder.actions == [.executeCommand(name: "paste_system_clipboard")])
    }

    @Test("native field ownership consumes unavailable actions without falling through to the editor")
    @MainActor func menuNativeFieldOwnership() {
        let encoder = SpyEncoder()
        let pickerQueryFieldEditor = NSTextView()
        let settingsSearchFieldEditor = NSTextView()

        for fieldEditor in [pickerQueryFieldEditor, settingsSearchFieldEditor] {
            var routedSelectors: [String] = []

            for command in NativeTextCommandRouter.Command.allCases {
                NativeMenuTextRouter.route(command, encoder: encoder, responder: fieldEditor) { selector, target in
                    #expect(target === fieldEditor)
                    routedSelectors.append(NSStringFromSelector(selector))
                    return false
                } fallback: { _ in
                    Issue.record("A native field action must never fall through to the editor")
                }
            }

            #expect(routedSelectors == ["undo:", "redo:", "cut:", "copy:", "paste:", "selectAll:"])
        }

        #expect(encoder.actions.isEmpty)
        #expect(encoder.keyPressCalls.isEmpty)
    }

    @Test("disconnected editor fallback is harmless")
    @MainActor func disconnectedEditorFallback() {
        for command in NativeTextCommandRouter.Command.allCases {
            NativeMenuTextRouter.route(command, encoder: nil, responder: nil) { _, _ in
                Issue.record("No native responder is available")
                return true
            } fallback: { _ in
                Issue.record("No editor connection is available")
            }
            #expect(!NativeMenuTextRouter.isAvailable(command, encoder: nil, responder: NSView()) { _, _ in nil })
        }
    }

    @Test("disconnected editor preserves native field ownership")
    @MainActor func disconnectedNativeFieldOwnership() {
        let fieldEditor = NSTextView()
        var routedSelectors: [String] = []

        for command in NativeTextCommandRouter.Command.allCases {
            NativeMenuTextRouter.route(command, encoder: nil, responder: fieldEditor) { selector, target in
                #expect(target === fieldEditor)
                routedSelectors.append(NSStringFromSelector(selector))
                return true
            } fallback: { _ in
                Issue.record("A disconnected native field must not call an editor fallback")
            }
        }

        #expect(routedSelectors == ["undo:", "redo:", "cut:", "copy:", "paste:", "selectAll:"])
    }

    @Test("Select All operates on the focused native field without a backend")
    @MainActor func disconnectedNativeFieldSelectAll() throws {
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 320, height: 80), styleMask: [.titled], backing: .buffered, defer: false)
        let field = NSTextField(frame: NSRect(x: 20, y: 20, width: 280, height: 24))
        field.stringValue = "disposable query"
        window.contentView = NSView(frame: window.contentLayoutRect)
        window.contentView?.addSubview(field)
        window.makeKeyAndOrderFront(nil)
        #expect(window.makeFirstResponder(field))
        let fieldEditor = try #require(window.firstResponder as? NSTextView)
        fieldEditor.allowsUndo = true
        let undoManager = try #require(fieldEditor.undoManager)
        undoManager.removeAllActions()
        undoManager.groupsByEvent = false
        let isAvailable: (NativeTextCommandRouter.Command) -> Bool = { command in
            NativeMenuTextRouter.isAvailable(command, encoder: nil, responder: fieldEditor) { selector, responder in
                NSApp.target(forAction: selector, to: responder, from: nil)
            }
        }

        #expect(!isAvailable(.undo))
        #expect(!isAvailable(.redo))

        NativeMenuTextRouter.route(.selectAll, encoder: nil, responder: fieldEditor) { selector, target in
            target.tryToPerform(selector, with: nil)
        } fallback: { _ in
            Issue.record("The native field owns Select All")
        }

        #expect(fieldEditor.selectedRange() == NSRange(location: 0, length: fieldEditor.string.utf16.count))

        fieldEditor.string = "replacement"
        undoManager.beginUndoGrouping()
        undoManager.registerUndo(withTarget: fieldEditor) { _ in }
        undoManager.endUndoGrouping()
        #expect(isAvailable(.undo))
        #expect(!isAvailable(.redo))
        window.orderOut(nil)
    }

    @Test("query payloads stay within the complete UTF-8 wire limit")
    func queryWireLimit() {
        #expect(PickerQueryReconciler.queryFitsWire(String(repeating: "a", count: Int(UInt16.max))))
        #expect(!PickerQueryReconciler.queryFitsWire(String(repeating: "😀", count: 20_000)))
    }

    @Test("selection preservation clamps against UTF-16 text length")
    func selectionClamping() {
        #expect(PickerQueryReconciler.clampSelection(NSRange(location: 1, length: 5), to: "a😀") == NSRange(location: 1, length: 2))
        #expect(PickerQueryReconciler.clampSelection(NSRange(location: 20, length: 1), to: "abc") == NSRange(location: 3, length: 0))
    }

    @Test("a native picker routes the event identity before Cocoa's selector")
    func routesReboundKeysBeforeSelectors() {
        let rebound = KeyPressIdentity(codepoint: 110, modifiers: 0x02)
        let old = KeyPressIdentity(codepoint: 106, modifiers: 0x02)
        let pageUp = KeyPressIdentity(codepoint: 57_362, modifiers: 0)
        let escape = KeyPressIdentity(codepoint: 27, modifiers: 0)
        let binds: (KeyPressIdentity) -> Bool = { [rebound, pageUp, escape].contains($0) }

        #expect(PickerQueryKeyRouting.route(key: rebound, selector: "moveDown:", fieldIsEmpty: false, binds: binds) == .forward(rebound))
        #expect(PickerQueryKeyRouting.route(key: old, selector: "insertNewline:", fieldIsEmpty: false, binds: binds) == .ignore)
        #expect(PickerQueryKeyRouting.route(key: pageUp, selector: "pageUp:", fieldIsEmpty: false, binds: binds) == .forward(pageUp))
        #expect(PickerQueryKeyRouting.route(key: nil, selector: "cancelOperation:", fieldIsEmpty: false, binds: binds) == .forward(escape))
    }

    @Test("text editing and IME shortcuts are not picker actions")
    func preservesTextEditingKeys() {
        let keys: [(UInt32, PickerQueryKeyRouting.Route)] = [
            (97, .native), (101, .native), (104, .native),
            (119, .lineEdit(.deleteWordBackward)), (117, .lineEdit(.deleteToLineStart))
        ]
        for (code, expected) in keys {
            let key = KeyPressIdentity(codepoint: code, modifiers: 0x02)
            #expect(PickerQueryKeyRouting.route(key: key, selector: "deleteBackward:", fieldIsEmpty: true, binds: { _ in true }) == expected)
        }
        let backspace = KeyPressIdentity(codepoint: 127, modifiers: 0)
        #expect(PickerQueryKeyRouting.route(key: backspace, selector: "deleteBackward:", fieldIsEmpty: false, binds: { _ in false }) == .native)
        #expect(PickerQueryKeyRouting.route(key: backspace, selector: "deleteBackward:", fieldIsEmpty: true, binds: { _ in false }) == .forward(backspace))
        #expect(PickerQueryKeyRouting.route(key: nil, selector: "paste:", fieldIsEmpty: false, binds: { _ in true }) == .native)
    }

    @Test("AppKit normalizes keypad Enter, but not plain text or system shortcuts")
    func normalizesPickerKeyIdentity() throws {
        func event(code: UInt16, text: String, flags: NSEvent.ModifierFlags) throws -> NSEvent {
            try #require(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: flags, timestamp: 1,
                                         windowNumber: 0, context: nil, characters: text, charactersIgnoringModifiers: text, isARepeat: false, keyCode: code))
        }

        let keypad = try event(code: 76, text: "\u{3}", flags: .numericPad)
        let rebound = try event(code: 45, text: "N", flags: [.control, .capsLock])
        let shifted = try event(code: 45, text: "N", flags: [.control, .shift])
        let plain = try event(code: 45, text: "n", flags: [])
        let paste = try event(code: 9, text: "v", flags: .command)
        #expect(KeyPressIdentity.command(from: keypad) == KeyPressIdentity(codepoint: 13, modifiers: 0))
        #expect(KeyPressIdentity.command(from: rebound) == KeyPressIdentity(codepoint: 110, modifiers: 0x02))
        #expect(KeyPressIdentity.command(from: shifted) == KeyPressIdentity(codepoint: 110, modifiers: 0x03))
        #expect(KeyPressIdentity.command(from: plain) == nil)
        #expect(KeyPressIdentity.command(from: paste) == nil)
    }

    @Test("dragging picker text cannot move the window")
    @MainActor func windowDragSuppression() {
        #expect(PickerNSTextField().mouseDownCanMoveWindow == false)
    }
}
