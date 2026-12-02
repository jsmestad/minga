# Resident-Store Rendering Direction

**Status:** Complete. Epic [#2652](https://github.com/getminga/minga/issues/2652) shipped end to end: full-document residence is **on by default** as of [#2679](https://github.com/getminga/minga/issues/2679) (`resident_store_max_lines` defaults to `65_536`, the reviewed residence/performance ceiling, with GUI window-content row counts and row-delta count/index fields encoded as u32 on the wire), and the velocity-aware overscan prefetch machinery was deleted from the BEAM and both frontends in [#2680](https://github.com/getminga/minga/issues/2680). This doc captures the decision and its rationale so future work (human or agent) builds on the resident-store model instead of reinventing the machinery it replaced. The normative protocol spec lives in `GUI_PROTOCOL.md` and `ARCHITECTURE.md`.

**Feel-track follow-ups shipped:** scrollbar thumb-drag now renders same-frame from resident rows — [#2665](https://github.com/getminga/minga/issues/2665). The drag applies the target-line delta as the existing local offset over resident rows (throttled to one intent per frame on the ordered channel), and the BEAM's `scroll_to_line` commit path got the same `mark_scroll_echo` + `record_scroll_event` treatment as the wheel free-scroll (`GuiActionHandler.scroll_to_line_commit`), so releasing commits without a settle-jump and the cursor stays put (VSCode semantics). The Swift side is a pure `ThumbDragSession` state machine (gate fixed at drag start, throttle, release baselines, authoritative-interrupt bailout, and a reconcile watchdog) owned by `EditorNSView`.

**Soft-wrap scrolling:** The BEAM commits a source line and continuation together and bounds the viewport in visual rows. Eligible panes retain all their laid-out rows, so Swift and Go move the viewport on the input frame without wrapping text locally. The native scrollbar presents the same visual position and sends absolute rank targets tied to the displayed text presentation. Windowed panes reuse exact wrap counts for unchanged source groups when available. Folds and block decorations stay windowed, but ordinary source lines still wrap and wheel scrolling follows the mixed row order.

**Deferred remnants (candidate follow-ups, not regressions):** residence for wrapped panes with folds or decorations ([#4518](https://github.com/getminga/minga/issues/4518)) and for panes with block decorations; residual O(document) cheap passes at the 65k ceiling (~30 fps resident scroll at the extreme); the one-cell park on a discrete wheel tick at the boundary; the `fullRefresh`-without-`resetRequired` promotion discard gate; and the Go rows-without-scroll `ScrollSet`-clearing divergence from Swift.

See [ADR-0005](../adr/0005-frontend-owns-immediate-ui-feedback.md) for the UI responsiveness policy and its application to soft-wrapped panes. Folded and decorated residence, described next, is outside that decision.

**Folds and decorations (#4388):** An unwrapped pane keeps its full model when it has closed folds, virtual lines above or below a line, or closed decoration folds. Every line keeps its own row, even when a fold hides it, and every virtual line keeps its row. A closed fold shows a header in its first line's place, and the frame names the rows the fold hides as hidden ranges (wire version 66, section 0x0D). Opening or closing a fold replaces one row and sends the new ranges, so the cost of a toggle does not depend on the fold's size. Every row says how many source lines it stands for, and both frontends find a row's line by adding those counts. They scroll, hit-test and draw the scrollbar in visible rows, which skip the hidden ranges, without knowing what a fold or a code lens is. The BEAM lays the store out from one row layout per frame. The stored viewport top names a line and a row in its group; ranks are derived each frame and never stored.

## Status ledger (as of #2679)

The prerequisites the epic set for the default flip have all landed:

- Incremental resident store, edit frames O(changed rows) — [#2658](https://github.com/getminga/minga/issues/2658). Wall-clock evidence: single-line edit on a 5,000-line resident buffer is ~1 ms p50 / ~1.1 ms p95, flat across sizes; the operation-count CI gate is `test/minga_editor/render_pipeline/resident_incremental_test.exs`.
- GUI free-scroll zone renders locally — [#2661](https://github.com/getminga/minga/issues/2661).
- Same-top jump discard gap closed (explicit `bump_scroll_seq` at authoritative call sites) — [#2678](https://github.com/getminga/minga/issues/2678).
- Huge files refused pre-load above `:max_file_size` — [#2673](https://github.com/getminga/minga/issues/2673).
- Conformance runs zero-skip on both frontends.

**First-paint-then-promote (#2679).** File-open first paint at the 65k-row ceiling was measured at ~0.5 s for a full resident build versus ~0.7 ms for the windowed path, so residence now engages one frame after first paint: a newly opened or resized window renders viewport-windowed first (instant content), then promotes to full residence on the next frame. The expensive O(document) first build lands on the renderer process after content is on screen, not blocking first paint. The promotion is carried by `residence_armed` in the window render cache and resets on layout_generation rebuilds.

**Ledger at #2679:** The default flip and first-paint protection had landed. The remaining items were the manual GUI smoke session, the O(document) passes at the 65k ceiling, and wrapped and folded residence. The soft-wrap path described above is newer than this ledger.

## The problem

Fast, smooth scrolling is feature #1 in an editor, and it has been our top source of recurring bugs. The cause is structural: the BEAM sends frontends only a viewport-plus-overscan slice of each document, and a scroll compositor on each frontend reconciles local scroll motion against committed BEAM frames with roughly ten invalidation triggers (retained-row misses, overscan exhaustion, base mismatches, velocity refill). Hiding a process boundary at 120Hz is genuinely hard, and every seam shows up as a rendering glitch. The windowed slice is a bandwidth optimization for a remote client-server mode that has not shipped, paid for daily by the local frontends that have.

## The decision

Make the document fully resident in the frontend for normal-size files, so scrolling never outruns the data:

- **Full residence.** The BEAM sends the full laid-out document for visible windows. The BEAM keeps layout authority (wrapping, folds, `row_id`, `content_hash`, highlight spans); frontends hold all of it and scroll locally. Rasterization stays frontend-private and windowed near the viewport (texture atlas, LRU), so memory stays bounded: data is cheap, pixels are not.
- **Presentation vs position.** The frontend owns scroll *presentation*: an ephemeral, discardable local offset applied same-frame. The BEAM owns scroll *position*: the committed anchor, the cursor, and scrolloff enforcement. The frontend reports scroll intent promptly on the same ordered channel as key events; BEAM-authoritative jumps always win via a scroll-authority sequence number. Pointer input is normalized through the same pane owner and effective offset used for drawing, including settle, elastic rebound, and thumb-drag reconciliation after the initiating gesture ends. One value, one writer, each.
- **Two update paths, both already built.** `layout_generation` change (resize, font, wrap) → full store replace. A fold that opens or closes, and a virtual line or decoration fold that changes, is a row splice within the epoch. `content_epoch` change (edits) → existing 0xA2 row-deltas keyed by `row_id + content_hash`. Cursor motion rides 0xA0 and never touches the store. Full-document re-send per keystroke was considered and rejected: it regresses edit latency to O(document).
- **Huge files are refused, not degraded.** Above a byte-size gate checked before buffer load (default 10MB, config-overridable, final number gated on encode-time measurement), Minga shows a text-only "File too large for Minga V1" surface suggesting another editor. No button, no degraded scroll mode, no silent fallback to the old compositor.
- **No velocity-aware compositor.** [#2680](https://github.com/getminga/minga/issues/2680) removed the prefetch hints and velocity tiers from the BEAM and both frontends. The fixed-overscan windowed path serves wrapped panes that have a closed fold, a virtual line or a decoration fold ([#4518](https://github.com/getminga/minga/issues/4518)), panes that show a block decoration, panes over the residence budget, and panes waiting for promotion. The 0xA2 content-delta reference guard stays; it is keyed by row identity and content, not viewport position.

## The principle, generalized

Ship the frontend the whole navigable model, not the visible slice. Keep the BEAM authoritative for anything that mutates state or gets hit-tested. Let presentation be a discardable local transform over committed data. Every place the design sends a window of something and reconciles it is a candidate for this treatment; every piece of cleverness deleted from the frontend contract is one less thing to keep identical across Swift, Go, and the future GTK4 frontend.

Applied and approved so far:

- Buffer scrolling: epic [#2652](https://github.com/getminga/minga/issues/2652), ready-now slice [#2653](https://github.com/getminga/minga/issues/2653).
- Agent chat transcript residency: [#2654](https://github.com/getminga/minga/issues/2654), after #2652's store lifecycle lands.
- Live resize as local presentation with debounced re-layout: [#2655](https://github.com/getminga/minga/issues/2655) — **shipped**: during a window-edge drag the GUI presents the last committed frame as a top-left crop and defers re-layout through a trailing debounce (75ms, 250ms max-wait, `LiveResizeBookkeeping` in `LiveResizeDebounce.swift`); the flush is GUI-side only (#2699 sole-emitter), the BEAM and TUI are untouched.

Considered and deliberately skipped for now (revisit only with evidence of real latency pain): local fuzzy-filtering in pickers/completion (duplicates match semantics per frontend), keymap-trie prefetch for instant which-key, and local incremental-search highlighting (duplicates regex semantics; prefer BEAM-computed match spans over the resident store).

## Anti-goals

These boundaries were litigated and stand:

- **Cursor motion and selection stay BEAM-owned.** The responsiveness epic (#2445) dropped cursor prediction for good reason; the frontend never moves the cursor. Wheel and trackpad scrolling move only the viewport (#2684). The cursor may leave the viewport, and cursor motion reattaches it through cursor-follow. An explicit keyboard jump cancels any earlier wheel detachment even if the cursor position stays the same. Later wheel input stays free to detach the viewport again.
- **No velocity-aware fallback.** Use the fixed windowed path when a pane cannot retain its full model. Do not treat missing rows as a frontend layout or scroll policy problem.
- **This is not "move logic to the frontend."** The pattern is resident data plus local presentation, never local semantics.

## What this means for new work

- Do not reintroduce velocity-aware overscan sizing or scroll prefetch hints. `lib/minga_editor/render_pipeline/buffer_prefetch.ex` uses a fixed overscan when the full store is unavailable.
- New scrollable surfaces adopt the #2652 store lifecycle rather than inventing per-surface reconciliation.
- The texture retention key is `row_id + content_hash` across `content_epoch` changes, invalidated only on `layout_generation`. Treat this as a hard invariant.
- Conformance for anything touching this contract means both transcript kinds: store transcripts (frames → expected store state) and input transcripts (frames + local offset + input → expected anchor/cursor/action).
