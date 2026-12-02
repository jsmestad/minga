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
(*                 |   BufferScroll.advance_logical,                       *)
(*                 |   Window.scroll_buffer_viewport, mark_scroll_echo,    *)
(*                 |   record_scroll_event, Viewport.last_scroll_top       *)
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
(* Observe         | State.integrate_fresh_renderer_receipt ->             *)
(*                 |   RenderCorrelation.classify_receipt ->               *)
(*                 |   Session.State.observe_window -> Window.observe_render*)
(* Receive, Swift  | CommandDispatcher.shouldResetScrollPresentation,      *)
(*   half          |   MingaApp scrollPresentationReset ->                 *)
(*                 |   EditorNSView.resetScrollPresentation; then the draw *)
(*                 |   prepareLocalScrollPresentationForDraw ->            *)
(*                 |   advancePresentationScrollAnimation ->               *)
(*                 |   reconcileUnconfirmedLines,                          *)
(*                 |   reconciledUnconfirmedLines, boundedScrollOffset,    *)
(*                 |   WindowContent.residentMaxTop                        *)
(* Receive, Go     | model.go reconcilePresentationScroll ->               *)
(*   half          |   local_presentation.go reconcileScroll;              *)
(*                 |   render_content.go presentationSourceStart,          *)
(*                 |   unwrappedResidentScroll, residentScroll.top         *)
(*                                                                         *)
(* Both frontends draw each frame in the same step, so they are compared   *)
(* on the same input in the same order (acceptance criterion 3). Each      *)
(* frontend is still checked against every order of frames and input.     *)
(*                                                                         *)
(* Historical bugs, switched on by constants for specs/scroll/bugs/*.cfg:  *)
(*   Bug3282: a Swift draw during a live gesture does not reconcile the    *)
(*            unconfirmed lines against the frame it draws, so an          *)
(*            acknowledged line is counted twice (fixed by #3397).         *)
(*   Bug4669: the BEAM's wheel limit is the last full page while the       *)
(*            frontends let the last line reach the top (fixed by #4680).  *)
(*   Bug4419: an authoritative jump keeps the wheel's detachment, so a     *)
(*            jump to a cursor that is already there does not follow it    *)
(*            (fixed by #4420).                                            *)
(*                                                                         *)
(* Counterexamples against today's design (specs/scroll/findings/*.cfg):  *)
(*   go-forgets-reports-in-flight: Go drops its whole offset on any        *)
(*     anchor move and deletes it at zero, so reports still in flight are  *)
(*     forgotten and the view steps back, then forward.                    *)
(*   swift-loses-lines: the sign-flip clamp in reconciledUnconfirmedLines, *)
(*     a settle or gesture end that stops at zero unconfirmed lines with   *)
(*     reports in flight, and reports Swift sends without counting (the   *)
(*     rubber band, a mouse tick at what it thinks is the edge).           *)
(*   swift-new-gesture-drops-lines: a new trackpad gesture on an unwrapped *)
(*     pane resets the unconfirmed lines still in flight.                  *)
(*   reset-forgets-later-motion: a jump's scroll_seq reset also discards   *)
(*     motion the user made after the jump.                                *)
(*   beam-scrolls-unobserved-top: a wheel report handled before the        *)
(*     render receipt of a jump moves the editor's pre-jump top.           *)
(*   layout-reset-steps-back: a resize snaps a scrolling view back (the    *)
(*     documented reset).                                                  *)
(*   frontends-send-different-reports: Swift ignores the rest of a gesture *)
(*     after a reset; Go keeps scrolling.                                  *)
(*   4548-edit-slides-text: #4548, an edit above the view slides the text. *)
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
    Bug3282, Bug4669, Bug4419

NONE == -1
NoObs == [top |-> NONE, fresh |-> FALSE]
Deltas == {d \in -MaxDelta..MaxDelta : d # 0}
FEs == {"swift", "go"}

Min(a, b) == IF a < b THEN a ELSE b
Max(a, b) == IF a > b THEN a ELSE b
Clamp(x, lo, hi) == Max(lo, Min(x, hi))
Sign(x) == IF x > 0 THEN 1 ELSE IF x < 0 THEN -1 ELSE 0

\* Viewport.last_scroll_top/1: the last line may come to the top of the pane.
LastTop(n) == Max(n - 1, 0)
\* The top the BEAM lets a wheel report reach. Bug4669 restores the last full page.
BeamLimit(n, rows) == IF Bug4669 THEN Max(n - rows, 0) ELSE LastTop(n)

\* Viewport.scroll_to_cursor/3 (adjust_top) then Viewport.settle_followed_top/4.
Follow(t, c, rows, n) ==
    LET m == Min(Margin, (rows - 1) \div 2)
        f == IF c < t + m THEN Max(c - m, 0)
             ELSE IF c >= t + rows - m THEN c - rows + 1 + m
             ELSE t
        bottom == Max(n - rows, 0)
        s == IF f > t THEN Min(f, Max(t, bottom)) ELSE f
    IN Min(s, LastTop(n))

\* BufferPrefetch.scroll_window: follow the cursor unless a wheel detached the
\* view at this cursor position (RenderWindow.scroll_follow_cursor?), then clamp
\* the top to the end of the buffer (layout_anchor).
Resolve(s) ==
    LET n == Len(s.buf)
        t == IF s.detach = NONE \/ s.detach # s.cursor
             THEN Follow(s.top, s.cursor, s.rows, n)
             ELSE s.top
    IN Min(t, LastTop(n))

RECURSIVE ApplyAll(_, _, _)
ApplyAll(t, ds, lim) ==
    IF ds = <<>> THEN t ELSE ApplyAll(Clamp(t + Head(ds), 0, lim), Tail(ds), lim)

RECURSIVE Sum(_)
Sum(ds) == IF ds = <<>> THEN 0 ELSE Head(ds) + Sum(Tail(ds))

InsertAt(s, i, x) == SubSeq(s, 1, i) \o <<x>> \o SubSeq(s, i + 1, Len(s))
RemoveAt(s, i) == SubSeq(s, 1, i) \o SubSeq(s, i + 2, Len(s))

VARIABLES
    \* BEAM editor (MingaEditor.Window fields)
    buf, top, cursor, detach, echo, auth, rows, wheelsDone, jumpTarget,
    \* renderer (WindowCache scroll_seq baselines, layout generation)
    snaps, lastAnchor, lastAuth, seq, lgen, lastRows, obs,
    \* channels: ordered input to the BEAM, frames to the frontends
    inbox, fq,
    \* each frontend's committed frame and drawn top line
    com, shown,
    \* Swift: scrollUnconfirmedLines, scrollLastConfirmedAnchor, gesture phase
    unc, lastConf, phase, alive,
    \* Go: presentationScroll.rowOffset
    gOff,
    \* user and checking state
    ug, budget, wheelLog, dirF, backstep, layoutBackstep, textSlide, diverged, clamped, sDropped, gDropped, sLost, staleBase, rDropped

beamVars == <<buf, top, cursor, detach, echo, auth, rows, wheelsDone, jumpTarget>>
rendVars == <<snaps, lastAnchor, lastAuth, seq, lgen, lastRows, obs>>
swiftVars == <<unc, lastConf, phase, alive>>
userVars == <<ug, budget, wheelLog>>
checkVars == <<dirF, backstep, layoutBackstep, textSlide, diverged, clamped, sDropped, gDropped, sLost, staleBase, rDropped>>
vars == <<beamVars, rendVars, inbox, fq, com, shown, swiftVars, gOff, userVars, checkVars>>

-----------------------------------------------------------------------------
(* Displayed top line for each frontend.                                   *)

\* boundedScrollOffset with presentationScrollBounds for a resident store:
\* from 0 to residentMaxTop, the last row at the top.
SwiftTop(f, u) == Clamp(f.top + u, 0, LastTop(Len(f.buf)))

\* residentScroll.top: a committed anchor past the limit still paints there.
GoTop(f, o) == Clamp(f.top + o, 0, Max(LastTop(Len(f.buf)), f.top))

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

\* Whether reconciling against anchor a throws motion away: the sign-flip clamp
\* in reconciledUnconfirmedLines forgets lines that are still in flight.
\* Reports sent after frame f that f does not yet reflect.
InFlight(f) == Len(wheelLog) > f.acked

ClampHit(u, lc, a) == lc # NONE /\ lc # a /\ Reconcile(u, lc, a)[1] # u - (a - lc)

-----------------------------------------------------------------------------
(* Initial state: everything at rest, both frontends showing the frame.    *)

Snapshot(b, t, c, d, e, a, r, w, j) ==
    [buf |-> b, top |-> t, cursor |-> c, detach |-> d, echo |-> e,
     auth |-> a, rows |-> r, acked |-> w, jt |-> j]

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
                               rows |-> RowsA, acked |-> 0]]
    /\ shown = [fe \in FEs |-> top]
    /\ unc = 0 /\ lastConf = NONE /\ phase = "idle" /\ alive = FALSE
    /\ gOff = 0
    /\ ug = FALSE
    /\ budget = [wheel |-> 0, gesture |-> 0, jump |-> 0, edit |-> 0, resize |-> 0]
    /\ wheelLog = <<>>
    /\ dirF = [fe \in FEs |-> 0]
    /\ backstep = [fe \in FEs |-> FALSE]
    /\ layoutBackstep = [fe \in FEs |-> FALSE]
    /\ textSlide = [fe \in FEs |-> FALSE]
    /\ diverged = FALSE
    /\ clamped = FALSE
    /\ sDropped = FALSE
    /\ gDropped = FALSE
    /\ sLost = FALSE
    /\ staleBase = FALSE
    /\ rDropped = FALSE

-----------------------------------------------------------------------------
(* The user. Every input reaches both frontends, so their rules are        *)
(* compared on the same input.                                             *)

\* Marks a move of fe's drawn top from old to new that goes against the user's
\* last scroll direction.
\* Where the line drawn at top line t of buffer b sits in buffer nb: an edit
\* above the view renumbers lines without moving the text on screen.
Rebased(b, nb, t) ==
    LET id == b[t + 1]
        at == {i \in 1..Len(nb) : nb[i] = id}
    IN IF at = {} THEN t ELSE (CHOOSE i \in at : TRUE) - 1

Events == budget.jump + budget.edit + budget.resize

Against(fe, old, new) == (new - old) * dirF[fe] < 0

\* A trackpad delta inside a gesture. Swift applies it only while its gesture
\* is alive; a reset kills the gesture and Swift ignores the rest of it, while
\* Go keeps scrolling (the two frontends then send different reports).
UserWheel(d) ==
    /\ ug /\ budget.wheel < MaxWheel
    /\ budget' = [budget EXCEPT !.wheel = @ + 1]
    /\ inbox' = Append(inbox, [kind |-> "wheel", d |-> d])
    /\ wheelLog' = Append(wheelLog, d)
    /\ dirF' = [fe \in FEs |-> Sign(d)]
    /\ LET fs == com["swift"]
           \* reconcile first, then count the sent lines as unconfirmed
           r == Reconcile(unc, lastConf, fs.top)
           \* presentationScrollTranslation: at an edge with no content beyond,
           \* the rubber band takes the motion and zeroes the unconfirmed lines
           elastic == (d > 0 /\ fs.top >= LastTop(Len(fs.buf))) \/ (d < 0 /\ fs.top <= 0)
           u2 == IF elastic THEN 0 ELSE r[1] + d
           fg == com["go"]
           g2 == GoTop(fg, GoTop(fg, gOff) - fg.top + d) - fg.top
           shownBefore == fs.top + r[1]
       IN /\ IF alive
             THEN /\ unc' = u2 /\ lastConf' = r[2]
                  /\ diverged' = diverged
                  \* Swift forgets or over-predicts lines: the sign-flip clamp,
                  \* the rubber band zeroing lines in flight, or lines counted
                  \* past the first or last top
                  /\ sLost' = (sLost \/ ClampHit(unc, lastConf, fs.top)
                                \/ elastic
                                \/ (~elastic /\ (shownBefore + d < 0 \/ shownBefore + d > LastTop(Len(fs.buf)))))
             ELSE /\ UNCHANGED <<unc, lastConf, sLost>>
                  /\ diverged' = TRUE
          /\ gOff' = g2
          \* Go deletes its offset at zero, forgetting reports still in flight, and
          \* sends a report it clamped and did not show
          /\ gDropped' = (gDropped \/ (g2 = 0 /\ Len(wheelLog) > fg.acked)
                           \/ GoTop(fg, g2) - GoTop(fg, gOff) # d)
          /\ shown' = [shown EXCEPT !["swift"] = IF alive THEN SwiftTop(fs, u2) ELSE @,
                                    !["go"] = GoTop(fg, g2)]
    /\ UNCHANGED <<beamVars, rendVars, fq, com, phase, alive, ug, backstep, layoutBackstep, textSlide, clamped, sDropped, staleBase, rDropped>>

\* A mouse-wheel tick outside a trackpad gesture.
UserTick(d) ==
    /\ ~ug /\ budget.wheel < MaxWheel /\ d \in {-1, 1}
    /\ budget' = [budget EXCEPT !.wheel = @ + 1]
    /\ inbox' = Append(inbox, [kind |-> "wheel", d |-> d])
    /\ wheelLog' = Append(wheelLog, d)
    /\ dirF' = [fe \in FEs |-> Sign(d)]
    /\ LET fs == com["swift"]
           settling == phase = "settle"
           \* a tick outside a running settle starts from no prediction
           u0 == IF settling THEN unc ELSE 0
           lc0 == IF settling THEN lastConf ELSE NONE
           \* discreteTickSeedsPrediction against the committed frame
           seeds == (d < 0 /\ fs.top > 0) \/ (d > 0 /\ fs.top < LastTop(Len(fs.buf)))
           u1 == IF seeds THEN u0 + d ELSE u0
           lc1 == IF seeds /\ lc0 = NONE THEN fs.top ELSE lc0
           fg == com["go"]
           g2 == GoTop(fg, GoTop(fg, gOff) - fg.top + d) - fg.top
           pt == fs.top + u0 + d
       IN /\ unc' = u1 /\ lastConf' = lc1
          \* the tick's edge check reads the committed top, not the shown one
          \* and a tick it does not count is still sent to the BEAM
          /\ sLost' = (sLost \/ ~seeds \/ ~(0 <= pt /\ pt <= LastTop(Len(fs.buf))))
          /\ gDropped' = (gDropped \/ (g2 = 0 /\ Len(wheelLog) > fg.acked)
                           \/ GoTop(fg, g2) - GoTop(fg, gOff) # d)
          /\ phase' = IF seeds THEN "settle" ELSE phase
          /\ gOff' = g2
          /\ shown' = [shown EXCEPT !["swift"] = SwiftTop(fs, u1), !["go"] = GoTop(fg, g2)]
    /\ UNCHANGED <<beamVars, rendVars, fq, com, alive, ug, backstep, layoutBackstep, textSlide, diverged, clamped, sDropped, staleBase, rDropped>>

\* Fingers touch the trackpad. For an unwrapped pane Swift starts the gesture
\* from no prediction, even if earlier lines are still unconfirmed.
UserBegin ==
    /\ ~ug /\ budget.gesture < MaxGestures
    /\ budget' = [budget EXCEPT !.gesture = @ + 1]
    /\ ug' = TRUE
    /\ unc' = 0 /\ lastConf' = NONE /\ phase' = "live" /\ alive' = TRUE
    \* the dropped lines are still on their way to the BEAM
    /\ sDropped' = (sDropped \/ InFlight(com["swift"]))
    /\ shown' = [shown EXCEPT !["swift"] = SwiftTop(com["swift"], 0)]
    /\ backstep' = [backstep EXCEPT !["swift"] =
                        @ \/ Against("swift", shown["swift"], SwiftTop(com["swift"], 0))]
    /\ UNCHANGED <<beamVars, rendVars, inbox, fq, com, gOff, wheelLog, dirF, layoutBackstep, textSlide, diverged, clamped, gDropped, sLost, staleBase, rDropped>>

\* The gesture and its momentum end. Unconfirmed lines keep settling.
UserEnd ==
    /\ ug
    /\ ug' = FALSE
    /\ IF alive
       THEN IF unc # 0
            THEN /\ phase' = "settle"
                 /\ lastConf' = IF lastConf = NONE THEN com["swift"].top ELSE lastConf
                 /\ unc' = unc
            ELSE /\ phase' = "idle" /\ lastConf' = NONE /\ unc' = 0
       ELSE UNCHANGED <<phase, lastConf, unc>>
    \* with no unconfirmed lines left Swift stops reconciling, even if a
    \* reversal left reports in flight
    /\ sLost' = (sLost \/ (alive /\ unc = 0 /\ InFlight(com["swift"])))
    /\ alive' = FALSE
    /\ UNCHANGED <<beamVars, rendVars, inbox, fq, com, shown, gOff, budget, wheelLog, dirF, backstep, layoutBackstep, textSlide, diverged, clamped,
                   sDropped, gDropped, staleBase, rDropped>>

\* A keyboard jump: gg or G.
UserJump(target) ==
    /\ budget.jump < MaxJumps /\ Events < MaxEvents
    /\ budget' = [budget EXCEPT !.jump = @ + 1]
    /\ inbox' = Append(inbox, [kind |-> "jump", d |-> target])
    /\ UNCHANGED <<beamVars, rendVars, fq, com, shown, swiftVars, gOff, ug, wheelLog, checkVars>>

\* The frontend's row fit changes and it reports its grid.
UserResize ==
    /\ budget.resize < MaxResizes /\ Events < MaxEvents
    /\ budget' = [budget EXCEPT !.resize = @ + 1]
    /\ inbox' = Append(inbox, [kind |-> "resize", d |-> 0])
    /\ UNCHANGED <<beamVars, rendVars, fq, com, shown, swiftVars, gOff, ug, wheelLog, checkVars>>

-----------------------------------------------------------------------------
(* The BEAM editor process. Every handled input submits a render.          *)

Submit(b, t, c, d, e, a, r, w, j) ==
    /\ snaps' = Append(snaps, Snapshot(b, t, c, d, e, a, r, w, j))
    \* A newer render intent makes any receipt still on its way stale.
    /\ obs' = IF obs = NoObs THEN obs ELSE [obs EXCEPT !.fresh = FALSE]

BeamWheel ==
    /\ inbox # <<>> /\ Head(inbox).kind = "wheel"
    /\ LET d == Head(inbox).d
           t == Clamp(top + d, 0, BeamLimit(Len(buf), rows))
       IN /\ top' = t /\ echo' = t /\ detach' = cursor
          /\ clamped' = (clamped \/ t # top + d)
          \* the report moves a top the renderer has already moved (a receipt not yet back)
          /\ staleBase' = (staleBase \/ top # lastAnchor)
          /\ wheelsDone' = wheelsDone + 1 /\ jumpTarget' = NONE
          /\ Submit(buf, t, cursor, cursor, t, auth, rows, wheelsDone + 1, NONE)
    /\ inbox' = Tail(inbox)
    /\ UNCHANGED <<buf, cursor, auth, rows, lastAnchor, lastAuth, seq, lgen, lastRows,
                   fq, com, shown, swiftVars, gOff, userVars, dirF, backstep, layoutBackstep, textSlide, diverged, sDropped, gDropped, sLost, rDropped>>

BeamJump ==
    /\ inbox # <<>> /\ Head(inbox).kind = "jump"
    /\ LET c == Min(Head(inbox).d, Len(buf) - 1)
           d2 == IF Bug4419 THEN detach ELSE NONE
           e2 == IF Bug4419 THEN echo ELSE NONE
       IN /\ cursor' = c /\ auth' = auth + 1 /\ detach' = d2 /\ echo' = e2
          /\ jumpTarget' = c
          /\ Submit(buf, top, c, d2, e2, auth + 1, rows, wheelsDone, c)
    /\ inbox' = Tail(inbox)
    /\ UNCHANGED <<buf, top, rows, wheelsDone, lastAnchor, lastAuth, seq, lgen, lastRows,
                   fq, com, shown, swiftVars, gOff, userVars, checkVars>>

BeamResize ==
    /\ inbox # <<>> /\ Head(inbox).kind = "resize"
    /\ LET r == IF rows = RowsA THEN RowsB ELSE RowsA
       IN /\ rows' = r
          /\ Submit(buf, top, cursor, detach, echo, auth, r, wheelsDone, jumpTarget)
    /\ inbox' = Tail(inbox)
    /\ UNCHANGED <<buf, top, cursor, detach, echo, auth, wheelsDone, jumpTarget,
                   lastAnchor, lastAuth, seq, lgen, lastRows,
                   fq, com, shown, swiftVars, gOff, userVars, checkVars>>

\* An edit made elsewhere inserts or deletes one line above the view. The
\* cursor and the viewport keep their line numbers.
BeamEdit ==
    /\ budget.edit < MaxEdits /\ Events < MaxEvents /\ top > 0
    /\ \E p \in 0..(top - 1), insert \in BOOLEAN :
        LET b == IF insert THEN InsertAt(buf, p, 100 + budget.edit) ELSE RemoveAt(buf, p)
        IN /\ cursor < Len(b)
           /\ buf' = b
           /\ Submit(b, top, cursor, detach, echo, auth, rows, wheelsDone, jumpTarget)
    /\ budget' = [budget EXCEPT !.edit = @ + 1]
    /\ UNCHANGED <<cursor, top, detach, echo, auth, rows, wheelsDone, jumpTarget,
                   lastAnchor, lastAuth, seq, lgen, lastRows, inbox,
                   fq, com, shown, swiftVars, gOff, ug, wheelLog, checkVars>>

\* A render receipt writes the resolved viewport back unless a newer render
\* intent was submitted after it.
Observe ==
    /\ obs # NoObs
    /\ top' = IF obs.fresh THEN obs.top ELSE top
    /\ obs' = NoObs
    /\ UNCHANGED <<buf, cursor, detach, echo, auth, rows, wheelsDone, jumpTarget,
                   snaps, lastAnchor, lastAuth, seq, lgen, lastRows,
                   inbox, fq, com, shown, swiftVars, gOff, userVars, checkVars>>

-----------------------------------------------------------------------------
(* The renderer.                                                           *)

Render ==
    /\ snaps # <<>>
    /\ LET s == Head(snaps)
           t == Resolve(s)
           authMove == s.auth # lastAuth
           anchorMove == lastAnchor # NONE /\ t # lastAnchor /\ t # s.echo
           seq2 == IF authMove \/ anchorMove THEN seq + 1 ELSE seq
           lgen2 == IF s.rows # lastRows THEN lgen + 1 ELSE lgen
           frame == [top |-> t, seq |-> seq2, lgen |-> lgen2, buf |-> s.buf,
                     rows |-> s.rows, acked |-> s.acked]
       IN /\ seq' = seq2 /\ lastAnchor' = t /\ lastAuth' = s.auth
          /\ lgen' = lgen2 /\ lastRows' = s.rows
          /\ fq' = Append(fq, frame)
          \* Only the newest receipt can be fresh, so older ones need no queue.
          /\ obs' = [top |-> t, fresh |-> Len(snaps) = 1]
          /\ snaps' = Tail(snaps)
    /\ UNCHANGED <<beamVars, inbox, com, shown, swiftVars, gOff, userVars, checkVars>>

Coalesce ==
    /\ Len(snaps) > 1
    /\ snaps' = Tail(snaps)
    /\ UNCHANGED <<beamVars, lastAnchor, lastAuth, seq, lgen, lastRows, obs,
                   inbox, fq, com, shown, swiftVars, gOff, userVars, checkVars>>

-----------------------------------------------------------------------------
(* The frontends receive and draw frames.                                  *)

\* Whether the edit in frame f moved the text at fe's drawn top line without
\* any acknowledged scroll or authoritative jump (#4548).
Slid(prev, f, oldTop, newTop) ==
    /\ prev.buf # f.buf /\ prev.acked = f.acked
    /\ prev.buf[oldTop + 1] # f.buf[newTop + 1]

\* Both frontends draw each frame at the same moment, so they are compared on
\* the same input in the same order. Each frontend's rule is still checked
\* against every order of frames and input, because a frame can arrive
\* between any two inputs.
Receive ==
    /\ fq # <<>>
    /\ LET f == Head(fq)
           \* Swift: CommandDispatcher.shouldResetScrollPresentation, then the draw.
           ps == com["swift"]
           sAuth == f.seq > ps.seq
           sLayout == f.lgen # ps.lgen
           sReset == sAuth \/ sLayout
           reconciles == phase \in {"live", "settle"} /\ ~(Bug3282 /\ phase = "live")
           r == IF reconciles THEN Reconcile(unc, lastConf, f.top) ELSE <<unc, lastConf>>
           settled == phase = "settle" /\ r[1] = 0
           u2 == IF sReset THEN 0 ELSE r[1]
           sNew == SwiftTop(f, u2)
           sOld == shown["swift"]
           \* Go: reconcileScroll drops the offset on any reset or a moved anchor.
           pg == com["go"]
           gAuth == f.seq > pg.seq
           gLayout == f.lgen # pg.lgen
           gReset == gAuth \/ gLayout
           o2 == IF gOff = 0 \/ gReset \/ f.top # pg.top THEN 0 ELSE gOff
           gNew == GoTop(f, o2)
           gOld == shown["go"]
       IN /\ unc' = u2
          /\ lastConf' = IF sReset \/ settled THEN NONE ELSE r[2]
          /\ phase' = IF sReset \/ settled THEN "idle" ELSE phase
          /\ alive' = IF sReset THEN FALSE ELSE alive
          /\ gOff' = o2
          \* an echo of part of the offset drops the rest, which is still in flight
          /\ sLost' = (sLost \/ (reconciles /\ ~sReset /\ ClampHit(unc, lastConf, f.top))
                        \/ (settled /\ ~sReset /\ InFlight(f)))
          /\ gDropped' = (gDropped \/ (~gReset /\ f.top # pg.top /\ InFlight(f)))
          \* a reset forgets reports the user sent after the jump
          /\ rDropped' = (rDropped \/ ((sReset \/ gReset) /\ InFlight(f)))
          /\ shown' = [swift |-> sNew, go |-> gNew]
          /\ dirF' = [swift |-> IF sAuth THEN 0 ELSE dirF["swift"],
                      go |-> IF gAuth THEN 0 ELSE dirF["go"]]
          /\ backstep' = [swift |-> backstep["swift"] \/ (~sReset /\ ps.buf = f.buf /\ Against("swift", sOld, sNew)),
                          go |-> backstep["go"] \/ (~gReset /\ pg.buf = f.buf /\ Against("go", gOld, gNew))]
          /\ layoutBackstep' =
                [swift |-> layoutBackstep["swift"] \/ (sLayout /\ ~sAuth /\ Against("swift", Rebased(ps.buf, f.buf, sOld), sNew)),
                 go |-> layoutBackstep["go"] \/ (gLayout /\ ~gAuth /\ Against("go", Rebased(pg.buf, f.buf, gOld), gNew))]
          /\ textSlide' = [swift |-> textSlide["swift"] \/ (~sReset /\ Slid(ps, f, sOld, sNew)),
                           go |-> textSlide["go"] \/ (~gReset /\ Slid(pg, f, gOld, gNew))]
          /\ com' = [fe \in FEs |-> f]
          /\ fq' = Tail(fq)
    /\ UNCHANGED <<beamVars, rendVars, inbox, userVars, diverged, clamped, sDropped, staleBase>>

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

\* The top the BEAM will commit once it has handled the reports fe has sent
\* past frame f.
Ideal(f) ==
    ApplyAll(f.top, SubSeq(wheelLog, f.acked + 1, Len(wheelLog)), BeamLimit(Len(f.buf), f.rows))

\* Swift checks hold only while Swift has sent the same reports as Go, because
\* the model's one BEAM handles the reports Go sends.
SwiftValid == ~diverged /\ ~sDropped /\ ~sLost /\ ~staleBase /\ ~rDropped
GoValid == ~gDropped /\ ~staleBase /\ ~rDropped

\* 1. Once input stops and every frame has arrived, the frontend shows the
\*    BEAM's committed top line.
SettlesOnCommittedTop(fe) == Quiescent => shown[fe] = top
SwiftSettles == SwiftValid => SettlesOnCommittedTop("swift")
GoSettles == GoValid => SettlesOnCommittedTop("go")

\* 2. The view never moves against the user's last scroll direction unless a
\*    newer authoritative jump arrives. A layout reset is tracked separately,
\*    and what an edit does to the text on screen is rule TextStays below.
SwiftNoBackstep == SwiftValid => ~backstep["swift"]
GoNoBackstep == GoValid => ~backstep["go"]
\* A finding check, not one of the rules: a layout reset is the documented
\* snap to the committed frame.
SwiftNoLayoutBackstep == ~diverged => ~layoutBackstep["swift"]
GoNoLayoutBackstep == ~layoutBackstep["go"]

\* 3. No scroll movement is applied twice: the drawn top stays between the
\*    committed top and the top the BEAM will reach for the reports in flight.
NotPast(fe) ==
    LET f == com[fe]
        i == Ideal(f)
    IN Min(f.top, i) <= shown[fe] /\ shown[fe] <= Max(f.top, i)
\*    A report the BEAM clamps at the first or last top is tracked by the ghost
\*    `clamped`; the rule covers movement the BEAM takes in full, which is
\*    where an acknowledgement can be counted twice.
InFull(f) ==
    LET ds == SubSeq(wheelLog, f.acked + 1, Len(wheelLog))
        lim == BeamLimit(Len(f.buf), f.rows)
    IN /\ ~clamped
       /\ \A k \in 0..Len(ds) :
            LET t == f.top + Sum(SubSeq(ds, 1, k)) IN 0 <= t /\ t <= lim
SwiftNoDoubleCount == (SwiftValid /\ InFull(com["swift"])) => NotPast("swift")
GoNoDoubleCount == (GoValid /\ InFull(com["go"])) => NotPast("go")

\* 4. The view at rest never sits outside the BEAM's valid range of top lines.
InRange(fe) == Quiescent => 0 <= shown[fe] /\ shown[fe] <= BeamLimit(Len(buf), rows)
SwiftInRange == SwiftValid => InRange("swift")
GoInRange == GoValid => InRange("go")

\* 5. An authoritative jump wins over earlier local movement: at rest the
\*    jump's target line is on screen, unless a later wheel report moved on.
JumpShown(fe) ==
    (Quiescent /\ jumpTarget # NONE) =>
        shown[fe] <= jumpTarget /\ jumpTarget < shown[fe] + rows
SwiftJumpWins == SwiftValid => JumpShown("swift")
GoJumpWins == GoValid => JumpShown("go")

\* Acceptance criterion 3: for the same input, Swift and Go send the same
\* reports and settle on the same top line.
SameReports == ~diverged
SameSettledTop == (Quiescent /\ SwiftValid /\ GoValid) => shown["swift"] = shown["go"]

\* Counterexamples against today's design. Each has a ghost flag that marks
\* the step where it happens and an invariant that fails on it, run by
\* specs/scroll/findings/*.cfg. The rules above are checked past these flags,
\* so Scroll.cfg passes and still finds any new way to break a rule. When the
\* owner fixes one, drop its flag from SwiftValid or GoValid and move its
\* config's invariant into Scroll.cfg.
\* Swift: a new trackpad gesture on an unwrapped pane resets the unconfirmed
\* lines that are still on their way to the BEAM.
SwiftKeepsPendingOnNewGesture == ~sDropped
\* Go: an echo that acknowledges part of the offset drops all of it.
\* Go: an echo that acknowledges part of the offset drops all of it, and an
\* offset that returns to zero is deleted while reports are in flight.
GoKeepsPendingOnEcho == ~gDropped
\* Swift: the sign-flip clamp, the rubber band, or a mouse tick's edge check
\* throws away or invents lines the BEAM will apply differently.
SwiftKeepsPendingLines == ~sLost
\* BEAM: a wheel report handled before the previous render's receipt comes
\* back moves the editor's old top, not the top the frontend was shown.
BeamScrollsShownTop == ~staleBase
\* Both: an authoritative reset discards local motion the user made after the
\* jump, while its reports are still on their way.
ResetKeepsLaterMotion == ~rDropped

\* #4548: an edit above the view keeps the view on the same text.
SwiftTextStays == SwiftValid => ~textSlide["swift"]
GoTextStays == GoValid => ~textSlide["go"]

=============================================================================
