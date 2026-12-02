#if DEBUG
import AppKit

/// Builds the AppKit events a keyboard, mouse or trackpad would deliver to one window (#4656).
///
/// Every event names its window, so `NSWindow.sendEvent` routes it through the same responders, hit tests and scroll handling as real input, without moving the shared pointer or taking keyboard focus.
enum DriverEvents {
    /// Key down and key up for one key, as a US keyboard reports them.
    static func keyEvents(_ key: DriverKey, windowNumber: Int, timestamp: TimeInterval) -> [NSEvent] {
        let stroke = KeyStroke(key)
        return [NSEvent.EventType.keyDown, .keyUp].compactMap { type in
            NSEvent.keyEvent(
                with: type, location: .zero, modifierFlags: stroke.flags, timestamp: timestamp,
                windowNumber: windowNumber, context: nil, characters: stroke.characters,
                charactersIgnoringModifiers: stroke.charactersIgnoringModifiers, isARepeat: false, keyCode: stroke.keyCode
            )
        }
    }

    /// One scroll-wheel event at `location` (window points, bottom-left origin). Quartz holds a trackpad's point delta as a whole number, so a fractional `dy` arrives truncated.
    ///
    /// AppKit has no initializer for a scroll event, so this starts from a mouse event that carries the window and location, retypes its Quartz event, and sets the fields `NSEvent` reads: point deltas and phases for a trackpad, line deltas for a mouse wheel.
    static func wheelEvent(_ wheel: DriverWheel, location: NSPoint, windowNumber: Int, timestamp: TimeInterval) -> NSEvent? {
        guard let carrier = NSEvent.mouseEvent(
            with: .mouseMoved, location: location, modifierFlags: [], timestamp: timestamp,
            windowNumber: windowNumber, context: nil, eventNumber: 0, clickCount: 0, pressure: 0
        ), let event = carrier.cgEvent else { return nil }
        event.type = .scrollWheel
        if wheel.precise {
            event.setIntegerValueField(.scrollWheelEventIsContinuous, value: 1)
            event.setDoubleValueField(.scrollWheelEventPointDeltaAxis1, value: wheel.dy)
            event.setDoubleValueField(.scrollWheelEventPointDeltaAxis2, value: wheel.dx)
            event.setDoubleValueField(.scrollWheelEventFixedPtDeltaAxis1, value: wheel.dy / 10)
            event.setDoubleValueField(.scrollWheelEventFixedPtDeltaAxis2, value: wheel.dx / 10)
        } else {
            event.setIntegerValueField(.scrollWheelEventIsContinuous, value: 0)
            event.setIntegerValueField(.scrollWheelEventDeltaAxis1, value: Int64(wheel.dy.rounded()))
            event.setIntegerValueField(.scrollWheelEventDeltaAxis2, value: Int64(wheel.dx.rounded()))
            event.setDoubleValueField(.scrollWheelEventFixedPtDeltaAxis1, value: wheel.dy)
            event.setDoubleValueField(.scrollWheelEventFixedPtDeltaAxis2, value: wheel.dx)
        }
        event.setIntegerValueField(.scrollWheelEventScrollPhase, value: scrollPhase(wheel.phase))
        event.setIntegerValueField(.scrollWheelEventMomentumPhase, value: momentumPhase(wheel.momentumPhase))
        return NSEvent(cgEvent: event)
    }

    /// Mouse down and up for one click of a multi-click, at `location` (window points, bottom-left origin).
    static func clickEvents(_ click: DriverClick, clickNumber: Int, location: NSPoint, windowNumber: Int,
                            timestamp: TimeInterval) -> (down: NSEvent, up: NSEvent)? {
        let types: (NSEvent.EventType, NSEvent.EventType) = switch click.button {
        case .left: (.leftMouseDown, .leftMouseUp)
        case .right: (.rightMouseDown, .rightMouseUp)
        case .middle: (.otherMouseDown, .otherMouseUp)
        }
        let flags = modifierFlags(click.modifiers)
        guard let down = NSEvent.mouseEvent(
            with: types.0, location: location, modifierFlags: flags, timestamp: timestamp, windowNumber: windowNumber,
            context: nil, eventNumber: clickNumber * 2, clickCount: clickNumber, pressure: 1
        ), let up = NSEvent.mouseEvent(
            with: types.1, location: location, modifierFlags: flags, timestamp: timestamp, windowNumber: windowNumber,
            context: nil, eventNumber: clickNumber * 2 + 1, clickCount: clickNumber, pressure: 0
        ) else { return nil }
        return (down, up)
    }

