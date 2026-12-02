import AppKit
import Combine
import MingaProtocol
@_spi(FocusPolicy) import MingaUI
import os

private let focusLogger = Logger(subsystem: PortLogger.subsystem, category: "Focus")

/// Owns AppKit focus reclamation and overlay key-routing lifetime for one editor view.
@MainActor
final class EditorFocusPolicy: EditorFocusControlling {
    private static let maximumLoggedFirstResponderEvents = 32

    private weak var editorView: NSView?
    private weak var attachedWindow: NSWindow?
#if DEBUG
    /// Cleared for an instance the debug control socket drives (#4656): it never activates itself or takes the key window, so the user keeps the keyboard.
    var activatesApplication = true
#endif
    private let focusDiagnosticLog = EditorFocusDiagnosticLog()
    private var firstResponderTask: Task<Void, Never>?
    private var windowUpdateTask: Task<Void, Never>?
    private var applicationActivationTask: Task<Void, Never>?
    private var deferredReclaimTask: Task<Void, Never>?
    private var agentKeyMonitor: Any?
    private var nativeModalDepth = 0
    private var presentationFocusRequested = false
    private var firstResponderEventCount = 0
    let focusOwnerState: FocusOwnerState
    private(set) var decodedOwner: Wire.FocusOwner?
    private(set) var localTextEditing: LocalTextEditing?
    private(set) var pendingOwnerApply = false
    private weak var pickerQuery: NSResponder?
    private weak var searchQuery: NSResponder?
    private weak var inlineEdit: NSResponder?
    private var applyingOwner = false

    private(set) var agentOverlayVisible = false
    /// Counts deferred reclaims ever scheduled, so a waiter can tell whether new reclaim work arrived while it was settling.
    private(set) var deferredReclaimsScheduled = 0

    convenience init(editorView: EditorNSView) {
        self.init(editorView: editorView, focusOwnerState: editorView.dispatcher.guiState.focusOwnerState)
    }

    /// Accepts a real NSView so offscreen-window tests exercise the AppKit responder chain.
    init(editorView: NSView, focusOwnerState: FocusOwnerState) {
        self.editorView = editorView
        self.focusOwnerState = focusOwnerState
    }

    /// Records the authoritative owner only after its frame commits.
    func focusOwnerDidChange(_ owner: Wire.FocusOwner) {
        let gainedActMenu = owner.ownsActMenu && decodedOwner?.ownsActMenu != true
        decodedOwner = owner
        focusOwnerState.publish(owner: owner)
        if gainedActMenu { (editorView as? EditorNSView)?.actMenuTookKeyboardFocus() }
        applyDecodedOwner()
    }

    /// Registers a field even when SwiftUI has not attached it to its window yet.
    func register(_ responder: NSResponder, as kind: Wire.FocusOwner.Responder) {
        switch kind {
        case .editorView: return
        case .pickerQuery: pickerQuery = responder
        case .searchQuery: searchQuery = responder
        case .inlineEdit: inlineEdit = responder
        }
        applyDecodedOwner()
        scheduleDeferredReclaim()
    }

    /// Removes only this instance; dismantling an old hierarchy cannot unregister its replacement.
    func unregister(_ responder: NSResponder, as kind: Wire.FocusOwner.Responder) {
        guard self.responder(for: kind) === responder else { return }
        unregister(kind: kind)
    }

    func unregister(kind: Wire.FocusOwner.Responder) {
        switch kind {
        case .editorView: return
        case .pickerQuery: pickerQuery = nil
        case .searchQuery: searchQuery = nil
        case .inlineEdit: inlineEdit = nil
        }
        applyDecodedOwner()
    }

    /// Grants immediate frontend-local focus, without a BEAM round trip.
    func beginLocalTextEditing(_ editing: LocalTextEditing) {
        guard nativeModalDepth == 0 else { return }
        localTextEditing = editing
        focusOwnerState.publish(localTextEditing: editing)
    }

