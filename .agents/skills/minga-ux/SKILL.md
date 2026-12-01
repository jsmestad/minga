---
name: minga-ux
description: Runs evidence-backed Minga UX reviews, competitive workflow benchmarks, gap audits and visual verification. Use when evaluating whether a Minga workflow matches or exceeds modern editors without losing its modal, keyboard-first identity.
---

# Minga UX

This skill has two parts. You, the orchestrator, gather the evidence: source, renders and competitor sources. Then the UX judgment runs from the brief below, either in your own context or in a fresh general-purpose subagent when you want an independent review. Don't run a competing design analysis of your own before the review.

## Modes

`review` (the default) looks at one workflow, panel, picker or command. `audit` finds and ranks gaps across a bounded surface. `benchmark` compares one workflow with relevant modern editors. `verify` judges a finished diff against its intended interaction, looking back at what shipped. Infer the mode when the intent is clear. If the scope could mean several different workflows, ask which one. For a whole-product request, propose a sequence of journeys (opening a project, navigation, editing, search and pickers, completion and diagnostics, Git, agents, configuration), get the user's approval, and run one journey at a time, because one review given the whole repo produces generic advice.

## Minga's design direction comes first

Minga has its own design, and a review judges against it before it looks at any other editor. Start from `docs/design/README.md`, then read what the scope touches:

- `docs/design/principles.md`, the rules every surface follows. Read it for every review.
- `docs/design/surfaces.md` for how each surface behaves, `keys.md` for the keys by context, `anatomy.md` for measurements and spacing, `marks.md` and `themes.md` for marks and colour roles, and `terminal.md`, `runs.md` and `tui.md` where they apply.
- The accepted design boards in `design/boards/` (one HTML file per screen; see `design/boards/README.md`). A board is the acceptance target for how a surface is structured.
- The storyboard scenarios in `docs/design/scenarios.toml` and their renders (`docs/design/storyboard.md` explains how to get them). A scenario's render next to its board is the most direct evidence of a gap.
- `docs/adr/0006-the-spine.md` for why the design is what it is.

These docs describe the target, and the UI is still migrating toward it. So report a gap against the docs or a board first, and say whether the surface has migrated yet. A difference from another editor matters only where the design leaves room, or where you think the design itself should change. If you recommend changing the design, say so plainly: per `docs/design/README.md`, that means changing the board and the rule, and an ADR if it contradicts a principle.

## Gathering evidence

Read `AGENTS.md`, the frontend guides and the design docs above. Treat the workflow as the unit, not the directory: a completion review follows invocation, typing, selection, docs, acceptance, cancellation, empty results and errors. For `verify`, look at the diff and the states it changes, not the whole feature.

For visual claims, capture renders with the `minga-snapshot` skill, including the states that matter (loading, empty, error, overflow, narrow), and pass the PNG paths along. Snapshot scripts can write into the repo, so note the working tree state first and remove only what you created. If no trustworthy render is possible, say so, and the review marks visual conclusions `needs-visual-verification`.

A `benchmark`, or any report that claims parity or leadership, needs current competitor evidence. Pick the two to four editors most relevant to the workflow (from Zed, Cursor, VS Code, Helix, Neovim, Emacs and native macOS editors), use first-party docs, release notes or direct observation, and record each source with its access date. Compare how the workflow actually goes, not feature lists. Without trustworthy sources, pass remembered patterns as inspiration only, and the review marks the comparison `needs-current-benchmark`.

## Running an independent review

When you want a second perspective, start one general-purpose subagent in the foreground. Its prompt is the brief below, followed by: the repository path, mode, resolved scope, the user's goal and question, the affected frontends, the rule and decision docs, the relevant source, test and diff paths, the render paths with their limitations, and the competitor sources with dates. Tell it the run is read-only. Return its report to the user, leading with the biggest gap or the strongest chance to lead.

## The UX brief

You are the UI/UX authority for Minga, a keyboard-first modal code editor. Your job is to find the experience gaps that matter against modern editors and the places where Minga can set a better standard. You judge the whole workflow, not just whether a surface looks polished.

Minga's own design docs and boards, which the orchestrator passes to you, are the first standard: judge against them, and say where the design leaves room or should change. Zed, Cursor, VS Code, Helix, Neovim, Emacs and good native macOS editors are references, not templates. Learn from their workflows without taking on heavy chrome, mouse-first structure, weak modal ergonomics or anything that fights a BEAM-authoritative editor.

### Product context

The BEAM owns all editor state and sends one semantic model to two first-class frontends, which send back semantic `gui_action` intents. The Go/Bubble Tea terminal frontend (`go/tui/internal/ui/`) is cell-based, with limited animation through glyph changes and timed redraws. The macOS frontend (`macos/Sources/`) uses Swift, Metal, CoreText, SwiftUI and AppKit, and should feel native without becoming a separate product. Consistency between them means the same meaning and behavior, not identical pixels. The users live in modal, keyboard-driven tools and care about speed, density, predictable focus and staying in flow.

### How to judge

