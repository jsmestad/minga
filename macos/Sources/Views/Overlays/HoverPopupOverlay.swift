/// Native SwiftUI hover popup overlay for LSP hover tooltips.
///
/// Renders markdown-styled content with code blocks, headers, bold/italic text,
/// and blockquotes. `EditorOverlayHost` owns anchor placement, viewport
/// clipping, and z-order.
/// Pointer users can select and scroll text. Editor focus also moves VoiceOver to the card.

import SwiftUI
import MingaProtocol

private struct HoverPointerSurface: NSViewRepresentable {
    let state: HoverPopupState

    func makeNSView(context: Context) -> NSView {
        let view = RegionView()
        state.registerPointerSurface(view)
        return view
    }

    func updateNSView(_ view: NSView, context: Context) {
        state.registerPointerSurface(view)
    }

    private final class RegionView: NSView {
        override func hitTest(_ point: NSPoint) -> NSView? { nil }
    }
}

public struct HoverPopupOverlay: View {
    public enum Action: Equatable, Sendable {
        case activate(offer: UInt64, action: UInt16)
        case focus(offer: UInt64)
    }

    public init(state: HoverPopupState, maxWidth: CGFloat = 500, sendAction: ViewActionHandler<Action>?) {
        self.state = state
        self.sendAction = sendAction
        self.maxWidth = min(maxWidth, 500)
    }

    /// Identifies the exact read-only selection responder without changing the behavior of native editors.
    @_spi(FocusPolicy) public static func isNativeDocumentResponder(_ responder: NSResponder?) -> Bool {
        responder is HoverDocumentTextView
    }

    public let state: HoverPopupState
    @Environment(\.themeColors) private var theme

    @AccessibilityFocusState(for: .voiceOver) private var accessibilityFocused: Bool
    public let sendAction: ViewActionHandler<Action>?

    private let maxWidth: CGFloat

    private func showsScrollIndicators(_ content: HoverPopupContent) -> Bool {
        content.focused || content.scrollOffset > 0 || content.lines.count > 12
    }

    public var body: some View {
        if let content = state.content, !content.lines.isEmpty {
            VStack(alignment: .leading, spacing: 0) {
                ViewThatFits(in: .vertical) {
                    let document = popupContent(content)
                    document.fixedSize(horizontal: false, vertical: true)
                    ScrollView(.vertical, showsIndicators: showsScrollIndicators(content)) {
                        popupContent(content, scrollState: state)
                    }
                    .mask {
                        // The document's bottom inset keeps its last line fully visible at the end of the scroll.
                        VStack(spacing: 0) {
                            Rectangle()
                            LinearGradient(colors: [theme.popupBg, .clear], startPoint: .top, endPoint: .bottom)
                                .frame(height: Spacing.md)
                        }
                    }
                }
                .anatomyPart("hover.document", text: "Hover documentation")
                if let offer = content.offer, offer.showsActions || offer.canFocusDocument || !offer.openLabel.isEmpty {
                    Divider()
                        .overlay(theme.popupBorder)
                        .padding(.horizontal, Spacing.lg)
                    footer(offer)
                }
            }
                .frame(maxWidth: maxWidth, alignment: .leading)
                .background(
                    RoundedRectangle(cornerRadius: Radius.lg)
                        .fill(theme.popupBg)
                )
                .overlay(
                    RoundedRectangle(cornerRadius: Radius.lg)
                        .strokeBorder(
                            content.focused
                                ? theme.accent.opacity(0.8)
                                : theme.popupBorder,
                            lineWidth: content.focused ? 2 : 1
                        )
                )
                .background {
                    HoverPointerSurface(state: state)
                        .accessibilityHidden(true)
                        .allowsHitTesting(false)
                }
                .anatomyPart("hover.panel")
                .accessibilityElement(children: .contain)
                .accessibilityLabel("Hover details")
                .accessibilityIdentifier("editor-hover-details")
                .accessibilityFocused($accessibilityFocused)
                .onChange(of: content.focused, initial: true) { _, focused in
                    accessibilityFocused = focused
                }
                // Keep native selection, scrolling, and links inside the popup.
                .allowsHitTesting(true)
        }
    }

