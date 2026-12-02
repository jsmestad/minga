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

## Tech Stack

- **Elixir 1.20 / OTP 29**: editor core (buffers, modes, commands, orchestration)
- **Swift 6 / Metal 3.1** — macOS native GUI frontend (primary)
- **GTK4** — Linux native GUI frontend (planned)
- **Go 1.26 / Bubble Tea**: terminal frontend (the only TUI)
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

All feature branches use git worktrees. This keeps the main checkout clean and lets multiple agent sessions work on different features concurrently without stepping on each other.

**Starting work:**

1. Create the worktree and branch with the helper script:
   ```bash
   scripts/create_worktree <branch-name>
   ```
   A new branch starts from the latest `origin/main` (the helper fetches first), so it never starts from a stale local `main`.
2. Do all work inside the created worktree under `../minga-worktrees/`. The agent's working directory must be set to the worktree, not the main checkout.
3. The helper clones `deps/`, `_build/dev`, `_build/test`, and Expert's `.expert/build/` cache into the new worktree when `mix.lock` matches, which keeps first-run Mix commands, Dialyzer, and Expert fast. Other `_build` environments (`prod`, `highlight_bench`, Storyboard builds) are not cloned; a worktree that needs one builds it. The clone is copy-on-write where the filesystem supports it: `cp -cR` on macOS APFS, and `cp -R --reflink=auto` on Linux, which shares blocks on Btrfs, XFS with reflinks, bcachefs, and OpenZFS 2.2+ and falls back to a plain copy on ext4. `rsync` is the last resort. The caches cost almost no disk until a build rewrites them. The helper never hard-links, because builds rewrite files in place and a shared inode would let one worktree corrupt another's build. Incremental Dialyzer PLTs are seeded only from the primary checkout. Each cloned PLT is a private, mutable file in the new worktree; feature worktree caches never flow back into the primary checkout or into other feature worktrees. A stale primary seed remains correct because Dialyzer compares current BEAM hashes and analyzes changed modules, but the first analysis may take longer. The helper intentionally skips Expert's project indexes because they are large and worktree-specific. If the helper skips the clone, run `mix deps.get` and let the worktree rebuild normally.
4. Run the helper from any Minga checkout, but only when no Mix or Expert command is active in the source checkout, the primary checkout, or target worktree. Cloning build caches while they are being written can produce confusing compile, Dialyzer, or Expert failures.
5. Zig builds share one local cache outside the worktrees. `mix native.build.support`, `mix zig.lint`, and the Zig benchmarks set `ZIG_LOCAL_CACHE_DIR` to `${XDG_CACHE_HOME:-$HOME/.cache}/minga/zig-local` unless the variable is already set, so a new worktree does not build its own per-worktree Zig cache (about 1.6 GB each before this change). Zig's cache is content-addressed and file-locked, so concurrent builds from different worktrees are safe. Set `ZIG_LOCAL_CACHE_DIR` to use another directory; CI sets it to a directory it caches.

**After the PR is merged:**

1. `scripts/create_worktree` runs `scripts/prune_worktrees --yes --quiet` before it creates a worktree, so finished worktrees are removed automatically. A pruning failure prints a warning and does not stop the new worktree. Set `MINGA_SKIP_PRUNE=1` to skip it.
2. To clean up by hand, run `scripts/prune_worktrees` (a dry run that prints each worktree and why it would be kept or removed), then `scripts/prune_worktrees --yes`. It removes a worktree only when every pull request for its branch is merged or closed, `git status` shows no uncommitted or untracked files, and its HEAD equals a pull request head or has no commits outside `origin/main` and `origin/<branch>`. It always keeps the primary checkout, the current worktree, locked and detached worktrees, and branches without a pull request. Without an authenticated `gh` it removes nothing. Local branches are kept.
3. Pull main in the primary checkout: `cd <your-main-checkout> && git pull origin main`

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

Minga's code is organized by **dependency direction** and **state ownership**, not by domain-driven design bounded contexts. The goal is a stable core that doesn't change when we experiment with different UX patterns (traditional editor, future shells). These rules are designed to be mechanically verifiable: you can check them by looking at imports and struct updates without understanding architectural philosophy.

### Rule 1: Dependencies flow one way

Code is organized in three layers. Dependencies flow downward only. A module in Layer 0 never imports from Layer 1 or 2. A module in Layer 1 never imports from Layer 2. If you find yourself adding an upward dependency, you're putting logic in the wrong layer.

**Layer 0: Pure foundations**
The exact global foundation list is returned by `Minga.Credo.DependencyDirectionCheck.layer_0_prefixes/0`. Pure Agent-internal contracts have a separate Level 0 classification; they are not automatically global Layer 0 modules.

These are pure functions and data structures. They take values in and return values out. They don't call GenServers, don't subscribe to events, don't log. They're the stable core that everything else builds on.

**Layer 1 — Stateful services (depend on Layer 0 only):**
`Minga.Buffer.Process`, `Minga.Config.*`, `Minga.Events`, `Minga.Language.*`, `Minga.LSP.*`, `Minga.Git.*`, `Minga.Project.*`, `MingaAgent.*` (session management, tool execution), `Minga.Keymap.*`, `Minga.Parser.Manager`

