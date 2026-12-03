#if DEBUG
import AppKit

/// Keeps a driven instance out of the user's way (#4795): it never becomes the active app, never shows in the Dock or the app switcher, and its windows sit past a screen corner, behind every other app's windows.
///
/// Driven instances run while the user types in another app, often several at once, so none of them may take the keyboard or cover the user's work. Activation is closed at the source: the app's activation policy is `.prohibited`, so no call to `NSApp.activate`, no launch, no click and no modal loop can make it the active app. Windows are kept out of sight by place and by level. Every top-level window sits past the bottom-right corner of the screens, as far as AppKit lets a titled window go, which leaves a corner a few dozen points across on the screen; it still draws there, and ScreenCaptureKit still captures it. It also sits below the normal window level, so it stays behind other apps' windows even when AppKit orders it front. Sheets, alerts and popovers are child windows: they move with the editor window and take the same level.
///
/// The driver injects every event into the window itself and reports every position in window points, so nothing a script sees depends on where the window sits.
@MainActor
enum DriverBackground {
    /// Below `.normal`, so a driven window never covers another app's ordinary window, and above the desktop.
    static let level = NSWindow.Level(rawValue: NSWindow.Level.normal.rawValue - 1)
    /// How far past the screen corner a parked window aims, before AppKit pulls it back to keep its title bar reachable.
    nonisolated static let gap: CGFloat = 64

    /// The app that was frontmost when this instance started, before it could have taken anything, so a check can prove it still is.
    private(set) static var frontmostAtLaunch: NSRunningApplication?
    private static var observers: [NSObjectProtocol] = []

    /// Closes activation and starts parking windows. Called from `applicationWillFinishLaunching`, before AppKit handles the launch event or SwiftUI opens the editor window.
    static func begin() {
        frontmostAtLaunch = NSWorkspace.shared.frontmostApplication
        NSApp.setActivationPolicy(.prohibited)
        let center = NotificationCenter.default
        // A window moves or resizes synchronously as AppKit or SwiftUI places it (centring a new window, a driver resize), so parking it again here keeps it out of sight before the move is ever drawn.
        for name in [NSWindow.didMoveNotification, NSWindow.didResizeNotification] {
            observers.append(center.addObserver(forName: name, object: nil, queue: nil) { note in
                guard let window = note.object as? NSWindow else { return }
                MainActor.assumeIsolated { park(window) }
            })
        }
        // A window can open where it should be, without moving, and child windows open without moving their parent, so each pass of the event loop parks any window that has not been parked yet.
        observers.append(center.addObserver(forName: NSApplication.didUpdateNotification, object: nil, queue: nil) { _ in
            MainActor.assumeIsolated { parkAll() }
        })
    }

    /// Parks every window the app shows.
    static func parkAll() {
        for window in NSApp.windows where window.isVisible { park(window) }
    }

    /// Lowers the window below other apps' windows and, for a top-level window, tucks it past the screen corner. A child window (a sheet, an alert, a popover) stays where AppKit puts it relative to its parent, which is already tucked away.
    static func park(_ window: NSWindow) {
        if window.level != level { window.level = level }
        guard window.parent == nil, !window.isSheet else { return }
        let screens = NSScreen.screens
        guard let index = cornerScreen(screens.map(\.frame)) else { return }
        // AppKit keeps part of a titled window on its screen, so the window goes as far past the corner as AppKit allows, and a later move AppKit makes lands on the same spot instead of starting a tug of war.
        let wanted = beyondCorner(size: window.frame.size, of: screens[index].frame)
        let origin = window.constrainFrameRect(wanted, to: screens[index]).origin
        if window.frame.origin != origin { window.setFrameOrigin(origin) }
    }

