import SwiftUI

/// Frontend-owned chrome gaps. Editor cells and scroll tracks keep their own metrics.
public enum Spacing {
    /// 1pt: optical separation for compact badges and rules.
    public static let pixel: CGFloat = 1
    /// 2pt: badge internals and tight vertical rhythm.
    public static let hairline: CGFloat = 2
    /// 4pt: tight inline groups.
    public static let xs: CGFloat = 4
    /// 6pt: compact row gaps and vertical control padding.
    public static let sm: CGFloat = 6
    /// 8pt: default control gaps and insets.
    public static let md: CGFloat = 8
    /// 12pt: comfortable rows and panel insets.
    public static let lg: CGFloat = 12
    /// 16pt: separation between groups.
    public static let xl: CGFloat = 16
    /// 20pt: section padding.
    public static let xxl: CGFloat = 20
    /// 24pt: spacious empty-state and dialog insets.
    public static let panel: CGFloat = 24
    /// 32pt: major section breaks.
    public static let section: CGFloat = 32
}

/// Title bar insets shared by the shell layout and the wordmark.
enum TitleBarMetrics {
    /// 12pt: space around the trailing and bottom edges of the native window controls.
    static let trafficLightGap: CGFloat = Spacing.lg
    /// 12pt: the wordmark's leading inset in full screen, where the traffic lights were.
    static let fullScreenLeadingInset: CGFloat = Spacing.lg
    /// 30pt: the title bar height when the native controls are absent in full screen.
    static let fullScreenHeight: CGFloat = 30
    /// 40pt: room for the 15pt `minga` wordmark, so the centred title never runs under it.
    static let wordmarkWidth: CGFloat = 40
}

/// Chrome text sizes and shared styles, independent of theme and editor state.
public enum Typography {
    /// Named point sizes, including display-only symbols that must not shrink to body text.
    public enum Step: CGFloat, Sendable {
        case tiny = 7
        case symbol = 8
        case micro = 9
        case caption = 10
        case small = 11
        case body = 12
        case emphasis = 13
        case title = 14
        case toolbar = 15
        case heading = 16
        case illustration = 20
        case completion = 22
        case action = 24
    }

    /// Builds a chrome font with explicit size, weight, and design.
    public static func font(_ size: Step, weight: Font.Weight = .regular, design: Font.Design = .default) -> Font {
        .system(size: size.rawValue, weight: weight, design: design)
    }

    /// Key columns and candidate rows share this compact monospaced style.
    public static let monospacedSmall = font(.small, weight: .medium, design: .monospaced)

    /// Keeps runtime editor-relative text sizing explicit without assigning it a chrome step.
    public static func relative(to pointSize: CGFloat, scale: CGFloat = 1, weight: Font.Weight = .regular, design: Font.Design = .default) -> Font {
        .system(size: pointSize * scale, weight: weight, design: design)
    }
}

/// Chrome corner treatments, unrelated to scroll-thumb geometry.
public enum Radius {
    /// 1pt: a narrow active-row accent, not a rounded card.
    public static let accent: CGFloat = 1
    /// 4pt: compact rows, badges, and fields.
    public static let sm: CGFloat = 4
    /// 6pt: small panels and controls.
    public static let md: CGFloat = 6
    /// 8pt: overlays and cards.
    public static let lg: CGFloat = 8
    /// 12pt: large cards and prompt capsules.
    public static let xl: CGFloat = 12
}

/// Empty state: every empty list and every notice with actions (docs/design/anatomy.md, "Empty state").
public enum EmptyStateMetrics {
    /// Inset from the panel edge, and the leading edge the title, why line and action keys share.
    public static let inset = Spacing.panel
    /// The trailing inset of the title, why line and action labels: a list row's trailing inset (`lg`), as in the TUI, so a sidebar's short line has the panel's width to fit in instead of wrapping early.
    public static let trailingInset = Spacing.lg
    public static let glyphToTitle = Spacing.sm
    public static let titleToWhy = Spacing.xs
    public static let whyToActions = Spacing.xxl
    /// Row pitch of an action: every clickable row is at least 24pt tall.
    public static let actionPitch: CGFloat = 24
    /// The key column is as wide as the widest key plus this gap.
    public static let keyColumnGap = Spacing.lg
}
