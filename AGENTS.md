# Minga — Agent & Developer Guide

## Project Overview

Minga is a BEAM-powered modal text editor with native GUI frontends. The editor core runs on the Erlang VM (Elixir), and platform-native frontends handle rendering and input. Read `docs/ARCHITECTURE.md` for the multi-frontend design and its benefits.

## Strategic Direction: GUI-First

Native GUI experiences lead the design. The macOS frontend (Swift/Metal) is the most mature and sets the quality bar. A Linux frontend (GTK4) is planned. The TUI frontend (Go/Bubble Tea) continues to ship features, but new work is designed for GUI frontends first. Think Emacs: the GUI is the primary experience, the terminal mode is a capable fallback that benefits from the same core improvements.

When building new features, design for the GUI rendering path first, then ensure the TUI has a reasonable equivalent.

### Frontend-specific guides

Each frontend has its own AGENTS.md with architecture, coding standards, and conventions specific to that platform. **Read the relevant frontend guide before working on frontend code.**

- **macOS (Swift/Metal):** `macos/AGENTS.md` — CoreText rendering pipeline, State+View pattern, Metal shader conventions, protocol sync rules
- **Terminal (Go/Bubble Tea):** `docs/CHARM_TUI.md` — semantic Charm/Bubble Tea client, the only terminal frontend
- **Parser (Zig + tree-sitter):** `zig/AGENTS.md` — the `minga-parser` Port, tree-sitter grammar registration, queries, highlighter

## Agent skills

Minga-specific agent skills live in `.agents/skills/`, one folder per skill with a `SKILL.md`. Change a skill in the same PR as the code or workflow it describes. pi, omp and Codex read `.agents/skills/` directly; Claude Code reads `.claude/skills/`, which is a committed symlink to `.agents/skills/`. Do not add harness-specific copies or agent files.

## macOS and Storyboard verification

- **A live macOS check or a reproduced macOS bug:** drive debug instances with `scripts/minga-drive` (see the `minga-snapshot` skill), not computer use.
- **A change that moves a storyboard render:** list each changed scenario with its reason under `Render changes` in the pull request description, and commit no baseline; `main`'s CI run records the new renders after the merge ([Renders and baselines](docs/design/storyboard.md#renders-and-baselines)). Visual review is not a per-PR step; it is a look-back against the design boards: `docs/recipes/visual-review.md`

## Tech Stack

- **Elixir 1.20 / OTP 29**: editor core (buffers, modes, commands, orchestration)
- **Swift 6 / Metal 3.1** — macOS native GUI frontend (primary)
- **GTK4** — Linux native GUI frontend (planned)
- **Go 1.27 / Bubble Tea**: terminal frontend (the only TUI)
- **Zig 0.17**: tree-sitter parser infrastructure (`minga-parser`)
- **ExUnit** + **StreamData** — testing
- Pinned versions in `.tool-versions`

## Logs

Runtime logs are written to `~/.local/share/minga/minga.log`. macOS crash reports land in `~/Library/Logs/DiagnosticReports/` as `.ips` files (look for `minga-mac-*.ips`). Check both when investigating crashes.

## Repository Map

Use the directory and entry-point tables in `docs/agents/code-organization.md` to find the Elixir owners. Frontend-specific guides cover their own directory layouts.

## Git Branching

**`main` is protected.** All changes must go through feature branches and pull requests. Never commit directly to main.