    /// Releases only the matching lease, then retries the latest decoded owner.
    func endLocalTextEditing(_ editing: LocalTextEditing) {
        guard localTextEditing == editing else { return }
        localTextEditing = nil
        focusOwnerState.publish(localTextEditing: nil)
        applyDecodedOwner()
        scheduleDeferredReclaim()
    }

    /// Retries after the native field editor has finished its end-editing notification.
    func nativeTextEditingDidEnd() {
        scheduleDeferredReclaim()
    }

    /// Selection is native, but hover navigation and dismissal still go to the editor's committed route.
    func routeHoverSelectionKey(_ event: NSEvent, from document: NSView) -> Bool {
        guard nativeModalDepth == 0, localTextEditing == nil,
              decodedOwner?.retainsNativeHoverSelection == true,
              let window = attachedWindow, window.firstResponder === document,
              document.window === window, event.windowNumber == window.windowNumber,
              let editor = editorView as? EditorNSView, editor.window === window else { return false }

        switch event.type {
        case .keyDown:
            guard !shouldYieldShortcut(event) else { return false }
            editor.keyDown(with: event)
        case .keyUp:
            editor.keyUp(with: event)
        case .flagsChanged:
            editor.flagsChanged(with: event)
        default:
            return false
        }
        return true
    }

    deinit {
        firstResponderTask?.cancel()
        firstResponderTask = nil
        windowUpdateTask?.cancel()
        applicationActivationTask?.cancel()
        deferredReclaimTask?.cancel()
    }

    /// Attaches the policy to the editor's current window and installs its focus hooks.
    func attach(to window: NSWindow) {
        guard attachedWindow !== window else {
            reconcileAgentKeyMonitor()
            applyDecodedOwner()
            return
        }

        detach()
        attachedWindow = window
        applyDecodedOwner()
        firstResponderTask = Task { @MainActor [weak self, weak window] in
            guard let window else { return }
            for await _ in window.publisher(for: \.firstResponder, options: [.new]).values {
                guard let self else { return }
                self.recordFirstResponderEvent()
                self.windowFirstResponderDidChange()
            }
        }
        windowUpdateTask = Task { @MainActor [weak self, weak window] in
            guard let window else { return }
            for await _ in NotificationCenter.default.notifications(named: NSWindow.didUpdateNotification, object: window) {
                guard let self else { return }
                self.applyDecodedOwner()
            }
        }
        applicationActivationTask = Task { @MainActor [weak self] in
            for await _ in NotificationCenter.default.notifications(
                named: NSApplication.didBecomeActiveNotification,
                object: NSApp
            ) {
                guard let self else { return }
                self.applicationDidBecomeActive()
            }
        }
        reconcileAgentKeyMonitor()
        scheduleDeferredReclaim()
    }

    /// Detaches all focus hooks and invalidates work queued for the old window.
    func detach() {
        attachedWindow?.initialFirstResponder = nil
        firstResponderTask?.cancel()
        firstResponderTask = nil
        windowUpdateTask?.cancel()
        windowUpdateTask = nil
        applicationActivationTask?.cancel()
        applicationActivationTask = nil
        deferredReclaimTask?.cancel()
        deferredReclaimTask = nil
        removeAgentKeyMonitor()
        attachedWindow = nil
        presentationFocusRequested = false
    }

    /// Rechecks editor focus after SwiftUI updates its hosted AppKit hierarchy.
    func swiftUIUpdateDidOccur() {
        scheduleDeferredReclaim()
    }

    /// Records native state when the first render frame reaches the application.
    func firstFrameDidRender() {
        recordFocusDiagnostic(point: "first-frame")
        applyDecodedOwner()
    }

    /// Reclaims the decoded owner after the attached window becomes key.
    func windowDidBecomeKey() {
        recordFocusDiagnostic(point: "window-did-become-key")
        applyDecodedOwner()
        reconcileRequestedPresentationFocus()
        scheduleDeferredReclaim()
    }

