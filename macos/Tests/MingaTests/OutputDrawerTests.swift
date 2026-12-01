import MingaProtocol
@testable import MingaUI
import Testing

enum OutputDrawerFixture {
    static func row(_ id: UInt32, source: Bool = false, text: String = "message") -> Wire.OutputDrawerRow {
        .init(id: id, level: .warning, subsystem: .parser, tsSecs: 3661, hasSource: source, text: text)
    }

    static func update(
        offer: UInt64 = 41, stream: UInt32 = 7, focused: Bool = true, title: String = "Messages",
        levelMask: UInt8 = 14, subsystemMask: UInt8 = 255, query: String = "", selected: UInt32 = 0,
        follow: Bool = true, height: UInt8 = 30, replace: Bool = true,
        firstRetained: UInt32 = 1, rows: [Wire.OutputDrawerRow] = [],
        anchor: UInt32 = 0, resume: UInt32 = 0, sequence: UInt32 = 0
    ) -> Wire.OutputDrawer {
        .init(offer: offer, streamInstance: stream, focused: focused, title: title, levelMask: levelMask,
              subsystemMask: subsystemMask, query: query, selectedID: selected, follow: follow,
              heightPercent: height, replaceRows: replace, firstRetainedID: firstRetained, rows: rows,
              anchorID: anchor, resumeGeneration: resume, scrollSequence: sequence)
    }
}

@Suite("Output drawer state and semantic control routing")
@MainActor
struct OutputDrawerTests {
    @Test("Rows are complete BEAM projections; deltas append and prune even with no new matches")
    func filterMetadataAndResidentDeltas() {
        let state = OutputDrawerState()
        state.update(OutputDrawerFixture.update(selected: 8, rows: [OutputDrawerFixture.row(1), OutputDrawerFixture.row(8)]))
        state.update(OutputDrawerFixture.update(
            levelMask: 12, subsystemMask: 4, query: "PARSER", selected: 8,
            rows: [OutputDrawerFixture.row(8, text: "authoritative result")]
        ))
        #expect(state.presentation?.offer == 41)
        #expect(state.presentation?.levelMask == 12)
        #expect(state.presentation?.subsystemMask == 4)
        #expect(state.presentation?.query == "PARSER")
        #expect(state.rows.map(\.text) == ["authoritative result"])

        state.update(OutputDrawerFixture.update(
            focused: false, levelMask: 12, subsystemMask: 4, query: "PARSER", selected: 8,
            follow: false, height: 40, replace: false, rows: [OutputDrawerFixture.row(12)]
        ))
        #expect(state.rows.map(\.id) == [8, 12])
        #expect(state.presentation?.focused == false)
        #expect(state.presentation?.selectedID == 8)
        #expect(state.presentation?.follow == false)
        #expect(state.presentation?.heightPercent == 40)

        state.update(OutputDrawerFixture.update(
            levelMask: 12, subsystemMask: 4, query: "PARSER", selected: 12, follow: false,
            replace: false, firstRetained: 10
        ))
        #expect(state.rows.map(\.id) == [12])
        #expect(state.row(id: 8) == nil)
        #expect(state.row(id: 12)?.id == 12)
    }

