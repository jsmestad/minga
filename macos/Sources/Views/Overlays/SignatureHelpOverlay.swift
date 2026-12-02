/// Native SwiftUI signature help overlay for LSP signature help.
///
/// Shows the active argument and the current overload. `EditorOverlayHost`
/// owns anchor placement and z-order.

import AppKit
import SwiftUI
import MingaProtocol

/// The card occludes the editor's pointer targets, but has no keyboard interaction.
struct SignatureCardPointerShield: NSViewRepresentable {
    func makeNSView(context: Context) -> NSView { PointerShield() }
    func updateNSView(_ view: NSView, context: Context) {}

    final class PointerShield: NSView {
        override var acceptsFirstResponder: Bool { false }

        override func hitTest(_ point: NSPoint) -> NSView? {
            let local = convert(point, from: superview)
            guard bounds.contains(local) else { return nil }
            let shape = CGPath(roundedRect: bounds, cornerWidth: Radius.lg, cornerHeight: Radius.lg, transform: nil)
            return shape.contains(local) ? self : nil
        }

        // Consume the gesture instead of forwarding it through the responder chain.
        override func mouseDown(with event: NSEvent) {}
        override func mouseDragged(with event: NSEvent) {}
        override func mouseUp(with event: NSEvent) {}
        override func rightMouseDown(with event: NSEvent) {}
        override func rightMouseDragged(with event: NSEvent) {}
        override func rightMouseUp(with event: NSEvent) {}
        override func otherMouseDown(with event: NSEvent) {}
        override func otherMouseDragged(with event: NSEvent) {}
        override func otherMouseUp(with event: NSEvent) {}
    }
}

public struct SignatureHelpOverlay: View {
    public init(state: SignatureHelpState) {
        self.state = state
    }
    public let state: SignatureHelpState
    @Environment(\.themeColors) private var theme

    @Environment(\.anchoredOverlayContext) private var overlayContext

    private let maxWidth: CGFloat = 600

    public var body: some View {
        if let content = state.content, content.signatures.indices.contains(content.activeSignature) {
            let signature = content.signatures[content.activeSignature]
            let parameter = signature.parameters.indices.contains(content.activeParameter)
                ? signature.parameters[content.activeParameter] : nil
            let hasDetails = !(parameter?.documentation ?? "").isEmpty || !signature.documentation.isEmpty
            ViewThatFits(in: .vertical) {
                card(content, signature: signature, parameter: parameter, compact: false)
                card(content, signature: signature, parameter: parameter, compact: true)
                HStack(spacing: Spacing.sm) {
                    if let parameter {
                        argumentLabel(parameter, index: content.activeParameter)
                    } else {
                        Text(signature.label).lineLimit(1)
                    }
                    if hasDetails {
                        detailsHint
                            .fixedSize(horizontal: true, vertical: false)
                    }
                }
                .fixedSize(horizontal: false, vertical: true)
                Color.clear.frame(width: 0, height: 0)
            }
            .padding(.horizontal, Spacing.lg)
            .frame(maxWidth: maxWidth)
            .clipped()
            .background(
                RoundedRectangle(cornerRadius: Radius.lg)
                    .fill(theme.popupBg)
                    .shadow(color: .black.opacity(0.4), radius: 12, y: overlayContext.shadowYOffset)
            )
            .overlay(
                RoundedRectangle(cornerRadius: Radius.lg)
                    .strokeBorder(theme.popupBorder.opacity(0.5), lineWidth: 1)
            )
            .overlay {
                SignatureCardPointerShield()
                    .accessibilityHidden(true)
            }
        }
    }

    private func card(_ content: SignatureHelpContent, signature: SignatureInfo, parameter: SignatureParameter?, compact: Bool) -> some View {
        VStack(alignment: .leading, spacing: Spacing.xs) {
            if let parameter {
                argumentLabel(parameter, index: content.activeParameter)
            }
            Text(signature.label)
                .font(Typography.font(.body, design: .monospaced))
                .foregroundStyle(theme.popupFg)
                .lineLimit(compact ? 1 : nil)
            if content.signatures.count > 1 {
                Text("\(content.activeSignature + 1)/\(content.signatures.count)")
                    .font(Typography.font(.caption, design: .monospaced))
                    .foregroundStyle(theme.popupFg)
            }
            if compact {
                if !(parameter?.documentation ?? "").isEmpty || !signature.documentation.isEmpty {
                    detailsHint
                }
            } else {
                if let parameter, !parameter.documentation.isEmpty {
                    documentation(parameter.documentation)
                }
                if !signature.documentation.isEmpty {
                    documentation(signature.documentation)
                }
            }
        }
        .padding(.vertical, Spacing.md)
        .fixedSize(horizontal: false, vertical: true)
    }

    private func argumentLabel(_ parameter: SignatureParameter, index: Int) -> some View {
        let ordinal = "Argument \(index + 1)"
        return Text(parameter.label.isEmpty ? ordinal : "\(ordinal) · \(parameter.label)")
            .font(Typography.font(.body, weight: .semibold, design: .monospaced))
            .foregroundStyle(theme.accent)
            .lineLimit(1)
    }

    private var detailsHint: some View {
        Text("PgDn details")
            .font(Typography.font(.caption))
            .foregroundStyle(theme.popupFg)
    }

    private func documentation(_ text: String) -> some View {
        Text(text)
            .font(Typography.font(.body))
            .foregroundStyle(theme.popupFg)
            .fixedSize(horizontal: false, vertical: true)
    }
}

// MARK: - Previews

private func signatureHelpPreviewState() -> SignatureHelpState {
    let state = SignatureHelpState()
    state.update(
        visible: true, anchorRow: 8, anchorCol: 6,
        activeSignature: 0, activeParameter: 1,
        rawSignatures: [
            Wire.Signature(
                label: "GenServer.start_link(module, init_arg, options)",
                documentation: "Starts a GenServer process linked to the current process.",
                parameters: [
                    Wire.SignatureParameter(label: "module", documentation: "The module implementing the GenServer callbacks."),
                    Wire.SignatureParameter(label: "init_arg", documentation: "The argument passed to init/1."),
                    Wire.SignatureParameter(label: "options", documentation: "Options such as :name, :timeout, and :hibernate_after."),
                ]
            ),
        ]
    )
    return state
}

#Preview("Signature Help") {
    let theme = PreviewFixtures.theme()
    SignatureHelpOverlay(state: signatureHelpPreviewState())
        .frame(width: 500, height: 200)
        .background(theme.editorBg)
        .environment(\.themeColors, theme)
}