    /// Reapplies the decoded owner when a pointer interaction returns to the editor.
    func pointerReturnedToEditor() {
        applyDecodedOwner()
    }

    /// Reclaims the decoded owner after AppKit completes a file-drop interaction.
    func fileDropDidComplete() {
        scheduleDeferredReclaim()
    }

    /// Suspends owner application while an AppKit sheet or modal panel owns focus.
    func beginNativeModal() {
        nativeModalDepth += 1
        deferredReclaimTask?.cancel()
        deferredReclaimTask = nil
    }

    /// Ends one native modal scope and restores the named responder when the last scope closes.
    func endNativeModalAndRestore() {
        nativeModalDepth = max(0, nativeModalDepth - 1)
        guard nativeModalDepth == 0 else { return }
        restoreAfterNativeModal()
    }

    /// Brings the window forward and restores the decoded owner after a native modal closes.
    func restoreAfterNativeModal() {
        guard let window = attachedWindow else { return }
        // Prepare an offscreen window's committed initial responder before AppKit orders it and chooses a field of its own.
        // Otherwise that incidental field editor looks like native editing and correctly blocks the subsequent owner application.
        // Visible non-key windows still defer here until ordering delivers the real key-window event.
        applyDecodedOwner()
        window.makeKeyAndOrderFront(nil)
        applyDecodedOwner()
    }

    /// Updates overlay key routing and reapplies the decoded owner.
    func agentOverlayVisibilityDidChange(_ visible: Bool) {
        guard agentOverlayVisible != visible else { return }
        agentOverlayVisible = visible
        reconcileAgentKeyMonitor()
        applyDecodedOwner()
        if !visible {
            scheduleDeferredReclaim()
        }
    }

    /// Returns true while AppKit's native field editor owns text input or IME composition.
    func nativeTextEditingIsActive() -> Bool {
        guard let window = attachedWindow else { return false }
        return window.firstResponder is NSText
    }

    /// Activates the window without overriding the owner named by the BEAM.
    func requestAccessibilityFocus() -> Bool {
        guard let window = attachedWindow else { return false }
        activateAndOrderFront(window)
        applyDecodedOwner()
        return NSApp.isActive && window.isKeyWindow && decodedResponderHasFocus()
    }

    /// Activates the app and returns whether the requested editor focus postcondition now holds.
    func requestPresentationFocus() -> Bool {
        recordFocusDiagnostic(point: "presentation-focus-request")
        guard nativeModalDepth == 0 else {
            recordFocusDiagnostic(point: "presentation-focus-result", requestResult: false)
            return false
        }
        guard let window = attachedWindow,
              editorView?.window === window
        else {
            recordFocusDiagnostic(point: "presentation-focus-result", requestResult: false)
            return false
        }
        presentationFocusRequested = true
        activateAndOrderFront(window)
        applyDecodedOwner()
        reconcileRequestedPresentationFocus()
        let result = presentationFocusReady()
        recordFocusDiagnostic(point: "presentation-focus-result", requestResult: result)
        return result
    }

    private func activateAndOrderFront(_ window: NSWindow) {
#if DEBUG
        guard activatesApplication else { return }
#endif
        NSApp.activate(ignoringOtherApps: true)
        window.makeKeyAndOrderFront(nil)
    }

    /// Verifies the named responder postcondition required by a native open receipt.
    func presentationFocusReady() -> Bool {
        guard nativeModalDepth == 0, localTextEditing == nil,
              let window = attachedWindow,
              window.isVisible, !window.isMiniaturized,
              NSApp.isActive, window.isKeyWindow
        else { return false }
        applyDecodedOwner()
        return decodedResponderHasFocus()
    }

