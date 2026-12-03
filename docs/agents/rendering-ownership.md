# Rendering Ownership

The full split between what the BEAM decides and what frontends decide. `AGENTS.md` keeps the summary. Read `docs/workstreams/resident-scroll.md` for the resident-store design.

## Ownership: what the BEAM decides vs what frontends decide

This is the load-bearing boundary of the whole architecture. When in doubt about where logic goes, resolve it against this section, and read `docs/workstreams/resident-scroll.md` for the resident-store design.

**The BEAM owns (authoritative, durable, shared across frontends):**

- All editor state: buffers, cursor, selection, modes, undo, registers, marks
- Layout authority over buffer content: wrapping, folds, visual rows with stable identity (`row_id`, `content_hash`), highlight spans. Frontends never run their own text-layout opinions against buffer content
- The semantic UI model for every shared surface: window content, chrome (tabs, file tree, modeline), pickers, completion, agent chat, overlays
- Scroll *position*: the committed anchor, scrolloff enforcement, and any wheel motion that would move the cursor
- Surface placement, stacking, and containment; interpretation of committed intents; all product policy

**Frontends own (local, per-frontend, discardable):**

- Presentation: turning committed models into pixels or cells. Rasterization strategy, texture/glyph caches, and composition are frontend-private and non-normative. The texture retention key `row_id + content_hash` survives `content_epoch` changes and invalidates only on `layout_generation`
- Ephemeral presentation transforms: the local scroll offset, cursor blink, spinners, live-resize scale/crop. All discardable at any time; a BEAM-authoritative update always wins
- Zero-latency interaction previews resolvable from the last committed model (file-tree selection, completion highlight), confirmed by sending a semantic intent on activation
- Native input capture, normalized through the current presentation transform before anything is sent. A click during a local scroll must map to the row the user actually saw

**The contract between them (the resident-store principle):**

- The BEAM ships the whole navigable model, not the visible slice: full document rows for normal-size files, full chat transcripts, full committed row models. Frontends navigate resident data locally and never wait on a round-trip to show content the user scrolls to
- Updates flow by stable identity, not position: full store replace only on `layout_generation` change; row-deltas (0xA2) within an epoch; cursor-only deltas (0xA0) for motion. Never full re-sends per keystroke
- Frontends send semantic intents (`gui_action` with row identity and offsets), never mutate state locally, and never duplicate semantics (no local cursor motion, selection logic, fuzzy matching, or regex search per frontend). The pattern is resident data plus local presentation, never local semantics
- Uniformity across Swift, Go, and the future GTK4 frontend comes from making the BEAM say more and the frontends decide less, enforced by conformance transcripts (store transcripts and input transcripts), not by hand-kept parity docs

New scrollable surfaces adopt the resident-store lifecycle (resident data plus a discardable local presentation offset) instead of inventing per-surface reconciliation. Do not reintroduce velocity-aware overscan prefetch. The windowed emit path survives only for wrapped buffers with folds or row decorations (#4518), buffers that show a block decoration, buffers over the residence budget, and the brief pre-promotion arming frame, which asks the editor for the one follow-up frame that promotes it (#4689). It uses a fixed overscan, not velocity tiers. An unwrapped buffer with closed folds, virtual lines or decoration folds is resident: lay its rows out through `MingaEditor.RenderModel.Window.RowLayout`. An unwrapped resident store keeps a row for every line, a closed fold hides rows through the frame's hidden ranges, a fold change replaces only the header row, and ranks are never stored in editor state.

**Row fit is a presentation fact (ADR-0001).** The frontend computes how many rows fit (one floor: `content_pixels / (cell_height × line_spacing)`) and reports it; the BEAM lays out in the rows it is given and never derives row counts from pixel math or line spacing. Line spacing is a draw-time hint with zero BEAM-side layout influence. If a bug smells like "line height broke the layout," the real defect is a unit conversion on the wrong side of the process boundary or chrome double-booking. Read `docs/adr/0001-frontend-owns-row-fit.md` before touching viewport/row/geometry accounting, and do not reintroduce `effective_rows`-style derivation on the BEAM.

**Scroll reconciliation is model-checked.** `specs/scroll/Scroll.tla` is a bounded TLA+ model of how a frontend's local scroll, the BEAM's committed top, `scroll_seq`, layout generations, edits, resizes and keyboard jumps reconcile, under both the Swift rule and the Go rule. It maps each action to the code that performs it. A change to scrolling on the BEAM, Swift or Go updates the model in the same PR. Each counterexample against today's design is a constant that selects today's rule or a candidate fix; `specs/scroll/findings/` runs today's rule for each one and fails, and `Scroll.cfg` checks the candidate fixes together.
