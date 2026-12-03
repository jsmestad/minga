/// The small italic `minga` wordmark after the traffic lights (docs/design/surfaces.md, "Title bar").

import AppKit
import CoreText
import SwiftUI

public struct TitleBarWordmark: View {
    public init() {}

    @Environment(\.themeColors) private var theme

    public var body: some View {
        Text(verbatim: "minga")
            .font(WordmarkFont.font)
            .foregroundStyle(theme.roleColor(.textMuted))
            .lineLimit(1)
            .fixedSize()
            .accessibilityHidden(true)
            .anatomyPart("titleBar.wordmark", text: "minga")
    }
}

/// Instrument Serif italic, bundled under the SIL Open Font License in `Resources/Fonts`.
public enum WordmarkFont {
    /// The PostScript name inside `InstrumentSerif-Italic.ttf`.
    public static let postScriptName = "InstrumentSerif-Italic"
    private static let resourceName = "InstrumentSerif-Italic"
    /// The boards set the wordmark at 15px.
    public static let size: CGFloat = Typography.Step.toolbar.rawValue

    /// Whether the bundled face resolved, so the wordmark is not drawn in the system fallback.
    public static var isAvailable: Bool {
        NSFont(name: postScriptName, size: size) != nil
    }

    /// The bundled face, or the system serif italic when it did not load; `Font.custom` alone would fall back to the sans-serif system font.
    public static var font: Font { font(available: isAvailable) }

    static func font(available: Bool) -> Font {
        available ? Font.custom(postScriptName, fixedSize: size) : Font.system(size: size, design: .serif).italic()
    }

    /// Registers the bundled face for this process. Called at launch, before the first window draws.
    /// Returns nil when the face is available afterwards, otherwise why it is not, for the caller to log.
    public static func registerBundledFont(in bundle: Bundle = .main) -> String? {
        guard let url = bundle.url(forResource: resourceName, withExtension: "ttf", subdirectory: "Fonts") else {
            return "\(resourceName).ttf is not in the app bundle"
        }
        var error: Unmanaged<CFError>?
        let registered = CTFontManagerRegisterFontsForURL(url as CFURL, .process, &error)
        let detail = error.map { CFErrorCopyDescription($0.takeRetainedValue()) as String }
        if isAvailable { return nil }
        return detail ?? (registered ? "\(postScriptName) could not be resolved" : "unknown registration error")
    }
}