    /// Routes one overlay event through the editor's existing responder methods when policy permits.
    func routeAgentOverlayEvent(_ event: NSEvent) -> NSEvent? {
        guard nativeModalDepth == 0,
              agentOverlayVisible,
              let window = attachedWindow,
              let editorView = editorView as? EditorNSView,
              editorView.window === window
        else {
            return event
        }
        if event.windowNumber != window.windowNumber {
            return event
        }
        if event.type == .keyDown, shouldYieldShortcut(event) {
            return event
        }
        if nativeTextEditingIsActive() {
            return event
        }

        switch event.type {
        case .keyDown:
            editorView.keyDown(with: event)
        case .keyUp:
            editorView.keyUp(with: event)
        case .flagsChanged:
            editorView.flagsChanged(with: event)
        default:
            return event
        }
        return nil
    }

    /// Text shortcuts belong to the menu's key route while it owns the editor
    /// responder. Keep yielding actual application and window commands to AppKit.
    func shouldYieldShortcut(_ event: NSEvent) -> Bool {
        if decodedOwner?.ownsActMenu == true {
            let modifiers = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
            if modifiers == .command {
                switch event.charactersIgnoringModifiers {
                case "a", "c", "v", "x", "z": return false
                default: break
                }
            } else if modifiers == [.command, .shift] {
                switch event.charactersIgnoringModifiers {
                case "z", "Z": return false
                default: break
                }
            }
        }
        return Self.shouldYieldSystemCommandShortcut(event)
    }

    /// Returns true for shortcuts that AppKit or the menu bar must handle.
    static func shouldYieldSystemCommandShortcut(_ event: NSEvent) -> Bool {
        let modifiers = event.modifierFlags.intersection(.deviceIndependentFlagsMask)

        if modifiers == .command {
            switch event.charactersIgnoringModifiers {
            // "[" and "]" are the Go menu's Back and Forward, the macOS aliases of ⌃O and ⌃I.
            case "q", "h", "m", "n", "o", "s", "w", "z", "x", "c", "v", "a", "f", "b", ",", "=", "+", "-", "0", "[", "]":
                return true
            default:
                return false
            }
        }

        if modifiers == [.command, .shift] {
            switch event.charactersIgnoringModifiers {
            case "s", "S", "z", "Z", "=", "+":
                return true
            default:
                return false
            }
        }

        if modifiers == [.command, .control] {
            return event.charactersIgnoringModifiers == "f"
        }

        return false
    }

    /// Suspends until every queued deferred reclaim has run or been cancelled.
    /// A reclaim scheduled while waiting is awaited too, so callers observe the retry causally rather than by counting scheduler turns.
    func deferredReclaimSettled() async {
        while let task = deferredReclaimTask {
            await task.value
            if deferredReclaimTask == task { return }
        }
    }

    private func scheduleDeferredReclaim() {
        guard nativeModalDepth == 0 else { return }
        deferredReclaimTask?.cancel()
        deferredReclaimsScheduled += 1
        deferredReclaimTask = Task { @MainActor [weak self] in
            await Task.yield()
            guard !Task.isCancelled, let self else { return }
            self.applyDecodedOwner()
        }
    }

    private func applicationDidBecomeActive() {
        recordFocusDiagnostic(point: "application-did-become-active")
        reconcileRequestedPresentationFocus()
        applyDecodedOwner()
    }

    private func recordFirstResponderEvent() {
        if firstResponderEventCount < Self.maximumLoggedFirstResponderEvents + 1 {
            firstResponderEventCount += 1
        }
        guard firstResponderEventCount <= Self.maximumLoggedFirstResponderEvents else { return }
        recordFocusDiagnostic(point: "first-responder-publisher-event")
    }

    private func recordFocusDiagnostic(point: String, requestResult: Bool? = nil) {
        focusDiagnosticLog.record(
            point: point,
            applicationIsActive: NSApp.isActive,
            window: attachedWindow,
            editorView: editorView,
            nativeModalDepth: nativeModalDepth,
            presentationFocusRequested: presentationFocusRequested,
            firstResponderEventCount: firstResponderEventCount,
            committedOwner: decodedOwner,
            resolvedKind: attachedWindow.flatMap { resolvedKind(in: $0) },
            requestResult: requestResult
        )
    }

