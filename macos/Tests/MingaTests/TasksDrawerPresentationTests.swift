import AppKit
import MingaProtocol
@testable import MingaUI
import SwiftUI
import Testing
import ViewInspector

@Suite("Tasks drawer presentation", .serialized)
@MainActor
struct TasksDrawerPresentationTests {
    private let approvalActions: [Wire.TasksDrawer.Hint] = [
        .init(key: "y", label: "Approve once"),
        .init(key: "a", label: "Always for this session"),
        .init(key: "t", label: "This turn"),
        .init(key: "n", label: "Deny"),
        .init(key: "=", label: "Show diff"),
        .init(key: "↩", label: "Open conversation")
    ]

    private func requestRow(offer: UInt64 = 81,
                            summary: String = "Create test/minga_agent/usage_limit_test.exs +86") -> Wire.TasksDrawer.Row {
        .init(id: "request", depth: 0, isLastChild: false, isSelected: true, state: .needsYou,
              title: "Add tests for the usage-limit classifier", words: "Needs you · wants to change a file",
              age: "2m", detail: [summary], actions: approvalActions, approvalOffer: offer)
    }

    private var rows: [Wire.TasksDrawer.Row] {
        [
            requestRow(),
            .init(id: "working", depth: 0, isLastChild: false, isSelected: false, state: .working,
                  title: "Show the plan limit instead of rate limited", words: "Editing chrome_state.ex · step 2 of 3",
                  age: "4m", detail: [], actions: [.init(key: "i", label: "Inspect"), .init(key: "↩", label: "Open")]),
            .init(id: "waiting", depth: 0, isLastChild: false, isSelected: false, state: .waiting,
                  title: "Refactor the picker sources", words: "Waiting · retry in 40 s",
                  age: "9m", detail: [], actions: [.init(key: "r", label: "Retry now")]),
            .init(id: "failed", depth: 0, isLastChild: false, isSelected: false, state: .failed,
                  title: "Run the session test suite", words: "Failed · test run crashed",
                  age: "11m", detail: [], actions: [.init(key: "o", label: "Output"), .init(key: "r", label: "Retry")]),
            .init(id: "done", depth: 0, isLastChild: false, isSelected: false, state: .done,
                  title: "Update the docs for the Spine", words: "Done",
                  age: "12m", detail: [], actions: [.init(key: "↩", label: "Review")])
        ]
    }

    private func drawer(focused: Bool, rows: [Wire.TasksDrawer.Row]) -> Wire.TasksDrawer {
        .init(visible: true, focused: focused, name: "*minga-tasks*", title: "Minga Tasks", note: "",
              counts: [(.needsYou, 1), (.working, 1), (.waiting, 1), (.failed, 1), (.done, 1)],
              hints: [.init(key: "j/k", label: "move"), .init(key: "↩", label: "open"), .init(key: "c", label: "new task"),
                      .init(key: "x", label: "stop"), .init(key: "q", label: "close")],
              rows: rows, keyOffer: focused ? 81 : 0)
    }