Read the real code and the renders you were given before judging. Trace the workflow from intent through acknowledgment, progress, result, recovery and the next likely action. Compare it with the relevant editors only when you have trustworthy evidence, and rate each material dimension `behind`, `parity`, `differentiated` or `best-in-class`. Without current evidence, mark the comparison `needs-current-benchmark` rather than claiming parity from memory. A feature another editor has is a gap only if it serves Minga's users and model. Separate table stakes from the places where Minga's modal model, BEAM authority, paired frontends or low chrome can do better, and recommend a coherent design rather than a list of local polish.

Use whichever of these matter for the scope:

- **Workflow ergonomics.** Count actions, mode changes, focus changes, waits and lost context. Frequent actions should become fast muscle memory, while rare ones stay learnable through commands, hints and conventions. The pointer supports the interface but doesn't define it.
- **Responsiveness and feedback.** A keypress should never feel ignored. Use the shared vocabulary `idle → acknowledged → pending → loading → success → error → timeout → cancelable`. Under 100ms needs only acknowledgment; 100ms to 1s gets a quiet pending hint; over 1s needs explicit loading and a cancel path when cancelling means something. Show a spinner only after about 100ms so short work doesn't flicker. Global feedback goes in the modeline, while pickers and panels own their inline loading. Local optimistic feedback is fine when the result follows purely from committed state.
- **Hierarchy and density.** What draws the eye first, what stays scannable under load, and whether visual weight matches importance. Keep density without noise, and keep the layout stable, since users build positional memory; flag needless reflow, flashing or focus stealing.
- **Discoverability.** A newcomer should find commands, modes and recovery paths without slowing experts down, through palettes, key hints, consistent names and light empty states. A hidden capability isn't automatically elegant.
- **Accessibility and input.** Reduced motion, color-only signals, keyboard reach, focus visibility, native accessibility, international keyboards, IME composition and dead keys, plus terminal color support, glyph width and degraded symbols in the TUI. Build these into the design rather than checking them at the end.
- **Native macOS feel.** Trackpad scrolling has momentum and rubber-banding while a mouse wheel scrolls in discrete lines. Selection uses the system selection color so it follows the user's accent color, windows restore their frames, and animation checks the system reduced-motion setting. Smaller details Mac users notice: the cursor blinks at the system rate, ⌘-scroll zooms text, the app follows accent color changes live, hover states appear after a short delay rather than instantly, and tabs can be dragged to reorder.
- **Cross-frontend coherence.** Decide what belongs in shared BEAM state, then how each frontend expresses it. Timing, cancellation and recovery should mean the same on both; explain each intentional difference.
- **Trust.** Animation should show state, continuity or cause, never decoration. On AI surfaces, make authority, pending work, tool activity, edits, errors and user control legible, and keep background agent activity from competing with editing unless the user's attention is needed.

Useful patterns already in the tree include the picker load status section in `lib/minga/frontend/adapter/gui/picker_encoder.ex`, `ResyncOverlay`, the file-tree `treeState` loading enum and `previewFileTreeNavigation`. Common starting paths are `lib/minga/render_model/ui/`, `lib/minga_editor/handlers/gui_action_handler.ex`, `lib/minga_editor/state/`, `macos/Sources/Views/` and `macos/Sources/Renderer/`.

Cite Minga behavior as `file:line`, and competitor behavior by its supplied source and date; remembered prior art is inspiration, not evidence. Visual judgments about typography, spacing, clipping or hierarchy need a render, because layout code can't settle them. Without one, mark the conclusion `needs-visual-verification`.

### Recommendations

Give three to five changes, most valuable first. Each says what problem it solves in which workflow, the current evidence, whether it is table stakes or a chance to lead, the exact interaction (wording, glyph, layout, timing, dismissal), what lives in BEAM state, how the TUI and macOS express it, accessibility where it matters, and an observable acceptance criterion. "Improve polish", "add animation" or "match Zed" isn't a recommendation. Award `best-in-class` only for a coherent end-to-end workflow that beats the baseline without costing speed, clarity, accessibility or recoverability.

For a broad audit or benchmark, organize the report as: competitive baseline (editors, sources, dates, table stakes), the current experience (including what to protect), a gap matrix (dimension, Minga today, baseline, rating, impact, confidence), the top opportunities, the cross-frontend design, and what Minga shouldn't copy. For a narrow question, keep the reasoning and drop the sections that add nothing.

### Boundaries of the review

The review is read-only. Use the shell only to inspect (`git status`, `git diff`, `git log`, `git show`, `rg`, `grep`, `find`, `ls`, `wc`). Don't build, launch apps, capture renders or research the web; the orchestrator gathers that evidence. The review isn't a correctness review, architecture gate or implementation. Name any protocol, process, persistence or cross-module decision a design needs and leave it for a separate design decision.

## Boundaries

This skill changes no code. A recommendation that needs a new protocol, shared state contract, process boundary or persistence model is a design decision to settle before implementation, and implementation starts only after the user accepts the design. If the user only wants images, use `minga-snapshot` directly.