    private func windowFirstResponderDidChange() {
        if !applyingOwner { applyDecodedOwner() }
        guard presentationFocusRequested, presentationFocusReady(),
              let editorView = editorView as? EditorNSView else { return }
        presentationFocusRequested = false
        editorView.nativeApplicationFocusDidSettle()
    }

    private func reconcileRequestedPresentationFocus() {
        guard presentationFocusRequested,
              presentationFocusReady(),
              let editorView = editorView as? EditorNSView
        else { return }
        presentationFocusRequested = false
        editorView.nativeApplicationFocusDidSettle()
    }

    private func responder(for kind: Wire.FocusOwner.Responder) -> NSResponder? {
        switch kind {
        case .editorView: return editorView
        case .pickerQuery: return pickerQuery
        case .searchQuery: return searchQuery
        case .inlineEdit: return inlineEdit
        }
    }

    private func responderForDecodedOwner() -> NSResponder? {
        guard let kind = decodedOwner?.responderKind else { return nil }
        return responder(for: kind)
    }

    private func hasFocus(_ responder: NSResponder, in window: NSWindow) -> Bool {
        if window.firstResponder === responder { return true }
        guard let field = responder as? NSTextField, let editor = field.currentEditor() else { return false }
        return window.firstResponder === editor
    }

    private func decodedResponderHasFocus() -> Bool {
        guard let window = attachedWindow, let responder = responderForDecodedOwner() else { return false }
        return hasFocus(responder, in: window)
    }

    /// The only native first-responder writer. Missing fields and text/modal leases
    /// retain the latest owner until registration or a lifecycle retry can apply it.
    private func applyDecodedOwner() {
        guard !applyingOwner, decodedOwner != nil else { return }
        pendingOwnerApply = true
        guard let window = attachedWindow else { return }
        guard let kind = resolvedKind(in: window),
              let responder = responder(for: kind),
              let view = responder as? NSView, view.window === window else { return }
        if hasFocus(responder, in: window) {
            pendingOwnerApply = false
            (responder as? any EditorFocusReceiving)?.editorFocusDidApply()
            return
        }
        applyingOwner = true
        window.initialFirstResponder = view
        let applied = window.makeFirstResponder(responder)
        if applied { (responder as? any EditorFocusReceiving)?.editorFocusDidApply() }
        applyingOwner = false
        pendingOwnerApply = !applied
    }

    private func resolvedKind(in window: NSWindow) -> Wire.FocusOwner.Responder? {
        let alreadyFocused = responderForDecodedOwner().map { hasFocus($0, in: window) } ?? false
        // A mounted picker or Find field can hand focus to the Act menu.
        // Do not interrupt marked text or an unrelated native text lease.
        let overlayFieldHandsOff = decodedOwner?.ownsActMenu == true
            && (pickerQuery.map { hasFocus($0, in: window) } == true
                || searchQuery.map { hasFocus($0, in: window) } == true)
            && (window.firstResponder as? NSTextView)?.hasMarkedText() != true
        let hoverHandsOff = decodedOwner?.retainsNativeHoverSelection == false
            && HoverPopupOverlay.isNativeDocumentResponder(window.firstResponder)
        return FocusResolution.resolve(
            committed: decodedOwner,
            lifecycle: FocusLifecycleState(
                nativeModalDepth: nativeModalDepth,
                // Offscreen hierarchies may prepare their initial responder;
                // visible non-key windows never steal native input.
                windowIsKey: window.isKeyWindow || !window.isVisible,
                nativeTextEditingActive: localTextEditing != nil
                    || (editorView as? EditorNSView)?.hasMarkedText() == true
                    || (nativeTextEditingIsActive() && !alreadyFocused && !overlayFieldHandsOff && !hoverHandsOff)
            )
        )
    }

