------------------------------- MODULE Scroll -------------------------------
(***************************************************************************)
(* Scroll reconciliation between the BEAM and both live frontends (#4712). *)
(*                                                                         *)
(* A frontend moves the view as soon as wheel or trackpad input arrives    *)
(* and reports the movement in a `scroll_batch`. The BEAM owns the         *)
(* committed top line. Vertical wheel input has no acknowledgement, so     *)
(* each frontend works out from later frames which of its local movement   *)
(* the BEAM has taken. Swift subtracts the anchor's movement from its      *)
(* unconfirmed lines; Go drops its whole local offset whenever the anchor  *)
(* moves. This model runs both rules side by side against one BEAM, fed    *)
(* the same user input, so it checks each rule and whether they agree.     *)
(*                                                                         *)
(* Scope: one unwrapped resident buffer pane with no folds, the default    *)
(* editor pane. Wrapped rows and folds are out of scope (#4518, #4677).    *)
(* `cursor` is this pane's cursor, not the live cursor of another pane.    *)
(* Inactive panes sharing a buffer keep their own parked cursor; focusing  *)
(* the pane restores that cursor without constituting a jump or motion.    *)
(* Horizontal pan has its own acknowledgement and is left out. Sub-line    *)
(* pixel residue, the settle easing and the rubber band are presentation   *)
(* detail; the model tracks the whole-line top each frontend aims at.      *)
(* Wheel velocity is left out: it only delays cursor-follow after the      *)
(* cursor moves, and every cursor move here is an authoritative jump,      *)
(* which resets the velocity.                                              *)
(*                                                                         *)
(* Each action maps to the code that performs it:                          *)
(*                                                                         *)
(* Action          | Code                                                  *)
(* ----------------+------------------------------------------------------ *)
(* UserWheel       | Swift EditorNSView.handleTrackpadScroll and           *)
(*                 |   applyVerticalTrackpadDelta; Go                      *)
(*                 |   semantic_mouse.go scrollWindowByWheel and           *)
(*                 |   previewVerticalScroll                               *)
(* UserTick        | Swift EditorNSView.handleDiscreteScroll and           *)
(*                 |   seedDiscreteScrollAnimation; Go as UserWheel        *)
(* UserBegin       | Swift handleTrackpadScroll(startsGesture: true),      *)
(*                 |   resetScrollReconciliation for an unwrapped pane     *)
(* UserEnd         | Swift finishSmoothScrollGesture and beginScrollSettle *)
(* UserJump        | a keyboard jump (gg, G) on the ordered input channel  *)
(* UserResize      | a grid report (resize) on the ordered input channel   *)
(* BeamWheel       | MingaEditor.Mouse.apply_scroll_intent,                *)
(*                 |   BufferScroll.advance_logical and pane_cursor,       *)
(*                 |   Window.scroll_buffer_viewport, mark_scroll_echo,    *)
(*                 |   record_scroll_event, Viewport.last_scroll_top and   *)
(*                 |   scroll_top, RenderSnapshot.last_text_line           *)
(* BeamJump        | command sets the cursor, then                         *)
(*                 |   Window.mark_authoritative_scroll                    *)
(* BeamResize      | Window.resize and Viewport.resize (keep the top)      *)
(* BeamEdit        | an edit above the view made elsewhere; the viewport   *)
(*                 |   keeps its line number (#4548)                       *)
(* Submit (inside  | Input.Router.post_action_housekeeping -> do_render -> *)
(*  each Beam* step) |   Renderer.submit_frame, State.submit_render_intent *)
(* Render          | BufferPrefetch.scroll_window (cursor follow:          *)
(*                 |   Viewport.scroll_to_cursor, settle_followed_top;     *)
(*                 |   layout_anchor clamp), RenderWindow.settle_scroll_seq*)
(*                 |   and WindowCache.settle_scroll_seq, prepare_epoch    *)
(*                 |   (a new row count is a new layout generation),       *)
(*                 |   window_encoder ScrollPresentation section           *)
(* Coalesce        | the renderer rendering only the newest snapshot       *)
(* Observe         | RenderHandler.handle_render_done reads buffer revision *)
(*                 |   State.integrate_fresh_renderer_receipt ->           *)
(*                 |   RenderCorrelation.classify_receipt ->               *)
(*                 |   Session.State.observe_window -> Window.observe_render*)
(* Receive, Swift  | CommandDispatcher.shouldResetScrollPresentation,      *)
(*   half          |   MingaApp scrollPresentationReset ->                 *)
(*                 |   EditorNSView.resetScrollPresentation; then the draw *)
(*                 |   prepareLocalScrollPresentationForDraw ->            *)
(*                 |   advancePresentationScrollAnimation ->               *)
(*                 |   reconcileUnconfirmedLines,                          *)
(*                 |   reconciledUnconfirmedLines, boundedScrollOffset,    *)
(*                 |   WindowContent.residentMaxTop, lastTextLineRank      *)
(* Receive, Go     | model.go reconcilePresentationScroll ->               *)
(*   half          |   local_presentation.go reconcileScroll;              *)
(*                 |   render_content.go presentationSourceStart,          *)
(*                 |   unwrappedResidentScroll, residentScroll.top,        *)
(*                 |   documentLastTop, lastTextLineRank                   *)
(*                                                                         *)
(* Both frontends draw each frame in the same step, so they are compared   *)
(* on the same input in the same order (acceptance criterion 3). Each      *)
(* frontend is still checked against every order of frames and input.     *)
(*                                                                         *)
(* Today's rules and candidate fixes. Each counterexample the model found  *)
(* against today's design is a constant: TRUE selects today's behaviour,   *)
(* FALSE a corrected rule. Scroll.cfg sets every one to FALSE and checks   *)
(* every rule; each specs/scroll/findings/*.cfg sets exactly one to TRUE   *)
(* and fails. The corrected rules are candidate fixes the model shows are  *)
(* sufficient at these bounds, not decisions.                              *)
(*                                                                         *)
(*   WheelReportIsRelative: a scroll_batch carries a line delta that the *)
(*     editor adds to its own top. Around a jump the frontend made it      *)
(*     against the view before the jump and the editor applies it after,   *)
(*     and before the jump's render receipt returns the editor's top is    *)
(*     the pre-jump one. Corrected: the report carries the absolute top    *)
(*     the frontend shows after the move, as scroll_to_line already does,  *)
(*     and the editor clamps it.                                           *)
(*   GoZeroesOffsetOnEcho: Go's reconcileScroll zeroes the whole offset    *)
(*     when the anchor moves and deletes an offset of zero. Corrected:     *)
(*     the frame acknowledges vertical reports by sequence, as             *)
(*     horizontal_pan_ack does, and Go draws the target of its newest      *)
(*     report the frame has not acknowledged.                              *)
(*   SwiftCountsUnconfirmedLines: Swift infers acknowledgement from anchor *)
(*     movement (reconcileUnconfirmedLines with the sign-flip clamp in     *)
(*     reconciledUnconfirmedLines, a settle that ends at zero, the rubber  *)
(*     band and edge ticks that are sent but not counted). Corrected: as   *)
(*     for Go.                                                             *)
(*   NewGestureDropsLines: handleTrackpadScroll resets reconciliation when *)
(*     a gesture starts on an unwrapped pane. Corrected: it keeps it.      *)
(*   LayoutResetDropsLines: a new layout generation discards local motion  *)
(*     still in flight (a resize mid-scroll snaps back). Corrected: keep   *)
(*     unacknowledged reports; an unwrapped row-count change moves no row. *)
(*   SwiftDropsGestureTail: after any reset Swift ignores the rest of the  *)
(*     gesture while Go keeps scrolling. Corrected: keep the gesture.      *)
(*   EditKeepsTopLine: #4548, an edit above the view keeps the top's line  *)
(*     number, so the text slides. Corrected: shift the top, the cursor    *)
(*     and the detachment point by the edit's line delta, and always       *)
(*     record the shifted top as an echo, so it is not an authoritative    *)
(*     move.                                                               *)
(*   With absolute reports a target goes stale when lines change above it.*)
(*     Corrected (part of the absolute-report fix): each report carries    *)
(*     the buffer version it was measured against, the BEAM rebases it     *)
(*     through the edits since then, and frontends rebase their            *)
(*     unacknowledged targets when an edit frame arrives.                  *)
(*                                                                         *)
(* Today's frontend rules (GoZeroesOffsetOnEcho,                           *)
(* SwiftCountsUnconfirmedLines) exist only with today's relative reports,  *)
(* so their findings configs also set WheelReportIsRelative. They always   *)
(* discard local motion on a reset; LayoutResetDropsLines applies to the   *)
(* corrected acknowledgement rule. Every frontend rule discards local       *)
(* motion on an authoritative reset, which the rules allow.                *)
(*                                                                         *)
(* Historical bugs, switched on by constants for specs/scroll/bugs/*.cfg   *)
(* on top of the corrected rules:                                          *)
(*   Bug3282: a Swift draw during a live gesture keeps its local offset    *)
(*            relative to the frame before the one it draws, so an         *)
(*            acknowledged line is counted twice (fixed by #3397).         *)
(*   Bug4669: the BEAM's wheel limit is the last full page while the       *)
(*            frontends let the last line reach the top (fixed by #4680).  *)
(*   Bug4419: an authoritative jump keeps the wheel's detachment, so a     *)
(*            jump to a cursor that is already there does not follow it    *)
(*            (fixed by #4420).                                            *)
(*                                                                         *)
(* Guards for the model's own checks (specs/scroll/bugs/guard-*.cfg): each *)
(* removes one piece of a candidate fix, so the rules must fail. The       *)
(* direction and text checks exempt only frames a ghost marks as a user     *)
(* jump (jn) or a resize that forces the top to follow the cursor, never    *)
(* the renderer's own scroll_seq bump, so these guards stay meaningful.    *)
(***************************************************************************)
EXTENDS Integers, Sequences, TLC

CONSTANTS
    N0,           \* lines in the buffer at the start
    InitTops,     \* top lines the pane may start at
    RowsA,        \* viewport rows at the start
    RowsB,        \* viewport rows after a resize
    Margin,       \* the scroll_margin option
    MaxDelta,     \* the most lines one wheel report may carry
    MaxWheel,     \* wheel, trackpad and mouse-tick reports in a run
    MaxGestures,  \* trackpad gestures in a run
    MaxJumps,     \* keyboard jumps in a run
    MaxEdits,     \* edits above the view in a run
    MaxResizes,   \* resizes in a run
    MaxEvents,    \* jumps, edits and resizes together in a run
    \* today's behaviour (TRUE) or the corrected rule (FALSE), one per finding
    WheelReportIsRelative, GoZeroesOffsetOnEcho, SwiftCountsUnconfirmedLines,
    NewGestureDropsLines, LayoutResetDropsLines, SwiftDropsGestureTail,
    EditKeepsTopLine,
    \* TRUE when the buffer's text ends with a newline, so its last line is the
    \* empty line after it, which is not a line of text (#4687)
    FinalNewline,
    \* historical bugs
    Bug3282, Bug4669, Bug4419,
    \* guards for the model's own checks: each removes one piece of a candidate
    \* fix, and specs/scroll/bugs/guard-*.cfg asserts the rules then fail
    GuardEditEchoNone, GuardSettleIgnoresEcho, GuardFrontendNoRebase, GuardBeamNoRebase

NONE == -1
NoObs == [top |-> NONE, fresh |-> FALSE, ver |-> NONE]
Deltas == {d \in -MaxDelta..MaxDelta : d # 0}
FEs == {"swift", "go"}

Min(a, b) == IF a < b THEN a ELSE b
Max(a, b) == IF a > b THEN a ELSE b
Clamp(x, lo, hi) == Max(lo, Min(x, hi))
Sign(x) == IF x > 0 THEN 1 ELSE IF x < 0 THEN -1 ELSE 0

\* The last line a top may name: the end of the BEAM's valid range of tops
\* (Viewport.settle_followed_top/4 and the layout_anchor clamp).
LastRow(n) == Max(n - 1, 0)
\* RenderSnapshot.last_text_line/1: a final newline ends the last line instead
\* of starting another, so the empty line after it is not a line of text.
LastText(n) == IF FinalNewline /\ n > 1 THEN n - 2 ELSE LastRow(n)
\* Viewport.last_scroll_top/3: the last line of text may come to the top of
\* the pane, or further down when the lines from it do not fit the pane.
LastTop(n, rows) == Max(LastText(n), n - rows)
\* The top the BEAM lets a wheel report reach. Bug4669 restores the last full page.
BeamLimit(n, rows) == IF Bug4669 THEN Max(n - rows, 0) ELSE LastTop(n, rows)
\* Viewport.scroll_top/3: a scroll stops at the limit, and never pulls back a top
\* already past it, which following the cursor in a short pane can leave.
ScrollTo(x, t, lim) == Clamp(x, 0, Max(lim, t))

\* Viewport.scroll_to_cursor/3 (adjust_top) then Viewport.settle_followed_top/4.
Follow(t, c, rows, n) ==
    LET m == Min(Margin, (rows - 1) \div 2)
        f == IF c < t + m THEN Max(c - m, 0)
             ELSE IF c >= t + rows - m THEN c - rows + 1 + m
             ELSE t
        bottom == Max(n - rows, 0)
        s == IF f > t THEN Min(f, Max(t, bottom)) ELSE f
    IN Min(s, LastRow(n))

\* BufferPrefetch.scroll_window: follow the cursor unless a wheel detached the
\* view at this cursor position (RenderWindow.scroll_follow_cursor?), then clamp
\* the top to the end of the buffer (layout_anchor).
Resolve(s) ==
    LET n == Len(s.buf)
        t == IF s.detach = NONE \/ s.detach # s.cursor
             THEN Follow(s.top, s.cursor, s.rows, n)
             ELSE s.top
    IN Min(t, LastRow(n))

RECURSIVE ApplyAll(_, _, _)
ApplyAll(t, ds, lim) ==
    IF ds = <<>> THEN t ELSE ApplyAll(ScrollTo(t + Head(ds), t, lim), Tail(ds), lim)

\* The edit log holds each edit above the view as <<line, +1 or -1>>; a
\* frame's and a report's version is the number of edits it reflects.
\* Shifting a line through one edit, as BeamEdit shifts the top.
ShiftLine(x, e) == IF x < e[1] THEN x ELSE Max(x + e[2], 0)
RECURSIVE ShiftThrough(_, _)
ShiftThrough(x, es) == IF es = <<>> THEN x ELSE ShiftThrough(ShiftLine(x, Head(es)), Tail(es))

InsertAt(s, i, x) == SubSeq(s, 1, i) \o <<x>> \o SubSeq(s, i + 1, Len(s))
RemoveAt(s, i) == SubSeq(s, 1, i) \o SubSeq(s, i + 2, Len(s))

VARIABLES
    \* BEAM editor (MingaEditor.Window fields)
    buf, top, cursor, detach, echo, auth, rows, wheelsDone, jumpTarget, edits,
    \* ghost: user jumps the BEAM has handled
    gj,
    \* renderer (WindowCache scroll_seq baselines, layout generation)
    snaps, lastAnchor, lastAuth, seq, lgen, lastRows, obs,
    \* channels: ordered input to the BEAM, frames to the frontends
    inbox, fq,
    \* each frontend's committed frame and drawn top line
    com, shown,
    \* Swift today: scrollUnconfirmedLines, scrollLastConfirmedAnchor, phase
    unc, lastConf, phase, alive,
    \* Go today: presentationScroll.rowOffset
    gOff,
    \* corrected rule: each report's target as this frontend computed it, the
    \* report before which local motion was discarded, and the acknowledgement
    \* and frame top the last draw measured the target against
    tgt, base, ackUsed, ackTop,
    \* user and checking state
    ug, budget, wheelLog, dirF, backstep, textSlide, diverged

beamVars == <<buf, top, cursor, detach, echo, auth, rows, wheelsDone, jumpTarget, edits, gj>>
rendVars == <<snaps, lastAnchor, lastAuth, seq, lgen, lastRows, obs>>
swiftVars == <<unc, lastConf, phase, alive>>
ackVars == <<tgt, base, ackUsed, ackTop>>
userVars == <<ug, budget, wheelLog>>
checkVars == <<dirF, backstep, textSlide, diverged>>
vars == <<beamVars, rendVars, inbox, fq, com, shown, swiftVars, gOff, ackVars, userVars, checkVars>>

-----------------------------------------------------------------------------
(* Displayed top line for each frontend.                                   *)

\* The last top both frontends let local motion reach: the BEAM's limit for
\* the frame's lines and rows, or a committed anchor past it, which still
\* paints where the BEAM put it (Swift residentMaxTop, Go documentLastTop and
\* residentScroll.top).
FeLimit(fe, f) == Max(LastTop(Len(f.buf), f.rows), f.top)

\* boundedScrollOffset with presentationScrollBounds for a resident store:
\* from 0 to residentMaxTop.
SwiftTop(f, u) == Clamp(f.top + u, 0, FeLimit("swift", f))

\* residentScroll.top.
GoTop(f, o) == Clamp(f.top + o, 0, FeLimit("go", f))

FeTop(fe, f, o) == IF fe = "swift" THEN SwiftTop(f, o) ELSE GoTop(f, o)

\* The corrected rule: the target of the newest report the frame has not
\* acknowledged (a) and no reset discarded (b), or the committed top. at is
\* the frame top the target is measured against; it is f.top except under
\* Bug3282, which keeps the offset from an older frame (with relative reports
\* Bug3282 replays reports the frame already acknowledged).
\* With today's relative reports the corrected rule instead replays, on the
\* committed top, the line deltas of those reports, clamping each step as the
\* BEAM does. An absolute target is rebased through the edits between the
\* version it was measured against and the frame's.
Rebase(t, v, w) == ShiftThrough(t, SubSeq(edits, v + 1, w))

AckTop(fe, f, a, b, at) ==
    LET k == Max(a, b)
    IN IF WheelReportIsRelative
       THEN ApplyAll(f.top, [i \in 1..(Len(wheelLog) - k) |-> wheelLog[k + i].d], FeLimit(fe, f))
       ELSE IF Len(tgt[fe]) > k
       THEN LET e == tgt[fe][Len(tgt[fe])]
            IN Clamp(f.top + (IF GuardFrontendNoRebase THEN e.t ELSE Rebase(e.t, e.v, f.ver)) - at, 0, FeLimit(fe, f))
       ELSE f.top

\* reconciledUnconfirmedLines: subtract, and clamp to 0 on a sign flip.
Reconciled(cur, d) ==
    IF d = 0 THEN cur
    ELSE LET nx == cur - d
         IN IF cur >= 0 /\ nx < 0 THEN 0
            ELSE IF cur <= 0 /\ nx > 0 THEN 0
            ELSE nx

\* reconcileUnconfirmedLines against anchor a. Returns <<unconfirmed, lastConfirmed>>.
\* Without folds an anchor's visible rank is its line (wheelAnchorDelta).
Reconcile(u, lc, a) ==
    IF lc = NONE \/ lc = a THEN <<u, a>> ELSE <<Reconciled(u, a - lc), a>>

-----------------------------------------------------------------------------
(* Initial state: everything at rest, both frontends showing the frame.    *)

Snapshot(b, t, c, d, e, a, r, w, j, v, n) ==
    [buf |-> b, top |-> t, cursor |-> c, detach |-> d, echo |-> e,
     auth |-> a, rows |-> r, acked |-> w, jt |-> j, ver |-> v, jn |-> n]

Init ==
    /\ buf = [i \in 1..N0 |-> i]
    /\ rows = RowsA
    /\ top \in {t \in InitTops : t <= BeamLimit(N0, RowsA)}
    \* At the first line or the last (where gg or G finds it already), or on screen.
    /\ cursor \in {0, N0 - 1, top}
    \* A cursor off screen means an earlier wheel scroll detached the view there.
    /\ \/ /\ top <= cursor /\ cursor < top + RowsA
          /\ detach = NONE /\ echo = NONE
          /\ Follow(top, cursor, RowsA, N0) = top
       \/ /\ ~(top <= cursor /\ cursor < top + RowsA)
          /\ detach = cursor /\ echo = top
    /\ auth = 0 /\ wheelsDone = 0 /\ jumpTarget = NONE
    /\ snaps = <<>> /\ obs = NoObs
    /\ lastAnchor = top /\ lastAuth = 0 /\ seq = 0 /\ lgen = 0 /\ lastRows = RowsA
    /\ inbox = <<>>
    /\ fq = <<>>
    /\ com = [fe \in FEs |-> [top |-> top, seq |-> 0, lgen |-> 0, buf |-> buf,
                               rows |-> RowsA, acked |-> 0, ver |-> 0, jn |-> 0, cur |-> cursor]]
    /\ edits = <<>>
    /\ gj = 0
    /\ shown = [fe \in FEs |-> top]
    /\ unc = 0 /\ lastConf = NONE /\ phase = "idle" /\ alive = FALSE
    /\ gOff = 0
    /\ tgt = [fe \in FEs |-> <<>>]
    /\ base = [fe \in FEs |-> 0]
    /\ ackTop = [fe \in FEs |-> top]
    /\ ackUsed = [fe \in FEs |-> 0]
    /\ ug = FALSE
    /\ budget = [wheel |-> 0, gesture |-> 0, jump |-> 0, edit |-> 0, resize |-> 0]
    /\ wheelLog = <<>>
    /\ dirF = [fe \in FEs |-> 0]
    /\ backstep = [fe \in FEs |-> FALSE]
    /\ textSlide = [fe \in FEs |-> FALSE]
    /\ diverged = FALSE

-----------------------------------------------------------------------------
(* The user. Every input reaches both frontends, so their rules are        *)
(* compared on the same input.                                             *)

Events == budget.jump + budget.edit + budget.resize

\* A move of fe's drawn top from old to new against the user's last direction.
Against(fe, old, new) == (new - old) * dirF[fe] < 0

\* One wheel report as each frontend handles it. trackpad: inside a gesture.
\* Both frontends send the report; the model's one BEAM handles Go's copy.
Wheel(d, trackpad) ==
    /\ budget' = [budget EXCEPT !.wheel = @ + 1]
    /\ dirF' = [fe \in FEs |-> Sign(d)]
    /\ LET fs == com["swift"]
           fg == com["go"]
           \* Swift's gesture is gone after a reset when it drops the tail.
           sTakes == ~trackpad \/ alive
           \* --- Swift today (applyVerticalTrackpadDelta, seedDiscreteScrollAnimation)
           r == Reconcile(unc, lastConf, fs.top)
           \* the rubber band takes motion at an edge and zeroes the count
           elastic == (d > 0 /\ fs.top >= FeLimit("swift", fs)) \/ (d < 0 /\ fs.top <= 0)
           settling == phase = "settle"
           u0 == IF settling THEN unc ELSE 0
           lc0 == IF settling THEN lastConf ELSE NONE
           \* discreteTickSeedsPrediction reads the committed frame
           seeds == (d < 0 /\ fs.top > 0) \/ (d > 0 /\ fs.top < FeLimit("swift", fs))
           sUnc == IF trackpad THEN (IF elastic THEN 0 ELSE r[1] + d)
                   ELSE (IF seeds THEN u0 + d ELSE u0)
           sLc == IF trackpad THEN r[2]
                  ELSE (IF seeds /\ lc0 = NONE THEN fs.top ELSE lc0)
           sPhase == IF trackpad THEN phase ELSE (IF seeds THEN "settle" ELSE phase)
           \* --- Go today (previewVerticalScroll)
           g2 == GoTop(fg, GoTop(fg, gOff) - fg.top + d) - fg.top
           \* --- corrected rule: move on from the drawn top; that is the target
           sNew == IF SwiftCountsUnconfirmedLines THEN SwiftTop(fs, sUnc)
                   ELSE Clamp(AckTop("swift", fs, fs.acked, base["swift"], fs.top) + d, 0, FeLimit("swift", fs))
           gNew == IF GoZeroesOffsetOnEcho THEN GoTop(fg, g2)
                   ELSE Clamp(AckTop("go", fg, fg.acked, base["go"], fg.top) + d, 0, FeLimit("go", fg))
       IN /\ inbox' = Append(inbox, [kind |-> "wheel", d |-> d, t |-> gNew, v |-> fg.ver])
          /\ wheelLog' = Append(wheelLog, [d |-> d, t |-> gNew, v |-> fg.ver])
          \* With absolute targets the two frontends must agree on the target.
          /\ diverged' = (diverged \/ ~sTakes \/ (~WheelReportIsRelative /\ sNew # gNew))
          /\ IF SwiftCountsUnconfirmedLines /\ sTakes
             THEN /\ unc' = sUnc /\ lastConf' = sLc /\ phase' = sPhase
             ELSE UNCHANGED <<unc, lastConf, phase>>
          /\ gOff' = IF GoZeroesOffsetOnEcho THEN g2 ELSE gOff
          /\ tgt' = [swift |-> Append(tgt["swift"], [t |-> IF sTakes THEN sNew ELSE shown["swift"], v |-> fs.ver]),
                     go |-> Append(tgt["go"], [t |-> gNew, v |-> fg.ver])]
          /\ ackUsed' = [swift |-> fs.acked, go |-> fg.acked]
          /\ ackTop' = [swift |-> fs.top, go |-> fg.top]
          /\ shown' = [swift |-> IF sTakes THEN sNew ELSE shown["swift"], go |-> gNew]
    /\ UNCHANGED <<beamVars, rendVars, fq, com, alive, base, ug, backstep, textSlide>>

UserWheel(d) == ug /\ budget.wheel < MaxWheel /\ Wheel(d, TRUE)

\* A mouse-wheel tick outside a trackpad gesture.
UserTick(d) == ~ug /\ budget.wheel < MaxWheel /\ d \in {-1, 1} /\ Wheel(d, FALSE)

\* Fingers touch the trackpad.
UserBegin ==
    /\ ~ug /\ budget.gesture < MaxGestures
    /\ budget' = [budget EXCEPT !.gesture = @ + 1]
    /\ ug' = TRUE
    /\ phase' = "live" /\ alive' = TRUE
    /\ LET fs == com["swift"]
           keepsToday == ~NewGestureDropsLines
           \* today: resetScrollReconciliation for an unwrapped pane
           u2 == IF keepsToday THEN unc ELSE 0
           lc2 == IF keepsToday /\ lastConf # NONE THEN lastConf
                  ELSE IF keepsToday THEN fs.top ELSE NONE
           b2 == IF NewGestureDropsLines THEN Len(wheelLog) ELSE base["swift"]
           new == IF SwiftCountsUnconfirmedLines THEN SwiftTop(fs, u2)
                  ELSE AckTop("swift", fs, ackUsed["swift"], b2, ackTop["swift"])
       IN /\ unc' = IF SwiftCountsUnconfirmedLines THEN u2 ELSE unc
          /\ lastConf' = IF SwiftCountsUnconfirmedLines THEN lc2 ELSE lastConf
          /\ base' = [base EXCEPT !["swift"] = b2]
          /\ shown' = [shown EXCEPT !["swift"] = new]
          /\ backstep' = [backstep EXCEPT !["swift"] = @ \/ Against("swift", shown["swift"], new)]
    /\ UNCHANGED <<beamVars, rendVars, inbox, fq, com, gOff, tgt, ackUsed, ackTop, wheelLog, dirF, textSlide, diverged>>

\* The gesture and its momentum end. Unconfirmed lines keep settling.
UserEnd ==
    /\ ug
    /\ ug' = FALSE
    /\ IF SwiftCountsUnconfirmedLines /\ alive
       THEN IF unc # 0
            THEN /\ phase' = "settle"
                 /\ lastConf' = IF lastConf = NONE THEN com["swift"].top ELSE lastConf
                 /\ unc' = unc
            ELSE /\ phase' = "idle" /\ lastConf' = NONE /\ unc' = 0
       ELSE /\ phase' = IF SwiftCountsUnconfirmedLines THEN phase ELSE "idle"
            /\ UNCHANGED <<lastConf, unc>>
    /\ alive' = FALSE
    /\ UNCHANGED <<beamVars, rendVars, inbox, fq, com, shown, gOff, ackVars, budget, wheelLog, checkVars>>

\* A keyboard jump: gg or G.
UserJump(target) ==
    /\ budget.jump < MaxJumps /\ Events < MaxEvents
    /\ budget' = [budget EXCEPT !.jump = @ + 1]
    /\ inbox' = Append(inbox, [kind |-> "jump", d |-> target])
    /\ UNCHANGED <<beamVars, rendVars, fq, com, shown, swiftVars, gOff, ackVars, ug, wheelLog, checkVars>>

\* The frontend's row fit changes and it reports its grid.
UserResize ==
    /\ budget.resize < MaxResizes /\ Events < MaxEvents
    /\ budget' = [budget EXCEPT !.resize = @ + 1]
    /\ inbox' = Append(inbox, [kind |-> "resize", d |-> 0])
    /\ UNCHANGED <<beamVars, rendVars, fq, com, shown, swiftVars, gOff, ackVars, ug, wheelLog, checkVars>>

-----------------------------------------------------------------------------
(* The BEAM editor process. Every handled input submits a render.          *)

Submit(b, t, c, d, e, a, r, w, j, v, n) ==
    /\ snaps' = Append(snaps, Snapshot(b, t, c, d, e, a, r, w, j, v, n))
    \* A newer render intent makes any receipt still on its way stale.
    /\ obs' = IF obs = NoObs THEN obs ELSE [obs EXCEPT !.fresh = FALSE]

feVars == <<fq, com, shown, swiftVars, gOff, ackVars>>

BeamWheel ==
    /\ inbox # <<>> /\ Head(inbox).kind = "wheel"
    /\ LET \* today the line delta moves the editor's own top, which a jump's
           \* cursor follow reaches only through the render receipt
           t == IF WheelReportIsRelative
                THEN ScrollTo(top + Head(inbox).d, top, BeamLimit(Len(buf), rows))
                ELSE ScrollTo(IF GuardBeamNoRebase THEN Head(inbox).t ELSE Rebase(Head(inbox).t, Head(inbox).v, Len(edits)),
                              top, BeamLimit(Len(buf), rows))
       IN /\ top' = t /\ echo' = t /\ detach' = cursor
          /\ wheelsDone' = wheelsDone + 1 /\ jumpTarget' = NONE
          /\ Submit(buf, t, cursor, cursor, t, auth, rows, wheelsDone + 1, NONE, Len(edits), gj)
    /\ inbox' = Tail(inbox)
    /\ UNCHANGED <<gj, edits, buf, cursor, auth, rows, lastAnchor, lastAuth, seq, lgen, lastRows,
                   feVars, userVars, checkVars>>

BeamJump ==
    /\ inbox # <<>> /\ Head(inbox).kind = "jump"
    /\ LET c == Min(Head(inbox).d, Len(buf) - 1)
           d2 == IF Bug4419 THEN detach ELSE NONE
           e2 == IF Bug4419 THEN echo ELSE NONE
       IN /\ cursor' = c /\ auth' = auth + 1 /\ detach' = d2 /\ echo' = e2
          /\ jumpTarget' = c /\ gj' = gj + 1
          /\ Submit(buf, top, c, d2, e2, auth + 1, rows, wheelsDone, c, Len(edits), gj + 1)
    /\ inbox' = Tail(inbox)
    /\ UNCHANGED <<edits, buf, top, rows, wheelsDone, lastAnchor, lastAuth, seq, lgen, lastRows,
                   feVars, userVars, checkVars>>

BeamResize ==
    /\ inbox # <<>> /\ Head(inbox).kind = "resize"
    /\ LET r == IF rows = RowsA THEN RowsB ELSE RowsA
       IN /\ rows' = r
          /\ Submit(buf, top, cursor, detach, echo, auth, r, wheelsDone, jumpTarget, Len(edits), gj)
    /\ inbox' = Tail(inbox)
    /\ UNCHANGED <<gj, edits, buf, top, cursor, detach, echo, auth, wheelsDone, jumpTarget,
                   lastAnchor, lastAuth, seq, lgen, lastRows,
                   feVars, userVars, checkVars>>

\* An edit made elsewhere inserts or deletes one line above the view. Today
\* the viewport and the cursor keep their line numbers, as in #4548's
\* reproduction. The corrected rule shifts the top, the cursor and the wheel's
\* detachment point with the text, and records the shifted top as an echo.
\* jumpTarget is a checking ghost for the line a jump went to; it moves with
\* its text.
BeamEdit ==
    /\ budget.edit < MaxEdits /\ Events < MaxEvents
    \* Above the view: above the editor's top, the top its next render resolves
    \* to, and the top each frontend draws. An edit inside a view the user has
    \* scrolled locally, or that a jump is about to show, is out of scope.
    /\ \E p \in 0..(Min(Min(top, Resolve(Snapshot(buf, top, cursor, detach, echo, auth, rows, wheelsDone, jumpTarget, Len(edits), gj))),
                         Min(shown["swift"], shown["go"])) - 1),
          insert \in BOOLEAN :
        LET b == IF insert THEN InsertAt(buf, p, 100 + budget.edit) ELSE RemoveAt(buf, p)
            sh == IF insert THEN 1 ELSE -1
            Shift(x) == IF EditKeepsTopLine \/ x = NONE \/ x < p THEN x ELSE Max(x + sh, 0)
            t == Shift(top)
            c == IF EditKeepsTopLine THEN cursor ELSE Min(Shift(cursor), Len(b) - 1)
            d == Shift(detach)
            j == IF jumpTarget = NONE THEN NONE ELSE Min(Shift(jumpTarget), Len(b) - 1)
            \* GuardEditEchoNone restores the earlier guard that kept an unset echo.
            e == IF EditKeepsTopLine \/ (GuardEditEchoNone /\ echo = NONE) THEN echo ELSE t
        IN /\ c < Len(b)
           /\ buf' = b /\ top' = t /\ cursor' = c /\ detach' = d /\ echo' = e
           /\ jumpTarget' = j
           /\ edits' = Append(edits, <<p, sh>>)
           /\ Submit(b, t, c, d, e, auth, rows, wheelsDone, j, Len(edits) + 1, gj)
    /\ budget' = [budget EXCEPT !.edit = @ + 1]
    /\ UNCHANGED <<gj, auth, rows, wheelsDone,
                   lastAnchor, lastAuth, seq, lgen, lastRows, inbox,
                   feVars, ug, wheelLog, checkVars>>

\* A render receipt writes the resolved viewport back only at the current
\* document sequence, and only if no newer render intent superseded it.
Observe ==
    /\ obs # NoObs
    /\ top' = IF obs.fresh /\ obs.ver = Len(edits) THEN obs.top ELSE top
    /\ obs' = NoObs
    /\ UNCHANGED <<gj, edits, buf, cursor, detach, echo, auth, rows, wheelsDone, jumpTarget,
                   snaps, lastAnchor, lastAuth, seq, lgen, lastRows,
                   inbox, feVars, userVars, checkVars>>

-----------------------------------------------------------------------------
(* The renderer.                                                           *)

Render ==
    /\ snaps # <<>>
    /\ LET s == Head(snaps)
           t == Resolve(s)
           authMove == s.auth # lastAuth
           anchorMove == lastAnchor # NONE /\ t # lastAnchor /\ (GuardSettleIgnoresEcho \/ t # s.echo)
           seq2 == IF authMove \/ anchorMove THEN seq + 1 ELSE seq
           lgen2 == IF s.rows # lastRows THEN lgen + 1 ELSE lgen
           frame == [top |-> t, seq |-> seq2, lgen |-> lgen2, buf |-> s.buf,
                     rows |-> s.rows, acked |-> s.acked, ver |-> s.ver, jn |-> s.jn, cur |-> s.cursor]
       IN /\ seq' = seq2 /\ lastAnchor' = t /\ lastAuth' = s.auth
          /\ lgen' = lgen2 /\ lastRows' = s.rows
          /\ fq' = Append(fq, frame)
          \* Only the newest receipt can be fresh, so older ones need no queue.
          /\ obs' = [top |-> t, fresh |-> Len(snaps) = 1, ver |-> s.ver]
          /\ snaps' = Tail(snaps)
    /\ UNCHANGED <<beamVars, inbox, com, shown, swiftVars, gOff, ackVars, userVars, checkVars>>

Coalesce ==
    /\ Len(snaps) > 1
    /\ snaps' = Tail(snaps)
    /\ UNCHANGED <<beamVars, lastAnchor, lastAuth, seq, lgen, lastRows, obs,
                   inbox, feVars, userVars, checkVars>>

-----------------------------------------------------------------------------
(* The frontends receive and draw frames.                                  *)

\* Where the line drawn at top t of buffer b sits in buffer nb, or t when an
\* edit deleted it.
Rebased(b, nb, t) ==
    LET at == {i \in 1..Len(nb) : nb[i] = b[t + 1]}
    IN IF at = {} THEN t ELSE (CHOOSE i \in at : TRUE) - 1

\* Whether frame f moved the text at fe's drawn top line (#4548): an edit may
\* renumber the top, but the line the user was looking at stays on top. A
\* line the edit deleted cannot stay, so only surviving lines count.
Survives(b, nb, t) == \E i \in 1..Len(nb) : nb[i] = b[t + 1]

Slid(prev, f, oldTop, newTop) ==
    /\ prev.buf # f.buf
    /\ Survives(prev.buf, f.buf, oldTop)
    /\ Rebased(prev.buf, f.buf, oldTop) # newTop

\* Both frontends draw each frame at the same moment, so they are compared on
\* the same input in the same order. Each frontend's rule is still checked
\* against every order of frames and input, because a frame can arrive
\* between any two inputs.
Receive ==
    /\ fq # <<>>
    /\ LET f == Head(fq)
           prev == com["swift"]
           \* CommandDispatcher.shouldResetScrollPresentation and reconcileScroll
           authReset == f.seq > prev.seq
           \* ghost: this frame carries a user jump the previous one did not
           jumpFrame == f.jn > prev.jn
           \* ghost geometry: the user shrank the pane so the cursor must be followed.
           \* A deliberate exemption for the documented resize-follows-cursor
           \* behaviour. findings/layout-reset-steps-back.cfg already tracks resets
           \* on resize and catches any widening of this to all resizes.
           followFrame == f.rows # prev.rows /\ Follow(prev.top, f.cur, f.rows, Len(f.buf)) # prev.top
           moveOK == jumpFrame \/ followFrame
           layoutReset == f.lgen # prev.lgen
           reset == authReset \/ layoutReset
           \* the corrected rule discards local motion only where today's reset does
           \* An authoritative reset discards local motion, as today; the rules allow
           \* it because the jump is authoritative.
           drops == authReset \/ (layoutReset /\ LayoutResetDropsLines)
           \* Swift's gesture ends on a reset when it drops the tail
           alive2 == IF reset /\ SwiftDropsGestureTail THEN FALSE ELSE alive
           \* --- Swift today
           reconciles == phase \in {"live", "settle"}
           r == IF reconciles THEN Reconcile(unc, lastConf, f.top) ELSE <<unc, lastConf>>
           settled == phase = "settle" /\ r[1] = 0
           u2 == IF reset THEN 0 ELSE r[1]
           sPhase == IF reset THEN (IF alive2 THEN "live" ELSE "idle")
                     ELSE IF settled THEN "idle" ELSE phase
           \* --- corrected rule; Bug3282 draws a live gesture with the last acknowledgement
           stale == Bug3282 /\ phase = "live"
           sAck == IF stale THEN ackUsed["swift"] ELSE f.acked
           sAt == IF stale THEN ackTop["swift"] ELSE f.top
           sBase == IF drops THEN Len(wheelLog) ELSE base["swift"]
           gBase == IF drops THEN Len(wheelLog) ELSE base["go"]
           \* --- Go today: any reset or a moved anchor drops the offset
           o2 == IF gOff = 0 \/ reset \/ f.top # prev.top THEN 0 ELSE gOff
           sNew == IF SwiftCountsUnconfirmedLines THEN SwiftTop(f, u2)
                   ELSE AckTop("swift", f, sAck, sBase, sAt)
           gNew == IF GoZeroesOffsetOnEcho THEN GoTop(f, o2)
                   ELSE AckTop("go", f, f.acked, gBase, f.top)
           new == [swift |-> sNew, go |-> gNew]
       IN /\ IF SwiftCountsUnconfirmedLines
             THEN /\ unc' = u2
                  /\ lastConf' = IF reset \/ settled THEN NONE ELSE r[2]
                  /\ phase' = sPhase
             ELSE UNCHANGED <<unc, lastConf, phase>>
          /\ alive' = alive2
          /\ gOff' = IF GoZeroesOffsetOnEcho THEN o2 ELSE gOff
          /\ base' = [swift |-> sBase, go |-> gBase]
          /\ ackUsed' = [swift |-> sAck, go |-> f.acked]
          /\ ackTop' = [swift |-> sAt, go |-> f.top]
          /\ shown' = new
          /\ dirF' = [fe \in FEs |-> IF moveOK THEN 0 ELSE dirF[fe]]
          \* An authoritative jump may move the view anywhere. Otherwise the view
          \* is measured in text: an edit may renumber the top line, and a top
          \* line the edit deleted has no text to keep.
          /\ backstep' = [fe \in FEs |-> backstep[fe] \/
                             (~moveOK /\ Survives(prev.buf, f.buf, shown[fe])
                              /\ Against(fe, Rebased(prev.buf, f.buf, shown[fe]), new[fe]))]
          /\ textSlide' = [fe \in FEs |-> textSlide[fe] \/
                              (~moveOK /\ Slid(prev, f, shown[fe], new[fe]))]
          /\ com' = [fe \in FEs |-> f]
          /\ fq' = Tail(fq)
    /\ UNCHANGED <<beamVars, rendVars, inbox, tgt, userVars, diverged>>

-----------------------------------------------------------------------------

Next ==
    \/ \E d \in Deltas : UserWheel(d)
    \/ \E d \in Deltas : UserTick(d)
    \/ UserBegin \/ UserEnd
    \/ \E t \in {0, N0 - 1} : UserJump(t)
    \/ UserResize
    \/ BeamWheel \/ BeamJump \/ BeamResize \/ BeamEdit \/ Observe
    \/ Render \/ Coalesce
    \/ Receive

Spec == Init /\ [][Next]_vars

-----------------------------------------------------------------------------
(* The rules (#4712 acceptance criterion 1).                               *)

\* Every message has been handled and every frame drawn.
Quiescent ==
    /\ inbox = <<>> /\ snaps = <<>> /\ obs = NoObs
    /\ fq = <<>>

\* The top the BEAM will commit once it has handled the reports sent past frame f.
Ideal(f) ==
    LET rs == SubSeq(wheelLog, f.acked + 1, Len(wheelLog))
        lim == BeamLimit(Len(f.buf), f.rows)
    IN IF WheelReportIsRelative
       THEN ApplyAll(f.top, [i \in 1..Len(rs) |-> rs[i].d], lim)
       ELSE IF rs = <<>> THEN f.top
       ELSE ScrollTo(Rebase(rs[Len(rs)].t, rs[Len(rs)].v, f.ver), f.top, lim)

\* The model's one BEAM handles the reports Go sends. When Swift ignores a
\* report (SwiftDropsGestureTail) the Swift rules no longer describe a real
\* run, so they stop applying; SameReports reports that instead. In Scroll.cfg
\* SameReports holds, so this never excludes a state there.
SwiftSent == ~diverged

\* 1. Once input stops and every frame has arrived, the frontend shows the
\*    BEAM's committed top line.
SwiftSettles == (SwiftSent /\ Quiescent) => shown["swift"] = top
GoSettles == Quiescent => shown["go"] = top

\* 2. The view never moves against the user's last scroll direction unless a
\*    newer authoritative jump arrives. What an edit does to the text on
\*    screen is TextStays below.
SwiftNoBackstep == SwiftSent => ~backstep["swift"]
GoNoBackstep == ~backstep["go"]

\* 3. No scroll movement is applied twice: the drawn top stays between the
\*    committed top and the top the BEAM will reach for the reports in flight.
NotPast(fe) ==
    LET f == com[fe]
        i == Ideal(f)
    IN Min(f.top, i) <= shown[fe] /\ shown[fe] <= Max(f.top, i)
SwiftNoDoubleCount == SwiftSent => NotPast("swift")
GoNoDoubleCount == NotPast("go")

\* 4. The view at rest never sits outside the BEAM's valid range of top lines.
InRange(fe) == Quiescent => 0 <= shown[fe] /\ shown[fe] <= LastRow(Len(buf))
SwiftInRange == SwiftSent => InRange("swift")
GoInRange == InRange("go")

\* 5. An authoritative jump wins over earlier local movement: at rest the
\*    jump's target line is on screen, unless a later wheel report moved on.
JumpShown(fe) ==
    (Quiescent /\ jumpTarget # NONE) =>
        shown[fe] <= jumpTarget /\ jumpTarget < shown[fe] + rows
SwiftJumpWins == SwiftSent => JumpShown("swift")
GoJumpWins == JumpShown("go")

\* Acceptance criterion 3: for the same input, Swift and Go send the same
\* reports and settle on the same top line.
SameReports == ~diverged
SameSettledTop == (Quiescent /\ SwiftSent) => shown["swift"] = shown["go"]

\* #4548: an edit above the view keeps the view on the same text.
SwiftTextStays == SwiftSent => ~textSlide["swift"]
GoTextStays == ~textSlide["go"]

=============================================================================
