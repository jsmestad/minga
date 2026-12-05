import AppKit
import MingaProtocol
import Observation

/// The tasks drawer's stable state. Only CommandDispatcher writes its committed model;
/// the drawer's own resize gesture controls its local presentation height.
@Observable
public final class TasksDrawerState {
    public init(drawer: Wire.TasksDrawer = .hidden) {
        self.drawer = drawer
    }

    public private(set) var drawer: Wire.TasksDrawer
    @ObservationIgnored public let keyboardPresentation = ApprovalKeyboardPresentation()
    @ObservationIgnored public let requestPresentation = ApprovalKeyboardPresentation()
    @ObservationIgnored let viewport = ListDrawerViewport()
    /// A presentation preference, retained while another drawer covers Tasks.
    public private(set) var heightShare: CGFloat = TasksDrawerMetrics.defaultShare

    /// Resize or reset the native drawer without changing its committed model.
    public func resizePresentation(to share: CGFloat) {
        heightShare = min(max(share, TasksDrawerMetrics.minimumShare), TasksDrawerMetrics.maximumShare)
    }

    public var visible: Bool { drawer.visible }

    /// Installs the drawer the BEAM committed.
    public func update(_ drawer: Wire.TasksDrawer) {
        guard drawer != self.drawer else { return }
        self.drawer = drawer
    }

    /// Hides the drawer, for a reconnect before the BEAM's first frame.
    public func hide() {
        keyboardPresentation.reset()
        requestPresentation.reset()
        viewport.reset()
        update(.hidden)
    }
}

/// The same native draw witness is used by Tasks and its approval Act menu.
public final class ApprovalKeyboardPresentation {
    private(set) var keyboardPresentationEpoch: UInt64 = 0
    private var painted: PaintedKeyboard?

    private struct PaintedKeyboard {
        weak var probe: NSView?
        let window: ObjectIdentifier
        let offer: UInt64?
        let ownsKeyboard: Bool
        let firstDrawTime: TimeInterval
    }

    /// Optional because zero is still the origin of a key in an answerless drawer.
    @MainActor public func paintedKeyOffer(in window: NSWindow?, receivedAt: TimeInterval? = nil) -> UInt64? {
        guard let window, let painted, painted.ownsKeyboard,
              painted.window == ObjectIdentifier(window),
              receivedAt.map({ $0 >= painted.firstDrawTime }) ?? true else { return nil }
        return visibleOffer
    }

    @MainActor var visibleOffer: UInt64? {
        guard let painted, let probe = painted.probe, let window = probe.window,
              painted.window == ObjectIdentifier(window), !probe.isHiddenOrHasHiddenAncestor,
              !probe.bounds.isEmpty, probe.visibleRect.contains(probe.bounds) else { return nil }
        return painted.offer
    }

    func keyboardPresentationDidDraw(
        _ offer: UInt64?, in window: NSWindow, probe: NSView, epoch: UInt64, ownsKeyboard: Bool = true
    ) {
        guard epoch == keyboardPresentationEpoch else { return }
        let windowID = ObjectIdentifier(window)
        let firstDrawTime: TimeInterval
        if let painted, painted.window == windowID, painted.probe === probe,
           painted.offer == offer, painted.ownsKeyboard == ownsKeyboard {
            firstDrawTime = painted.firstDrawTime
        } else {
            firstDrawTime = ProcessInfo.processInfo.systemUptime
        }
        painted = PaintedKeyboard(probe: probe, window: windowID, offer: offer,
                                  ownsKeyboard: ownsKeyboard, firstDrawTime: firstDrawTime)
    }

    func keyboardPresentationDidDisappear(probe: NSView) {
        if painted?.probe === probe { painted = nil }
    }

    public func reset() {
        keyboardPresentationEpoch &+= 1
        painted = nil
    }
}