    private func reconcileAgentKeyMonitor() {
        guard agentOverlayVisible, attachedWindow != nil else {
            removeAgentKeyMonitor()
            return
        }
        guard agentKeyMonitor == nil else { return }

        agentKeyMonitor = NSEvent.addLocalMonitorForEvents(matching: [.keyDown, .keyUp, .flagsChanged]) { [weak self] event in
            guard let self else { return event }
            return self.routeAgentOverlayEvent(event)
        }
    }

    private func removeAgentKeyMonitor() {
        guard let agentKeyMonitor else { return }
        NSEvent.removeMonitor(agentKeyMonitor)
        self.agentKeyMonitor = nil
    }
}

@MainActor
private final class EditorFocusDiagnosticLog {
    private static let environmentKey = "MINGA_AX_FOCUS_LOG"
    private static let maximumRecords = 64

    private let outputURL: URL?
    private var records: [Record] = []

    init(environment: [String: String] = ProcessInfo.processInfo.environment) {
        guard environment["MINGA_AX_ISOLATED_RUN"] == "1",
              let path = environment[Self.environmentKey],
              path.hasPrefix("/")
        else {
            outputURL = nil
            return
        }
        outputURL = URL(fileURLWithPath: path)
    }

    func record(
        point: String,
        applicationIsActive: Bool,
        window: NSWindow?,
        editorView: NSView?,
        nativeModalDepth: Int,
        presentationFocusRequested: Bool,
        firstResponderEventCount: Int,
        committedOwner: Wire.FocusOwner?,
        resolvedKind: Wire.FocusOwner.Responder?,
        requestResult: Bool?
    ) {
        guard let outputURL, records.count < Self.maximumRecords else { return }
        let responder = window?.firstResponder
        records.append(
            Record(
                sequence: records.count + 1,
                point: point,
                applicationIsActive: applicationIsActive,
                windowAttached: window != nil,
                windowMatchesEditor: editorView?.window === window,
                windowIsVisible: window?.isVisible,
                windowIsMiniaturized: window?.isMiniaturized,
                windowIsKey: window?.isKeyWindow,
                responderType: responder.map { String(reflecting: type(of: $0)) },
                responderIdentity: responder.map { String(describing: ObjectIdentifier($0)) },
                editorIdentity: editorView.map { String(describing: ObjectIdentifier($0)) },
                responderIsEditor: responder === editorView,
                responderIsNativeText: responder is NSText,
                nativeModalDepth: nativeModalDepth,
                presentationFocusRequested: presentationFocusRequested,
                firstResponderEventCount: firstResponderEventCount,
                committedOwner: committedOwner.map {
                    "\($0.responder):\($0.surface):\($0.windowID):\($0.generation)"
                },
                resolvedKind: resolvedKind.map { String(describing: $0) },
                requestResult: requestResult
            )
        )
        do {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            try encoder.encode(records).write(to: outputURL, options: .atomic)
        } catch {
            PortLogger.report(.error, "Accessibility focus diagnostic write failed", to: focusLogger, privateDetail: error.localizedDescription)
        }
    }

    private struct Record: Encodable {
        let sequence: Int
        let point: String
        let applicationIsActive: Bool
        let windowAttached: Bool
        let windowMatchesEditor: Bool
        let windowIsVisible: Bool?
        let windowIsMiniaturized: Bool?
        let windowIsKey: Bool?
        let responderType: String?
        let responderIdentity: String?
        let editorIdentity: String?
        let responderIsEditor: Bool
        let responderIsNativeText: Bool
        let nativeModalDepth: Int
        let presentationFocusRequested: Bool
        let firstResponderEventCount: Int
        let committedOwner: String?
        let resolvedKind: String?
        let requestResult: Bool?
    }
}
