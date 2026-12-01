import AppKit
import SwiftUI

enum PickerQueryKeyRouting {
    /// Readline edits the native field performs itself, so the local caret stays authoritative while you type.
    enum LineEdit: Equatable {
        case deleteWordBackward
        case deleteToLineStart
    }

    enum Route: Equatable {
        case forward(KeyPressIdentity)
        case lineEdit(LineEdit)
        case ignore
        case native
    }

    /// Keeps writing in Cocoa, and forwards only the BEAM's resolved picker commands.
    static func route(key: KeyPressIdentity?, selector: String, fieldIsEmpty: Bool, binds: (KeyPressIdentity) -> Bool) -> Route {
        if let key, key.modifiers == 0x02 {
            switch key.codepoint {
            case 119: return .lineEdit(.deleteWordBackward)
            case 117: return .lineEdit(.deleteToLineStart)
            case 97, 101, 104: return .native // Preserve Control-A, Control-E and Control-H in the text editor.
            default: break
            }
        }

        // AppKit's Command-. is the platform Escape alias, not a separate picker binding.
        let candidate = key ?? (selector == "cancelOperation:" ? KeyPressIdentity(codepoint: 27, modifiers: 0) : nil)
        if let candidate, binds(candidate) { return .forward(candidate) }

        // Empty Backspace leaves a source prefix or directory at the BEAM; a nonempty query edits locally.
        if selector == "deleteBackward:", fieldIsEmpty, candidate?.modifiers == 0 {
            return .forward(KeyPressIdentity(codepoint: 127, modifiers: 0))
        }

        switch selector {
        case "insertNewline:", "insertNewlineIgnoringFieldEditor:", "insertLineBreak:",
             "insertTab:", "insertTabIgnoringFieldEditor:", "insertBacktab:", "cancelOperation:":
            return .ignore
        default:
            return .native
        }
    }
}

/// Native single-line picker editor with optimistic local caret and selection state.
struct PickerQueryField: NSViewRepresentable {
    @Environment(\.editorFocusPolicy) private var focusPolicy
    enum Action: Equatable, Sendable {
        case queryChanged(generation: UInt32, editSequence: UInt32, text: String)
        case keyPress(codepoint: UInt32, modifiers: UInt8)
    }

    let authoritativeText: String
    let generation: UInt32
    let acknowledgedEditSequence: UInt32
    let placeholder: String
    let style: InlineEditFieldStyle
    let binds: (KeyPressIdentity) -> Bool
    let sendAction: ViewActionHandler<Action>?
    var completionPending = false
    var awaitingCompletion: () -> Bool = { false }

    func makeCoordinator() -> Coordinator {
        let coordinator = Coordinator(sendAction: sendAction, style: style, binds: binds)
        coordinator.awaitingCompletion = awaitingCompletion
        return coordinator
    }

    func makeNSView(context: Context) -> PickerNSTextField {
        let field = PickerNSTextField()
        field.setAccessibilityIdentifier("minga.picker.query")
        field.isBezeled = false
        field.drawsBackground = false
        field.focusRingType = .none
        field.font = .monospacedSystemFont(ofSize: Typography.Step.emphasis.rawValue, weight: .regular)
        field.lineBreakMode = .byClipping
        field.isSelectable = true
        field.isEditable = sendAction != nil
        field.delegate = context.coordinator
        field.cell?.usesSingleLineMode = true
        field.cell?.isScrollable = true
        field.cell?.wraps = false
        context.coordinator.apply(style: style, to: field)
        context.coordinator.reconcile(field: field, generation: generation, acknowledgedSequence: acknowledgedEditSequence, authoritativeText: authoritativeText)
        context.coordinator.reconcileFocusPolicy(focusPolicy, field: field)
        return field
    }