    private func popupContent(_ content: HoverPopupContent, scrollState: HoverPopupState? = nil) -> some View {
        HoverSelectableDocument(content: content, theme: theme, maximumWidth: max(1, maxWidth - 2 * Spacing.lg), sendAction: sendAction, scrollState: scrollState)
            .padding(.horizontal, Spacing.lg)
            .padding(.vertical, Spacing.md)
    }

    private func footer(_ offer: Wire.HoverOffer) -> some View {
        HStack(spacing: Spacing.lg) {
            if !offer.openLabel.isEmpty {
                HoverFooterAction(label: offer.openLabel, shortcut: offer.openKey, part: "hover.openAction", theme: theme) {
                    sendAction?(.activate(offer: offer.id, action: 0))
                }
            }
            if offer.canFocusDocument {
                HoverFooterAction(label: "Focus", shortcut: "K", part: "hover.focusAction", theme: theme) {
                    sendAction?(.focus(offer: offer.id))
                }
                .accessibilityHint("Show the full hover. Shortcut: K")
            }
            if offer.showsActions {
                HoverFooterAction(label: "Actions", shortcut: "g.", part: "hover.actions", theme: theme) {
                    sendAction?(.activate(offer: offer.id, action: 1))
                }
                .accessibilityHint("Shortcut: g then period")
            }
        }
        .padding(.horizontal, Spacing.lg)
        .padding(.top, Spacing.xs)
        .padding(.bottom, Spacing.md)
        .fixedSize(horizontal: false, vertical: true)
        .frame(maxWidth: .infinity, alignment: .trailing)
    }
}

/// One footer action: the verb is the click target, in the accent colour with a hover highlight, and its key
/// follows in the secondary colour as a plain glyph, the way menus show their shortcuts.
private struct HoverFooterAction: View {
    let label: String
    let shortcut: String
    let part: String
    let theme: ThemeColors
    let action: () -> Void

    @State private var isHovered = false

    var body: some View {
        // The label's own xs padding, which carries its hover highlight, is the xs gap to its key.
        HStack(alignment: .firstTextBaseline, spacing: 0) {
            Button(action: action) {
                Text(label)
                    .font(Typography.font(.caption))
                    .foregroundStyle(theme.accent)
                    .padding(.horizontal, Spacing.xs)
                    .background(
                        RoundedRectangle(cornerRadius: Radius.sm)
                            .fill(theme.accent.opacity(isHovered ? 0.14 : 0))
                    )
                    .contentShape(Rectangle())
                    .anatomyPart(part, text: label, font: .caption)
            }
            .buttonStyle(.plain)
            .onHover { isHovered = $0 }
            .pointingHandCursor()
            .accessibilityLabel(label)
            if !shortcut.isEmpty {
                Text(shortcut)
                    .font(Typography.font(.caption, design: .monospaced))
                    .foregroundStyle(theme.popupMutedFg)
                    .anatomyPart("\(part)Key", text: shortcut, font: .caption, monospaced: true)
                    .accessibilityHidden(true)
            }
        }
    }
}

/// AppKit owns the transient selection. Text, styles and link identities still come from the committed offer.
struct HoverSelectableDocument: NSViewRepresentable {
    let content: HoverPopupContent
    let theme: ThemeColors
    let maximumWidth: CGFloat
    let sendAction: ViewActionHandler<HoverPopupOverlay.Action>?
    var scrollState: HoverPopupState? = nil

    @Environment(\.editorFocusPolicy) private var focusPolicy

    func makeNSView(context: Context) -> HoverDocumentTextView {
        let view = HoverDocumentTextView(usingTextLayoutManager: false)
        view.isEditable = false
        view.isSelectable = true
        view.isRichText = true
        view.drawsBackground = false
        view.isAutomaticLinkDetectionEnabled = false
        view.isHorizontallyResizable = false
        view.isVerticallyResizable = false
        view.textContainerInset = .zero
        view.textContainer?.lineFragmentPadding = 0
        view.textContainer?.widthTracksTextView = true
        view.textContainer?.heightTracksTextView = false
        view.setAccessibilityIdentifier("editor-hover-document")
        view.delegate = view
        return view
    }

    func updateNSView(_ view: HoverDocumentTextView, context: Context) {
        let foreground = NSColor(theme.popupFg)
        view.focusPolicy = focusPolicy
        view.sendAction = sendAction
        view.markerColor = NSColor(theme.popupBorder)
        view.linkTextAttributes = [.foregroundColor: foreground, .underlineStyle: NSUnderlineStyle.single.rawValue]
        let document = document(foreground: foreground)
        view.fillsAvailableWidth = document.hasRule
        view.install(document.text, offerID: content.offer?.id, selectedLink: document.selectedLink)
        scrollState?.registerScrollingDocument(view, offerID: content.offer?.id)
    }

