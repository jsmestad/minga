import SwiftUI
import MingaProtocol

/// One tool call in the conversation: the BEAM's state mark and sentence. Clicking the step toggles its output, and an offered recovery or retained-output reader stays below the step.
public struct AgentToolCallCard: View {
    public enum Action: Equatable, Sendable {
        case toggle(messageID: UInt32)
        case readRetainedOutput(messageID: UInt32, offer: Wire.RetainedOutputOffer)
        case openSource(messageID: UInt32, offer: Wire.TranscriptSourceOffer)
        case folderRecovery(messageID: UInt32, offer: Wire.FolderRecoveryOffer)
    }

    public init(messageID: Int, name: String, summary: String, step: Wire.ToolStep, collapsed: Bool, autoApprovedScope: UInt8, result: String? = nil, resultLines: [[Wire.StyledTextRun]]? = nil, previewLines: [String], retainedOutputOffer: Wire.RetainedOutputOffer? = nil, sourceOffer: Wire.TranscriptSourceOffer? = nil, sendAction: ViewActionHandler<Action>?) {
        self.messageID = messageID
        self.name = name
        self.summary = summary
        self.step = step
        self.collapsed = collapsed
        self.autoApprovedScope = autoApprovedScope
        self.result = result
        self.resultLines = resultLines
        self.previewLines = previewLines
        self.retainedOutputOffer = retainedOutputOffer
        self.sourceOffer = sourceOffer
        self.sendAction = sendAction
    }
    public let messageID: Int
    public let name: String
    public let summary: String
    public let step: Wire.ToolStep
    public let collapsed: Bool
    public let autoApprovedScope: UInt8
    public let result: String?
    public let resultLines: [[Wire.StyledTextRun]]?
    public let previewLines: [String]
    public let retainedOutputOffer: Wire.RetainedOutputOffer?
    public let sourceOffer: Wire.TranscriptSourceOffer?
    @Environment(\.themeColors) private var theme
    public let sendAction: ViewActionHandler<Action>?

    /// The state the BEAM drew the step in; an unknown byte draws as working rather than inventing a word.
    private var state: SpineState { SpineState(wire: step.state) ?? .working }

    /// The sentence, falling back to the tool's name and arguments for a BEAM that sent none.
    private var sentence: String {
        if !step.text.isEmpty { return step.text }
        return summary.isEmpty ? name : "\(name) \(summary)"
    }

    private var hasResult: Bool { result?.isEmpty == false || resultLines?.isEmpty == false }

    /// The mark is a shape, which takes all the room it is offered, so the step gives it the modeline mark's size.
    static let markSize: CGFloat = Typography.Step.micro.rawValue

    public var body: some View {
        VStack(alignment: .leading, spacing: Spacing.xs) {
            if let sourceOffer {
                sourceStepRow(sourceOffer)
            } else {
                HStack(alignment: .firstTextBaseline, spacing: Spacing.sm) {
                    stepMark
                    stepText
                    if hasResult && sendAction != nil {
                        resultChevron
                    }
                    Spacer(minLength: 0)
                }
                .contentShape(Rectangle())
                .accessibilityElement(children: .combine)
                .accessibilityLabel("\(state.word): \(sentence)")
                .onTapGesture { toggleResult() }
            }

            if let offer = retainedOutputOffer, let sendAction, let id = UInt32(exactly: messageID), id != 0 {
                Button("Read retained output") { sendAction(.readRetainedOutput(messageID: id, offer: offer)) }
                    .buttonStyle(.borderless)
                    .font(Typography.font(.small, weight: .medium))
            }

            if let offer = step.folderRecovery, let sendAction, let id = UInt32(exactly: messageID), id != 0 {
                HStack(alignment: .firstTextBaseline, spacing: Spacing.sm) {
                    Button {
                        sendAction(.folderRecovery(messageID: id, offer: offer))
                    } label: {
                        Text(offer.label)
                            .fixedSize(horizontal: false, vertical: true)
                            .foregroundStyle(theme.accent)
                    }
                    .buttonStyle(.borderless)
                    .font(Typography.font(.small, weight: .medium))
                    .accessibilityIdentifier("agent-folder-recovery-\(id)")
                    .accessibilityHint(Text(offer.keyHint))
                    .layoutPriority(1)

                    if !offer.keyHint.isEmpty {
                        Text(offer.keyHint)
                            .font(Typography.monospacedSmall)
                            .foregroundStyle(theme.agentMutedFg)
                            .accessibilityHidden(true)
                    }
                }
                .padding(.leading, Self.markSize + Spacing.sm)
            }

            if !collapsed {
                expandedDetail
            }
        }
    }