    func updateNSView(_ field: PickerNSTextField, context: Context) {
        context.coordinator.sendAction = sendAction
        context.coordinator.style = style
        context.coordinator.binds = binds
        context.coordinator.awaitingCompletion = awaitingCompletion
        field.isEditable = sendAction != nil
        field.placeholderString = placeholder
        context.coordinator.apply(style: style, to: field)

        context.coordinator.reconcile(field: field, generation: generation, acknowledgedSequence: acknowledgedEditSequence, authoritativeText: authoritativeText)
        context.coordinator.completionUpdated(pending: completionPending, in: field)
        context.coordinator.reconcileFocusPolicy(focusPolicy, field: field)
    }

    static func dismantleNSView(_ field: PickerNSTextField, coordinator: Coordinator) {
        coordinator.discardDeferredKeys()
        coordinator.focusPolicy?.unregister(field, as: .pickerQuery)
        field.window?.endEditing(for: field)
        coordinator.focusPolicy?.nativeTextEditingDidEnd()
    }

    final class Coordinator: NSObject, NSTextFieldDelegate {
        var sendAction: ViewActionHandler<Action>?
        var style: InlineEditFieldStyle
        var binds: (KeyPressIdentity) -> Bool
        var reconciler = PickerQueryReconciler()
        weak var focusPolicy: (any EditorFocusControlling)?
        private var applyingAuthoritativeText = false
        private enum DeferredInput {
            case key(NSEvent)
            case replacement(NSRange, followedSelection: Bool, String)
        }

        var awaitingCompletion: () -> Bool = { false }
        private var completionPending = false
        private var keyMonitor: Any?
        private var deferredInput: ArraySlice<DeferredInput> = []
        private var deferredSelection: NSRange?
        private weak var observedWindow: NSWindow?
        private weak var deferredField: NSTextField?
        private var isReplaying = false
        private var replayScheduled = false
        private var replayedKey: NSEvent?
        private var consumedKeyTimestamp: TimeInterval?

        init(sendAction: ViewActionHandler<Action>?, style: InlineEditFieldStyle, binds: @escaping (KeyPressIdentity) -> Bool = { _ in false }) {
            self.sendAction = sendAction
            self.style = style
            self.binds = binds
        }

        func reconcileFocusPolicy(_ policy: (any EditorFocusControlling)?, field: NSTextField) {
            guard focusPolicy !== policy else { return }
            focusPolicy?.unregister(field, as: .pickerQuery)
            focusPolicy = policy
            policy?.register(field, as: .pickerQuery)
        }


        func reconcile(field: NSTextField, generation: UInt32, acknowledgedSequence: UInt32, authoritativeText: String) {
            reconcile(field: field, editor: field.currentEditor() as? NSTextView, generation: generation, acknowledgedSequence: acknowledgedSequence, authoritativeText: authoritativeText)
        }

        func reconcile(field: NSTextField, editor: NSTextView?, generation: UInt32, acknowledgedSequence: UInt32, authoritativeText: String) {
            guard let text = reconciler.reconcile(generation: generation, acknowledgedSequence: acknowledgedSequence, authoritativeText: authoritativeText) else { return }
            guard field.stringValue != text else { return }

            applyingAuthoritativeText = true
            let selection = editor?.selectedRange()
            let previousText = editor?.string ?? field.stringValue
            field.stringValue = text
            if let deferredSelection {
                self.deferredSelection = PickerQueryReconciler.adoptedSelection(deferredSelection, previousText: previousText, adoptedText: text)
            }

            if let editor, let selection {
                editor.string = text
                editor.setSelectedRange(PickerQueryReconciler.adoptedSelection(selection, previousText: previousText, adoptedText: text))
            }

            applyingAuthoritativeText = false
        }

        func apply(style: InlineEditFieldStyle, to field: NSTextField) {
            field.textColor = style.nsTextColor
            guard let editor = field.currentEditor() as? NSTextView else { return }
            style.apply(to: editor)
        }

        func controlTextDidBeginEditing(_ notification: Notification) {
            guard let field = notification.object as? NSTextField else { return }
            apply(style: style, to: field)
            scheduleReplay(in: field)
        }

        func controlTextDidEndEditing(_ notification: Notification) {
            focusPolicy?.nativeTextEditingDidEnd()
        }