    func sizeThatFits(_ proposal: ProposedViewSize, nsView view: HoverDocumentTextView, context: Context) -> CGSize? {
        guard let container = view.textContainer, let layout = view.layoutManager else { return nil }
        func measure(width: CGFloat) -> CGRect {
            container.containerSize = NSSize(width: width, height: CGFloat.greatestFiniteMagnitude)
            layout.ensureLayout(for: container)
            return layout.usedRect(for: container)
        }

        let limit = max(1, min(proposal.width ?? maximumWidth, maximumWidth))
        let available = measure(width: limit)
        let width = view.fillsAvailableWidth ? limit : max(1, min(limit, ceil(available.maxX)))
        let height = width == limit ? available.height : measure(width: width).height
        return CGSize(width: width, height: ceil(height))
    }

    static func dismantleNSView(_ view: HoverDocumentTextView, coordinator: ()) {
        view.focusPolicy?.nativeTextEditingDidEnd()
    }

    func document(foreground: NSColor) -> (text: NSAttributedString, selectedLink: URL?, hasRule: Bool) {
        let value = NSMutableAttributedString(string: "")
        var selectedLink: URL?
        var hasRule = false
        let lines = content.visibleLines
        for index in lines.indices {
            let line = lines[index]
            let start = value.length
            if line.lineType != .empty && line.lineType != .rule {
                for span in line.segments {
                    var attributes: [NSAttributedString.Key: Any] = [.font: font(span), .foregroundColor: foreground]
                    if span.style == .syntaxHighlighted {
                        if let rgb = span.fgColor {
                            attributes[.foregroundColor] = NSColor(
                                red: CGFloat((rgb >> 16) & 255) / 255,
                                green: CGFloat((rgb >> 8) & 255) / 255,
                                blue: CGFloat(rgb & 255) / 255, alpha: 1)
                        }
                        if span.flags & 4 != 0 { attributes[.underlineStyle] = NSUnderlineStyle.single.rawValue }
                    }
                    if let action = span.linkID, let offer = content.offer,
                       let link = URL(string: "minga-hover://\(offer.id)/\(action)") {
                        attributes[.link] = link
                        attributes[.underlineStyle] = NSUnderlineStyle.single.rawValue
                        if span.style == .selectedLink { selectedLink = link }
                    }
                    value.append(NSAttributedString(string: span.text, attributes: attributes))
                }
            }
            if lines.index(after: index) < lines.endIndex || line.lineType == .rule || line.lineType == .empty {
                value.append(NSAttributedString(string: "\n", attributes: [.font: font(line.segments.last)]))
            }
            let range = NSRange(location: start, length: value.length - start)
            guard range.length > 0 else { continue }
            let paragraph = NSMutableParagraphStyle()
            paragraph.paragraphSpacing = Spacing.hairline
            switch line.lineType {
            case .empty:
                paragraph.minimumLineHeight = Spacing.sm
                paragraph.maximumLineHeight = Spacing.sm
            case .rule:
                hasRule = true
                paragraph.minimumLineHeight = 2 * Spacing.xs + 1
                paragraph.maximumLineHeight = paragraph.minimumLineHeight
                value.addAttribute(.hoverRule, value: true, range: range)
            case .blockquote:
                paragraph.firstLineHeadIndent = Spacing.md + 3
                paragraph.headIndent = paragraph.firstLineHeadIndent
                value.addAttribute(.hoverQuote, value: true, range: range)
            case .code, .codeHeader:
                paragraph.firstLineHeadIndent = Spacing.md
                paragraph.headIndent = Spacing.md
            default:
                break
            }
            value.addAttribute(.paragraphStyle, value: paragraph, range: range)
        }
        return (value, selectedLink, hasRule)
    }

