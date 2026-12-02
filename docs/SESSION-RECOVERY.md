# Session Recovery

If Minga crashes, or you quit and come back later, your agent conversations are still there. You can reopen a saved session and continue it, and the model sees the conversation that really happened, including its tool calls and their results. Minga does not rerun a tool call that was interrupted. It marks that call's outcome as unknown in the transcript, so you can check the result before you continue.

This page is for readers who want to know how that works and what its limits are. It describes what Minga stores for each session and how it restores it.

A saved session must resume from the model conversation that actually completed, not from a reconstruction of the visible transcript. Minga stores the lossless provider continuation beside the editable display history and restores both as one session snapshot.

## Unreviewed file changes

Reopen the file to review its pending Minga changes. You do not have to find it first: each project keeps a list of its files with unreviewed Minga changes, rebuilt from the review records when the session starts, so `*minga-review*` (`SPC a r`) lists them for their task even when nobody has opened them since the restart, and which-key's Review entry counts them. The buffer keeps their authorship and Reject anchors separately from the conversation, so you do not have to reopen the task or restore the old window layout. Saving writes your current file and records its review state, but does not Keep the changes. `SPC a u` names the latest task in the current buffer and asks before rejecting its changes. Your own edits stay.

A recovered unsaved file gets the review state that was recorded with those bytes. While a saved file has Minga changes nobody kept or rejected, its review record also keeps the saved text (up to 64 MiB). So when the file changed outside Minga in the meantime, for example after a `git checkout` or a formatter run in your terminal, reopening it restores the review state against that text and records the difference as untracked changes: unchanged lines keep their author, and only the lines that changed lose Minga's marks. A save writes the new checkpoint as pending before it writes the file and promotes it afterwards, so a crash between the two still finds a checkpoint for whatever the file holds. When the marks cannot come back (the file changed and no text was kept, or the record cannot be read), the changes become untracked, and the start says once in *Messages*: "Could not restore review marks for N files; their changes are now untracked." (for one file: "for 1 file; its changes are now untracked.") Reopening a file does not restore your ordinary undo stack.

Reject and explicit review restore update the buffer and its recovery checkpoint, not the project file. Save to write the current buffer to disk. A later ordinary edit resumes auto-save if it was enabled. To discard recovered review text without saving it, use `:e!` to reload the file.

If the file on disk changed after a review swap was written, Minga does not replace it on startup. Open the waiting text from recovery to inspect it yourself. If the file save succeeds but the review checkpoint fails, *Messages* reports that distinction.

If Minga cannot confirm a swap discard before quitting, the editor reports the affected file in its log and exits with status 1. The next start can still offer that text. A forced buffer close stays open when discarding its swap fails.

## Draft storage

The Session store can keep a bounded composer draft without creating a model conversation. The version 7 record keeps the conversation and draft in separate members and commits them together. A conversation save preserves the last committed draft. A draft write names its expected revision, preserves the exact conversation payload, and rejects a stale write unless it is an exact retry. Clearing a draft advances its revision.

An older readable conversation without a draft starts at revision zero. A draft-only record has no conversation and does not appear in conversation history. Artifact pins cover both members. Automatic pruning skips a record with an unsent draft, and clearing conversation history leaves draft-only records intact. Explicit deletion removes the entire record. This storage contract is not composer autosave and does not authorize writing credential input.

## Completed turns

`MingaAgent.Session` owns two related records. The display transcript contains stable entry IDs, user-visible tool calls, thinking, usage, branches, and pins. The provider continuation contains the exact ReqLLM messages used for the next model request, including inline attachment bytes, grouped tool calls and results, reasoning details, and provider-native content.

After a turn completes, Session persists the continuation boundary, transcript, branch boundaries, pins, provider selection, usage, and memory snapshot together. Reopening the saved session restores that boundary. Collapsing tool output or thinking changes only the display transcript; it does not rewrite the next model request.

Adjacent native tool turns use the completed assistant ReqLLM message, not reconstructed display text. Ordered content, supported provider blocks and reasoning signatures, and the original tool-call group and IDs reach the next request through the selected transport's encoder. Text, thinking, tool progress, and usage are separate projections. A cancelled or malformed response is incomplete and never becomes a successful assistant turn.

