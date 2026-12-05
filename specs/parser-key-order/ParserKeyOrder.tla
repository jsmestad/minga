--------------------------- MODULE ParserKeyOrder ---------------------------
\* Keys that wait for an answer still run in the order they were typed or replayed (#4723, for the design question in #4497).
\*
\* Today a key such as `]f`, `vif`, `%` or `SPC s i` blocks the Editor process on a GenServer.call to the parser worker, and that block is the only thing that keeps `]fdd`, macro replay and dot-repeat in order. This model makes the wait asynchronous and checks, under every timing of answers, edits, timeouts, parser restarts and buffer closes, whether a design still runs every key in order and never applies an answer to text it was not computed for.
\*
\* A key is abstract. "W" is a key that waits for an answer (a parser motion or text object such as `]f`, or the LSP `gd`), "E" is an edit at the cursor (such as `dd`), and "M" is `@q`, which replays the sequence Macro in one step, the way MacroReplay.replay/2 does today. Dot-repeat replays its keys the same way (ChangeTracking.replay_last_change/2), so "M" stands for both.
\*
\* Every key gets a logical number in the order it was typed or replayed, with a macro's keys numbered where the macro key was typed. The Editor appends one entry to `log` when a key takes effect, including a wait that ends with no effect, so "in order" means log[i].id = i.
\*
\* The constant Design picks what keeps later keys behind a waiting key:
\*   "EditorQueue": the Editor keeps a queue. While a key waits, later typed keys are received (and rendered) but queued, and a macro key puts its replayed keys at the head of the queue when it reaches the head itself.
\*   "FrontendBarrier": the frontend sends an input_barrier (0x5E) after each key and holds further input until the frame that echoes it, and the BEAM withholds that echo while a key waits. The Editor itself does not queue.
\*   "NoOrdering": the wait is asynchronous and nothing holds later keys back (#4723 AC 3).
\*   "TodayLSP": today's `gd`. The request goes out asynchronously, later keys run at once, and the answer is dropped if the buffer version or cursor changed (#4723 AC 2). It behaves exactly like NoOrdering; it has its own name so the table below can point at the code.
\*
\* What each action stands for. "Today" is code on main; "design" is behaviour a candidate would add.
\*
\* | Action        | Code it represents |
\* |---------------|--------------------|
\* | FrontendSend  | The frontend writes key_press (0x01). Design FrontendBarrier: it also writes input_barrier (0x5E, docs/PROTOCOL.md) and holds input until the commit_frame that echoes it, as scripts/minga-drive already does after a batch. |
\* | EditorReceive | Today: lib/minga_editor.ex handle_info({:minga_input, {:key_press, ...}}) -> Input.Router.dispatch/3 -> KeyDispatch.handle_key/3, which renders afterwards (Router post_action_housekeeping). A macro key goes Commands.Macros.replay_last/1 -> KeyDispatch.execute_admitted_command/2 -> MacroReplay.replay/2, which feeds every recorded key through do_handle_key/3 in one Enum.reduce, so the whole macro runs in one step. Design EditorQueue: the key is appended to the queue instead. |
\* | EditorRun     | Design EditorQueue only: the head of the queue runs when no key waits; a macro key expands into its replayed keys there. |
\* | RunOne "E"    | An edit command (Minga.Buffer.apply_edit/6) bumps the buffer version. |
\* | RunOne "W"    | Today: Commands.goto_textobject/4 -> Parser.Manager.request_textobject_target/7 -> Parser.Worker GenServer.call, which blocks. Helpers.request_textobject/5, movement.ex, syntax_selection.ex, indent.ex and ui/picker/symbol_source.ex have the same shape. The request is sequence-fenced (RequestHandler.enqueue/7 and defer, InFlight owner {:request, ...}), so it is answered on the tree of the text it was sent against; the model records that text in the request. TodayLSP: LspActions.goto_definition/1 -> send_navigation_request -> LSP.Client.request/3 (asynchronous) and track_response_request with the captured buffer version and cursor. |
\* | ServerAnswer  | Parser: RequestHandler.reply/3 -> GenServer.reply. LSP: the client sends {:lsp_response, ref, result}. Answers may arrive after any delay, or never. |
\* | ServerRestart | When the parser Port exits, PortLifecycle.fail_pending/2 calls RequestHandler.fail_all/1, which replies nil to every request. A crash of the Parser.Worker process itself ends today's GenServer.call at once with an exit (answered nil by `catch :exit`), not a timeout; in an asynchronous design that is a lost reply ended by a monitor or the timeout. Both are covered by letting any subset of the answers be nil and the rest go missing. |
\* | CloseBuffer   | A closed or dead buffer reaches RequestHandler.fail_buffer/2 through BufferLifecycle (fail_requests, after release_buffer) and ParseSync (fail_requests), which replies nil to that buffer's requests. The buffer that becomes active is different text. |
\* | ExternalEdit  | An edit that does not come from a key: an agent edit, an LSP workspace edit, a reload from disk. |
\* | EditorAnswer  | Today, parser: the GenServer.call returns, and nil means no effect (Worker.request_* `catch :exit, _ -> nil`). TodayLSP: LspEventHandler.handle({:lsp_response, ...}) -> dispatch_pending_response -> response_current?/6, which silently drops the answer when the buffer version, cursor, active buffer or tab changed, and otherwise LspActions.handle_definition_response/3 jumps. Answers are matched to the waiting key by request id (today the call ref or the LSP ref), so a late answer is dropped. |
\* | EditorTimeout | Today: the 2 s GenServer.call timeout (@default_textobject_request_timeout_ms) or RequestHandler.timeout/2. LSP: LSP.Client @request_timeout replies {:error, :timeout}. The wait ends with no effect. |
\* | EditorEcho    | Design FrontendBarrier: the BEAM commits the frame that echoes the barrier's input_seq (handle_info({:minga_input, {:input_barrier, seq}})) only once no key waits. |
EXTENDS Naturals, Sequences, FiniteSets

CONSTANTS
    Design,            \* "EditorQueue", "FrontendBarrier", "NoOrdering" or "TodayLSP"
    Script,            \* the keys the user types, a sequence over {"W", "E", "M"}
    Macro,             \* the keys "M" replays, a sequence over {"W", "E"}
    ReplayAt,          \* EditorQueue: "head" puts replayed keys first in the queue, "tail" appends them
    StaleCheck,        \* TRUE: an answer computed for older text is dropped instead of applied
    MaxExternalEdits,  \* edits that do not come from a key
    MaxRestarts,       \* parser (or language server) restarts
    MaxCloses          \* closes of the buffer a key waits on

\* Key sequences the .cfg files pick with `Script <- ...` and `Macro <- ...`.
AllCases == <<"W", "E", "M", "E">>   \* `]f` `dd` `@q` `dd`
TypedFdd == <<"W", "E">>             \* `]f` then `dd` typed (or `gd` then `dd`)
MacroBehindWait == <<"W", "M", "E">> \* `]f` `@q` `dd`, with `@q` queued behind the wait
Fdd == <<"W", "E">>                  \* the macro `]fdd`

ASSUME Design \in {"EditorQueue", "FrontendBarrier", "NoOrdering", "TodayLSP"}
ASSUME ReplayAt \in {"head", "tail"}
ASSUME StaleCheck \in BOOLEAN

\* Logical numbering: typed key i owns ids Before(i-1)+1 .. Before(i).
Width(k) == IF k = "M" THEN Len(Macro) ELSE 1
RECURSIVE Before(_)
Before(i) == IF i = 0 THEN 0 ELSE Before(i - 1) + Width(Script[i])
N == Before(Len(Script))
IdsOf(i) == [k \in 1..Width(Script[i]) |-> Before(i - 1) + k]
KindOf(id) ==
    LET i == CHOOSE j \in 1..Len(Script) : Before(j - 1) < id /\ id <= Before(j)
    IN IF Script[i] = "M" THEN Macro[id - Before(i - 1)] ELSE Script[i]

VARIABLES
    typed,        \* how many keys of Script the frontend has sent
    chan,         \* typed key indices in flight from the frontend to the Editor (FIFO, the Port)
    hold,         \* FrontendBarrier: the frontend holds input until the echo frame
    pending,      \* EditorQueue: the Editor's queue, items <<"typed", i>> or <<"key", id>>
    outstanding,  \* keys waiting for an answer: [id, rid, text]
    requests,     \* requests the server has not answered: [rid, text]
    answers,      \* answers delivered to the Editor's mailbox: [rid, ok]
    nextRid,      \* next request id
    text,         \* the buffer the keys act on: <<buffer, version>>
    log,          \* effects in the order they happened: [id, outcome, pressed, applied]
    edits, restarts, closes

vars == <<typed, chan, hold, pending, outstanding, requests, answers, nextRid, text, log,
          edits, restarts, closes>>

Entry(id, outcome, pressed, applied) ==
    [id |-> id, outcome |-> outcome, pressed |-> pressed, applied |-> applied]

(* The Editor's own state as one record, so a whole macro can run in one step. *)
Cur == [text |-> text, log |-> log, out |-> outstanding, reqs |-> requests, rid |-> nextRid]

Install(st) ==
    /\ text' = st.text
    /\ log' = st.log
    /\ outstanding' = st.out
    /\ requests' = st.reqs
    /\ nextRid' = st.rid

RunOne(st, id) ==
    IF KindOf(id) = "E"
    THEN [st EXCEPT !.log = Append(@, Entry(id, "edit", st.text, st.text)),
                    !.text = <<@[1], @[2] + 1>>]
    ELSE [st EXCEPT !.out = @ \cup {[id |-> id, rid |-> st.rid, text |-> st.text]},
                    !.reqs = @ \cup {[rid |-> st.rid, text |-> st.text]},
                    !.rid = @ + 1]

RECURSIVE RunAll(_, _)
RunAll(st, ids) == IF ids = <<>> THEN st ELSE RunAll(RunOne(st, Head(ids)), Tail(ids))

KeyItems(i) == [k \in 1..Len(Macro) |-> <<"key", Before(i - 1) + k>>]

Init ==
    /\ typed = 0
    /\ chan = <<>>
    /\ hold = FALSE
    /\ pending = <<>>
    /\ outstanding = {}
    /\ requests = {}
    /\ answers = {}
    /\ nextRid = 1
    /\ text = <<1, 0>>
    /\ log = <<>>
    /\ edits = 0 /\ restarts = 0 /\ closes = 0

----------------------------------------------------------------------------
(* Frontend *)

FrontendSend ==
    /\ typed < Len(Script)
    /\ ~hold
    /\ chan' = Append(chan, typed + 1)
    /\ typed' = typed + 1
    /\ hold' = (Design = "FrontendBarrier")
    /\ UNCHANGED <<pending, outstanding, requests, answers, nextRid, text, log, edits, restarts, closes>>

----------------------------------------------------------------------------
(* Editor *)

EditorReceive ==
    /\ chan # <<>>
    /\ chan' = Tail(chan)
    /\ IF Design = "EditorQueue"
       THEN /\ pending' = Append(pending, <<"typed", Head(chan)>>)
            /\ UNCHANGED <<outstanding, requests, nextRid, text, log>>
       ELSE /\ Install(RunAll(Cur, IdsOf(Head(chan))))
            /\ UNCHANGED pending
    /\ UNCHANGED <<typed, hold, answers, edits, restarts, closes>>

EditorRun ==
    /\ Design = "EditorQueue"
    /\ pending # <<>>
    /\ outstanding = {}
    /\ LET item == Head(pending) IN
       IF item[1] = "typed" /\ Script[item[2]] = "M"
       THEN /\ pending' = IF ReplayAt = "head"
                          THEN KeyItems(item[2]) \o Tail(pending)
                          ELSE Tail(pending) \o KeyItems(item[2])
            /\ UNCHANGED <<outstanding, requests, nextRid, text, log>>
       ELSE LET id == IF item[1] = "typed" THEN Before(item[2] - 1) + 1 ELSE item[2]
            IN /\ pending' = Tail(pending)
               /\ Install(RunOne(Cur, id))
    /\ UNCHANGED <<typed, chan, hold, answers, edits, restarts, closes>>

EditorAnswer(a) ==
    /\ answers' = answers \ {a}
    /\ IF \E w \in outstanding : w.rid = a.rid
       THEN LET w == CHOOSE w \in outstanding : w.rid = a.rid
                outcome == IF ~a.ok THEN "failed"
                           ELSE IF StaleCheck /\ w.text # text THEN "stale"
                           ELSE "jump"
            IN /\ outstanding' = outstanding \ {w}
               /\ log' = Append(log, Entry(w.id, outcome, w.text, text))
       ELSE UNCHANGED <<outstanding, log>>
    /\ UNCHANGED <<typed, chan, hold, pending, requests, nextRid, text, edits, restarts, closes>>

EditorTimeout(w) ==
    /\ outstanding' = outstanding \ {w}
    /\ log' = Append(log, Entry(w.id, "timeout", w.text, text))
    /\ UNCHANGED <<typed, chan, hold, pending, requests, answers, nextRid, text, edits, restarts, closes>>

EditorEcho ==
    /\ Design = "FrontendBarrier"
    /\ hold
    /\ chan = <<>>
    /\ outstanding = {}
    /\ hold' = FALSE
    /\ UNCHANGED <<typed, chan, pending, outstanding, requests, answers, nextRid, text, log,
                   edits, restarts, closes>>

----------------------------------------------------------------------------
(* Parser (or language server) and the world around the buffer *)

ServerAnswer(r) ==
    /\ requests' = requests \ {r}
    /\ answers' = answers \cup {[rid |-> r.rid, ok |-> TRUE]}
    /\ UNCHANGED <<typed, chan, hold, pending, outstanding, nextRid, text, log, edits, restarts, closes>>

ServerRestart ==
    /\ restarts < MaxRestarts
    /\ requests # {}
    /\ \E answered \in SUBSET requests :
          answers' = answers \cup {[rid |-> r.rid, ok |-> FALSE] : r \in answered}
    /\ requests' = {}
    /\ restarts' = restarts + 1
    /\ UNCHANGED <<typed, chan, hold, pending, outstanding, nextRid, text, log, edits, closes>>

ExternalEdit ==
    /\ edits < MaxExternalEdits
    /\ text' = <<text[1], text[2] + 1>>
    /\ edits' = edits + 1
    /\ UNCHANGED <<typed, chan, hold, pending, outstanding, requests, answers, nextRid, log, restarts, closes>>

CloseBuffer ==
    /\ closes < MaxCloses
    /\ LET closed == {r \in requests : r.text[1] = text[1]}
       IN /\ requests' = requests \ closed
          /\ answers' = answers \cup {[rid |-> r.rid, ok |-> FALSE] : r \in closed}
    /\ text' = <<text[1] + 1, 0>>
    /\ closes' = closes + 1
    /\ UNCHANGED <<typed, chan, hold, pending, outstanding, nextRid, log, edits, restarts>>

Finished ==
    /\ Len(log) = N
    /\ UNCHANGED vars

Next ==
    \/ FrontendSend
    \/ EditorReceive
    \/ EditorRun
    \/ \E a \in answers : EditorAnswer(a)
    \/ \E w \in outstanding : EditorTimeout(w)
    \/ EditorEcho
    \/ \E r \in requests : ServerAnswer(r)
    \/ ServerRestart
    \/ ExternalEdit
    \/ CloseBuffer
    \/ Finished

(* The server may never answer; the Editor's timeout is what ends a wait. *)
Spec ==
    /\ Init /\ [][Next]_vars
    /\ WF_vars(FrontendSend)
    /\ WF_vars(EditorReceive)
    /\ WF_vars(EditorRun)
    /\ WF_vars(EditorEcho)
    /\ WF_vars(\E a \in answers : EditorAnswer(a))
    /\ WF_vars(\E w \in outstanding : EditorTimeout(w))

----------------------------------------------------------------------------
(* The rules of #4723 AC 1 *)

\* Rule 1: every key takes effect in the order it was typed or replayed, exactly once.
KeyOrder == \A i \in 1..Len(log) : log[i].id = i

\* Rule 2: a waiting key only acts on the text it was pressed against. When the text changed before the answer, the wait ends with no effect ("stale"); a design could instead ask again, but it must never apply the old range to the newer text.
NoStaleRange == \A i \in 1..Len(log) : log[i].outcome = "jump" => log[i].pressed = log[i].applied

\* Rule 3: a timeout ends the wait with no effect ("timeout"), and a parser restart or a closed buffer ends it with the nil answer the worker sends ("failed") or, if that answer is lost, with the timeout. KeyOrder, NoStaleRange and AllKeysTakeEffect carry this rule: the wait always ends, never with an answer for other text, and the keys behind it still run in order and to the end. WaitOutcomes is only a sanity check that each kind of key logs a known outcome; it cannot fail in this model.
WaitOutcomes ==
    \A i \in 1..Len(log) :
        log[i].outcome \in IF KindOf(log[i].id) = "E" THEN {"edit"}
                           ELSE {"jump", "stale", "failed", "timeout"}

\* Rule 4: while a key waits, the Editor still takes the next input event (and renders it), so nothing waits on the parser. TLC's deadlock check and AllKeysTakeEffect show that no state leaves the pipeline stuck, even when the parser never answers. AcceptsInputWhileWaiting is vacuous under FrontendBarrier, because the frontend sends nothing while a key waits, so chan is always empty then.
AcceptsInputWhileWaiting == (outstanding # {} /\ chan # <<>>) => ENABLED EditorReceive

AllKeysTakeEffect == <>(Len(log) = N)

TypeOK ==
    /\ typed \in 0..Len(Script)
    /\ hold \in BOOLEAN
    /\ Len(log) <= N
    /\ Cardinality(outstanding) <= N
=============================================================================