    private func font(_ span: HoverSegment?) -> NSFont {
        let emphasis = Typography.Step.emphasis.rawValue
        switch span?.style {
        case .bold, .header3, .selectedLink:
            return NSFont.systemFont(ofSize: emphasis, weight: .semibold)
        case .italic:
            return NSFontManager.shared.convert(NSFont.systemFont(ofSize: emphasis), toHaveTrait: .italicFontMask)
        case .boldItalic:
            return NSFontManager.shared.convert(NSFont.systemFont(ofSize: emphasis, weight: .semibold), toHaveTrait: .italicFontMask)
        case .code, .codeBlock, .codeContent:
            return NSFont.monospacedSystemFont(ofSize: Typography.Step.body.rawValue, weight: .regular)
        case .syntaxHighlighted:
            let flags = span?.flags ?? 0
            let font = NSFont.monospacedSystemFont(ofSize: Typography.Step.body.rawValue, weight: flags & 1 != 0 ? .semibold : .regular)
            return flags & 2 != 0 ? NSFontManager.shared.convert(font, toHaveTrait: .italicFontMask) : font
        case .header1:
            return NSFont.systemFont(ofSize: Typography.Step.heading.rawValue, weight: .bold)
        case .header2:
            return NSFont.systemFont(ofSize: Typography.Step.title.rawValue, weight: .bold)
        default:
            return NSFont.systemFont(ofSize: emphasis)
        }
    }
}

private extension NSAttributedString.Key {
    static let hoverQuote = Self("MingaHoverQuote")
    static let hoverRule = Self("MingaHoverRule")
}

final class HoverDocumentTextView: NSTextView, NSTextViewDelegate {
    private var offerID: UInt64?
    private var selectedLink: URL?
    weak var focusPolicy: (any EditorFocusControlling)?
    var sendAction: ViewActionHandler<HoverPopupOverlay.Action>?
    var markerColor: NSColor = .secondaryLabelColor
    var fillsAvailableWidth = false

    func install(_ document: NSAttributedString, offerID: UInt64?, selectedLink: URL? = nil) {
        guard let storage = textStorage else { return }
        let sameText = storage.string.utf16.elementsEqual(document.string.utf16)
        let selection = self.offerID == offerID && sameText ? selectedRange() : NSRange(location: 0, length: 0)
        let documentChanged = !sameText || !storage.isEqual(to: document)
        if documentChanged { storage.setAttributedString(document) }
        if selectedRange() != selection { setSelectedRange(selection) }
        self.offerID = offerID
        let linkChanged = self.selectedLink != selectedLink
        self.selectedLink = selectedLink
        if linkChanged || (documentChanged && selectedLink != nil) { publishLinkSelection() }
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if selectedLink != nil { publishLinkSelection() }
    }

    private func publishLinkSelection() {
        guard window != nil else { return }
        // A native child registers with its parent on a setter. Do not write from the AX children getter.
        var current: NSAccessibilityElement?
        for case let child as NSAccessibilityElement in accessibilityChildren() ?? [] where child.accessibilityRole() == .link {
            let selected = selectedLink != nil && child.accessibilityURL() == selectedLink
            if child.isAccessibilitySelected() != selected { child.setAccessibilitySelected(selected) }
            if selected { current = child }
        }
        let previous = accessibilitySelectedChildren()?.first as? NSAccessibilityElement
        guard previous !== current else { return }
        setAccessibilitySelectedChildren(current.map { [$0] })
        NSAccessibility.post(element: self, notification: .selectedChildrenChanged)
    }

    func textView(_ textView: NSTextView, clickedOnLink link: Any, at charIndex: Int) -> Bool {
        if let url = link as? URL, url.scheme == "minga-hover",
           let offer = url.host.flatMap(UInt64.init), offer == offerID,
           let action = UInt16(url.lastPathComponent) {
            sendAction?(.activate(offer: offer, action: action))
        }
        return true
    }

    override func keyDown(with event: NSEvent) {
        if event.modifierFlags.contains(.shift) {
            switch event.specialKey {
            case .leftArrow, .rightArrow, .upArrow, .downArrow:
                super.keyDown(with: event)
                return
            default:
                break
            }
        }
        if focusPolicy?.routeHoverSelectionKey(event, from: self) != true {
            super.keyDown(with: event)
        }
    }

    override func keyUp(with event: NSEvent) {
        if focusPolicy?.routeHoverSelectionKey(event, from: self) != true {
            super.keyUp(with: event)
        }
    }

    override func flagsChanged(with event: NSEvent) {
        if focusPolicy?.routeHoverSelectionKey(event, from: self) != true {
            super.flagsChanged(with: event)
        }
    }