    private var stepMark: some View {
        StateMark(state: state)
            .frame(width: Self.markSize, height: Self.markSize)
    }

    private var stepText: some View {
        Text(sentence)
            .font(Typography.font(.body))
            .foregroundStyle(theme.agentTextFg)
            .lineLimit(step.folderRecovery == nil ? 1 : nil)
            .truncationMode(.middle)
            .fixedSize(horizontal: false, vertical: step.folderRecovery != nil)
            .layoutPriority(1)
    }

    private var resultChevron: some View {
        Image(systemName: collapsed ? "chevron.right" : "chevron.down")
            .font(Typography.font(.micro, weight: .medium))
            .foregroundStyle(theme.agentMutedFg)
    }

    /// The filename is a sibling of the result controls, never inside their tap target.
    private func sourceStepRow(_ offer: Wire.TranscriptSourceOffer) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: Spacing.xs) {
            HStack(alignment: .firstTextBaseline, spacing: Spacing.sm) {
                stepMark
                stepText
            }
            .fixedSize()
            .contentShape(Rectangle())
            .accessibilityElement(children: .combine)
            .accessibilityLabel("\(state.word): \(sentence)")
            .onTapGesture { toggleResult() }

            Button {
                if let id = UInt32(exactly: messageID), id != 0 {
                    sendAction?(.openSource(messageID: id, offer: offer))
                }
            } label: {
                Text(offer.label)
                    .underline()
                    .font(Typography.font(.body))
                    .foregroundStyle(theme.accent)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
            .buttonStyle(.plain)
            .disabled(sendAction == nil)
            .accessibilityLabel("Open \(offer.label) in editor")
            .accessibilityIdentifier("agent-transcript-source-\(messageID)")
            .layoutPriority(1)

            if hasResult && sendAction != nil {
                Button { toggleResult() } label: { resultChevron }
                    .buttonStyle(.plain)
                    .accessibilityLabel(collapsed ? "Expand result" : "Collapse result")
            }
            Spacer(minLength: 0)
        }
    }

    private func toggleResult() {
        if hasResult, let id = UInt32(exactly: messageID), id != 0 {
            sendAction?(.toggle(messageID: id))
        }
    }

    // MARK: - Expanded output

    @ViewBuilder
    private var expandedDetail: some View {
        let visiblePreviewLines = Array(previewLines.prefix(8))

        if !visiblePreviewLines.isEmpty {
            VStack(alignment: .leading, spacing: Spacing.hairline) {
                ForEach(Array(visiblePreviewLines.enumerated()), id: \.offset) { _, line in
                    Text(line)
                        .font(Typography.font(.caption, design: .monospaced))
                        .foregroundStyle(previewLineColor(line))
                        .truncationMode(.tail)
                }
            }
            .padding(.leading, Spacing.xl)
        }

        if hasResult {
            ScrollView([.horizontal, .vertical]) {
                if let lines = resultLines, !lines.isEmpty {
                    VStack(alignment: .leading, spacing: Spacing.hairline) {
                        ForEach(Array(lines.enumerated()), id: \.offset) { _, runs in
                            AgentStyledLine(runs: runs, baseFontSize: Typography.Step.small.rawValue, monospaced: true)
                        }
                    }
                } else if let text = result, !text.isEmpty {
                    Text(text)
                        .font(Typography.font(.small, design: .monospaced))
                        .foregroundStyle(theme.agentSecondaryFg)
                        .textSelection(.enabled)
                        .fixedSize(horizontal: true, vertical: false)
                }
            }
            .frame(maxHeight: 200)
            .padding(.leading, Spacing.xl)
        }
    }

    // A diff preview keeps its add and remove roles; any other line is secondary text.
    private func previewLineColor(_ line: String) -> Color {
        if line.hasPrefix("+") { return theme.roleColor(.done) }
        if line.hasPrefix("-") { return theme.roleColor(.failure) }
        return theme.agentSecondaryFg
    }
}