    @Test("A reoffered drawer restores the held row rather than the selected row")
    func restoresCoveredAnchor() {
        let state = OutputDrawerState()
        let rows = [5, 8, 12, 13].map { OutputDrawerFixture.row($0) }
        state.update(OutputDrawerFixture.update(selected: 13, rows: rows))
        var scroll = OutputDrawerScroll()
        let following = state.presentation
        _ = scroll.update(state: state, previous: nil, newestChanged: false, firstVisible: 8,
                          selectionVisible: true, isUserScrolling: false)

        state.update(OutputDrawerFixture.update(selected: 13, follow: false, replace: false, anchor: 8))
        let hold = scroll.update(state: state, previous: following, newestChanged: false, firstVisible: 8,
                                 selectionVisible: true, isUserScrolling: false)
        #expect(hold == nil)
        #expect(scroll.readingAnchor == 8)

        let held = state.presentation
        state.update(OutputDrawerFixture.update(selected: 12, follow: false, replace: false, anchor: 8))
        let selection = scroll.update(state: state, previous: held, newestChanged: false, firstVisible: 8,
                                      selectionVisible: true, isUserScrolling: false)
        #expect(selection == nil)
        if let presented = state.presentation {
            let reported = scroll.observe(at: 8, presentation: presented)
            #expect(reported)
        }

        state.hide()
        state.update(OutputDrawerFixture.update(offer: 42, selected: 12, follow: false, rows: rows, anchor: 8))

        scroll = OutputDrawerScroll()
        let reoffered = scroll.update(state: state, previous: nil, newestChanged: false, firstVisible: nil,
                                      selectionVisible: false, isUserScrolling: false)
        #expect(reoffered == .top(8))
        #expect(scroll.readingAnchor == 8)

        let previous = state.presentation
        state.update(OutputDrawerFixture.update(offer: 42, query: "filtered", selected: 13, follow: false,
                                                rows: [rows[0], rows[3]], anchor: 13))
        let filtered = scroll.update(state: state, previous: previous, newestChanged: false, firstVisible: 8,
                                      selectionVisible: false, isUserScrolling: false)
        #expect(filtered == .top(13))
    }

    @Test("An unchanged follow flag preserves a pending local hold until an explicit resume commits")
    func coalescedResumeReleasesLocalHold() {
        let state = OutputDrawerState()
        let rows = [5, 8, 13].map { OutputDrawerFixture.row($0) }
        state.update(OutputDrawerFixture.update(selected: 13, rows: rows))
        var scroll = OutputDrawerScroll()
        let following = scroll.update(state: state, previous: nil, newestChanged: false, firstVisible: nil,
                                       selectionVisible: false, isUserScrolling: false)
        #expect(following == .bottom(13))
        let firstScroll = scroll.hold(at: 8)
        #expect(firstScroll == 1)

        let initial = state.presentation
        state.update(OutputDrawerFixture.update(selected: 14, replace: false, rows: [OutputDrawerFixture.row(14)]))
        let appendedTarget = scroll.update(state: state, previous: initial, newestChanged: true, firstVisible: 8,
                                            selectionVisible: false, isUserScrolling: false)
        #expect(appendedTarget == nil)
        #expect(scroll.readingAnchor == 8)

        let appended = state.presentation
        state.update(OutputDrawerFixture.update(selected: 14, replace: false, resume: 1, sequence: 1))
        #expect(state.presentation?.follow == true)
        let resumed = scroll.update(state: state, previous: appended, newestChanged: false, firstVisible: 8,
                                     selectionVisible: false, isUserScrolling: false)
        #expect(resumed == .bottom(14))
        #expect(scroll.readingAnchor == nil)
    }

    @Test("An older resume and separate replies cannot override two newer wheel events")
    func newerWheelIntentsSupersedeResume() {
        let state = OutputDrawerState()
        let rows = [5, 8, 13, 14].map { OutputDrawerFixture.row($0) }
        state.update(OutputDrawerFixture.update(selected: 14, follow: false, rows: rows, anchor: 13, sequence: 1))
        var scroll = OutputDrawerScroll()
        _ = scroll.update(state: state, previous: nil, newestChanged: false, firstVisible: 13,
                          selectionVisible: true, isUserScrolling: false)
        let first = scroll.hold(at: 8)
        let second = scroll.hold(at: 5)
        #expect(first == 2)
        #expect(second == 3)

        for (follow, anchor, sequence) in [(true, UInt32(0), UInt32(1)), (false, 8, 2), (false, 5, 3)] {
            let previous = state.presentation
            state.update(OutputDrawerFixture.update(selected: 14, follow: follow, replace: false,
                                                    anchor: anchor, resume: 1, sequence: sequence))
            let destination = scroll.update(state: state, previous: previous, newestChanged: false, firstVisible: 5,
                                            selectionVisible: false, isUserScrolling: false)
            #expect(destination == nil)
            #expect(scroll.readingAnchor == 5)
        }
    }