    @Test("Wide task rows share title and state starts and trailing ages; compact controls wrap without clipping",
          arguments: [CGFloat(1440), 420])
    func rowColumnsAndControls(width: CGFloat) throws {
        let recorder = AnatomyPartRecorder()
        AnatomyPartRecorder.shared = recorder
        defer { AnatomyPartRecorder.shared = nil }
        let state = TasksDrawerState(drawer: drawer(focused: true, rows: rows))
        let host = NSHostingView(rootView: TasksDrawerView(state: state, sendAction: nil, availableHeight: 1500)
            .environment(\.themeColors, PreviewFixtures.theme()))
        let window = NSWindow(contentRect: CGRect(x: 0, y: 0, width: width, height: 600),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        window.contentView = host
        defer { window.contentView = nil }
        host.layoutSubtreeIfNeeded()
        let parts = recorder.frames
        let titles = parts.filter { $0.name == "listRow.title" }
        let words = parts.filter { $0.name == "listRow.meta" }
        let ages = parts.filter { $0.name == "listRow.age" }
        let controls = parts.filter { $0.name == "listRow.action" }
        #expect(Set(titles.compactMap(\.text)) == Set(rows.map(\.title)))
        #expect(Set(words.compactMap(\.text)) == Set(rows.map(\.words)))
        #expect(Set(ages.compactMap(\.text)) == Set(rows.map(\.age)))
        #expect(Set(controls.compactMap(\.text)) == Set(rows.flatMap(\.actions).map { "\($0.key) \($0.label)" }))
        #expect(controls.count == rows.flatMap(\.actions).count)
        let request = try #require(parts.first { $0.name == "listRow.request" })
        let firstTitle = try #require(titles.first)
        #expect(abs(request.frame.minX - firstTitle.frame.minX) < 1)
        let approvalLabels = Set(approvalActions.map { "\($0.key) \($0.label)" })
        let approvalControls = controls.filter { approvalLabels.contains($0.text ?? "") }
        let firstAction = try #require(approvalControls.first)
        #expect(abs(firstAction.frame.minX - firstTitle.frame.minX) < 1)
        #expect(firstAction.frame.minY >= request.frame.maxY)
        #expect(controls.allSatisfy {
            $0.frame.minX >= 0 && $0.frame.maxX <= width + 1 && $0.frame.maxY <= 600
                && $0.frame.height >= TasksDrawerMetrics.rowPitch
        })
        #expect(words.allSatisfy { $0.frame.width > Typography.Step.small.rawValue * 4 })
        #expect(ages.allSatisfy { abs($0.frame.maxX - (width - Spacing.lg)) < 1 })
        if width > 1000 {
            #expect(titles.allSatisfy { abs($0.frame.minX - firstTitle.frame.minX) < 1 })
            let firstWords = try #require(words.first)
            #expect(words.allSatisfy { abs($0.frame.minX - firstWords.frame.minX) < 1 })
            #expect(approvalControls.allSatisfy { abs($0.frame.midY - firstAction.frame.midY) < 1 })
        } else {
            #expect(approvalControls.contains { $0.frame.minY > firstAction.frame.maxY })
        }
    }

    @Test("A long provider error cannot collapse the other task goals", arguments: [CGFloat(1440), 720])
    func longStatePreservesGoals(width: CGFloat) throws {
        var tasks = rows
        tasks[3] = .init(id: "failed", depth: 0, isLastChild: false, isSelected: false, state: .failed,
                         title: "Run the session test suite", words: "Failed · " + String(repeating: "provider error ", count: 40),
                         age: "11m", detail: [], actions: [.init(key: "o", label: "Output"), .init(key: "r", label: "Retry")])
        let recorder = AnatomyPartRecorder()
        AnatomyPartRecorder.shared = recorder
        defer { AnatomyPartRecorder.shared = nil }
        let state = TasksDrawerState(drawer: drawer(focused: true, rows: tasks))
        let host = NSHostingView(rootView: TasksDrawerView(state: state, sendAction: nil, availableHeight: 1500)
            .environment(\.themeColors, PreviewFixtures.theme()))
        let window = NSWindow(contentRect: CGRect(x: 0, y: 0, width: width, height: 600),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        window.contentView = host
        defer { window.contentView = nil }
        host.layoutSubtreeIfNeeded()
        let title = try #require(recorder.frames.first { $0.name == "listRow.title" && $0.text == tasks[0].title })
        #expect(title.frame.width >= min(200, width * 0.23))
        let controls = recorder.frames.filter { $0.name == "listRow.action" }
        #expect(controls.count == tasks.flatMap(\.actions).count)
        #expect(controls.allSatisfy { $0.frame.maxX <= width + 1 })
    }

    @Test("Compact approval buttons send their drawn offer, and a retained control cannot claim its replacement was drawn")
    func compactControlActivation() async throws {
        let original = requestRow()
        let replacement = requestRow(offer: 82, summary: "Edit test/minga_agent/replacement_test.exs +4")
        let presentation = ApprovalKeyboardPresentation()
        let sink = Actions()
        let theme = PreviewFixtures.theme()
        func rowView(_ row: Wire.TasksDrawer.Row) -> some View {
            TasksDrawerRowView(row: row, columns: TasksDrawerColumns(rows: [row], width: 420), focused: true,
                               sendAction: { sink.values.append($0) }, requestPresentation: presentation)
                .environment(\.themeColors, theme)
        }
        let originalView = rowView(original)
        let host = NSHostingView(rootView: originalView)
        let window = NSWindow(contentRect: CGRect(x: 0, y: 0, width: 420, height: 360),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.contentView = host
        window.makeKeyAndOrderFront(nil)
        defer { window.orderOut(nil); window.contentView = nil }

        func awaitDraw(_ offer: UInt64) async throws {
            for _ in 0..<10 {
                host.layoutSubtreeIfNeeded()
                window.displayIfNeeded()
                if presentation.visibleOffer == offer { return }
                await Task.yield()
            }
            try #require(presentation.visibleOffer == offer)
        }

        // Exercise the real SwiftUI Button activations instead of injecting NSWindow mouse events in
        // an XCTest host. rowColumnsAndControls checks their mounted geometry; minga-drive checks
        // pointer delivery in the running editor. The request witness here comes from the real draw.
        try await awaitDraw(81)
        let retained = try originalView.inspect().findAll(ViewType.Button.self)
        #expect(try retained.map { try $0.accessibilityLabel().string() } == approvalActions.map(\.label))
        for button in retained { try button.tap() }
        let originalActions = approvalActions.map {
            TasksDrawerView.Action.rowAction(rowID: original.id, action: $0.key, offer: 81, targetVisible: true)
        }
        #expect(sink.values == originalActions)

        // Commit another request on the same task, with the same labels. The old buttons must not
        // substitute its offer or claim the old request is still visible.
        let replacementView = rowView(replacement)
        host.rootView = replacementView
        try await awaitDraw(82)
        for button in retained { try button.tap() }
        let staleActions = approvalActions.map {
            TasksDrawerView.Action.rowAction(rowID: original.id, action: $0.key, offer: 81, targetVisible: false)
        }
        #expect(sink.values == originalActions + staleActions)

        let fresh = try replacementView.inspect().findAll(ViewType.Button.self)
        #expect(try fresh.map { try $0.accessibilityLabel().string() } == approvalActions.map(\.label))
        for button in fresh { try button.tap() }
        let freshActions = approvalActions.map {
            TasksDrawerView.Action.rowAction(rowID: replacement.id, action: $0.key, offer: 82, targetVisible: true)
        }
        #expect(sink.values == originalActions + staleActions + freshActions)
    }

    @Test("Tasks focus dims the source without changing its frame or mouse recipient")
    func focusDimmingDoesNotMoveOrShieldSource() throws {
        func editorFrame(drawer: Wire.TasksDrawer) throws -> CGRect {
            let gui = GUIState()
            gui.tasksDrawerState.update(drawer)
            let marker = NSView()
            let recorder = AnatomyPartRecorder()
            AnatomyPartRecorder.shared = recorder
            defer { AnatomyPartRecorder.shared = nil }
            let root = ContentView(gui: gui, encoder: { nil }, editorGeometry: { .preview }, chrome: .preview,
                                   onAgentChatVisibleChange: { _ in }) {
                SourceSurface(view: marker)
            }
            let window = NSWindow(contentRect: CGRect(x: 0, y: 0, width: 900, height: 700),
                                  styleMask: [.borderless], backing: .buffered, defer: false)
            let host = NSHostingView(rootView: root)
            window.contentView = host
            defer { window.contentView = nil }
            host.layoutSubtreeIfNeeded()
            let frame = marker.convert(marker.bounds, to: host)
            let point = host.convert(NSPoint(x: frame.midX, y: frame.midY), to: host.superview)
            let hit = try #require(host.hitTest(point))
            #expect(hit === marker || (hit !== host && marker.isDescendant(of: hit)))
            let dims = recorder.frames.filter { $0.name == "editor.tasksDimming" }
            #expect(dims.count == (drawer.visible && drawer.focused ? 1 : 0))
            if let dim = dims.first {
                #expect(abs(dim.frame.width - frame.width) < 1)
                #expect(abs(dim.frame.height - frame.height) < 1)
            }
            return frame
        }
        let focused = try editorFrame(drawer: drawer(focused: true, rows: rows))
        let unfocused = try editorFrame(drawer: drawer(focused: false, rows: rows))
        #expect(focused == unfocused)
        #expect(try editorFrame(drawer: .hidden).height > unfocused.height)
    }

    @Test("Small state ink and selection remain readable on dark and light raised panels")
    func readableSelectionAndStateInk() throws {
        for (panel, text, tint, state) in [(0x414559, 0xC6D0F5, 0x8CAAEE, 0xEF9F76),
                                          (0xCCD0DA, 0x4C4F69, 0x1E66F5, 0x7C7F93)] {
            let theme = ThemeColors()
            theme.popupBg = rgb(panel)
            theme.popupFg = rgb(text)
            theme.accent = rgb(tint)
            let preferred = rgb(state)
            let resolved = TasksDrawerColors.readable(preferred, on: theme.popupBg, fallback: theme.popupFg)
            #expect(TasksDrawerColors.contrast(resolved, theme.popupBg) >= 4.5)
            let active = try composite(TasksDrawerColors.selection(theme, focused: true), over: theme.popupBg)
            let inactive = try composite(TasksDrawerColors.selection(theme, focused: false), over: theme.popupBg)
            #expect(TasksDrawerColors.contrast(theme.popupFg, active) >= 4.5)
            #expect(TasksDrawerColors.contrast(theme.popupFg, inactive) >= 4.5)
            #expect(TasksDrawerColors.contrast(active, inactive) > 1)
        }
    }

    private func rgb(_ value: Int) -> Color {
        Color(red: Double((value >> 16) & 255) / 255, green: Double((value >> 8) & 255) / 255,
              blue: Double(value & 255) / 255)
    }

    private func composite(_ fill: Color, over background: Color) throws -> Color {
        let fg = try #require(NSColor(fill).usingColorSpace(.sRGB))
        let bg = try #require(NSColor(background).usingColorSpace(.sRGB))
        let alpha = fg.alphaComponent
        return Color(red: Double(fg.redComponent * alpha + bg.redComponent * (1 - alpha)),
                     green: Double(fg.greenComponent * alpha + bg.greenComponent * (1 - alpha)),
                     blue: Double(fg.blueComponent * alpha + bg.blueComponent * (1 - alpha)))
    }

    @MainActor
    private final class Actions {
        var values: [TasksDrawerView.Action] = []
    }

    private struct SourceSurface: NSViewRepresentable {
        let view: NSView
        func makeNSView(context: Context) -> NSView { view }
        func updateNSView(_ nsView: NSView, context: Context) {}
    }
}