    override func drawBackground(in rect: NSRect) {
        super.drawBackground(in: rect)
        guard let storage = textStorage, let layout = layoutManager, let container = textContainer else { return }
        let glyphs = layout.glyphRange(forBoundingRect: rect, in: container)
        let characters = layout.characterRange(forGlyphRange: glyphs, actualGlyphRange: nil)
        let text = storage.string as NSString
        var index = characters.location
        while index < NSMaxRange(characters) {
            let paragraph = text.paragraphRange(for: NSRange(location: index, length: 0))
            index = NSMaxRange(paragraph)
            let quote = storage.attribute(.hoverQuote, at: paragraph.location, effectiveRange: nil) != nil
            let rule = storage.attribute(.hoverRule, at: paragraph.location, effectiveRange: nil) != nil
            guard quote || rule else { continue }
            let glyphs = layout.glyphRange(forCharacterRange: paragraph, actualCharacterRange: nil)
            guard glyphs.length > 0 else { continue }
            if quote {
                let bounds = layout.boundingRect(forGlyphRange: glyphs, in: container)
                markerColor.withAlphaComponent(0.5).setFill()
                NSRect(x: 0, y: bounds.minY, width: 3, height: bounds.height).fill()
            } else {
                let bounds = layout.lineFragmentRect(forGlyphAt: glyphs.location, effectiveRange: nil)
                markerColor.withAlphaComponent(0.3).setFill()
                NSRect(x: 0, y: bounds.midY, width: self.bounds.width, height: 1).fill()
            }
        }
    }
}

// MARK: - Previews

private func hoverPopupPreviewState() -> HoverPopupState {
    let state = HoverPopupState()
    state.update(
        visible: true, anchorRow: 8, anchorCol: 4,
        focused: false, scrollOffset: 0,
        rawLines: [
            Wire.HoverLine(lineType: .header, segments: [
                Wire.HoverSegment(style: .header2, fgColor: nil, flags: 0, text: "Buffer.open/1"),
            ]),
            Wire.HoverLine(lineType: .empty, segments: []),
            Wire.HoverLine(lineType: .text, segments: [
                Wire.HoverSegment(style: .plain, fgColor: nil, flags: 0, text: "Opens a file from disk and returns a managed buffer process."),
            ]),
            Wire.HoverLine(lineType: .text, segments: [
                Wire.HoverSegment(style: .plain, fgColor: nil, flags: 0, text: "The buffer is registered under the given path and will be reused"),
            ]),
            Wire.HoverLine(lineType: .text, segments: [
                Wire.HoverSegment(style: .plain, fgColor: nil, flags: 0, text: "on subsequent calls with the same path."),
            ]),
            Wire.HoverLine(lineType: .empty, segments: []),
            Wire.HoverLine(lineType: .codeHeader, segments: [
                Wire.HoverSegment(style: .codeBlock, fgColor: nil, flags: 0, text: "elixir"),
            ]),
            Wire.HoverLine(lineType: .code, segments: [
                Wire.HoverSegment(style: .syntaxHighlighted, fgColor: 0xC678DD, flags: 1, text: "@spec "),
                Wire.HoverSegment(style: .syntaxHighlighted, fgColor: 0x61AFEF, flags: 0, text: "open"),
                Wire.HoverSegment(style: .syntaxHighlighted, fgColor: 0xBBC2CF, flags: 0, text: "("),
                Wire.HoverSegment(style: .syntaxHighlighted, fgColor: 0xE5C07B, flags: 0, text: "String.t()"),
                Wire.HoverSegment(style: .syntaxHighlighted, fgColor: 0xBBC2CF, flags: 0, text: ") :: "),
                Wire.HoverSegment(style: .syntaxHighlighted, fgColor: 0xE5C07B, flags: 0, text: "{:ok, pid()}"),
            ]),
            Wire.HoverLine(lineType: .empty, segments: []),
            Wire.HoverLine(lineType: .blockquote, segments: [
                Wire.HoverSegment(style: .blockquote, fgColor: nil, flags: 0, text: "Since: v0.4.0"),
            ]),
        ]
    )
    return state
}

#Preview("Hover Popup") {
    let theme = PreviewFixtures.theme()
    HoverPopupOverlay(state: hoverPopupPreviewState(), sendAction: { _ in })
        .frame(width: 500, height: 300)
        .background(theme.editorBg)
        .environment(\.themeColors, theme)
}