    /// The screen whose bottom-right corner is furthest out: the right-most one, and of those the lowest, so the window past its corner lands on no other screen in the usual side-by-side arrangements.
    nonisolated static func cornerScreen(_ screens: [CGRect]) -> Int? {
        screens.indices.max { a, b in
            screens[a].maxX != screens[b].maxX ? screens[a].maxX < screens[b].maxX : screens[a].minY > screens[b].minY
        }
    }

    /// A frame of `size` wholly past the bottom-right corner of `screen`, in screen coordinates (bottom-left origin).
    nonisolated static func beyondCorner(size: CGSize, of screen: CGRect) -> CGRect {
        CGRect(origin: CGPoint(x: screen.maxX + gap, y: screen.minY - size.height - gap), size: size)
    }

    /// The facts a check needs to prove the instance stayed out of the way: whether it is active, which app is frontmost now and was at launch, and for each of its windows how much of it is on a screen and whether it is key or in front of a window of the frontmost app.
    static func report() -> [String: Any] {
        let frontmost = NSWorkspace.shared.frontmostApplication
        let listed = CGWindowListCopyWindowInfo([.optionOnScreenOnly], kCGNullWindowID) as? [[String: Any]] ?? []
        let stack = listed.compactMap { info -> (number: Int, pid: Int, layer: Int)? in
            guard let number = (info[kCGWindowNumber as String] as? NSNumber)?.intValue,
                  let pid = (info[kCGWindowOwnerPID as String] as? NSNumber)?.intValue else { return nil }
            return (number, pid, (info[kCGWindowLayer as String] as? NSNumber)?.intValue ?? 0)
        }
        let frontmostWindows = stack.filter { $0.pid == Int(frontmost?.processIdentifier ?? -1) && $0.layer == 0 }.map(\.number)
        let screens = NSScreen.screens.map(\.frame)
        let windows: [[String: Any]] = NSApp.windows.filter(\.isVisible).map { window in
            [
                "number": window.windowNumber,
                "class": NSStringFromClass(type(of: window)),
                "frame": [window.frame.minX, window.frame.minY, window.frame.width, window.frame.height],
                "level": window.level.rawValue,
                "onScreenFraction": onScreenFraction(window.frame, screens: screens),
                "key": window.isKeyWindow,
                "inFrontOfFrontmost": isInFront(window.windowNumber, of: frontmostWindows, frontToBack: stack.map(\.number)),
            ]
        }
        var reply: [String: Any] = [
            "pid": Int(ProcessInfo.processInfo.processIdentifier),
            "active": NSApp.isActive,
            "activationPolicy": NSApp.activationPolicy() == .prohibited ? "prohibited" : "\(NSApp.activationPolicy().rawValue)",
            "windows": windows,
        ]
        if let frontmost { reply["frontmost"] = describe(frontmost) }
        if let frontmostAtLaunch { reply["frontmostAtLaunch"] = describe(frontmostAtLaunch) }
        return reply
    }

    /// How much of `frame` lies on the screens, from 0 (none) to 1 (all of it).
    nonisolated static func onScreenFraction(_ frame: CGRect, screens: [CGRect]) -> Double {
        let area = frame.width * frame.height
        guard area > 0 else { return 0 }
        let shown = screens.reduce(0.0) { total, screen in
            let overlap = screen.intersection(frame)
            return overlap.isNull ? total : total + overlap.width * overlap.height
        }
        return min(Double(shown / area), 1)
    }

    /// Whether `window` comes before any of `others` in the window server's front-to-back list. A window the list leaves out is not on screen, so it is in front of nothing.
    nonisolated static func isInFront(_ window: Int, of others: [Int], frontToBack: [Int]) -> Bool {
        guard let mine = frontToBack.firstIndex(of: window) else { return false }
        return others.contains { other in frontToBack.firstIndex(of: other).map { mine < $0 } ?? false }
    }

    private static func describe(_ app: NSRunningApplication) -> [String: Any] {
        ["pid": Int(app.processIdentifier), "bundleID": app.bundleIdentifier ?? ""]
    }
}
#endif
