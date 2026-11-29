import AppKit

/// The key press identity the editor view and native picker field send to the BEAM.
public nonisolated struct KeyPressIdentity: Equatable, Sendable {
    public let codepoint: UInt32
    public let modifiers: UInt8

    /// Creates an identity from the protocol codepoint and modifier bits.
    public init(codepoint: UInt32, modifiers: UInt8) {
        self.codepoint = codepoint
        self.modifiers = modifiers
    }

    /// Encodes the Shift, Control, Option and Command flags used by the input protocol.
    public static func modifierBits(from flags: NSEvent.ModifierFlags) -> UInt8 {
        var mods: UInt8 = 0
        if flags.contains(.shift) { mods |= 0x01 }
        if flags.contains(.control) { mods |= 0x02 }
        if flags.contains(.option) { mods |= 0x04 }
        if flags.contains(.command) { mods |= 0x08 }
        return mods
    }

    /// Maps named AppKit keys to protocol codepoints; text-producing keys have no mapping here.
    // swiftlint:disable:next cyclomatic_complexity
    public static func namedCodepoint(_ keyCode: UInt16) -> UInt32? {
        switch keyCode {
        case 36, 76: return 13     // Return and keypad Enter
        case 48: return 9          // Tab
        case 51: return 127        // Backspace / Delete
        case 53: return 27         // Escape
        case 123: return 57_350    // Left arrow
        case 124: return 57_351    // Right arrow
        case 125: return 57_353    // Down arrow
        case 126: return 57_352    // Up arrow
        case 115: return 57_360    // Home
        case 119: return 57_361    // End
        case 116: return 57_362    // Page Up
        case 121: return 57_363    // Page Down
        case 117: return 57_376    // Forward Delete
        case 122: return 57_364    // F1
        case 120: return 57_365    // F2
        case 99: return 57_366     // F3
        case 118: return 57_367    // F4
        case 96: return 57_368     // F5
        case 97: return 57_369     // F6
        case 98: return 57_370     // F7
        case 100: return 57_371    // F8
        case 101: return 57_372    // F9
        case 109: return 57_373    // F10
        case 103: return 57_374    // F11
        case 111: return 57_375    // F12
        default: return nil
        }
    }

    /// Plain text and system shortcuts stay with Cocoa. Named keys and Control chords can be offered by the BEAM.
    public static func command(from event: NSEvent) -> KeyPressIdentity? {
        guard event.type == .keyDown, !event.modifierFlags.contains(.command) else { return nil }
        let modifiers = modifierBits(from: event.modifierFlags)
        if let codepoint = namedCodepoint(event.keyCode) {
            return KeyPressIdentity(codepoint: codepoint, modifiers: modifiers)
        }
        guard event.modifierFlags.contains(.control), let text = controlCharacters(from: event),
              text.unicodeScalars.count == 1, let scalar = text.unicodeScalars.first else { return nil }
        return KeyPressIdentity(codepoint: scalar.value, modifiers: modifiers)
    }

    /// Returns the underlying Control characters. Shift is a modifier bit, not a shifted codepoint.
    public static func controlCharacters(from event: NSEvent) -> String? {
        guard let text = event.charactersIgnoringModifiers else { return nil }
        if event.modifierFlags.contains(.capsLock) || event.modifierFlags.contains(.shift) {
            return (event.characters(byApplyingModifiers: []) ?? text).lowercased()
        }
        return text
    }
}