These are GenServers, registries, and OTP processes. They manage state and coordinate work. They use Layer 0 data structures and algorithms but don't know anything about how the editor presents itself.

**Layer 2 — Orchestration and presentation (depends on everything):**
`MingaEditor.*`, including shells, input, commands, rendering, session state, and frontend transport

This is where editing state, input dispatch, layout, rendering, and chrome live. It consumes everything from Layers 0 and 1. This layer changes the most because it's where UX experiments happen.

**Cross-cutting modules** (used by all layers): `Minga.Events`, `Minga.Log`, `Minga.Telemetry`, `Minga.Clipboard`. These are infrastructure, not domain logic.

Dependency direction is enforced by `DependencyDirectionCheck` (EX9001).

### Rule 2: State ownership (one writer per struct)

Each struct has **one module** that's allowed to construct and update it. Other modules may read fields but never do `%{thing | field: value}` on a struct they don't own. This is the single most important rule for preventing spaghetti code.

```elixir
# Good: VimState owns its own transitions
new_editing = MingaEditor.VimState.transition(state.workspace.editing, :insert, mode_state)

# Bad: random module reaches in and mutates VimState
new_editing = %{state.workspace.editing | mode: :insert, mode_state: mode_state}
```

If you need to change a struct's field from outside its owning module, add a function to the owning module and call that instead. If no suitable function exists, add one. The function name should describe the domain operation, not the field being changed: `VimState.transition(vim, :insert, ms)` not `VimState.set_mode(vim, :insert)`.

Editor state ownership is enforced by `EditorStateOwnershipCheck` (EX9012); state-machine gates are enforced by `NoDirectStateMachineWriteCheck` (EX9004).

Split a growing aggregate along independently owned invariants. Field count is a reason to inspect the design, not a limit.

### Rule 3: Put shared decisions on their owner

Centralize a rule when callers must agree on its meaning. Keep different consequences with the callers that own them. Extract when the new operation removes knowledge from callers, not just because a predicate recurs.

```elixir
# Bad: scattered conditional in 12 input handlers
if state.editing_model == :cua do
  handle_cua(key, state)
else
  handle_vim(key, state)
end

# Good: one dispatch point, callers don't know about editing models
active_model.handle_key(key, model_state)
```

### Rule 4: Module grouping and namespaces

Prefer a directory's entry-point module when one exists, because it gives callers a stable API. Reaching into a data structure module directly is fine when you need the data structure, not the GenServer. Minga uses three namespaces: `Minga.*` for foundations and services, `MingaAgent.*` for agent services and pure Agent contracts, and `MingaEditor.*` for orchestration and presentation. Namespace alone does not identify purity.

Read `docs/agents/code-organization.md` for the per-layer directory tables, the MingaAgent internal levels, and the Shell architecture.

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

Read `docs/agents/elixir-style.md` before you add a struct, a state transition, a GenServer dependency, or a dispatch abstraction. It covers list append strategy, value and struct modeling, dead GenServer dependencies, tagged state and transition APIs, type aliases, module decomposition, and protocols vs behaviours.

### Common Elixir Footguns

LLM agents hit these repeatedly. Read before writing any Elixir:

- **Lists don't support index access.** `mylist[0]` doesn't work. Use `Enum.at(mylist, 0)`, `hd/1`, or pattern matching.
- **Bind the result of block expressions.** Variables can't be rebound inside `if`/`case`/`with` and have the change leak out. Always bind: `state = if condition, do: new_state, else: state`.
- **Never nest multiple modules in one file.** It causes cyclic compilation dependencies. One `defmodule` per `.ex` file.
- **Don't use `String.to_atom/1` on user input.** Atoms are never garbage collected. Use `String.to_existing_atom/1` or keep it as a string.
- **Predicate functions end in `?`, not `is_`.** Reserve `is_` prefix for guard-compatible functions only.
- **`DynamicSupervisor` and `Registry` require names.** Always pass `name:` in the child spec: `{DynamicSupervisor, name: Minga.Buffer.Supervisor, strategy: :one_for_one}`.
- **Don't use map access syntax on structs.** `my_struct[:field]` doesn't work (structs don't implement Access). Use `my_struct.field` or pattern match.
- **`mix deps.clean --all` is almost never needed.** Don't nuke deps as a first troubleshooting step. Try `mix deps.get` or `mix compile --force` first.

### Custom Credo Checks

Project-specific Credo checks in `credo/checks/` (EX9001 to EX9016) enforce the layer, ownership, logging, blocking-call, and test-isolation rules. The full table is in `docs/agents/elixir-style.md`. Use `make lint` to run changed-file checks locally when they help diagnose the change. CI runs the full project-wide checks.

### Local validation and hosted merge gate

**Before opening or updating a PR:** review your own diff and run the smallest local checks that prove the change and its affected callers. For Elixir, use scoped tests for behavior changes and the appropriate static check for mechanical changes, such as `mix compile --warnings-as-errors` for type or signature changes. Include the applicable native, protocol, and visual evidence. Fix known failures before publishing. For touched `.ex` files, check that public functions have `@spec`, modules have `@moduledoc`, and required struct fields have `@enforce_keys`. Run `mix zig.lint` when `.zig` files change.

In a fresh worktree, run `mix native.build.support` before the first test that needs the parser or native helpers. Rebuild when the native inputs or toolchain change. A test skipped because a binary is missing is not coverage.

**Ordering:** run focused checks, then request acceptance review before starting any optional full local suite. Publish the reviewed candidate so hosted CI can run. `make done` is optional for reproducing integration failures or investigating broader risk, not a prerequisite to review, commit, or push.

**Before merging:** verify acceptance and all required hosted checks on the exact PR head. Keep the existing required checks and applicable frontend and Storyboard proof. A green local run or checks from an earlier head do not substitute for hosted results. Do not repeat acceptance review on an unchanged diff.

**Handling test failures (no escape hatches):**

When a test fails, you have exactly two options:
1. **Fix the code** so the test passes.
2. **Fix the test** if it's genuinely wrong (outdated assertion, testing removed behavior).

You do NOT have the option to:
- Claim the failure is "flaky" and move on. If it's flaky, fix the flakiness.
- Claim "not caused by my changes." If it fails on your branch, it's your problem. Prove it by running the test on `main` if you believe it's pre-existing.
- Re-run and hope it passes. If it failed once, understand why before re-running.
- Treat a passing focused check as a substitute for a required hosted check.

A failure your diff did not cause still gets fixed; it is never skipped. Prove it is pre-existing by reproducing it on `main`, then fix it as a separate commit in the same PR when the fix is small. CI is the scarce resource, so do not open another PR for it, and do not file a follow-up issue. If the fix is not small, stop and report the reproduction to the owner; do not grow the feature PR into a test-stability project.

Read `docs/agents/validation.md` for `make lint`, `make done`, expected one-time build costs, Swift harness tests, the first-diff-before-advisors rule, bug hunting, the Elixir craftsmanship review, and the acceptance reviewer flow.

### Elixir Testing

- Test files mirror `lib/` structure: `lib/minga/buffer/document.ex` → `test/minga/buffer/document_test.exs`
- **Descriptive names**: `"deleting at start of line joins with previous line"` not `"test delete_before/1"`
- **Property-based tests** with StreamData for data structure modules
- **Edge cases always tested**: empty state, boundaries, unicode
- **Screen snapshot tests**: follow `docs/recipes/update-snapshots.md` after intentional UI changes and review every baseline diff before committing.
- **Test the public promise at the cheapest layer that proves it:** a pure function first, then a single GenServer, then `EditorCase` input wiring, then rendered output.
- **New test files use `async: true`.** Every `async: false` needs a comment on the line above that names the global resource that forces serialization.
- **No `Process.sleep/1` and no `Process.alive?/1` assertions.** Synchronize with `:sys.get_state/1`, `Process.monitor/1` plus `assert_receive {:DOWN, ...}`, or `Minga.Events` subscriptions. Do not assert on `:sys.get_state` fields when an `EditorCase` query helper exists.
- **Async tests must not spawn OS processes.** Use backend stubs such as `Minga.Git.Stub`.

**Running tests (prefer these aliases over raw `mix test`):**

Run the cheapest test that proves the change: a focused test file first, then `mix test.quick` when the change affects a broader area. Use `mix test --failed` only to iterate on an observed failure. Run the full local non-heavy suite only when focused tests cannot answer the question.

```bash
mix test.debug test/minga/foo_test.exs    # Focused edit-loop test, verbose and fast.
mix test.quick                            # Broad edit-loop check for stale tests only (--stale), stops at 5 failures.
mix test --failed                         # Re-run only previously failed tests while debugging.
mix test.llm                              # Optional local non-heavy suite. Module-level summary, stops at 5 failures.
mix test.llm test/minga/buffer/           # Scoped LLM-formatted test run.
mix test                                  # Full suite, default ExUnit output. Use for CI or to reproduce that exact CI command.
```

`mix test.llm` uses a custom formatter (`Minga.Test.LLMFormatter` in `test/support/llm_formatter.ex`) that outputs one line per module with the file path, and groups all failure locations at the end with copy-pasteable `mix test file:line` commands. No dots, no ANSI colors.

Read `docs/agents/testing.md` before you add or restructure tests. It covers test boundaries, layer selection with examples, `:sys.get_state` usage, process synchronization, concurrency, ETS table parameters, and DI stubs.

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
- **A live macOS check or a reproduced macOS bug:** drive debug instances with `scripts/minga-drive` (see the `minga-snapshot` skill), not computer use.
- **A change that moves a storyboard render:** list each changed scenario with its reason under `Render changes` in the pull request description, and commit no baseline; `main`'s CI run records the new renders after the merge ([Renders and baselines](docs/design/storyboard.md#renders-and-baselines)). Visual review is not a per-PR step; it is a look-back against the design boards: `docs/recipes/visual-review.md`