- **Always create a feature branch** before making changes. Use descriptive names: `feat/release-pipeline`, `fix/viewport-scroll`, `refactor/layout-compute`.
- **Never switch branches if another agent session is active on a branch.** Multiple LLM agents may be working in this repo concurrently. If you see uncommitted changes or a branch that isn't yours, leave it alone. Create a new branch from `main` instead.
- **Check your current branch** before starting work: `git branch --show-current`. If you're on `main`, create a branch. If you're on someone else's feature branch, switch to `main` and branch from there.
- **Push your branch and open a PR** when the work is ready. An agent that pushes a PR owns its required CI checks until they pass on the current PR head, even when merging is out of scope. Stop earlier only if the user explicitly requests push-only delivery or a concrete blocker prevents progress. Report the blocker and the affected check. Green CI does not authorize merging.
- **A PR closes its ticket.** Its body says `Closes #N` and it delivers every acceptance criterion. Do not open "Part of" PRs that leave the ticket open. If the work is too big for one PR, split the ticket into smaller tickets first, each closed by its own PR. Do not file follow-up issues or tracker entries for leftovers: fix them in the PR, or tell the owner and let them decide.

### Git Worktrees

Use `scripts/create_worktree <branch-name>` from any checkout to start a feature branch from the latest `origin/main`. Work from the resulting directory under `../minga-worktrees/`. Before running the helper, make sure Mix and Expert are idle in the source checkout, the primary checkout, and the target worktree so the helper can safely copy caches. See [Worktree setup and cleanup](docs/agents/validation.md#worktree-setup-and-cleanup) for cache sharing and pruning.

## Iterative Fixes (especially rendering)

When a fix improves visible behavior (user confirms it's better), **commit it and stop**. Do not immediately try to "refine" or "optimize" the fix in the same session. The rendering pipeline has timing dependencies between the BEAM, the frontend Port, and the display surface that are impossible to fully reason about without seeing real output. What looks like an obvious improvement in theory (e.g., "skip the stale frame") can make things worse because your mental model of the frame ordering is wrong.

Rules:
1. Make one change. Rebuild. Have the user test.
2. If the user says it's better, commit. If there's a remaining glitch, ask the user to describe it before writing more code.
3. Never stack a second speculative fix on top of an untested first fix.
4. Never revert or replace a working fix with a "cleaner" version without user confirmation that the new version also works.

## Build It Right or Don't Build It

Never scope foundational infrastructure to a "V1" that deliberately skips known requirements. If a data structure needs to handle 10,000 entries in production (e.g., LSP diagnostics), build it with the right algorithm from the start (interval tree, not linear scan). If a system needs incremental updates, don't ship clear-and-reapply and plan to "optimize later." The optimization never happens, and every feature built on top inherits the limitation.

This applies to internal infrastructure like data structures, coordinate mapping systems, rendering pipelines, and protocol layers. It does not apply to user-facing features, where shipping a subset of functionality (e.g., keyboard selection before mouse selection) is a legitimate scoping choice.

The test: if cutting the corner means the next team building on this code has to work around the limitation or refactor the foundation, it's not a valid shortcut. Build the foundation once, correctly.

## Code Organization

- **Dependencies flow down.** Layer 0 holds pure foundations, Layer 1 holds stateful services, and Layer 2 holds orchestration and presentation. Layer 0 never imports from Layer 1 or 2, and Layer 1 never imports from Layer 2. `DependencyDirectionCheck` (EX9001) enforces the boundaries.
- **Each struct has one writer.** Its owning module constructs it and owns its state transitions. Other modules read fields and call domain operations on the owner to change state. `EditorStateOwnershipCheck` (EX9012) and `NoDirectStateMachineWriteCheck` (EX9004) enforce this for editor state and state machines.
- **Put shared decisions on their owner.** Centralize the rule callers must agree on and leave the consequences with the callers.

Read the [code organization guide](docs/agents/code-organization.md) for the exact layer boundaries, cross-cutting exceptions, module entry points, and Shell architecture.

## Coding Standards

### Elixir Types (mandatory)

Typespecs document contracts and support analysis. Patterns and guards also inform compiler inference.

- **`@spec`** on every public function — no exceptions
- **`@type` / `@typep`** for all custom types in every module
- **`@enforce_keys`** on structs for required fields
- **Guards** in function heads where they aid type inference
- **Choose control flow by what varies.** Use function clauses or `case` when alternatives are shapes of one value, `if` for one predicate, and `cond` for ordered predicates. Do not compute a tuple of booleans just to dispatch on it. Base performance claims on evidence for the actual code and supported runtime.
- **Bulk text operations** — when inserting or replacing multi-character text in a `Document`, always use bulk operations (`Document.insert_text/2`, `Minga.Buffer.apply_edit/6`). Never decompose a string into graphemes and reduce over `insert_char` in a loop. Character-by-character insertion is O(n²) on the gap buffer's binary and creates pathological undo stack growth.
- **No production sleeps:** `NoProcessSleepCheck` (EX9002).
- `mix compile --warnings-as-errors` must pass clean

Read the [Elixir style guide](docs/agents/elixir-style.md) before writing Elixir. It covers common language mistakes and the conventions for structs, state transitions, GenServer dependencies, and dispatch.

### Custom Credo Checks

Project-specific Credo checks in `credo/checks/` (EX9001 to EX9016) enforce the layer, ownership, logging, blocking-call, and test-isolation rules. The full table is in `docs/agents/elixir-style.md`. Use `make lint` to run changed-file checks locally when they help diagnose the change. CI runs the full project-wide checks.

### Local validation and hosted merge gate

Before publishing a PR, review the diff and run the smallest focused checks that prove the change, including applicable native, protocol, and visual checks. Fix known failures and get one acceptance review before publishing. Prove any pre-existing failure on `main`. Fix a small pre-existing failure in a separate commit on the same PR if you are authorized to do so. Otherwise, report the blocker to the owner. Diagnose failures before rerunning checks. In a fresh worktree, run `mix native.build.support` before tests that need the parser or other native helpers.

Run [Storyboard locally on a Mac](docs/design/storyboard.md#run-storyboard-on-a-mac) before opening a PR that affects a Storyboard scenario or its render. Check the affected frames against their design boards and describe visible changes in the PR.

Verify all required hosted checks on the current PR head before merging. Read the [validation guide](docs/agents/validation.md) before publishing or handling a failure.

### Elixir Testing

Read the [testing guide](docs/agents/testing.md) before adding or restructuring tests. Test the public promise at the cheapest layer that proves it. Start with `mix test.debug path/to/test.exs` for a focused test and use `mix test.quick` when the change affects a broader area.

### Zig

See `zig/AGENTS.md` for the full Zig developer guide. Quick reference:

- `zig fmt` for all formatting, `mix zig.lint` must pass
- Doc comments (`///`) on all public functions
- Explicit error handling, no `catch unreachable` outside tests
- `std.log` for debug output, never write to stdout (that's the Port channel)

### Logging, telemetry, and benchmarks

Use subsystem-aware `Minga.Log`, not direct `Logger` calls. Use `Minga.API.message/1` for user-visible lifecycle events that must always appear in `*Messages*`. Instrument timing with `Minga.Telemetry.span/3`, never ad-hoc `System.monotonic_time` timing. Commit benchmark scripts under `bench/`, never their run output. Read `docs/agents/logging-telemetry.md` before you add logging, a log subsystem, a telemetry span, or a benchmark.

### Commit Messages

```
type(scope): short description

Longer body if needed.
```

Types: `feat`, `fix`, `refactor`, `test`, `docs`, `chore` Scopes: `buffer`, `editing`, `ui`, `port`, `editor`, `mode`, `keymap`, `config`, `lsp`, `command`, `git`, `agent`, `input`, `language`, `session`, `project`, `zig`, `macos`, `gtk`, `cli`

Examples:
- `feat(buffer): implement gap buffer with cursor movement`
- `feat(macos): add native hover tooltips for LSP content`
- `feat(zig): add parser highlight query validation`
- `test(buffer): add property-based tests for insert/delete`

## Port Protocol

BEAM ↔ frontend communication uses length-prefixed binary messages over stdin/stdout of the frontend process. Both live frontends (Swift and Go) speak the same protocol; GTK4 is planned. The Go TUI uses `/dev/tty` for terminal I/O, not stdout.

See `docs/PROTOCOL.md` for the full message specification and `docs/GUI_PROTOCOL.md` for Semantic UI opcodes shared by the native GUI and Go TUI.

Ordering-sensitive protocols have bounded TLA+ models under `specs/`; read `docs/agents/protocol-models.md` before you change one, or a file its `sources.txt` lists.

## Rendering Architecture

The rendering pipeline builds a shared `Minga.RenderModel` and encodes it through `Minga.Frontend.Adapter.GUI` for both live frontends. The BEAM is the single authority for editor state and semantics; frontends render committed semantic models with a precisely bounded local-presentation layer (see "Ownership" below). See `docs/ARCHITECTURE.md#the-render-model-and-the-rendering-pipeline` for the pipeline and renderer-owned caches.

### Ownership: what the BEAM decides vs what frontends decide

This is the load-bearing boundary of the whole architecture. Read `docs/agents/rendering-ownership.md` before you change what crosses the BEAM and frontend boundary, scrolling, or a scrollable surface.

- **The BEAM owns** all editor state, layout authority over buffer content, the semantic UI model for every shared surface, scroll position, surface placement, and all product policy.
- **Frontends own** presentation, discardable presentation transforms (local scroll offset, cursor blink, live-resize scale), zero-latency previews resolvable from the last committed model, and native input capture.
- **The contract:** the BEAM ships the whole navigable model (the resident store), updates flow by stable identity, and frontends send semantic intents. Frontends never mutate state locally or duplicate semantics.
- **Row fit is a presentation fact (ADR-0001).** The frontend computes how many rows fit and reports it; the BEAM never derives row counts from pixel math or line spacing. Read `docs/adr/0001-frontend-owns-row-fit.md` before touching viewport, row, or geometry accounting.

## Keymap Architecture

Minga follows the Neovim/which-key model: flat, explicit, debuggable. This is a deliberate choice over Emacs's deep keymap hierarchy. The guiding principle is transparency: when you press a key, you should be able to look at one scope module and know exactly what will happen. No invisible stacks of keymaps silently shadowing each other.

### Three rules

**1. The keymap is the single authority for "should this command run here."** If a key resolves to a command through the scope trie, the command runs. Period. Commands never contain internal guards that re-check whether the context is appropriate (no `no_agent_ui?` patterns). If a command shouldn't run in a context, don't bind it in that context's scope. The dispatch layer is the gate; commands trust their caller.

**2. Scopes are flat, explicit declarations.** Each scope module (`Keymap.Scope.Agent`, `Keymap.Scope.Editor`, etc.) declares its own trie. No automatic composition, no implicit inheritance, no minor-mode-style stacking. Shared bindings (SPC leader sequences, Ctrl+S) use bulk registration helpers that merge named binding groups into a scope's trie at compile time. A scope declares which groups it includes; the helper merges them. Scope-specific bindings override group bindings on conflict.

**3. Derived scope, not managed scope.** The active scope should follow from what's on screen (window content type, focused panel), not from a field that activation code manually sets and command code manually checks. When the scope is derived, you can't forget to set it and you can't forget to check it. (This is the target architecture. Today `workspace.keymap_scope` is still a manually managed field. Move toward derived scope when touching this code.)

Every built-in binding follows the key grammar, which `test/minga/keymap/grammar_test.exs` enforces. Never add rows to `test/fixtures/keymap/grammar_baseline.tsv`; fix the binding instead. Read `docs/agents/keymap-mouse.md` before you add a binding, a command binding, or a scope. It also explains why scopes are flat.

## Mouse Support (first-class citizen)


Mouse support is not optional or secondary to keyboard input. Minga ships multiple frontends (macOS GUI via Swift/Metal, TUI via Go/Bubble Tea, Linux GUI via GTK4 planned), and all must handle mouse interactions properly. The bar is **Doom Emacs**: if Doom supports a mouse interaction, Minga should too.

Mouse events route through `MingaEditor.Input.Router.dispatch_mouse/7` and the `MingaEditor.FocusTree` hit path. When you add a clickable UI element, add mouse interaction in the same change. Read `docs/agents/keymap-mouse.md` for the routing rules and the Doom Emacs baseline.

## Keeping Documentation Updated

- **`docs/ARCHITECTURE.md`**: update when adding new process types, protocol opcodes, or changing supervision structure.
- **Site and key reference:** a PR that changes keys, state words, voice, or the chrome model updates `site/` and `docs/AGENTIC-KEYMAP.md` in the same PR.

Read `docs/agents/documentation.md` before you edit `site/` or write a doc. It covers planned-content markup, `design/tools/site_check.py`, and the documentation voice.

## Adding New Features

### The design is the spec for anything visible

For a change users can see, `docs/design/` is the spec (start at `docs/design/README.md`), and the surface's board in `design/boards/` is the acceptance target for its structure. Read both before building, add or update the surface's scenarios in `docs/design/scenarios.toml`, and compare your render with the board before opening the PR. If the change alters the design itself, change the board and the rule first, as `docs/design/README.md` describes.

### Semantic UI first for shared visible chrome
Shared visible chrome (status bar, tab bar, file tree, picker, popups, agent surfaces, panels, and similar) is delivered as a **Semantic UI** model, not as pre-encoded protocol binaries or cell draws. The canonical path is: build a `Minga.RenderModel.UI.*` semantic struct in a builder under `lib/minga_editor/render_model/ui/`, then encode it with a `Minga.Frontend.Adapter.GUI` encoder under `lib/minga/frontend/adapter/gui/`. The guardrail in `test/minga/render_model/guardrails_test.exs` enforces this: a `Minga.RenderModel.UI.*` struct must not carry a protocol-binary payload field (`:encoded`, `:cmd`, `*_encoded`, `*_cmd`, etc.), and a builder under `lib/minga_editor/render_model/` must not reference `MingaEditor.Frontend.Protocol.GUI`. Both allowlists are empty; keep them empty.

Do **not** add new shared chrome through `ProtocolGUI.encode_gui_*`, `DisplayList`, or another compatibility layer. The remaining `ProtocolGUI.encode_gui_*` functions exist only as byte-for-byte parity oracles for protocol tests. Picker orchestration remains in `picker_ui.ex`; semantic builders consume its state.

Render and command code selects the semantic path with `Capabilities.semantic_ui?`, never `gui?`. Both live frontends (macOS GUI and Go TUI) advertise `semantic_ui` and take `Chrome.GUI` / `Layout.GUI` / the semantic builders, which are the only render path. `gui?` is reserved for native-window-only concerns that are not render/command dispatch (native-renderer config, GUI defaults, the native-window title, GUI-only key bindings, settings-panel config push). Shared chrome commands live directly in their command module, without frontend-specific dispatch submodules.

When adding chrome data (diagnostic counts, indent info, selection size, etc.), design the semantic model fields first, extend the wire format in `docs/PROTOCOL.md` / `docs/GUI_PROTOCOL.md`, update the adapter encoder and `gui_protocol_test.exs`, then ensure each frontend that should display it decodes and renders the new fields. Cross-frontend coverage must include both macOS SwiftUI and the Charm/Go TUI.

### Development recipes

- **New command:** `docs/recipes/new-command.md`
- **New motion:** `docs/recipes/new-motion.md`
- **New text object:** `docs/recipes/new-text-object.md`
- **New or modified agent tool:** `docs/recipes/new-agent-tool.md`
- **New render command:** `docs/recipes/new-render-command.md`
- **New tree-sitter grammar:** `docs/recipes/new-grammar.md`