    /// The pointer's positions through a drag: the press point, then `steps` points evenly spaced along the line, the last on `to`.
    static func dragPath(from: CGPoint, to: CGPoint, steps: Int) -> [CGPoint] {
        let count = max(steps, 1)
        return [from] + (1...count).map { step in
            let t = CGFloat(step) / CGFloat(count)
            return CGPoint(x: from.x + (to.x - from.x) * t, y: from.y + (to.y - from.y) * t)
        }
    }

    /// A press at the first location, a mouse-dragged event at each later one, and a release at the last, for the drag's button and modifiers.
    static func dragEvents(_ drag: DriverDrag, locations: [NSPoint], windowNumber: Int, timestamp: TimeInterval) -> [NSEvent]? {
        guard let first = locations.first, let last = locations.last, locations.count >= 2 else { return nil }
        let types: (down: NSEvent.EventType, dragged: NSEvent.EventType, up: NSEvent.EventType) = switch drag.button {
        case .left: (.leftMouseDown, .leftMouseDragged, .leftMouseUp)
        case .right: (.rightMouseDown, .rightMouseDragged, .rightMouseUp)
        case .middle: (.otherMouseDown, .otherMouseDragged, .otherMouseUp)
        }
        let flags = modifierFlags(drag.modifiers)
        let plan = [(types.down, first, 1.0)] + locations.dropFirst().map { (types.dragged, $0, 1.0) } + [(types.up, last, 0.0)]
        var events: [NSEvent] = []
        for (number, (type, location, pressure)) in plan.enumerated() {
            guard let event = NSEvent.mouseEvent(
                with: type, location: location, modifierFlags: flags, timestamp: timestamp, windowNumber: windowNumber,
                context: nil, eventNumber: number, clickCount: 1, pressure: Float(pressure)
            ) else { return nil }
            events.append(event)
        }
        return events
    }

    /// The trackpad events of one gesture: began, one changed event per row, ended, then an optional momentum tail. Positive `lines` scroll toward the end of the buffer, which a trackpad reports as negative deltas.
    static func gesture(_ gesture: DriverScrollGesture, rowHeight: CGFloat) -> [DriverWheel] {
        let direction: Double = gesture.lines > 0 ? -1 : 1
        switch gesture.device {
        case .mouse:
            return (0..<abs(gesture.lines)).map { _ in DriverWheel(dy: direction, precise: false, at: gesture.at) }
        case .trackpad:
            let steps = rowSteps(abs(gesture.lines) + gesture.momentumLines, rowHeight: Double(rowHeight), down: gesture.lines > 0)
            let fingers = steps.prefix(abs(gesture.lines)), momentum = steps.dropFirst(abs(gesture.lines))
            var events = [DriverWheel(precise: true, phase: .began, at: gesture.at)]
            events += fingers.map { DriverWheel(dy: $0 * direction, precise: true, phase: .changed, at: gesture.at) }
            events.append(DriverWheel(precise: true, phase: .ended, at: gesture.at))
            for (index, step) in momentum.enumerated() {
                events.append(DriverWheel(
                    dy: step * direction, precise: true, momentumPhase: index == 0 ? .began : .changed, at: gesture.at
                ))
            }
            if !momentum.isEmpty {
                events.append(DriverWheel(precise: true, momentumPhase: .ended, at: gesture.at))
            }
            return events
        }
    }

    /// Whole-point steps, one per row, whose running sum crosses one more row boundary on each step.
    ///
    /// A Quartz scroll event carries its point delta as a whole number, so a fractional row height cannot be sent as is: truncating every step would lose a fraction of a row each time. The editor counts a row down once the offset reaches the row's end and a row up as soon as the offset passes the row's start. So after step `k` the sum is at least half a point past `k` rows going down, or at least half a point short of them going up, and less than a point and a half from them: on the side that counts the row exactly once, clear of the boundary by at least half a point, so float rounding in the editor's sum cannot count it twice.
    static func rowSteps(_ count: Int, rowHeight: Double, down: Bool) -> [Double] {
        let sums = [0] + (1...max(count, 1)).map { row in
            down ? (Double(row) * rowHeight + 0.5).rounded(.up) : (Double(row) * rowHeight - 0.5).rounded(.down)
        }
        return (0..<count).map { sums[$0 + 1] - sums[$0] }
    }

