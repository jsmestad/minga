----------------------------- MODULE LiveEdits -----------------------------
(***************************************************************************)
(* A bounded model of ADR-0012 (docs/adr/0012-live-edits.md), decisions 4  *)
(* to 8 and 12: Minga's live buffer call, parked requests, stop, keep and  *)
(* reject, and the per-file checkpoint record, with a crash and an outside *)
(* writer at every step.                                                   *)
(*                                                                         *)
(* This is a design-time model. When it was written none of the buffer     *)
(* call, the parked queue or the pending checkpoint existed; #4702 builds  *)
(* them. The code column in the map below names what exists today and     *)
(* what #4702 must fill in once it lands.                                  *)
(*                                                                         *)
(* How text is represented. A file's text is a set of atoms, one per edit. *)
(* M1 and M2 are Minga's edits, U1 and U2 are yours, and O1 is an outside  *)
(* change (a git checkout or a formatter in your terminal). Each atom sits *)
(* in one file and one region of it; Init explores every placement. The   *)
(* buffer keeps an author map from atom to author, and its text is the set *)
(* of atoms with an author. A digest is the text itself, which is an exact *)
(* hash with no collisions. A Minga edit "still matches" when the text of  *)
(* its region equals the text it read, which is the abstract form of       *)
(* decision 5's "each old text still matches exactly once".               *)
(*                                                                         *)
(* Three kinds of state are kept apart so a crash loses exactly what it    *)
(* would really lose:                                                      *)
(*   disk  the file bytes, which survive a crash;                          *)
(*   rec   the session store record per file, which survives a crash: one *)
(*         committed and at most one pending checkpoint, each an author    *)
(*         map whose text is its digest key (decision 7);                  *)
(*   buf   everything in the buffer process (text, saved point, mailbox,   *)
(*         parked queue, the call in progress), which a crash loses.       *)
(*                                                                         *)
(* Map from each action to the ADR-0012 decision it represents and to the *)
(* code. "#4702" marks code that does not exist yet; when #4702 lands,     *)
(* replace it with the module and function that performs the action.       *)
(*                                                                         *)
(* Action            | ADR-0012                     | Code                 *)
(* ------------------+------------------------------+--------------------- *)
(* TaskIssue         | 3, 12 multi-file order       | MingaAgent.ToolRouter.conditional_mutate/4, Minga.Buffer.conditional_mutate/5 *)
(* HEdit (park)      | 4, 5 the wait is a parked call | #4702: parked caller in Minga.Buffer.Process *)
(* HEdit, TryEdit    | 5 match, 7 checks in one call | Minga.Buffer.conditional_mutate/5 (checks today), #4702 (write) *)
(* StartWrite        | 7 pending checkpoint first   | #4702: record write in the session store *)
(* PhaseStep         | 7 atomic file write, commit  | #4702: atomic rename, then commit the pending checkpoint *)
(* RetryStep         | 5 retry in arrival order     | #4702: retry parked calls after a save *)
(* HSave, AutoSaveFires | 4 a save releases the wait | Minga.Buffer.Process save path, handle_info({:auto_save, token}) *)
(* PressStop, TaskHandleStop, HStop | 5, 12 stop drops parked calls | #4702: the task's stop removes its parked requests *)
(* StartRejectHere, HDropY | 6 SPC a d with unsaved edits | #4702 prompt; reject via UndoHistory.reject_task/4 *)
(* StartUndoTask     | 6 SPC a u with unsaved files | undo_agent_session, UndoHistory.next_reject/1; #4702 for many files *)
(* HReject           | 6 reject restores the file   | UndoHistory.reject_task/4, written by #4702 in decision 7's order *)
(* HKeep             | 6 keep writes no bytes       | #4702: record update on keep *)
(* Reload, Watcher   | 7 digest disk check, 10 reload | UndoHistory.reload/3 *)
(* HRevert           | 10 :e! takes the reload path | UndoHistory.reload/3 *)
(* HUndo             | 2 undo by author (#4048)     | Minga.Buffer.Process undo, SaveState.restore_version/2 *)
(* OutsideWrite      | 7 outside change             | the environment *)
(* Crash             | 7 what survives a crash      | disk and Minga.Session.Swap records survive *)
(* Restart, OpenAuth | 7 "Opening a file"           | Minga.Session.Swap.Recovery.clean_for/3, UndoHistory.restore_snapshot/3; #4702 record *)
(*                                                                         *)
(* Switches. The reversed orderings of AC 4 are FileBeforePending,         *)
(* SaveBeforeDrop and StopWaitsForSave; each bugs/*.cfg turns one on. The  *)
(* other switches are the resolutions this model proposes for the rules it *)
(* found broken in ADR-0012 as written; LiveEdits.cfg turns them on, and   *)
(* each findings/*.cfg turns one off to show the counterexample.           *)
(***************************************************************************)
EXTENDS Naturals, Sequences, FiniteSets

CONSTANTS
    AutoSave,             \* auto-save is on (the default, decision 4)
    MaxCrash,             \* crashes of the whole OS process
    MaxOutside,           \* outside writes
    MaxFail,              \* failed atomic file writes
    MaxReview,            \* keep / SPC a d / SPC a u commands
    \* Reversed orderings (AC 4). FALSE is the ADR's ordering.
    FileBeforePending,    \* write the file before the pending checkpoint
    SaveBeforeDrop,       \* SPC a d's y saves before it drops parked requests
    StopWaitsForSave,     \* stop leaves parked requests waiting for a save
    \* Proposed resolutions. FALSE is ADR-0012 as written.
    RetryOnClean,         \* retry parked requests whenever the buffer becomes clean, not only after a save
    PromotePendingOnOpen, \* opening from the pending checkpoint makes it the committed one
    CancelFlags,          \* stop and y mark the request cancelled at once; a retry checks the mark first
    RestoreNearest,       \* when neither checkpoint matches the disk, restore the nearer one, not always the committed one
    UndoWaitsForHalt,     \* SPC a u's y waits until the stopped task has halted before rejecting
    UserAnswersPrompts    \* liveness assumes you eventually answer a save prompt

Files   == {"f1", "f2"}
Regions == {"ra", "rb"}
MAtoms  == {"M1", "M2"}
UAtoms  == {"U1", "U2"}
Atoms   == MAtoms \cup UAtoms \cup {"O1"}
Reqs    == {"r1", "r2"}
Authors == {"none", "user", "minga", "kept", "untracked"}

Atom(r) == IF r = "r1" THEN "M1" ELSE "M2"

\* Terminal request states.
Done == {"applied", "refused", "dropped", "skipped", "lost", "failed"}

EmptyAuth == [a \in Atoms |-> "none"]
NoCp == [has |-> FALSE, au |-> EmptyAuth]
Cp(au) == [has |-> TRUE, au |-> au]
Text(au) == {a \in Atoms : au[a] # "none"}

IdlePh == [st |-> "idle", kind |-> "none", nxt |-> EmptyAuth, r |-> "none", from |-> "none"]

ClosedBuf == [open |-> FALSE, au |-> EmptyAuth, saved |-> {}, inbox |-> <<>>,
              parked |-> <<>>, retryQ |-> <<>>, ph |-> IdlePh, blocked |-> FALSE]

VARIABLES
    cfg,     \* [place, shape]: where each atom lands, and whether the task's two edits are one multi-file call or two parallel calls
    disk,    \* [Files -> SUBSET Atoms]
    rec,     \* [Files -> [committed, pending]]
    buf,     \* [Files -> buffer process state]
    editor,  \* [prog, wait]: the editor's current command, one synchronous call at a time
    task,    \* [alive, pressed, handled]
    req,     \* [Reqs -> [st, read, cancel]]
    cnt,     \* bounded counters
    typed,   \* [UAtoms -> BOOLEAN]
    g        \* ghost state for the properties

vars == <<cfg, disk, rec, buf, editor, task, req, cnt, typed, g>>

FileOf(a) == cfg.place[a][1]
RegOf(a)  == cfg.place[a][2]
ReqFile(r) == FileOf(Atom(r))

RegionText(au, r) == {a \in Text(au) : RegOf(a) = RegOf(Atom(r))}
Dirty(b) == Text(b.au) # b.saved
Busy(b) == b.ph.st # "idle" \/ b.retryQ # <<>>
EditorIdle == ~editor.wait /\ editor.prog = <<>>

\* Decision 10: reload is a history edit. Text the buffer and the new disk share keeps its author; new text is untracked.
Reload(b, d) ==
    [b EXCEPT !.au = [a \in Atoms |-> IF a \in d
                                       THEN IF b.au[a] # "none" THEN b.au[a] ELSE "untracked"
                                       ELSE "none"],
              !.saved = d]

\* :e! drops your unsaved edits, then reloads (decision 10).
DropUnsaved(b) ==
    [b EXCEPT !.au = [a \in Atoms |-> IF a \in UAtoms /\ a \notin b.saved THEN "none" ELSE b.au[a]]]

\* Decision 7, "Opening a file".
\* Restoring a checkpoint against its stored text and recording the difference to the disk as untracked.
RestoreAgainst(au, d) ==
    [a \in Atoms |-> IF a \in d THEN IF au[a] # "none" THEN au[a] ELSE "untracked" ELSE "none"]

\* How far a checkpoint's text is from the disk: the size of the difference.
Dist(cp, d) == Cardinality((Text(cp.au) \ d) \cup (d \ Text(cp.au)))

OpenAuth(r, d) ==
    IF r.committed.has /\ Text(r.committed.au) = d THEN r.committed.au
    ELSE IF r.pending.has /\ Text(r.pending.au) = d THEN r.pending.au
    \* Proposed: when neither matches, restore whichever checkpoint is nearer the disk.
    ELSE IF RestoreNearest /\ r.pending.has /\ Dist(r.pending, d) < Dist(r.committed, d)
         THEN RestoreAgainst(r.pending.au, d)
    \* As written: restore the committed checkpoint (an absent one has no text and no authors).
    ELSE RestoreAgainst(r.committed.au, d)

Relabel(au) == [a \in Atoms |-> IF au[a] = "minga" THEN "kept" ELSE au[a]]
RejectAu(au) == [a \in Atoms |-> IF a \in MAtoms /\ au[a] = "minga" THEN "none" ELSE au[a]]

\* Ghost updates when a write puts text on disk.
LandG(gg, f, kind, nxt, r) ==
    LET g1 == [gg EXCEPT
                 !.trueAuth[f] = nxt,
                 !.userSaved[f] = IF kind \in {"save", "force"} THEN gg.userSaved[f] \cup (Text(nxt) \cap UAtoms)
                                  ELSE gg.userSaved[f],
                 !.rejected = IF kind = "reject" THEN gg.rejected \cup ((Text(gg.trueAuth[f]) \cap MAtoms) \ Text(nxt))
                              ELSE gg.rejected,
                 !.blind = gg.blind \/ (kind # "force" /\ "O1" \in disk[f] /\ "O1" \notin Text(nxt) /\ ~gg.windowHit[f]),
                 !.windowHit[f] = FALSE]
    IN IF kind = "minga"
       THEN [g1 EXCEPT !.landed[r] = TRUE,
                       !.lateStop[r] = g1.stopSeen[r],
                       !.lateY[r] = g1.yPark[r],
                       !.latePress[r] = g1.pressPark[r],
                       !.lateUndo[r] = g1.undoPassed[f]]
       ELSE g1

\* Replies to the editor. A failed save or reject drops the rest of the command for that file (decision 6).
Bad == {"prompt", "fail", "refused"}
Filtered(ed, res, f) == IF res \in Bad THEN SelectSeq(ed.prog, LAMBDA c: c.f # f) ELSE ed.prog

\* The call returns now.
EdNow(from, ed, res, f) ==
    IF from = "editor" THEN editor' = [ed EXCEPT !.wait = FALSE, !.prog = Filtered(ed, res, f)]
    ELSE UNCHANGED editor

\* The call started a write; the editor waits for its commit.
EdWait(from, ed) == IF from = "editor" THEN editor' = ed ELSE UNCHANGED editor

\* The write the editor waited on finished.
EdLater(from, res, f) ==
    IF from = "editor" THEN editor' = [editor EXCEPT !.wait = FALSE, !.prog = Filtered(editor, res, f)]
    ELSE UNCHANGED editor

(***************************************************************************)
(* Decision 7, the order inside one buffer call: compute the next state,   *)
(* write the pending checkpoint, write the file atomically, commit. This   *)
(* is the first I/O step, after the checks.                                *)
(***************************************************************************)
StartWrite(f, b, kind, nxt, r, from, gg) ==
    IF ~FileBeforePending
    THEN /\ rec' = [rec EXCEPT ![f].pending = Cp(nxt)]
         /\ buf' = [buf EXCEPT ![f] = [b EXCEPT !.ph = [st |-> "pend", kind |-> kind, nxt |-> nxt, r |-> r, from |-> from]]]
         /\ g' = gg
         /\ UNCHANGED disk
    ELSE /\ disk' = [disk EXCEPT ![f] = Text(nxt)]
         /\ buf' = [buf EXCEPT ![f] = [b EXCEPT !.ph = [st |-> "fileFirst", kind |-> kind, nxt |-> nxt, r |-> r, from |-> from]]]
         /\ g' = LandG(gg, f, kind, nxt, r)
         /\ UNCHANGED rec

(***************************************************************************)
(* Decision 5: a Minga edit, first try or retry. The disk check by digest  *)
(* reloads and retries once (decision 7); then the edit applies only when  *)
(* its region still matches what Minga read.                               *)
(***************************************************************************)
TryEdit(f, b, r, fromRetry) ==
    LET b2 == IF disk[f] # b.saved THEN Reload(b, disk[f]) ELSE b
        gg == IF fromRetry THEN [g EXCEPT !.resolveLog[f] = Append(g.resolveLog[f], r)] ELSE g
    IN IF RegionText(b2.au, r) = req[r].read
       THEN /\ StartWrite(f, b2, "minga", [b2.au EXCEPT ![Atom(r)] = "minga"], r, "task", gg)
            /\ req' = [req EXCEPT ![r].st = "inflight"]
       ELSE /\ buf' = [buf EXCEPT ![f] = b2]
            /\ req' = [req EXCEPT ![r].st = "refused"]
            /\ g' = gg
            /\ UNCHANGED <<disk, rec>>

\* The task's requests parked in a buffer.
TaskParked(b) == {b.parked[i] : i \in 1..Len(b.parked)}

RetryAll(b) == [b EXCEPT !.retryQ = b.parked, !.parked = <<>>]

MaybeRetryOnClean(b) == IF RetryOnClean /\ ~Dirty(b) /\ b.parked # <<>> THEN RetryAll(b) ELSE b

---------------------------------------------------------------------------
(* Init *)

Order(p) == (IF p[1] = "f1" THEN 0 ELSE 2) + (IF p[2] = "ra" THEN 0 ELSE 1)

\* M1 is fixed and U1 comes no later than U2: the other placements are the same runs with names swapped.
Placements ==
    {p \in [Atoms -> Files \X Regions] :
        /\ p["M1"] = <<"f1", "ra">>
        /\ p["M2"] \in {<<"f1", "ra">>, <<"f1", "rb">>, <<"f2", "ra">>}
        /\ Order(p["U1"]) <= Order(p["U2"])}

Init ==
    /\ cfg \in [place : Placements, shape : {"multi", "parallel"}]
    /\ disk = [f \in Files |-> {}]
    /\ rec = [f \in Files |-> [committed |-> NoCp, pending |-> NoCp]]
    /\ buf = [f \in Files |-> [ClosedBuf EXCEPT !.open = TRUE]]
    /\ editor = [prog |-> <<>>, wait |-> FALSE]
    /\ task = [alive |-> TRUE, pressed |-> FALSE, handled |-> FALSE]
    /\ req = [r \in Reqs |-> [st |-> "idle", read |-> {}, cancel |-> FALSE]]
    /\ cnt = [crashes |-> 0, outsides |-> 0, fails |-> 0, reviews |-> 0]
    /\ typed = [u \in UAtoms |-> FALSE]
    /\ g = [trueAuth |-> [f \in Files |-> EmptyAuth],
            landed |-> [r \in Reqs |-> FALSE],
            userSaved |-> [f \in Files |-> {}],
            rejected |-> {},
            outRemoved |-> {},
            windowHit |-> [f \in Files |-> FALSE],
            blind |-> FALSE,
            stopSeen |-> [r \in Reqs |-> FALSE],
            yPark |-> [r \in Reqs |-> FALSE],
            pressPark |-> [r \in Reqs |-> FALSE],
            undoPassed |-> [f \in Files |-> FALSE],
            lateStop |-> [r \in Reqs |-> FALSE],
            lateY |-> [r \in Reqs |-> FALSE],
            latePress |-> [r \in Reqs |-> FALSE],
            lateUndo |-> [r \in Reqs |-> FALSE],
            parkLog |-> [f \in Files |-> <<>>],
            resolveLog |-> [f \in Files |-> <<>>]]

---------------------------------------------------------------------------
(* The buffer process. It handles one call at a time; a write in progress *)
(* or a pending retry keeps it busy, so no keystroke lands between a       *)
(* check and the write (decision 7).                                       *)
(*                                                                         *)
(* The editor's calls are synchronous, so each is handled in the step that *)
(* makes it, whenever the buffer is not busy. Only the task's messages     *)
(* queue in the mailbox. Handling an editor call ahead of a queued task    *)
(* message is the same as the editor having called before the task sent   *)
(* it, which is a real order, so this loses no behaviour.                  *)
(*                                                                         *)
(* Handle(f, b, m, from, ed) handles message m in buffer f, whose state is *)
(* b. It sets buf, disk, rec, g, req and editor.                           *)

HType(f, b, m, from, ed) ==
    /\ buf' = [buf EXCEPT ![f] = [b EXCEPT !.au[m.a] = "user"]]
    /\ EdNow(from, ed, "ok", f)
    /\ UNCHANGED <<disk, rec, g, req>>

\* Undo by author (#4048) takes out your own unsaved edit. The buffer can become clean without a save.
HUndo(f, b, m, from, ed) ==
    /\ buf' = [buf EXCEPT ![f] = MaybeRetryOnClean([b EXCEPT !.au[m.a] = "none"])]
    /\ EdNow(from, ed, "ok", f)
    /\ UNCHANGED <<disk, rec, g, req>>

\* Your save, from :w or auto-save. The save path stops at its prompt when the file changed on disk (decision 6).
HSave(f, b, m, from, ed) ==
    /\ IF ~Dirty(b)
       THEN /\ buf' = [buf EXCEPT ![f] = b]
            /\ EdNow(from, ed, "noop", f)
            /\ UNCHANGED <<disk, rec, g>>
       ELSE IF disk[f] # b.saved
       THEN /\ buf' = [buf EXCEPT ![f] = [b EXCEPT !.blocked = TRUE]]
            /\ EdNow(from, ed, "prompt", f)
            /\ UNCHANGED <<disk, rec, g>>
       ELSE /\ StartWrite(f, b, "save", b.au, "none", from, g)
            /\ EdWait(from, ed)
    /\ UNCHANGED req

\* Answering the save prompt by writing anyway.
HForce(f, b, m, from, ed) ==
    /\ StartWrite(f, [b EXCEPT !.blocked = FALSE], "force", b.au, "none", from, g)
    /\ EdWait(from, ed)
    /\ UNCHANGED req

\* Answering the save prompt with :e! (decision 10).
HRevert(f, b, m, from, ed) ==
    /\ buf' = [buf EXCEPT ![f] = MaybeRetryOnClean([Reload(DropUnsaved(b), disk[f]) EXCEPT !.blocked = FALSE])]
    /\ EdNow(from, ed, "ok", f)
    /\ UNCHANGED <<disk, rec, g, req>>

\* SPC a y: marks the change kept, writes no bytes, updates the record (decision 6).
HKeep(f, b, m, from, ed) ==
    /\ buf' = [buf EXCEPT ![f] = [b EXCEPT !.au = Relabel(b.au)]]
    /\ rec' = [rec EXCEPT ![f] = [committed |-> [rec[f].committed EXCEPT !.au = Relabel(@)],
                                  pending |-> [rec[f].pending EXCEPT !.au = Relabel(@)]]]
    /\ g' = [g EXCEPT !.trueAuth[f] = Relabel(@)]
    /\ EdNow(from, ed, "ok", f)
    /\ UNCHANGED <<disk, req>>

\* SPC a d / SPC a u reject in one buffer (decision 6), written in decision 7's order.
HReject(f, b, m, from, ed) ==
    /\ LET b2 == IF disk[f] # b.saved THEN Reload(b, disk[f]) ELSE b
           nxt == RejectAu(b2.au)
       IN IF Dirty(b)
          THEN /\ buf' = [buf EXCEPT ![f] = b]
               /\ EdNow(from, ed, "refused", f)
               /\ UNCHANGED <<disk, rec, g>>
          ELSE IF nxt = b2.au
          THEN /\ buf' = [buf EXCEPT ![f] = b2]
               /\ EdNow(from, ed, "noop", f)
               /\ UNCHANGED <<disk, rec, g>>
          ELSE /\ StartWrite(f, b2, "reject", nxt, "none", from, g)
               /\ EdWait(from, ed)
    /\ UNCHANGED req

\* SPC a d's y drops the task's parked requests in this buffer (decision 6).
HDropY(f, b, m, from, ed) ==
    /\ LET P == TaskParked(b)
       IN /\ buf' = [buf EXCEPT ![f] = [b EXCEPT !.parked = <<>>]]
          /\ req' = [r \in Reqs |-> IF r \in P THEN [req[r] EXCEPT !.st = "dropped"] ELSE req[r]]
    /\ EdNow(from, ed, "ok", f)
    /\ UNCHANGED <<disk, rec, g>>

\* The task's stop reaches the buffer (decisions 5 and 12). Under StopWaitsForSave it leaves them parked instead.
HStop(f, b, m, from, ed) ==
    /\ LET P == TaskParked(b)
       IN /\ g' = [g EXCEPT !.stopSeen = [r \in Reqs |-> @[r] \/ r \in P]]
          /\ IF StopWaitsForSave
             THEN /\ buf' = [buf EXCEPT ![f] = b]
                  /\ UNCHANGED req
             ELSE /\ buf' = [buf EXCEPT ![f] = [b EXCEPT !.parked = <<>>]]
                  /\ req' = [r \in Reqs |-> IF r \in P THEN [req[r] EXCEPT !.st = "dropped"] ELSE req[r]]
    /\ UNCHANGED <<disk, rec, editor>>

\* A Minga edit arrives (decisions 4, 5, 7): it parks behind your unsaved edits, or runs the one buffer call.
HEdit(f, b, m, from, ed) ==
    /\ IF Dirty(b)
       THEN /\ buf' = [buf EXCEPT ![f] = [b EXCEPT !.parked = Append(b.parked, m.r)]]
            /\ req' = [req EXCEPT ![m.r].st = "parked"]
            /\ g' = [g EXCEPT !.parkLog[f] = Append(@, m.r)]
            /\ UNCHANGED <<disk, rec>>
       ELSE TryEdit(f, b, m.r, FALSE)
    /\ UNCHANGED editor

Handle(f, b, m, from, ed) ==
    CASE m.k = "type"   -> HType(f, b, m, from, ed)
      [] m.k = "undo"   -> HUndo(f, b, m, from, ed)
      [] m.k = "save"   -> HSave(f, b, m, from, ed)
      [] m.k = "force"  -> HForce(f, b, m, from, ed)
      [] m.k = "revert" -> HRevert(f, b, m, from, ed)
      [] m.k = "keep"   -> HKeep(f, b, m, from, ed)
      [] m.k = "reject" -> HReject(f, b, m, from, ed)
      [] m.k = "drop_y" -> HDropY(f, b, m, from, ed)
      [] m.k = "stop"   -> HStop(f, b, m, from, ed)
      [] m.k = "edit"   -> HEdit(f, b, m, from, ed)

\* The buffer takes the next task message from its mailbox.
BufMsg(f) ==
    /\ buf[f].open /\ ~Busy(buf[f]) /\ buf[f].inbox # <<>>
    /\ Handle(f, [buf[f] EXCEPT !.inbox = Tail(buf[f].inbox)], Head(buf[f].inbox), "task", editor)
    /\ UNCHANGED <<cfg, task, cnt, typed>>

\* After a save, the parked requests retry one at a time in arrival order (decision 5).
RetryStep(f) ==
    /\ buf[f].open /\ buf[f].ph.st = "idle" /\ buf[f].retryQ # <<>>
    /\ LET r == Head(buf[f].retryQ)
           b == [buf[f] EXCEPT !.retryQ = Tail(buf[f].retryQ)]
       IN IF CancelFlags /\ req[r].cancel
          THEN /\ buf' = [buf EXCEPT ![f] = b]
               /\ req' = [req EXCEPT ![r].st = "dropped"]
               /\ UNCHANGED <<disk, rec, g>>
          ELSE TryEdit(f, b, r, TRUE)
    /\ UNCHANGED <<cfg, editor, task, cnt, typed>>

\* The rest of a write: the atomic file write (which may fail) and the commit.
PhaseStep(f) ==
    LET b == buf[f]
        ph == b.ph
    IN /\ b.open
       /\ \/ /\ ph.st = "pend"
             /\ disk' = [disk EXCEPT ![f] = Text(ph.nxt)]
             /\ g' = LandG(g, f, ph.kind, ph.nxt, ph.r)
             /\ buf' = [buf EXCEPT ![f].ph.st = "file"]
             /\ UNCHANGED <<rec, editor, req, cnt>>
          \/ /\ ph.st = "pend"
             /\ cnt.fails < MaxFail
             /\ cnt' = [cnt EXCEPT !.fails = @ + 1]
             /\ rec' = [rec EXCEPT ![f].pending = NoCp]
             /\ buf' = [buf EXCEPT ![f].ph = IdlePh]
             /\ IF ph.kind = "minga"
                THEN /\ req' = [req EXCEPT ![ph.r].st = "failed"]
                     /\ UNCHANGED editor
                ELSE /\ EdLater(ph.from, "fail", f)
                     /\ UNCHANGED req
             /\ UNCHANGED <<disk, g>>
          \/ /\ ph.st = "fileFirst"
             /\ rec' = [rec EXCEPT ![f].pending = Cp(ph.nxt)]
             /\ buf' = [buf EXCEPT ![f].ph.st = "file"]
             /\ UNCHANGED <<disk, g, editor, req, cnt>>
          \/ /\ ph.st = "file"
             /\ rec' = [rec EXCEPT ![f] = [committed |-> Cp(ph.nxt), pending |-> NoCp]]
             /\ LET b1 == [b EXCEPT !.au = ph.nxt, !.saved = Text(ph.nxt), !.ph = IdlePh]
                IN buf' = [buf EXCEPT ![f] = IF ph.kind \in {"save", "force"} THEN RetryAll(b1) ELSE b1]
             /\ IF ph.kind = "minga"
                THEN /\ req' = [req EXCEPT ![ph.r].st = "applied"]
                     /\ UNCHANGED editor
                ELSE /\ EdLater(ph.from, "ok", f)
                     /\ UNCHANGED req
             /\ UNCHANGED <<disk, g, cnt>>
       /\ UNCHANGED <<cfg, task, typed>>

\* The file watcher takes an outside change into a clean buffer (decision 10).
Watcher(f) ==
    /\ buf[f].open /\ ~Busy(buf[f]) /\ ~Dirty(buf[f]) /\ disk[f] # buf[f].saved
    /\ buf' = [buf EXCEPT ![f] = Reload(buf[f], disk[f])]
    /\ UNCHANGED <<cfg, disk, rec, editor, task, req, cnt, typed, g>>

\* The auto-save timer fires in the buffer process (Minga.Buffer.Process, {:auto_save, token}).
AutoSaveFires(f) ==
    /\ AutoSave
    /\ buf[f].open /\ ~Busy(buf[f]) /\ Dirty(buf[f]) /\ ~buf[f].blocked
    /\ Handle(f, buf[f], [k |-> "save"], "timer", editor)
    /\ UNCHANGED <<cfg, task, cnt, typed>>

BufStep(f) == BufMsg(f) \/ RetryStep(f) \/ PhaseStep(f)

---------------------------------------------------------------------------
(* The task: two Minga edits, as one multi-file call (written in order) or *)
(* two parallel calls (decision 12).                                       *)

TaskIssue(r) ==
    /\ task.alive /\ ~task.handled
    /\ req[r].st = "idle"
    /\ buf[ReqFile(r)].open
    /\ cfg.shape = "parallel" \/ r = "r1" \/ req["r1"].st \in Done
    /\ req' = [req EXCEPT ![r].st = "sent", ![r].read = RegionText(buf[ReqFile(r)].au, r)]
    /\ buf' = [buf EXCEPT ![ReqFile(r)].inbox = Append(@, [k |-> "edit", r |-> r])]
    /\ UNCHANGED <<cfg, disk, rec, editor, task, cnt, typed, g>>

\* The task handles Cmd-.: unsent edits are skipped, and the stop goes to every buffer holding its calls.
TaskHandleStop ==
    /\ task.alive /\ task.pressed /\ ~task.handled
    /\ task' = [task EXCEPT !.handled = TRUE]
    /\ req' = [r \in Reqs |-> IF req[r].st = "idle" THEN [req[r] EXCEPT !.st = "skipped"] ELSE req[r]]
    /\ LET Hit == {ReqFile(r) : r \in {s \in Reqs : req[s].st \in {"sent", "parked", "inflight"}}}
       IN buf' = [f \in Files |-> IF f \in Hit /\ buf[f].open
                                  THEN [buf[f] EXCEPT !.inbox = Append(@, [k |-> "stop"])]
                                  ELSE buf[f]]
    /\ UNCHANGED <<cfg, disk, rec, editor, cnt, typed, g>>

TaskHalted ==
    \/ ~task.alive
    \/ /\ task.handled
       /\ \A r \in Reqs : req[r].st \notin {"sent", "inflight"}
       /\ StopWaitsForSave \/ \A r \in Reqs : req[r].st # "parked"

---------------------------------------------------------------------------
(* You, through the editor. The editor makes one synchronous call at a    *)
(* time, and waits for a write it started to commit.                       *)

Call(f, m, ed) ==
    /\ buf[f].open /\ ~Busy(buf[f])
    /\ Handle(f, buf[f], m, "editor", [ed EXCEPT !.wait = TRUE])

Type(u) ==
    /\ EditorIdle /\ ~typed[u]
    /\ typed' = [typed EXCEPT ![u] = TRUE]
    /\ Call(FileOf(u), [k |-> "type", a |-> u], editor)
    /\ UNCHANGED <<cfg, task, cnt>>

Undo(u) ==
    /\ EditorIdle
    /\ buf[FileOf(u)].au[u] = "user" /\ u \notin buf[FileOf(u)].saved
    /\ Call(FileOf(u), [k |-> "undo", a |-> u], editor)
    /\ UNCHANGED <<cfg, task, cnt, typed>>

\* With auto-save on, an explicit :w adds no behaviour auto-save does not already have (it only makes the editor wait), so it is left out.
Save(f) ==
    /\ ~AutoSave
    /\ EditorIdle /\ Dirty(buf[f]) /\ ~buf[f].blocked
    /\ Call(f, [k |-> "save"], editor)
    /\ UNCHANGED <<cfg, task, cnt, typed>>

AnswerPrompt(f) ==
    /\ EditorIdle /\ buf[f].blocked
    /\ \E x \in {"force", "revert"} : Call(f, [k |-> x], editor)
    /\ UNCHANGED <<cfg, task, cnt, typed>>

HasMinga(f) == \E a \in MAtoms : buf[f].au[a] = "minga"

Keep(f) ==
    /\ EditorIdle /\ HasMinga(f) /\ cnt.reviews < MaxReview
    /\ cnt' = [cnt EXCEPT !.reviews = @ + 1]
    /\ Call(f, [k |-> "keep"], editor)
    /\ UNCHANGED <<cfg, task, typed>>

\* SPC a d. With unsaved edits you answer y: drop, save, reject (decision 6).
StartRejectHere(f) ==
    /\ EditorIdle /\ buf[f].open /\ HasMinga(f) /\ cnt.reviews < MaxReview
    /\ cnt' = [cnt EXCEPT !.reviews = @ + 1]
    /\ LET P == TaskParked(buf[f])
           drop == [k |-> "drop_y", f |-> f]
           save == [k |-> "save", f |-> f]
           rej == [k |-> "reject", f |-> f]
       IN IF Dirty(buf[f])
          THEN /\ editor' = [editor EXCEPT !.prog = IF SaveBeforeDrop THEN <<save, drop, rej>> ELSE <<drop, save, rej>>]
               /\ g' = [g EXCEPT !.yPark = [r \in Reqs |-> @[r] \/ r \in P]]
               /\ req' = [r \in Reqs |-> IF r \in P THEN [req[r] EXCEPT !.cancel = TRUE] ELSE req[r]]
          ELSE /\ editor' = [editor EXCEPT !.prog = <<rej>>]
               /\ UNCHANGED <<g, req>>
    /\ UNCHANGED <<cfg, disk, rec, buf, task, typed>>

\* SPC a u. With unsaved files you answer y: stop the task, save, reject file by file (decision 6).
StartUndoTask ==
    /\ EditorIdle /\ (\A f \in Files : buf[f].open) /\ (\E f \in Files : HasMinga(f))
    /\ cnt.reviews < MaxReview
    /\ cnt' = [cnt EXCEPT !.reviews = @ + 1]
    /\ LET y == \E f \in Files : Dirty(buf[f])
           per(f) == <<[k |-> "save", f |-> f], [k |-> "reject", f |-> f], [k |-> "passed", f |-> f]>>
       IN editor' = [editor EXCEPT !.prog = IF y THEN <<[k |-> "stop", f |-> "none"], [k |-> "halt", f |-> "none"]>>
                                          \o per("f1") \o per("f2")
                                     ELSE <<[k |-> "reject", f |-> "f1"], [k |-> "reject", f |-> "f2"]>>]
    /\ UNCHANGED <<cfg, disk, rec, buf, task, req, typed, g>>

\* Cmd-. The task hears it asynchronously. Under CancelFlags its requests are marked cancelled at once.
PressStopG == [g EXCEPT !.pressPark = [r \in Reqs |-> @[r] \/ req[r].st = "parked"]]
PressStopReq == [r \in Reqs |-> IF req[r].st \notin Done THEN [req[r] EXCEPT !.cancel = TRUE] ELSE req[r]]

PressStop ==
    /\ task.alive /\ ~task.pressed /\ \E r \in Reqs : req[r].st \notin Done
    /\ task' = [task EXCEPT !.pressed = TRUE]
    /\ g' = PressStopG
    /\ req' = PressStopReq
    /\ UNCHANGED <<cfg, disk, rec, buf, editor, cnt, typed>>

\* The editor runs the next step of a multi-step command.
EditorStep ==
    /\ ~editor.wait /\ editor.prog # <<>>
    /\ LET c == Head(editor.prog)
           rest == [editor EXCEPT !.prog = Tail(editor.prog)]
       IN CASE c.k = "stop" ->
                 /\ editor' = rest
                 /\ IF task.alive /\ ~task.pressed
                    THEN task' = [task EXCEPT !.pressed = TRUE] /\ g' = PressStopG /\ req' = PressStopReq
                    ELSE UNCHANGED <<task, g, req>>
                 /\ UNCHANGED <<buf, disk, rec>>
            [] c.k = "halt" ->
                 /\ ~UndoWaitsForHalt \/ TaskHalted
                 /\ editor' = rest
                 /\ UNCHANGED <<buf, disk, rec, task, g, req>>
            [] c.k = "passed" ->
                 /\ editor' = rest
                 /\ g' = [g EXCEPT !.undoPassed[c.f] = TRUE]
                 /\ UNCHANGED <<buf, disk, rec, task, req>>
            [] c.k = "save" /\ ~Dirty(buf[c.f]) ->
                 /\ editor' = rest
                 /\ UNCHANGED <<buf, disk, rec, task, g, req>>
            [] OTHER ->
                 /\ Call(c.f, [k |-> c.k], rest)
                 /\ UNCHANGED task
    /\ UNCHANGED <<cfg, cnt, typed>>
---------------------------------------------------------------------------
(* The world: an outside writer, a crash, a restart.                      *)

\* A git checkout or a formatter in your terminal. It adds O1, and a checkout may also take Minga's lines out.
OutsideWrite ==
    /\ cnt.outsides < MaxOutside
    /\ cnt' = [cnt EXCEPT !.outsides = @ + 1]
    /\ LET f == FileOf("O1")
       IN \E removeMinga \in BOOLEAN :
            LET d == (IF removeMinga THEN disk[f] \ MAtoms ELSE disk[f]) \cup {"O1"}
            IN /\ disk' = [disk EXCEPT ![f] = d]
               /\ g' = [g EXCEPT
                          !.trueAuth[f] = [a \in Atoms |-> IF a \in d
                                                            THEN IF a \in disk[f] THEN @[a] ELSE "untracked"
                                                            ELSE "none"],
                          !.outRemoved = @ \cup ((disk[f] \cap MAtoms) \ d),
                          \* It lands between a call's check and its atomic rename: decision 7 accepts losing it.
                          !.windowHit[f] = @ \/ (buf[f].ph.st = "pend")]
    /\ UNCHANGED <<cfg, rec, buf, editor, task, req, typed>>

\* The whole OS process dies. Disk and records survive; buffers, mailboxes, parked calls, the editor and the task do not.
Crash ==
    /\ cnt.crashes < MaxCrash
    /\ cnt' = [cnt EXCEPT !.crashes = @ + 1]
    /\ buf' = [f \in Files |-> ClosedBuf]
    /\ editor' = [prog |-> <<>>, wait |-> FALSE]
    /\ task' = [task EXCEPT !.alive = FALSE]
    /\ req' = [r \in Reqs |-> IF req[r].st \in Done THEN req[r] ELSE [req[r] EXCEPT !.st = "lost"]]
    /\ UNCHANGED <<cfg, disk, rec, typed, g>>

\* Decision 7, "Opening a file". Your unsaved edits would come back from the swap file; that path is out of scope here.
Restart ==
    /\ \A f \in Files : ~buf[f].open
    /\ cnt.crashes > 0
    /\ buf' = [f \in Files |-> [ClosedBuf EXCEPT !.open = TRUE, !.au = OpenAuth(rec[f], disk[f]), !.saved = disk[f]]]
    /\ rec' = [f \in Files |->
                 IF PromotePendingOnOpen
                    /\ ~(rec[f].committed.has /\ Text(rec[f].committed.au) = disk[f])
                    /\ rec[f].pending.has /\ Text(rec[f].pending.au) = disk[f]
                 THEN [committed |-> rec[f].pending, pending |-> NoCp]
                 ELSE rec[f]]
    /\ UNCHANGED <<cfg, disk, editor, task, req, cnt, typed, g>>

---------------------------------------------------------------------------

UserStep ==
    \/ \E u \in UAtoms : Type(u) \/ Undo(u)
    \/ \E f \in Files : Save(f) \/ AnswerPrompt(f) \/ Keep(f) \/ StartRejectHere(f)
    \/ StartUndoTask
    \/ PressStop

Next ==
    \/ \E f \in Files : BufStep(f) \/ Watcher(f) \/ AutoSaveFires(f)
    \/ \E r \in Reqs : TaskIssue(r)
    \/ TaskHandleStop
    \/ EditorStep
    \/ UserStep
    \/ OutsideWrite
    \/ Crash
    \/ Restart

Fairness ==
    /\ \A f \in Files : WF_vars(BufStep(f)) /\ WF_vars(Watcher(f)) /\ WF_vars(AutoSaveFires(f))
    /\ \A r \in Reqs : WF_vars(TaskIssue(r))
    /\ WF_vars(TaskHandleStop)
    /\ WF_vars(EditorStep)
    /\ WF_vars(Restart)
    /\ UserAnswersPrompts => \A f \in Files : WF_vars(AnswerPrompt(f))

Spec == Init /\ [][Next]_vars /\ Fairness

---------------------------------------------------------------------------
(* Properties. AC numbers refer to #4722.                                 *)

\* AC 1, decisions 4 and 6: text you typed and have not saved never reaches the disk through a Minga write or a reject.
UnsavedNeverOnDisk ==
    \A f \in Files : disk[f] \cap UAtoms \subseteq g.userSaved[f]

\* AC 1, decisions 6 and 12: a parked request never lands after the buffer handled its task's stop.
NoLandAfterStop == \A r \in Reqs : ~g.lateStop[r]

\* AC 1, decisions 6 and 12: a parked request never lands after you pressed Cmd-. or answered y.
NoLandAfterStopPressed == \A r \in Reqs : ~g.latePress[r]
NoLandAfterY == \A r \in Reqs : ~g.lateY[r]

\* Decision 6: SPC a u's y stops the task first, "so it cannot write files the reject has already passed".
NoLandAfterUndoPassed == \A r \in Reqs : ~g.lateUndo[r]

\* AC 1, decision 5: parked requests are retried in the order they parked.
PosIn(s, x) == CHOOSE i \in 1..Len(s) : s[i] = x
ArrivalOrder ==
    \A f \in Files : \A i, j \in 1..Len(g.resolveLog[f]) :
        i < j => PosIn(g.parkLog[f], g.resolveLog[f][i]) < PosIn(g.parkLog[f], g.resolveLog[f][j])

\* AC 1, decision 12: a task's result names exactly the edits that reached the disk.
ResultNamesWrites ==
    \A r \in Reqs : task.alive /\ req[r].st \in Done => (req[r].st = "applied" <=> g.landed[r])

\* AC 1, decision 12: a halted task has no write in progress; stop never cuts one short.
StopHaltsCleanly ==
    task.alive /\ task.handled /\ TaskHalted => \A f \in Files : buf[f].ph.kind # "minga"

\* AC 2, decision 7: if the process died now, opening each file would attribute every line correctly.
\* A line Minga wrote and you have not reviewed keeps its mark; no line gets a wrong author.
CrashSafeNow ==
    \A f \in Files :
        LET o == OpenAuth(rec[f], disk[f])
            t == g.trueAuth[f]
        IN \A a \in disk[f] :
              /\ o[a] \in {"minga", "kept"} => a \in MAtoms
              /\ o[a] = "user" => a \in UAtoms
              /\ t[a] = "minga" => o[a] = "minga"
              /\ t[a] = "kept" => o[a] \in {"minga", "kept"}

\* AC 2: no Minga write is lost. It stays on disk until you reject it or an outside change takes it out.
NoMingaWriteLost ==
    \A r \in Reqs : g.landed[r] =>
        Atom(r) \in disk[ReqFile(r)] \/ Atom(r) \in g.rejected \/ Atom(r) \in g.outRemoved

\* AC 3, decision 7: a Minga write, reject or save never writes over an outside change it could have seen.
\* The one window the ADR accepts (an outside write between the check and the rename) is excluded.
OutsideNotOverwritten == ~g.blind

\* AC 1: with auto-save on, every parked request eventually applies or is refused (or is dropped by a stop or y).
ParkedResolves == \A r \in Reqs : (req[r].st = "parked") ~> (req[r].st \in Done)

=============================================================================
