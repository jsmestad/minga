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

    func makeCoordinator() -> Coordinator {
        Coordinator(sendAction: sendAction, style: style, binds: binds)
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
        field.isEditable = sendAction != nil
        field.placeholderString = placeholder
        context.coordinator.apply(style: style, to: field)

        context.coordinator.reconcile(field: field, generation: generation, acknowledgedSequence: acknowledgedEditSequence, authoritativeText: authoritativeText)
        context.coordinator.reconcileFocusPolicy(focusPolicy, field: field)
    }

    static func dismantleNSView(_ field: PickerNSTextField, coordinator: Coordinator) {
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

        func control(_ control: NSControl, textView: NSTextView, shouldChangeTextIn affectedCharRange: NSRange, replacementString: String?) -> Bool {
            let replacement = replacementString ?? ""
            let candidate = (textView.string as NSString).replacingCharacters(in: affectedCharRange, with: replacement)
            return PickerQueryReconciler.queryFitsWire(candidate)
        }

        func control(_ control: NSControl, textView: NSTextView, doCommandBy commandSelector: Selector) -> Bool {
            guard !textView.hasMarkedText() else { return false }

            let event = NSApp.currentEvent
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
                consumedKeyTimestamp = timestamp
                sendAction?(.keyPress(codepoint: key.codepoint, modifiers: key.modifiers))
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

    }
}

final class PickerNSTextField: NSTextField {
    override var mouseDownCanMoveWindow: Bool { false }
}