    /// `kCGScrollPhase*` values.
    static func scrollPhase(_ phase: DriverPhase) -> Int64 {
        switch phase {
        case .none, .stationary: 0
        case .began: 1
        case .changed: 2
        case .ended: 4
        case .cancelled: 8
        case .mayBegin: 128
        }
    }

    /// `kCGMomentumScrollPhase*` values.
    static func momentumPhase(_ phase: DriverPhase) -> Int64 {
        switch phase {
        case .none, .mayBegin, .stationary: 0
        case .began: 1
        case .changed: 2
        case .ended, .cancelled: 3
        }
    }

    static func modifierFlags(_ modifiers: DriverModifiers) -> NSEvent.ModifierFlags {
        var flags: NSEvent.ModifierFlags = []
        if modifiers.contains(.shift) { flags.insert(.shift) }
        if modifiers.contains(.control) { flags.insert(.control) }
        if modifiers.contains(.option) { flags.insert(.option) }
        if modifiers.contains(.command) { flags.insert(.command) }
        return flags
    }
}

/// The characters, key code and modifier flags a US keyboard reports for one key.
struct KeyStroke: Equatable {
    let characters: String
    let charactersIgnoringModifiers: String
    let keyCode: UInt16
    let flags: NSEvent.ModifierFlags

    init(_ key: DriverKey) {
        var modifiers = key.modifiers
        switch key.base {
        case .named(let named):
            characters = named.character
            charactersIgnoringModifiers = named.character
            keyCode = named.keyCode
        case .character(let character):
            let text = String(character)
            let (code, shifted) = Self.usKey(for: character)
            if shifted { modifiers.insert(.shift) }
            keyCode = code
            charactersIgnoringModifiers = modifiers.contains(.control) ? text.lowercased() : text
            if modifiers.contains(.control), let control = Self.controlCharacter(for: character) {
                characters = control
            } else {
                characters = text
            }
        }
        flags = DriverEvents.modifierFlags(modifiers)
    }

    /// Control plus a letter or one of `@[\]^_` types the matching C0 control character.
    static func controlCharacter(for character: Character) -> String? {
        guard let ascii = character.lowercased().first?.asciiValue else { return nil }
        switch ascii {
        case 0x61...0x7A: return String(UnicodeScalar(ascii - 0x60))
        case 0x40, 0x5B...0x5F: return String(UnicodeScalar(ascii - 0x40))
        default: return nil
        }
    }

    /// The ANSI key code that types `character` on a US keyboard, and whether it needs Shift.
    static func usKey(for character: Character) -> (UInt16, Bool) {
        if let code = unshifted[character] { return (code, false) }
        if let base = shiftedBase[character], let code = unshifted[base] { return (code, true) }
        if character.isUppercase, let lower = character.lowercased().first, let code = unshifted[lower] { return (code, true) }
        // Text a US keyboard cannot type arrives through the input method; the key code only has to be a text key.
        return (unshifted["a"] ?? 0, false)
    }

    private static let unshifted: [Character: UInt16] = [
        "a": 0, "s": 1, "d": 2, "f": 3, "h": 4, "g": 5, "z": 6, "x": 7, "c": 8, "v": 9, "b": 11, "q": 12, "w": 13,
        "e": 14, "r": 15, "y": 16, "t": 17, "1": 18, "2": 19, "3": 20, "4": 21, "6": 22, "5": 23, "=": 24, "9": 25,
        "7": 26, "-": 27, "8": 28, "0": 29, "]": 30, "o": 31, "u": 32, "[": 33, "i": 34, "p": 35, "l": 37, "j": 38,
        "'": 39, "k": 40, ";": 41, "\\": 42, ",": 43, "/": 44, "n": 45, "m": 46, ".": 47, " ": 49, "`": 50,
    ]

    private static let shiftedBase: [Character: Character] = [
        "!": "1", "@": "2", "#": "3", "$": "4", "%": "5", "^": "6", "&": "7", "*": "8", "(": "9", ")": "0",
        "_": "-", "+": "=", "{": "[", "}": "]", "|": "\\", ":": ";", "\"": "'", "<": ",", ">": ".", "?": "/", "~": "`",
    ]
}
#endif