        func controlTextDidChange(_ notification: Notification) {
            guard let field = notification.object as? NSTextField,
                  let editor = field.currentEditor() as? NSTextView
            else { return }

            handleTextChange(field: field, editor: editor)
        }

        func handleTextChange(field: NSTextField, editor: NSTextView) {
            guard !applyingAuthoritativeText,
                  field.isEditable,
                  let sendAction,
                  !editor.hasMarkedText(),
                  let edit = reconciler.recordLocalEdit(field.stringValue)
            else { return }

            sendAction(.queryChanged(generation: edit.generation, editSequence: edit.sequence, text: edit.text))
        }

        func shouldApplyReplacement(_ replacement: String, in affectedCharRange: NSRange, editor textView: NSTextView) -> Bool {
            if keyMonitor != nil, !isReplaying {
                enqueue(.replacement(affectedCharRange, followedSelection: affectedCharRange == textView.selectedRange(), replacement), in: textView)
                return false
            }
            let candidate = (textView.string as NSString).replacingCharacters(in: affectedCharRange, with: replacement)
            return PickerQueryReconciler.queryFitsWire(candidate)
        }

        func control(_ control: NSControl, textView: NSTextView, doCommandBy commandSelector: Selector) -> Bool {
            guard !textView.hasMarkedText() else { return false }

            let event = replayedKey ?? NSApp.currentEvent
            let timestamp = event?.type == .keyDown ? event?.timestamp : nil
            // A single key event can ask Cocoa to run several selectors.
            if let timestamp, timestamp == consumedKeyTimestamp { return true }

            switch PickerQueryKeyRouting.route(
                key: event.flatMap(KeyPressIdentity.command(from:)),
                selector: NSStringFromSelector(commandSelector),
                fieldIsEmpty: textView.string.isEmpty,
                binds: binds
            ) {
            case .forward(let key):
                forward(key, timestamp: timestamp, field: control as? NSTextField)
                return true
            case .lineEdit(.deleteWordBackward):
                textView.deleteWordBackward(nil)
                return true
            case .lineEdit(.deleteToLineStart):
                textView.deleteToBeginningOfLine(nil)
                return true
            case .ignore:
                consumedKeyTimestamp = timestamp
                return true
            case .native:
                return false
            }
        }

        // Cocoa can consume a Control chord without calling doCommandBy, for example Control-Q.
        func forwardBoundControlKey(_ event: NSEvent, in field: NSTextField, editor: NSTextView) -> Bool {
            guard !editor.hasMarkedText(), event.modifierFlags.contains(.control),
                  let key = KeyPressIdentity.command(from: event),
                  case .forward = PickerQueryKeyRouting.route(key: key, selector: "", fieldIsEmpty: false, binds: binds)
            else { return false }

            forward(key, timestamp: event.timestamp, field: field)
            return true
        }

        private func forward(_ key: KeyPressIdentity, timestamp: TimeInterval?, field: NSTextField?) {
            consumedKeyTimestamp = timestamp
            sendAction?(.keyPress(codepoint: key.codepoint, modifiers: key.modifiers))
            if awaitingCompletion(), let field {
                beginCompletion(in: field)
            }
        }

        private func enqueue(_ input: DeferredInput, in editor: NSTextView) {
            if deferredInput.isEmpty { deferredSelection = editor.selectedRange() }
            deferredInput.append(input)
        }