Retained-output references and recovery bookkeeping stay in the durable history. The transient SDK request omits those host-only tool metadata fields after image hydration or unsupported-image projection, without removing provider-owned metadata. Tool arguments, result text, and filenames remain model-visible.

A branch can resume only from a recorded boundary. Branching from a display entry without a matching model boundary returns an error rather than guessing which provider messages belonged there. Switching branches restores the branch's messages and boundary identities together.

Changing models between turns keeps the same conversation and display history. Session converts only the active model continuation: ordinary text, supported attachments, and completed tool exchanges survive; incompatible reasoning signatures and native replay state do not. The target selection and converted continuation are persisted together before the provider adopts the change. Active branch boundaries are reindexed against the converted messages, while saved branch snapshots keep their original messages and epochs. Switching is refused during an active request or an unsettled tool group, or when substantive history cannot be represented by the target. See [agent model selection](AGENT-MODEL-SELECTION.md#native-replay-identity).

## Immutable request prefixes

Session's continuation owns an interned prefix store. Instructions and callback-free tool declarations are separate immutable components; an epoch joins their identities with the selected route and authentication evidence. The selected prefix also retains skill names, so a provider or runtime restart restores the selection without parsing historical prompt text or rewriting its immutable instructions. Requests, outcomes, tool checkpoints, boundaries, and branch snapshots reference that epoch. Display events report identity and status, not copies of the schema set.

Continuation codec version 4 stores each reachable component once. Dynamic declaration source owners are captured as durable binary identities before hashing, so an unloaded or removed extension cannot make its saved history undecodable; the changed live registry still requires an explicit transition. Versions 2 and 3 preserve their exact ReqLLM values, but missing historical prefix evidence remains unknown: today's prompt and registry cannot reconstruct it. Corrupt identities, digests, and dangling references are rejected. Branches retain their own references, and compaction keeps the provider's exact native window without prepending stored instructions.

Prefix changes require an idle request boundary with no unsettled tool group. Skill updates are previewed before effective mutation; a rejected transition or failed save leaves the last-good prefix and active skills unchanged. Unchanged turns and identical declarations reuse the same components and epoch. Model changes use the explicit history conversion described above; they do not require `/new`. See [native replay identity](AGENT-MODEL-SELECTION.md#native-replay-identity) for authentication and restart requirements.

Native loop refusals retain their structured context-transition identity through Session presentation. Their public error directs the user to retain the saved record or use `/new`; it is not reported as a provider outage or model-picker failure, and does not expose arbitrary diagnostic text.

## Live tool authority

An advertised declaration is not an execution grant. Session authorizes each correlated call using current mode, restrictions, permissions, and approval policy. After approval and hook/advice delays, Registry resolves the current registration and Executor validates arguments, builds its callback, and starts it once.

The final gate reads versioned policy before Registry resolution and validates the same ETS incarnation and option revisions afterward. Equal-value writes, allow–deny–allow changes, resets, source removal, and registration replacement cannot reuse an old grant. Refusal is an ordinary saved tool result; storage failure instead blocks continuation. Work that already crossed the start gate may settle after revocation. Revocation does not interrupt an instruction or undo an external effect.

## Default context and optional packs

Automatic memory injection, the built-in memory-write tool, default introspection tools, model-cycling commands, and backend choice in the default child-agent tool have been removed. Legacy `pi_rpc` configuration is rejected rather than resolved to an executable provider. Project/global instructions, selected skills, existing memory files, saved history, registered providers, and Runtime/Gateway introspection remain owned by their existing sources.

After the runtime starts, opt in to read-only memory discovery with `MingaAgent.ToolPacks.Memory.register()` or introspection with `MingaAgent.ToolPacks.Introspection.register()`. These packs are not registered automatically. New requests do not offer the hidden notebook tools. Existing notebook tool results remain readable in saved conversations.

## Resume unfinished tasks

Open **Tasks** in the Agent workspace, press `SPC a S k` in Normal mode, or run `/tasks` in the composer. Choose a row to inspect its status, blocker or result note, and any retained result. Enter copies the selected task details, including the reference token when one is available. An empty checklist reports that there are no tasks in this conversation. An active task remains active after cancellation or restart; that status does not mean the agent is currently working on it.

The model uses `todo_read` with no arguments to get the first page and its revision. If the result includes `next_offset`, pass it as `offset` with the same `expected_revision`. A null `next_offset` ends the list. If a revision changes while reading, start again at the first page.

To change the checklist, call `todo_write` with `expected_revision` and the complete `tasks` array. Keep each task's `id` and reuse its `result_ref` token when the evidence is unchanged. An empty array clears the list. A successful write returns the new revision and task count. A stale write or save failure does not publish the proposed update. These tools record task facts. They do not start or schedule work.

The checklist survives later prompts, compaction, and restart. Branching at an earlier resumable turn restores the task facts at that turn. Switching to the saved branch restores its own list. Changes do not carry across branches.

## Interrupted requests and tools

An interrupted provider request keeps its exact submitted prompt. The next continuation includes that prompt once; it does not replay a partial provider response.

Before an external tool effect starts, Session saves the assistant tool-call group and a single-attempt admission record. It saves each result before presenting that result as complete. During recovery:

- A call with a saved result keeps its recorded outcome and is not executed again.
- An admitted call without a saved result is marked indeterminate and is never run again automatically. If its exact delivery-key capture reached terminal storage before the process stopped, recovery attaches that retained `Output`; otherwise the result explicitly has no recovered output.
- A call without admission is marked not executed. It carries no execution duration, even when interruption is reported as an error.
- The recovered tool exchange receives a resumable boundary, so later branch operations do not truncate or invent the reconciled result.

A failed checkpoint or result save blocks further model execution. Minga preserves the last durable continuation and reports the persistence failure instead of claiming the newer state can resume safely.

Managed Session restart also waits for the prior provider and every registered effect worker to exit. A new generation cannot overlap an effect from the previous generation. Stopping or exhausting restart attempts keeps the session ID reserved until the Session, provider, and workers are down. The ownership and generation contract is described in [Architecture](ARCHITECTURE.md#agent-conversation-persistence-and-recovery).

## Keep source snapshots with an unsent draft

Open the destination Agent workspace, then select text in a file in your local editor. In Vim Visual mode, press `A` and choose the destination Agent workspace. On macOS, you can also choose **Attach Selection to Agent Draft** from the editor context menu. For a remote destination, check the server and session ID before confirming. The snapshot will be stored on that daemon.

To capture the whole current buffer, including changes you have not saved, press `SPC a x b` from the editor or choose **Attach Current Buffer to Agent Draft** in the macOS editor context menu. Choose the destination Agent workspace. The attachment is labeled **Buffer snapshot** and does not read the file from disk. The limit is 32 KiB per snapshot.

To attach a saved project file without opening it, press `SPC a x f` or choose **Attach project file** under **Draft attachments**. Select the file, then choose the destination Agent workspace. The **File snapshot** contains the saved text from disk, not any unsaved edits in an open buffer. Inspect or remove it from **Draft attachments** before sending. Only nonempty UTF-8 text up to 32 KiB can be attached this way.

To attach the diagnostics already published for the current file, press `SPC a x d` or choose **Attach File Diagnostics to Agent Draft** in the macOS editor context menu, then choose the destination Agent workspace. A **Diagnostics snapshot** records the messages, severities, producers, and locations at capture time. It does not run a compiler or refresh diagnostics. A file with no published diagnostics has nothing to attach. If the complete snapshot exceeds 32 KiB, the editor rejects it rather than sending a partial list.

In the destination composer, the paperclip on macOS or **Attachments** in the terminal shows the number of saved snapshots. Open it, or press `SPC a x l` in Normal mode. Select a snapshot to inspect its saved text. Choose **Remove snapshot** and confirm to remove it from the draft. Editing the source afterward does not change the snapshot.

An unsent snapshot stays with its original conversation after restart. Sending an attached prompt from an idle conversation saves the displayed snapshot with the accepted request and clears the unsent draft. If the displayed attachment set became stale or the route cannot accept it, Minga keeps the draft.

## Keep follow-up input across a restart

In a local Agent conversation that saves drafts, type the next instruction while a turn is running. Press `Alt+Enter` while typing, or use `SPC a q f` in Normal mode, to queue it for the next turn. Sending instead (`Enter` in Normal mode, or `Cmd+Enter`) steers the running turn. Stopping the turn (`SPC a s`, or `Cmd+.` on macOS) keeps the queue: it is sent after your next message. Minga clears the submitted draft only after the queue accepts it, including the snapshots shown in the composer. Typing after submission does not change what was queued.

If the Session process restarts before the composer receives the result, the replacement checks the original submission. It confirms the saved queue entry or reports that the queue did not accept the draft. This check does not submit the prompt again. Newer edits stay in the composer in either case.

To recall pending input before the Agent consumes it, run the `agent_dequeue` command ("Dequeue messages back to editor") from the command palette. To edit or withdraw one queued entry instead, open the queue with `SPC a q q`. Minga puts the recalled text ahead of your current draft and keeps its captured snapshots. Image mentions return as editable `@path` text. If you send them again, Minga resolves them again.

If the draft changes while recall is finishing, Minga keeps your visible edits and saves the recalled copy separately in the original conversation. Copy the visible text somewhere safe, clear the composer, then select the same conversation in Sessions (`SPC a S h`) to reload the recalled draft.

Reopening a saved conversation does not automatically start a queued turn. A prompt that already crossed into the saved continuation does not appear in the pending queue again. A session configured not to save its state has no restart guarantee for queued input.

## Retained tool output

Tool results keep two separate facts: a bounded model-visible `view` and, when admitted, a record-scoped reference to the exact captured bytes. A complete capture, a requested range, presentation truncation, and an incomplete capture are distinct states. A visible truncation does not mean retained bytes were discarded, while an incomplete capture never claims that omitted bytes exist.

References are authorized to one durable session record. They survive compaction, Session process exit, and application restart because snapshots pin the union reachable from the transcript, same-record branches, the checklist and its branch history, and the complete provider continuation, including pending tool arguments. Candidate pins are installed before a snapshot rename. Definite pre-rename failures release only candidate pins; ambiguous post-rename failures preserve all possible owners until a synchronized save or load validates the durable JSON authority.

Delivery ownership transfers only after the renamed snapshot and its parent directory are durable. A failure to release an obsolete pin after that point is logged and leaves a conservative pin, not a false report that the committed save failed. Malformed, unreadable, or schema-invalid prior JSON blocks replacement and cannot authorize cleanup.

Explicit session deletion removes the record namespace. Unreferenced cleanup can remove only artifacts without a delivery, snapshot, or task pin. Missing, expired, corrupt, cross-record, and quota-refused references fail visibly; retrieval never reruns the producer or reads the source again.

Source-backed results also record the selected range and a content revision. Buffer, fork, changeset, and project-view reads use the captured in-memory generation. Disk and query revisions include a digest of captured content, so a same-size metadata-only change cannot masquerade as the same source. A fork that creates a new session record must quota-admit a bounded copy and rewrite every reference; it must not reuse the source record's tokens.

Requested disk line ranges stop reading once the selected range is complete; their total is `unknown` unless the capture actually observes EOF. Full unsaved-buffer and fork captures ask their owners only for a bounded prefix. Search results are captured once with their paths and match locations, including results beyond the visible page. Later retrieval reads that fixed result set, not a mixture of the old query and changed sources.

Byte pages are binary-safe: non-UTF-8 text slices and non-text media are presented as labeled base64 instead of being rejected. Capture bytes, disk usage, item count, and image bytes have finite budgets. A refused capture or retained prefix reports its resource limit explicitly; it does not claim complete success.

Shell execution has one timeout owner. A timeout retains the bounded bytes already produced as an incomplete timeout `Output`; it does not replace them with a generic timeout string.

Image bytes remain in the artifact store. Delivery requires two independent facts on the frozen [exact model selection](AGENT-MODEL-SELECTION.md#capability-policy): image input support and image tool-result transport support. Unsupported routes and formats return an explicit tool limitation before full source capture. Supported images are fetched in bounded pages and hydrated only into the transient SDK request. Saved continuations, exports, hooks, and gateway events carry reference facts, not retained image payload bytes. A corrupt or unauthorized image reference fails visibly; an unsupported restored image becomes a model-visible tool error without fetching its bytes.

The combined snapshot format is version 6. Completed tool results carry an explicit outcome and a matching error flag; approval expiry also carries a structured reason. Missing or contradictory modern outcome data is rejected instead of becoming a fabricated completion. Supported historical results retain their recorded outcome and error semantics, including the historical completed default when neither outcome nor error evidence exists. Minga never classifies a refusal from result text.

Version 5 snapshots retain their existing artifact-generation validation. Historical model-selection versions 3 and 4 are read only when they contain no retained output; historical retained-output version 3 requires its generation authority and no model-route fields. Hybrid version-3 records are rejected. The next save writes the current combined format.

Run capture and restore in separate BEAM processes to exercise storage, source changes, compaction, and application restart:

```sh
root=$(mktemp -d "$PWD/../retained-output-smoke.XXXXXX")
MIX_ENV=prod mix run scripts/retained_output_smoke.exs capture "$root"
MIX_ENV=prod mix run scripts/retained_output_smoke.exs restore "$root"
```

Retained-image projection and exact SDK encoding are covered by the Native adapter/output-hydration tests. A loopback encoder fixture does not qualify a vendor route for retained native replay; that requires the exact-route prefix/restart conformance proof.

## Older display-only records

Older records do not contain enough information to recreate every provider request. They remain unchanged until the user explicitly imports them. Import preserves the source record and marks the new continuation as `legacy_reconstructed`.

The importer rebuilds only portable user and assistant text. It does not invent missing attachment bytes, provider signatures, or tool results. Tool and system entries remain readable in the imported display history but are not sent as model history. The imported provenance stays visible so callers can distinguish reconstructed text from a lossless continuation.

## Application restart

A completed session snapshot is durable across a full application restart. The manager does not recreate volatile sessions automatically; opening a saved session starts its registration and loads the saved ID and continuation before the next prompt is sent. The next provider request begins with the saved messages followed by the new user prompt.

The first Agent open in a fresh editor can show **Loading Agent model catalog**. You can keep editing while Minga reads the catalog. When loading finishes, the Agent opens if you are still on the tab that requested it. If you switch tabs, open Agent again from the tab where you want to work.

An application restart does not make an admitted effect safe to replay. If the snapshot contains an unfinished admitted effect, recovery records its unknown outcome and requires reconciliation. Use the visible tool result and the external system's state to decide what to do next.

### Name a saved session

Open the local saved conversation, then press `SPC a S R` or choose **Rename Agent session** from the command palette. Give it a short name that helps you find it in **Sessions**, such as `Release checklist`. Renaming does not send or discard your current draft.

### Archive a saved session

When a local saved conversation no longer belongs in your recent list, open the conversation, then open **Sessions** and choose **Archive Agent session**. Archiving does not close an open tab, stop a turn, answer a pending decision, or discard a draft.

To return to it after closing the tab or restarting Minga, open **Sessions** and select **Browse archived sessions**. Open the conversation to continue working. To return it to the recent list, reopen **Sessions** and choose **Unarchive Agent session**.

Archived conversations follow the same retention policy as other saved sessions.

### Recover unsent input

In a locally saved Agent session, Minga autosaves your composer text, caret, and pasted blocks after edits. The draft is private presentation data, not part of the transcript or the next provider request until you send it.

After restart, open the **Sessions** picker from the Agent workspace. Choose the original conversation, or choose **Unsent Agent draft** if you never sent a prompt in that session. The picker does not display the unsent text. Credential commands that may carry secrets are not autosaved; enter credentials through the masked setup controls instead.

If you close the workspace or quit before autosave finishes, Minga cancels the close and keeps your text. After a temporary storage failure, the next edit or close attempt can retry the save. If the record changed elsewhere, Minga does not overwrite it. Copy any changes you need to keep before a force quit. Restart restores the last confirmed draft.

For a remote session, reattach to the original active conversation on the same daemon. When the daemon supports remote drafts, the current driver recovers the last confirmed composer and snapshots. If Minga cannot confirm an attached send, check the conversation first, then open **Draft attachments** to reload the saved context before sending again.

For architecture ownership, see [Architecture](ARCHITECTURE.md#agent-conversation-persistence-and-recovery). For provider route selection and native replay identity, see [Agent Model Selection](AGENT-MODEL-SELECTION.md#native-replay-identity).