    @Test("Hiding clears presentation and rows; the next stream starts from a complete replacement")
    func hideAndReopen() {
        let state = OutputDrawerState()
        state.update(OutputDrawerFixture.update(rows: [OutputDrawerFixture.row(1, text: "old")]))
        state.update(OutputDrawerFixture.update(offer: 0, stream: 0))
        #expect(state.presentation == nil)
        #expect(state.rows.isEmpty)

        state.update(OutputDrawerFixture.update(offer: 42, stream: 8, replace: false, rows: [OutputDrawerFixture.row(2)]))
        #expect(state.presentation == nil)
        #expect(state.rows.isEmpty)
        state.update(OutputDrawerFixture.update(
            offer: 42, stream: 8, title: "Warnings", levelMask: 12,
            selected: 1, rows: [OutputDrawerFixture.row(1, text: "new")]
        ))
        #expect(state.presentation?.title == "Warnings")
        #expect(state.presentation?.streamInstance == 8)
        #expect(state.rows.map(\.text) == ["new"])
    }

    @Test("Close, source visit, filter prompt and row selection target the exact offer and stream")
    func routesSemanticControlActions() throws {
        let state = OutputDrawerState()
        state.update(OutputDrawerFixture.update(rows: [OutputDrawerFixture.row(1), OutputDrawerFixture.row(2, source: true)]))
        let presented = try #require(state.presentation)
        let spy = SpyEncoder()
        let view = OutputDrawerView(state: state, sendAction: { spy.send(FrontendActionComposition.outbound($0)) }, availableHeight: 600)
        view.emit(.visit(1), from: presented)
        view.emit(.visit(2), from: presented)
        view.emit(.select(1), from: presented)
        view.emit(.openQuery, from: presented)
        view.emit(.openLevels, from: presented)
        view.emit(.openSubsystems, from: presented)
        view.emit(.close, from: presented)
        #expect(spy.actions == [
            .outputDrawerAction(offer: 41, streamInstance: 7, intent: .visit(2)),
            .outputDrawerAction(offer: 41, streamInstance: 7, intent: .select(1)),
            .outputDrawerAction(offer: 41, streamInstance: 7, intent: .openQuery),
            .outputDrawerAction(offer: 41, streamInstance: 7, intent: .openLevels),
            .outputDrawerAction(offer: 41, streamInstance: 7, intent: .openSubsystems),
            .outputDrawerAction(offer: 41, streamInstance: 7, intent: .close),
        ])
    }

    @Test("Obsolete controls cannot act on a replaced offer, reused row ID or evicted row")
    func staleOffersAndEvictedRows() throws {
        let state = OutputDrawerState()
        state.update(OutputDrawerFixture.update(rows: [OutputDrawerFixture.row(1, source: true)]))
        let first = try #require(state.presentation)
        let spy = SpyEncoder()
        let view = OutputDrawerView(state: state, sendAction: { spy.send(FrontendActionComposition.outbound($0)) }, availableHeight: 600)
        state.update(OutputDrawerFixture.update(offer: 42, rows: [OutputDrawerFixture.row(1, source: true)]))
        view.emit(.close, from: first)
        view.emit(.visit(1), from: first)

        let second = try #require(state.presentation)
        state.update(OutputDrawerFixture.update(offer: 42, stream: 8, rows: [OutputDrawerFixture.row(1, source: true)]))
        view.emit(.visit(1), from: second)

        let third = try #require(state.presentation)
        state.update(OutputDrawerFixture.update(offer: 42, stream: 8, replace: false, firstRetained: 2))
        view.emit(.visit(1), from: third)
        view.emit(.scrolledAway(1, sequence: 1), from: third)
        state.hide()
        view.emit(.openQuery, from: third)
        #expect(spy.actions.isEmpty)
    }
}