        // Capture both events and native menu edits for this field until it adopts the completed query.
        private func beginCompletion(in field: NSTextField) {
            if !completionPending, !deferredInput.isEmpty, let editor = field.currentEditor() as? NSTextView {
                deferredSelection = editor.selectedRange()
            }
            completionPending = true
            guard keyMonitor == nil else { return }
            deferredField = field
            if let window = field.window {
                observedWindow = window
                NotificationCenter.default.addObserver(
                    self, selector: #selector(windowBecameKey(_:)), name: NSWindow.didBecomeKeyNotification, object: window
                )
            }
            keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self, weak field] event in
                guard let self, event !== self.replayedKey, let field, let window = field.window,
                      window.isKeyWindow, event.window === window || event.window == nil,
                      let editor = field.currentEditor() as? NSTextView,
                      window.firstResponder === editor else { return event }
                self.enqueue(.key(event), in: editor)
                return nil
            }
        }

        @objc private func windowBecameKey(_ notification: Notification) {
            if let field = deferredField { scheduleReplay(in: field) }
        }

        func completionUpdated(pending: Bool, in field: NSTextField) {
            if pending {
                beginCompletion(in: field)
            } else {
                completionPending = false
                scheduleReplay(in: field)
            }
        }

        private func scheduleReplay(in field: NSTextField) {
            guard keyMonitor != nil, !completionPending, !replayScheduled else { return }
            replayScheduled = true
            // Replaying an edit can send a new action. Do not do that inside a SwiftUI view update.
            Task { @MainActor [weak self, weak field] in
                guard let self else { return }
                self.replayScheduled = false
                guard let field, self.deferredField === field else { return }
                self.replay(in: field)
            }
        }

        private func replay(in field: NSTextField) {
            isReplaying = true
            defer { isReplaying = false }
            while !completionPending {
                if deferredInput.isEmpty {
                    discardDeferredKeys()
                    return
                }
                guard let window = field.window, window.isKeyWindow,
                      let editor = field.currentEditor() as? NSTextView,
                      window.firstResponder === editor,
                      let input = deferredInput.popFirst() else { return }
                if let deferredSelection {
                    // AppKit can select all when editing resumes. Input queued before that still belongs at its original caret.
                    editor.setSelectedRange(PickerQueryReconciler.clampSelection(deferredSelection, to: editor.string))
                    self.deferredSelection = nil
                }
                switch input {
                case .key(let event):
                    // Direct dispatch preserves the mixed queue's order; the field uses this event rather than AppKit's last dequeued event for command routing.
                    replayedKey = event
                    NSApp.sendEvent(event)
                    replayedKey = nil
                case .replacement(let range, let followedSelection, let text):
                    let destination = followedSelection
                        ? editor.selectedRange()
                        : PickerQueryReconciler.clampSelection(range, to: editor.string)
                    editor.insertText(text, replacementRange: destination)
                }
            }
        }

        func discardDeferredKeys() {
            if let keyMonitor { NSEvent.removeMonitor(keyMonitor) }
            if let observedWindow {
                NotificationCenter.default.removeObserver(self, name: NSWindow.didBecomeKeyNotification, object: observedWindow)
            }
            keyMonitor = nil
            observedWindow = nil
            deferredField = nil
            deferredInput = []
            deferredSelection = nil
        }

    }
}

final class PickerNSTextField: NSTextField {
    override class var cellClass: AnyClass? {
        get { PickerQueryCell.self }
        set { super.cellClass = newValue }
    }

    override var mouseDownCanMoveWindow: Bool { false }
}

/// A picker owns its field editor, so even AppKit Edit menu commands go through the completion fence.
private final class PickerQueryCell: NSTextFieldCell {
    private var queryEditor: PickerQueryEditor?

    override func fieldEditor(for controlView: NSView) -> NSTextView? {
        if let queryEditor { return queryEditor }
        let editor = PickerQueryEditor(frame: .zero)
        editor.isFieldEditor = true
        editor.queryField = controlView as? PickerNSTextField
        queryEditor = editor
        return editor
    }
}

private final class PickerQueryEditor: NSTextView {
    weak var queryField: PickerNSTextField?

    override func keyDown(with event: NSEvent) {
        if let field = queryField, let coordinator = field.delegate as? PickerQueryField.Coordinator,
           coordinator.forwardBoundControlKey(event, in: field, editor: self) {
            return
        }
        super.keyDown(with: event)
    }

    override func shouldChangeText(in affectedCharRange: NSRange, replacementString: String?) -> Bool {
        if let replacementString, let coordinator = queryField?.delegate as? PickerQueryField.Coordinator,
           !coordinator.shouldApplyReplacement(replacementString, in: affectedCharRange, editor: self) {
            return false
        }
        return super.shouldChangeText(in: affectedCharRange, replacementString: replacementString)
    }
}
