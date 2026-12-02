------------------------- MODULE MergeQueueCleanup -------------------------
EXTENDS Integers

(* Act                       Implementation or design
   Rebuild / Retry            GitHub merge queue and Actions run attempts
   Dequeue / Land             GitHub queue lifecycle and main first-parent history
   ReadRef / ObserveRetirement Proposed sweep and lifecycle notification
   Prepare                    Proposed sweep's final reads and cancellation decision
   Cancel                     Actions cancellation by run ID, or a conditional service operation

   One tail PR has an original request, a replacement on a different base, and
   a rerun of the original Actions run. The rerun may serve a recreated ref.
   A later queue entry may also need the original SHA as a prefix even after
   its ref disappears. These cases are allowed without assuming GitHub
   promises to reuse any of those identities.

   Ref observations may be stale arbitrarily long. Retirement observations
   concern an exact attempt at the time they are made. Only "fenced" assumes
   the writer can atomically compare the attempt and its live consumers at
   cancellation. GitHub's cancel-by-run-ID API does not offer that operation. *)

CONSTANT Policies

Attempts == {"original", "replacement", "rerun"}
RunId(a) == IF a = "replacement" THEN 2 ELSE 1
Source(a) == IF a = "replacement" THEN 2 ELSE 1
Heads == 0..3
Statuses == {"absent", "queued", "running", "finished", "cancelled"}
NoAttempt == "none"

ASSUME /\ Policies # {}
       /\ Policies \subseteq {"read-only", "ref-sweep", "retired-run-id", "fenced"}

VARIABLES policy, status, head, landed, oldEnough, selected, misses, retired,
          prepared, cancelledWhileLive, cancelledAfterLanding, wrongAttempt

vars == <<policy, status, head, landed, oldEnough, selected, misses, retired,
          prepared, cancelledWhileLive, cancelledAfterLanding, wrongAttempt>>
decision == <<selected, misses, retired, prepared>>
violations == <<cancelledWhileLive, cancelledAfterLanding, wrongAttempt>>

Init ==
    /\ policy \in Policies
    /\ status = [a \in Attempts |-> IF a = "original" THEN "queued" ELSE "absent"]
    /\ head = 1
    /\ landed = {}
    /\ oldEnough = FALSE
    /\ selected = NoAttempt
    /\ misses = 0
    /\ retired = FALSE
    /\ prepared = FALSE
    /\ cancelledWhileLive = {}
    /\ cancelledAfterLanding = {}
    /\ wrongAttempt = {}

Terminal(a) == status[a] \in {"finished", "cancelled"}

CurrentAttempt(a) ==
    IF RunId(a) = 1 /\ status["rerun"] # "absent" THEN "rerun" ELSE a

Live(a) == head = Source(a) \/ (head = 3 /\ Source(a) = 1)

Protected(a) == Live(a) \/ Source(a) \in landed

Rebuild ==
    /\ status["replacement"] = "absent"
    /\ status' = [status EXCEPT !["replacement"] = "queued"]
    /\ head' = 2
    /\ UNCHANGED <<policy, landed, oldEnough, decision, violations>>

Retry ==
    /\ Terminal("original")
    /\ status["rerun"] = "absent"
    /\ 1 \notin landed
    /\ status' = [status EXCEPT !["rerun"] = "queued"]
    /\ head' = 1
    /\ UNCHANGED <<policy, landed, oldEnough, decision, violations>>

RequestDescendant ==
    /\ head = 0
    /\ 1 \notin landed
    /\ head' = 3
    /\ UNCHANGED <<policy, status, landed, oldEnough, decision, violations>>

Dequeue ==
    /\ head # 0
    /\ head' = 0
    /\ UNCHANGED <<policy, status, landed, oldEnough, decision, violations>>

Land ==
    /\ head # 0
    /\ landed' = landed \cup (IF head = 3 THEN {1, 3} ELSE {head})
    /\ head' = 0
    /\ UNCHANGED <<policy, status, oldEnough, decision, violations>>

Run(a, result) ==
    /\ \/ status[a] = "queued" /\ result \in {"running", "finished"}
       \/ status[a] = "running" /\ result = "finished"
    /\ status' = [status EXCEPT ![a] = result]
    /\ UNCHANGED <<policy, head, landed, oldEnough, decision, violations>>

GraceElapsed ==
    /\ ~oldEnough
    /\ oldEnough' = TRUE
    /\ UNCHANGED <<policy, status, head, landed, decision, violations>>

Select(a) ==
    /\ selected = NoAttempt
    /\ status[a] = "queued"
    /\ a = CurrentAttempt(a)
    /\ selected' = a
    /\ UNCHANGED <<policy, status, head, landed, oldEnough, misses, retired, prepared, violations>>

ReadRef(result) ==
    /\ selected # NoAttempt
    /\ ~prepared
    /\ result \in {"present", "absent", "error"}
    /\ misses' = CASE result # "absent" -> 0
                      [] misses < 2 -> misses + 1
                      [] OTHER -> 2
    /\ UNCHANGED <<policy, status, head, landed, oldEnough, selected, retired, prepared, violations>>

ObserveRetirement ==
    /\ selected # NoAttempt
    /\ ~Protected(selected)
    /\ retired' = TRUE
    /\ UNCHANGED <<policy, status, head, landed, oldEnough, selected, misses, prepared, violations>>

Prepare ==
    /\ selected # NoAttempt
    /\ ~prepared
    /\ selected = CurrentAttempt(selected)
    /\ status[selected] = "queued"
    /\ CASE policy \in {"read-only", "ref-sweep"} -> oldEnough /\ misses = 2
         [] OTHER -> retired
    /\ prepared' = TRUE
    /\ UNCHANGED <<policy, status, head, landed, oldEnough, selected, misses, retired, violations>>

Cancel ==
    /\ prepared
    /\ policy # "read-only"
    /\ LET target == CurrentAttempt(selected) IN
        /\ status[target] = "queued"
        /\ policy = "fenced" => target = selected /\ ~Protected(target)
        /\ status' = [status EXCEPT ![target] = "cancelled"]
        /\ cancelledWhileLive' = cancelledWhileLive \cup
            (IF Live(target) THEN {target} ELSE {})
        /\ cancelledAfterLanding' = cancelledAfterLanding \cup
            (IF Source(target) \in landed THEN {target} ELSE {})
        /\ wrongAttempt' = wrongAttempt \cup (IF target # selected THEN {target} ELSE {})
    /\ UNCHANGED <<policy, head, landed, oldEnough, decision>>

Reset ==
    /\ selected # NoAttempt
    /\ selected' = NoAttempt
    /\ misses' = 0
    /\ retired' = FALSE
    /\ prepared' = FALSE
    /\ UNCHANGED <<policy, status, head, landed, oldEnough, violations>>

Next ==
    \/ Rebuild
    \/ Retry
    \/ RequestDescendant
    \/ Dequeue
    \/ Land
    \/ \E a \in Attempts : Select(a) \/ \E r \in {"running", "finished"} : Run(a, r)
    \/ GraceElapsed
    \/ \E result \in {"present", "absent", "error"} : ReadRef(result)
    \/ ObserveRetirement
    \/ Prepare
    \/ Cancel
    \/ Reset

Spec == Init /\ [][Next]_vars

TypeOK ==
    /\ policy \in Policies
    /\ status \in [Attempts -> Statuses]
    /\ head \in Heads
    /\ landed \subseteq {1, 2, 3}
    /\ oldEnough \in BOOLEAN
    /\ selected \in Attempts \cup {NoAttempt}
    /\ misses \in 0..2
    /\ retired \in BOOLEAN
    /\ prepared \in BOOLEAN
    /\ prepared => selected \in Attempts
    /\ cancelledWhileLive \subseteq Attempts
    /\ cancelledAfterLanding \subseteq Attempts
    /\ wrongAttempt \subseteq Attempts

NoLiveAttemptCancelled == cancelledWhileLive = {}
NoLandedAttemptCancelled == cancelledAfterLanding = {}
NoDifferentAttemptCancelled == wrongAttempt = {}

CanCancelRetiredAttempt ==
    IF policy = "fenced" /\ prepared
    THEN (selected = CurrentAttempt(selected) /\ status[selected] = "queued" /\
           ~Protected(selected)) => ENABLED Cancel
    ELSE TRUE

=============================================================================
