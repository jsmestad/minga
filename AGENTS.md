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

Use the directory and entry-point tables under [Code Organization](#code-organization) to find the Elixir owners. Frontend-specific guides cover their own directory layouts.

## Git Branching

**`main` is protected.** All changes must go through feature branches and pull requests. Never commit directly to main.

- **Always create a feature branch** before making changes. Use descriptive names: `feat/release-pipeline`, `fix/viewport-scroll`, `refactor/layout-compute`.
- **Never switch branches if another agent session is active on a branch.** Multiple LLM agents may be working in this repo concurrently. If you see uncommitted changes or a branch that isn't yours, leave it alone. Create a new branch from `main` instead.
- **Check your current branch** before starting work: `git branch --show-current`. If you're on `main`, create a branch. If you're on someone else's feature branch, switch to `main` and branch from there.
- **Push your branch and open a PR** when the work is ready. An agent that pushes a PR owns its required CI checks until they pass on the current PR head, even when merging is out of scope. Stop earlier only if the user explicitly requests push-only delivery or a concrete blocker prevents progress. Report the blocker and the affected check. Green CI does not authorize merging.

### Git Worktrees

All feature branches use git worktrees. This keeps the main checkout clean and lets multiple agent sessions work on different features concurrently without stepping on each other.

**Starting work:**

1. Create the worktree and branch with the helper script:
   ```bash
   scripts/create_worktree <branch-name>
   ```
2. Do all work inside the created worktree under `../minga-worktrees/`. The agent's working directory must be set to the worktree, not the main checkout.
3. The helper copies `deps/`, `_build/`, and Expert's `.expert/build/` cache into the new worktree when `mix.lock` matches, which keeps first-run Mix commands, Dialyzer, and Expert fast. Incremental Dialyzer PLTs are seeded only from the primary checkout. Each copied PLT is a private, mutable file in the new worktree; feature worktree caches never flow back into the primary checkout or into other feature worktrees. A stale primary seed remains correct because Dialyzer compares current BEAM hashes and analyzes changed modules, but the first analysis may take longer. The helper intentionally skips Expert's project indexes because they are large and worktree-specific. If the helper skips the copy, run `mix deps.get` and let the worktree rebuild normally.
4. Run the helper from any Minga checkout, but only when no Mix or Expert command is active in the source checkout, the primary checkout, or target worktree. Copying build caches while they are being written can produce confusing compile, Dialyzer, or Expert failures.

**After the PR is merged:**

1. Clean up using the path printed by `scripts/create_worktree`: `git worktree remove ../minga-worktrees/<worktree-name>`
2. Prune stale refs: `git worktree prune`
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

### Rule 4: Module grouping (directories, not facades)

Directories under `lib/minga/` group related modules. Some have a top-level entry-point module (e.g., `Minga.Buffer` delegates to `Buffer.Process`), others don't (e.g., `core/` is just a collection of pure data structures). Both patterns are fine. The entry-point module is a convenience for callers, not an access-control gate.

The practical rule: **prefer the entry-point module when one exists**, because it gives you a stable API if the internals are reorganized. But reaching into `Buffer.Document` directly from `Editing.Motion` is fine when you need the data structure, not the GenServer. The Layer rules (Rule 1) are what actually prevent bad coupling, not module access.

Minga uses three namespaces: `Minga.*` for foundations and services, `MingaAgent.*` for agent services and pure Agent contracts, and `MingaEditor.*` for orchestration and presentation. Namespace alone does not identify purity. Credo keeps global foundations and Agent-internal levels distinct; `.reach.exs` mirrors global foundations and explicitly names additional pure Agent values. `test/minga/credo/reach_policy_test.exs` guards that runtime effects policy.

MingaAgent also has internal Agent Level 0/1/2 boundaries: pure contracts and values, runtime services and safety owners, then bundled integrations and presentation. See `docs/ARCHITECTURE.md#mingaagent-internal-levels` for the classification enforced by `DependencyDirectionCheck` (EX9001).

#### Layer 0: `lib/minga/` (Minga.*)

| Directory | Entry point | What lives here |
|-----------|------------|------------------|
| `buffer/` | `Minga.Buffer` | Document storage, gap buffer, undo/redo, edit deltas |
| `editing/` | `Minga.Editing` | Motions, operators, text objects, search, auto-pair, completion, formatting |
| `core/` | (none) | Pure data structures: IntervalTree, Decorations, Face, Diff, Unicode |
| `mode/` | `Minga.Mode` | Vim modal FSM behaviour + mode implementations |
| `config/` | `Minga.Config` | Options, hooks, advice, per-filetype overrides |
| `keymap/` | `Minga.Keymap` | Key bindings, mode tries, scope management |
| `lsp/` | `Minga.LSP.Client`, `Minga.LSP.ServerRegistry` | Language server client, document sync, workspace edits |
| `command/` | `Minga.Command` | Command struct, registry, provider behaviour |
| `git/` | `Minga.Git` | Git operations, diff, blame, status |
| `language/` | `Minga.Language` | Language definitions, filetype detection, tree-sitter, grammar registry, devicons |
| `parser/` | `Minga.Parser.Manager` | Tree-sitter parser Port management, `Minga.Parser.Protocol` (wire format) |
| `popup/` | `Minga.Popup.Registry` | Popup rules and ETS registry (used by Config DSL, read by Editor) |
| `session/` | `Minga.Session` | Session persistence, swap files, event recording |
| `project/` | `Minga.Project` | Project root, file finding, project search, file tree, test detection |
| `events.ex` | `Minga.Events` | Cross-cutting event bus (Registry-backed pub/sub) |

#### Layer 1: `lib/minga_agent/` (MingaAgent.*)

| Directory | Entry point | What lives here |
|-----------|------------|------------------|
| (root) | `MingaAgent.Runtime` | Public API facade for external clients |
| `session*.ex` | `MingaAgent.SessionManager` | Agent session lifecycle, metadata |
| `provider_registry.ex` | `MingaAgent.ProviderRegistry` | Source-owned provider declarations, duplicate checks, enable/disable state |
| `tool/` | `MingaAgent.Tool.Registry` | Source-owned tool specs, `Tool.Context`, executor with advice integration |
| `tools/` | (none) | Individual tool implementations (read_file, write_file, shell, etc.) |
| `gateway/` | `MingaAgent.Gateway.Server` | WebSocket + JSON-RPC API gateway (Bandit/WebSock) |
| `introspection.ex` | `MingaAgent.Introspection` | Runtime self-description for external clients |
| `providers/` | (none) | LLM provider implementations (native) |

#### Layer 2: `lib/minga_editor/` (MingaEditor.*)

| Directory | Entry point | What lives here |
|-----------|------------|------------------|
| (root) | `MingaEditor` | Editor GenServer, commands, rendering, layout, viewport, windows |
| `shell/` | `MingaEditor.Shell` | Shell behaviour + implementation (Traditional) |
| `input/` | `MingaEditor.Input` | Input handler behaviour, shell overlay/surface handler producers, and all handler modules |
| `frontend/` | `MingaEditor.Frontend` | Frontend communication, protocol encoding, capabilities |
| `ui/` | `MingaEditor.UI` | Themes, faces, highlighting, picker, prompts, which-key |
| `session/` | `MingaEditor.Session.State` | Shared editing state across shells |
| `agent/` | `MingaEditor.Agent.Events` | Agent UI state, view renderers, slash commands |

### Shell architecture

The `MingaEditor.Shell` behaviour is the plug-in point for different UX models. Each shell owns its own layout, chrome, input routing, and rendering. The workspace (core editing state) is shared; the shell decides how to present it.

- `MingaEditor.Shell.Traditional`: tab-based editor with file tree, modeline, picker, agent panel

Shells should be as independent as possible. The ideal: a new shell can be built by implementing the Shell behaviour and using only Layer 0 + Layer 1 modules, without importing anything from another shell's implementation.

## Coding Standards

### Elixir Types (mandatory)

Typespecs document contracts and support analysis. Patterns and guards also inform compiler inference.

- **`@spec`** on every public function — no exceptions
- **`@type` / `@typep`** for all custom types in every module
- **`@enforce_keys`** on structs for required fields
- **Guards** in function heads where they aid type inference
- **Choose control flow by what varies.** Use function clauses or `case` when alternatives are shapes of one value, `if` for one predicate, and `cond` for ordered predicates. Do not compute a tuple of booleans just to dispatch on it. Base performance claims on evidence for the actual code and supported runtime.
- **List append strategy depends on context.** When credo (or your instincts) flags a `list ++ [item]`, don't reflexively reach for `Enum.reverse([item | Enum.reverse(list)])`. That double-reverse is *worse* than `++` for a single append (two O(n) traversals vs one). Evaluate each case:
  - **Small, genuinely bounded list, infrequent appends** (e.g., UI indicator lines capped by terminal height): `list ++ [item]` is fine. Retained chat transcripts are not bounded by human interaction speed: streaming appends and keyed revisions must use indexed source storage, not copy an unchanged list prefix. The `AppendSingleItem` Credo check is advisory (`exit_status: 0`), not disabled.
  - **Accumulating in a loop/reduce** (building a list item by item): prepend with `[item | acc]` inside the loop, then `Enum.reverse(acc)` once at the end. This is O(n) total vs O(n²) for repeated `++`. This is the one case where the pattern is correct.
  - **Frequent insertion and removal at the ends**: use `:queue` for amortized O(1) end operations, such as FIFO consumption. Traversing the queue, converting it to an ordered list, and asking for its length are O(n).
  - **Never use `Enum.reverse([item | Enum.reverse(list)])`** as a substitute for `list ++ [item]`. It's strictly worse: same O(n) complexity, 2x the constant factor, and much harder to read.
- **Bulk text operations** — when inserting or replacing multi-character text in a `Document`, always use bulk operations (`Document.insert_text/2`, `Minga.Buffer.apply_edit/6`). Never decompose a string into graphemes and reduce over `insert_char` in a loop. Character-by-character insertion is O(n²) on the gap buffer's binary and creates pathological undo stack growth.
- **Name a value when the name and fields help callers.** Use a struct when it owns construction, meaningful fields, or transitions that callers would otherwise reconstruct. Keep conventional tagged results, coordinates, small tuples, and local maps when their meaning is clear.
  - **Co-locate transitions on the owner.** Use operations such as `ToolCall.complete(tool_call, result)` and `ToolCall.abort(tool_call)` instead of making callers maintain the relationship between status, result, and error fields.
  - **`@enforce_keys` should list genuinely required fields, or be omitted entirely.** Don't add `@enforce_keys []` as documentation; it's noise. If a struct has fields that must always be provided at construction time (e.g., `id`, `name`), enforce those. If every field has a meaningful default, skip `@enforce_keys`.
  - **`| nil` belongs on the field or spec, not the type alias.** Write `@type approval :: ToolApproval.t()` and then `pending_approval: approval() | nil` on the field that can be nil. Baking nullability into the type alias hides it from every consumer.
  - **`@derive JSON.Encoder`** on any struct that gets serialized to disk or over the wire. Without it, `JSON.encode!/1` raises at runtime.
- **No production sleeps:** `NoProcessSleepCheck` (EX9002).
- **Handling dead GenServer dependencies** — when one GenServer (e.g., the Editor) holds a PID to another GenServer (e.g., an Agent Session) that might crash or stop independently, use the idiomatic OTP pattern: `Process.monitor` + `:DOWN` handler. Do not build wrapper modules, adapter layers, or blanket try/catch around every call site. The correct approach:
  1. **Monitor the dependency.** Call `Process.monitor(pid)` when you store the PID. Store the monitor ref alongside it so you can `Process.demonitor(ref, [:flush])` cleanly when switching or clearing.
  2. **Handle `:DOWN` in the dependent process.** Add a `handle_info({:DOWN, ref, :process, pid, reason}, state)` clause that clears the stale PID from state. Match on both the stored ref and PID to avoid swallowing unrelated `:DOWN` messages.
  3. **Existing nil-checks become sufficient.** Once the monitor clears the PID, code like `if session == nil do ... end` correctly short-circuits on all subsequent calls.
  4. **Targeted `catch :exit` only on user-facing hot paths.** There's a real (but narrow) race window: the dependency dies while you're mid-`GenServer.call`, before the `:DOWN` message is processed. Add `catch :exit, _` only on the specific functions where this race matters (e.g., "user presses Enter to send prompt"). Do not add catches to every call site; let the monitor handle the common case.
  5. **Never build a "safe client" wrapper module** that mirrors another module's API with nil-handling and exit-catching added. That's just indirection. The monitor is the real fix; the wrapper hides the problem behind a layer that every caller must remember to use.
- `mix compile --warnings-as-errors` must pass clean

### Tagged state and transition APIs

Use tagged values to make valid lifecycle states and transitions explicit:

- **Dispatch on tagged values directly.** Public transition functions should pattern-match valid source tags in their own clauses. Do not derive `active?`, `empty?`, or another boolean only to forward into a same-named private function with one extra argument. Projection predicates are for callers, not internal transition dispatch.
- **Repeated unwrap-update-rewrap code is a representation smell.** Mutually exclusive facts belong in sum types; orthogonal facts belong together in one product. If several transitions extract nested tagged data and reconstruct it afterward, revise the tagged shape before adding helpers.
- **Use keyed collection primitives for keyed data.** For lists of fixed tuples, prefer `List.keyfind/3`, `List.keymember?/3`, and `List.keytake/3` over a query followed by another `Enum` traversal.
- **Keep lifecycle effects in operation-named workflows.** Pure transitions return the next owned value or a named domain outcome. The owning process performs external work in the corresponding workflow and installs the returned value afterward. Do not introduce generic effect lists or universal effect interpreters, and do not let effect helpers invoke transitions or choose the next owned value. Return fallible work as an explicit orchestration outcome so the caller can apply the appropriate success or failure transition.
- **Pipe successive transformations of one subject.** Infallible stages return the value directly. A shared result-aware stage can transform `{:ok, value}` and forward `{:error, reason}` unchanged. Function arguments are eager, so keep success-only work inside the success clause. Do not add a carrier or widen an API just to keep a pipe.
  See [`reverse_restored_messages/1`](lib/minga_agent/session/continuation.ex) for a shared result-aware stage.
- **Carry the domain fact the next step needs.** Pass a resolved path, selected item, or edit receipt rather than redoing the lookup or deriving the outcome from before-and-after state. Keep execution context out of a stage that only builds data.
- **Use `with` for dependent success matches.** Keep earlier bindings available where they are needed. Return meaningful failure reasons from the step that knows them, rather than having `else` reconstruct their origin. Use `case` or explicit sequencing for recovery, partial success, and mandatory cleanup.
- **Do not use `true <- predicate` in `with`.** Use a local `if` or `cond` for a boolean decision. When rejection needs a reason, return `:ok | {:error, reason}` and match `:ok <-`. Do not add a tagged result solely to satisfy lint. EX9016 rejects new literal `true <-` clauses in Credo's source scope. When removing a legacy clause, also remove the matching entry from `credo/checks/no_true_with_baseline.tsv`. Do not add entries.

Use `with` to check the prerequisites and a pipe to build the result:

```elixir
with {:ok, document} <- fetch_document(id),
     :ok <- authorize_edit(actor, document) do
  document
  |> apply_edit(changes)
  |> render_preview()
end
```

Keep standalone effects visible. Do not return an unchanged context from a notification or send just to extend a pipe.

**Table-test transitions across every tag.** Every public transition should cover each valid source tag, including rejected states. A newly added tag must fail visibly in focused tests instead of inheriting a boolean fallback.

### Module-Level Type Aliases

Name a type when it conveys domain meaning or makes a contract easier to read. Use `@typep` for local vocabulary and `@type` when callers need it. Repetition alone is not a reason to introduce or export an alias.

### Module Decomposition

Keep an entry point where it gives callers a stable API. Use `defdelegate` when a public boundary earns it, not to hit a line count.

In OTP callbacks, keep the message match, acceptance decision, process-owned effects, reply, and state installation together when their order explains the operation. Extract a deterministic rule to its value owner, or extract a complete workflow when its interface lets the reader skip the implementation. Moving blocking work into a helper does not move it off the mailbox.

### Protocols vs Behaviours

Use the right abstraction for the dispatch pattern. Getting this wrong creates boilerplate (protocol for one implementation) or loses compile-time guarantees (behaviour where a protocol fits).

- **Protocol** when you have a value and don't know its type at the call site. The caller writes `MyProtocol.do_thing(some_value)` and dispatch happens on the value's struct type. Examples: serialization, text access across different document types, rendering different content kinds.
- **Behaviour** when you know the contract and want to swap the implementation module. The caller writes `impl_module.do_thing(args)` where `impl_module` is chosen at configuration time or stored in state. Examples: git backend (`System` vs `Stub`), rendering backend (`MingaEditor.Frontend.Adapter`), storage adapters.
- **Neither** when there's only one implementation (just call the function directly) or when you're doing simple value validation (pattern match, don't wrap it in a protocol).

For a selected implementation module, declare optional behaviour callbacks and make sure the module is loaded before probing exports. Invoke only the first supported callback in the documented order, and evaluate a fallback only if selected. Use a protocol when dispatch is on the type of a value.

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

Minga has project-specific Credo checks in `credo/checks/`. Use `make lint` to run changed-file checks locally when they help diagnose the change. CI runs the full project-wide checks.

| Check | ID | What it guards |
|-------|----|----------------|
| `DependencyDirectionCheck` | EX9001 | Dependencies flow down the editor and agent layers. |
| `NoProcessSleepCheck` | EX9002 | Production code must not call `Process.sleep/1`. |
| `NoDirectLoggerCheck` | EX9003 | Use subsystem-aware `Minga.Log`, not direct `Logger` calls (advisory). |
| `NoDirectStateMachineWriteCheck` | EX9004 | State-machine writes use the owning transition API. |
| `NoDirectModalOverlayWriteCheck` | EX9005 | Modal overlay writes use `MingaEditor.State.ModalOverlay`. |
| `NoRawWorkspaceSnapshotCheck` | EX9006 | Do not convert workspace structs to intermediate maps. |
| `CommandRegistrationCheck` | EX9007 | Parser, parsed types, dispatcher, and provider registration must agree. |
| `NoBlockingEditorCallCheck` | EX9008 | Move blocking calls off the Editor process. |
| `NoBlockingHandleInfoCheck` | EX9009 | Keep expensive synchronous work out of Editor `handle_info/2`. |
| `NoDelegateInEditorCheck` | EX9010 | Update editor callers instead of adding forwarding stubs (advisory). |
| `NoGlobalStateInTestCheck` | EX9011 | Isolate test state instead of mutating global resources (advisory). |
| `EditorStateOwnershipCheck` | EX9012 | Editor state values have one writer and pure owner APIs. |
| `NoEventBusBroadcastInTestCheck` | EX9013 | Do not broadcast on the global EventBus in tests. |
| `NoLossyGuiEncoderCheck` | EX9014 | GUI encoders must not silently truncate out-of-range values. |
| `ExplicitTargetCheck` | EX9015 | Targeted clauses cannot rediscover their subject from active state; GUI activations carry identity, not a list position. |
| `NoTrueWithCheck` | EX9016 | Rejects new literal `true <-` clauses in `with` without flagging generators in `for`. |

### Local validation and hosted merge gate

**Before opening or updating a PR:** review your own diff and run the smallest local checks that prove the change and its affected callers. For Elixir, use scoped tests for behavior changes and the appropriate static check for mechanical changes, such as `mix compile --warnings-as-errors` for type or signature changes. Include the applicable native, protocol, and visual evidence. Fix known failures before publishing. For touched `.ex` files, check that public functions have `@spec`, modules have `@moduledoc`, and required struct fields have `@enforce_keys`. Run `mix zig.lint` when `.zig` files change.

In a fresh worktree, run `mix native.build.support` before the first test that needs the parser or native helpers. Rebuild when the native inputs or toolchain change. A test skipped because a binary is missing is not coverage.

**Ordering:** run focused checks, then request acceptance review before starting any optional full local suite. Publish the reviewed candidate so hosted CI can run. `make done` is optional for reproducing integration failures or investigating broader risk, not a prerequisite to review, commit, or push.

**Before merging:** verify acceptance and all required hosted checks on the exact PR head. Keep the existing required checks and applicable frontend and Storyboard proof. A green local run or checks from an earlier head do not substitute for hosted results. Do not repeat acceptance review on an unchanged diff.

In a coordinated queue, keep one implementation active. Once a PR is frozen and hosted CI is running, work on an independent ticket in a separate worktree. Wait for prerequisites to merge before starting dependent changes, and do not modify the frozen candidate unless a check or reviewer finds a blocker.

`make lint` runs the local static checks without the test suite. Use it when multiple static checks are relevant; use the individual check when only one is needed. It reports each stage independently, with logs for failures and for compile warnings. Dialyzer and Reach are skipped if compilation fails. Branches with no Elixir-relevant changes skip the compile chain, Reach, and ExDNA. The gate requires the Elixir version pinned in `.tool-versions`.

`make done` runs the fast lint stages, then `mix test.llm`, and then `mix swift.build` and the `MingaTests` bundle when any file under `macos/` or `docs/protocol_schema.toml` changed. Lint, changed-file Credo, and the Swift gate share one change detector: branch changes against the merge-base with `main`, staged changes, unstaged changes, and untracked files. Set `CREDO_CHANGED_BASE_REF` to compare against another base. Both Swift stages report a skip reason when no macOS input changed or `xcodebuild` is unavailable. Swift test failures name the failing tests and retain the xcresult bundle and logs in a printed temporary directory; set `MINGA_DONE_DIR` to choose that directory (use a fresh directory for each run).

**Leave the broad checks to CI by default.** Use `make lint.full`, classic Dialyzer, full strict Credo, or Reach smells locally only to reproduce a corresponding CI failure or investigate a specific risk. Use `mix test.llm` for a local non-heavy suite with a compact failure report.

**Expected one-time costs, do not interrupt them:** changing `mix.exs` or `mix.lock` forces a full recompile (about 60s); a `mix.lock` or toolchain change also cold-starts incremental Dialyzer (about 3 minutes). Run `mix codegen` after changing the protocol schema, language aliases, design tokens (`docs/design_tokens.toml`), or generator code, and commit the changed generated sources. Ordinary Elixir compilation does not generate these sources. Two Elixir installs on `PATH` (for example Homebrew ahead of asdf) make every shell switch a full recompile; the toolchain must be the one in `.tool-versions`.

**Swift harness tests:** `test/minga_editor/integration/gui_protocol_test.exs` runs only when `priv/minga-test-harness` exists and is newer than every Swift source it compiles. A missing binary excludes the module silently; a stale one excludes it with a one-line notice, so failures there are never noise from a stale binary. The flip side: a change to `docs/protocol_schema.toml` regenerates `macos/.generated/protocol/*.swift`, which makes the harness stale and drops the encoder/decoder round-trip coverage locally. When you touch the protocol schema or a `Minga.Frontend.Adapter.GUI` encoder, run `mix swift.harness` and then the module, or you will first learn about drift in CI.

**Handling test failures (no escape hatches):**

When a test fails, you have exactly two options:
1. **Fix the code** so the test passes.
2. **Fix the test** if it's genuinely wrong (outdated assertion, testing removed behavior).

You do NOT have the option to:
- Claim the failure is "flaky" and move on. If it's flaky, fix the flakiness.
- Claim "not caused by my changes." If it fails on your branch, it's your problem. Prove it by running the test on `main` if you believe it's pre-existing.
- Re-run and hope it passes. If it failed once, understand why before re-running.
- Treat a passing focused check as a substitute for a required hosted check.

**First diff before advisors.** When a ticket has Developer Notes or clear acceptance criteria, implement the first working diff before calling advisory subagents unless there is a hard trigger: unresolved architecture choice, unclear test layer for risky behavior, security/privacy boundary, cross-platform contract decision, or the user explicitly asks for upfront advice. Before any pre-implementation advisory call, write: `Pre-implementation advisor needed because: ...`. If you cannot give a concrete hard-trigger reason, skip the subagent and implement first.

**Bug hunting is separate from acceptance review.** Use bug-hunting passes after code exists for large, cross-module, stateful, async, rendering, protocol, or agent-tooling diffs, or after a prior pass found a real correctness bug. Bug hunting should look for logic errors, state/data-flow mistakes, race conditions, silent failures, and drift from AGENTS.md or Developer Notes. Prefer focused PR Toolkit agents such as `prtk-code-reviewer` for logic errors and AGENTS.md deviations, plus narrower PR Toolkit agents when the risk is specific. If a bug-hunting pass finds a real correctness, data-loss, concurrency, rendering, security, or acceptance bug, another broad bug-hunting pass is justified after the fix. If it finds only process, style, or small mechanical issues, use a targeted re-check or self-check instead.

**Elixir craftsmanship review.** Before the acceptance verdict on a PR that changes `.ex` or `.exs` code, read and apply the [Minga Elixir review skill](.agents/skills/minga-elixir-review/SKILL.md) to the diff. If a focused Elixir reviewer already applied it to the same diff, use those findings instead of running it again. Resolve or decline findings in the normal review notes before merge. Craftsmanship advice alone does not block a merge; the existing hard rules and hosted checks still do. Skip this pass on PRs without Elixir changes.

**Before opening a PR: one acceptance reviewer, one verdict.** Run the reviewer once after you have self-checked the diff and run focused validation. Do not wait for a full local suite:

```
subagent({ agent: "reviewer", task: "Review the focused checks and diff for this pull request. Ticket: #{N}. Compare BASE_SHA to HEAD_SHA, or to the current working tree if uncommitted, including new files.", agentScope: "both" })
```

Use the PR's actual comparison base, not the name of an unrelated or stale local branch. For a published PR, give the reviewer its exact head SHA.

The reviewer verifies acceptance criteria, hard project rules, validation evidence, and merge safety. It should not be used after every fresh-eyes fix, every amend, every rebase, or every small cleanup. If it returns BLOCKED, fix the listed blockers and run one targeted re-review limited to those blockers. Do not request another broad review unless the fix materially changes architecture, API contract, security surface, data model, or acceptance scope.

Reviewer must not block solely because `test-advisor` was not consulted when Developer Notes, acceptance criteria, or nearby tests already prescribe a reasonable test strategy. Block for missing coverage, weak tests, failing validation, unsafe behavior, or explicit hard project gates, not missing advisory evidence.

Example:

```elixir
@type position :: {line :: non_neg_integer(), col :: non_neg_integer()}

@spec move(t(), :left | :right | :up | :down) :: t()
def move(%__MODULE__{} = buffer, direction) when direction in [:left, :right, :up, :down] do
  # ...
end
```

### Elixir Testing

- Test files mirror `lib/` structure: `lib/minga/buffer/document.ex` → `test/minga/buffer/document_test.exs`
- **Descriptive names**: `"deleting at start of line joins with previous line"` not `"test delete_before/1"`
- **Property-based tests** with StreamData for data structure modules
- **Edge cases always tested**: empty state, boundaries, unicode
- **Screen snapshot tests**: follow `docs/recipes/update-snapshots.md` after intentional UI changes and review every baseline diff before committing.

#### Sandi Metz-style test boundaries

Write tests against the public promise of the object at the cheapest useful layer. A good test should answer four questions before it asserts anything: what behavior is promised, who relies on that behavior, what is the cheapest layer that proves it, and would this fail after a refactor that kept the public behavior unchanged?

Think in clients, not implementation. The client of `Minga.Mode.*` is the input dispatcher, so mode tests should mostly assert emitted commands and transitions. The client of `Minga.Command.Parser` is command execution, so parser tests should assert parsed command values. The client of a protocol encoder is another process or frontend, so exhaustive wire-format compatibility tests are legitimate. The client of `Window.RenderCache` is the render pipeline, so render-cache tests may assert cache fields because the cache is the object under test.

Prefer behavior tests that read like documentation:

- `"linewise paste inserts full lines below the cursor"`
- `"operator-pending multiplies operator count by motion count"`
- `"parser preserves shell command arguments"`
- `"window invalidates cached draws when the viewport changes"`

Avoid tests that mostly prove the implementation stayed the same:

- Retesting the same command through pure function, command module, Editor GenServer, and rendered screen layers.
- One test per key, alias, status, or flag when one table-driven contract test is clearer.
- Full `EditorCase` tests for pure functions, parser behavior, mode FSM dispatch, or command-state behavior.
- `:sys.get_state` field assertions when a public query helper or visible outcome exists.
- Assertions on internal structs unless that struct is the unit under test.
- Test names like `"works"`, `"handles foo"`, or `"test function_name/2"`.

Exceptions are intentional, not loopholes:

- Protocol and wire-format suites may stay exhaustive because compatibility is the public contract.
- Core data structures (`Document`, interval trees, unicode helpers, folds, decorations) should use examples plus property tests when invariants matter.
- Render-cache and state-machine modules may assert internal fields when those fields are the public behavior of the unit under test.
- Integration smoke tests should stay thin and prove wiring only, not re-cover every behavior from cheaper layers.

When consolidating tests, preserve the public promise even if the raw test count drops sharply. If removing a test would make a future behavior regression invisible at every layer, keep or replace it. If a cheaper boundary already proves the promise, delete the duplicate heavier test.

#### Test Layer Selection

Pick the lightest test layer that covers the behavior. Heavier tests are slower, flakier, and more sensitive to unrelated changes. Use this decision tree:

**1. Pure function?** (Motion, TextObject, Operator, Document operations) → Test the function directly with `Document.new()` + assertion. No GenServer, no Editor, no HeadlessPort.

```elixir
# ✅ Good: pure function test (microseconds, never flakes)
test "word_forward moves to start of next word" do
  doc = Document.new("hello world")
  assert Motion.word_forward(doc, {0, 0}) == {0, 6}
end

# ❌ Bad: booting 3 GenServers to test a pure function
test "w moves cursor to next word" do
  ctx = start_editor("hello world")
  send_keys_sync(ctx, "w")
  state = editor_state(ctx)
  assert state.workspace.buffers.active.cursor == {0, 6}
end
```

**2. Single GenServer operation?** (Buffer.Process insert, delete, undo) → Start the GenServer, call the function, assert. No Editor or HeadlessPort needed.

```elixir
# ✅ Good: test the GenServer directly
test "insert_text adds text at cursor" do
  {:ok, buf} = start_supervised({Minga.Buffer, content: "hello"})
  Minga.Buffer.insert_text(buf, " world")
  assert Minga.Buffer.content(buf) == "hello world"
end
```

**3. Input dispatch wiring?** (key X reaches command Y) → Use EditorCase with `send_key_sync` + `editor_state()`. Screen assertions are unnecessary here since you're verifying wiring, not rendering.

```elixir
# ✅ Good: verifying wiring through EditorCase
test "dd deletes current line" do
  ctx = start_editor("line one\nline two\nline three")
  send_keys_sync(ctx, "dd")
  assert buffer_content(ctx) == "line two\nline three"
end
```

**4. Rendered output?** (screen shows correct text after an action) → Use EditorCase with `send_key` + `assert_row_contains` or snapshot. This is the heaviest layer; use it only when verifying what the user actually sees on screen.

```elixir
# ✅ Good: verifying rendered output
test "status line shows mode after ESC" do
  ctx = start_editor("hello")
  send_keys_sync(ctx, "i")
  send_keys_sync(ctx, "<Esc>")
  assert_row_contains(ctx, last_row(ctx), "NORMAL")
end
```

**Reference patterns:** `test/minga/editing/motion/word_test.exs` (pure function tests), `test/minga/editing/text_object_test.exs` (pure text objects), `test/minga/mode/operator_pending_test.exs` (FSM dispatch without GenServer). These are the gold standard.

#### `:sys.get_state` Usage in Tests

EditorCase tests must not assert on internal state fields via `:sys.get_state` unless the test is specifically verifying state machine transitions. Use EditorCase query helpers instead:

- `buffer_content(ctx)` instead of `:sys.get_state(editor).workspace.buffers.active.document |> Document.content()`
- `buffer_cursor(ctx)` instead of `:sys.get_state(editor).workspace.buffers.active.cursor`
- `editor_mode(ctx)` instead of `:sys.get_state(editor).workspace.editing.mode`
- `screen_row(ctx, n)` / `assert_row_contains(ctx, n, text)` for rendered output

`:sys.get_state/1` remains valid as a **synchronization barrier** (ensuring messages are processed before asserting). Just don't pattern-match on the returned state fields.

```elixir
# Good: synchronize, then query the public promise.
:sys.get_state(editor)
assert buffer_content(ctx) == "hello"

# Bad: couple the assertion to the Editor's internal layout.
assert :sys.get_state(editor).workspace.buffers.active == expected_buffer
```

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

**Process synchronization in tests:**

- **Use `start_supervised!/1`** to start processes in tests. It guarantees cleanup between tests.
- **Avoid `Process.sleep/1` in tests.** Use `:sys.get_state/1` as a synchronization barrier (ensures the process has handled prior messages), or `Process.monitor/1` + `assert_receive {:DOWN, ...}` to wait for process exit. Sleep is acceptable only in integration tests that interact with external OS processes.
- **Avoid `Process.alive?/1` in assertions.** It's a race condition. Monitor the process instead.
- **For timer-triggered callbacks** (e.g., `Process.send_after(self(), :timeout, 200)`), send the timer message directly in tests (`send(pid, :timeout)`) followed by `:sys.get_state/1`, instead of sleeping for the timer duration.
- **For async events** the test needs to wait for, use `Minga.Events.subscribe(topic)` in setup and `assert_receive {:minga_event, topic, payload}` after the action. Pin unique fields (e.g., `^dir`, `^buf`) to avoid matching events from concurrent tests.

**Test concurrency (`async: true` by default):**

All new test files must use `async: true` unless they have a documented reason for serialization. Every `async: false` must have a comment on the line above explaining the specific global resource that forces serialization.
Global-state isolation is checked by `NoGlobalStateInTestCheck` (EX9011); the serialization and synchronization rules below still apply.

Legitimate reasons for `async: false`:
- Mutates global state that cannot be parameterized (Application env, Logger config, global telemetry handlers, `persistent_term`)
- Spawns real OS processes (`System.cmd`, `Port.open`) that hit the BEAM's `erl_child_setup` EPIPE race
- Uses `capture_io(:stderr)` which replaces the global `:standard_error` registered process

These are NOT legitimate reasons for `async: false`:
- **HeadlessPort.** `Minga.Test.HeadlessPort` is a pure Elixir GenServer. It does not spawn OS processes, does not touch `:standard_error`, and is safe for concurrent use. Tests using `EditorCase` should be `async: true`.
- **"Tests are flaky when async."** That means the test has a synchronization bug. Fix the synchronization, don't serialize.
- **Global ETS table.** Parameterize the table (see below) instead of forcing serialization.

**ETS singletons must accept a table parameter:**

When a module uses a module-level `@table __MODULE__` ETS table, expose the table name as a parameter on all public functions (with `@table` as the default). Follow the pattern in `Minga.Config.Advice` and `Minga.Popup.Registry`: production callers pass no argument (uses the default), tests pass a private table name created via `start_supervised!` with a unique name.

**async: false submodules must live in separate files:**

Never embed an `async: false` module inside an `async: true` test file. ExUnit applies `async` at the module level. An `async: false` submodule drags the entire file into the sync queue. Extract to a separate file and keep `async: false` on the extracted module.

**Assert on content, not position:**

When testing UI state that can shift under concurrency (file tree entries, picker results, completion items), assert on presence or content, not index position. `FileTree.selected_entry(tree)` rescans the filesystem and can return a different entry if concurrent tests create/delete files. Use `assert Enum.any?(entries, fn e -> e.name == "target.txt" end)` instead of `assert Enum.at(entries, 3).name == "target.txt"`.

**Design for event-based synchronization:**

When production code performs an async operation that tests need to wait for, add a broadcast event via `Minga.Events` if one doesn't exist. Events like `:project_rebuilt` and `:command_done` have genuine production value (other subsystems react to them) and give tests a clean synchronization point. Don't force tests to poll with `Process.sleep` when an event would be the right production design anyway.

**Debugging test failures:**

```bash
mix test.debug test/minga/foo_test.exs    # One file, verbose names, stops at 3 failures
mix test.llm test/minga/foo_test.exs:42   # One test (line number)
mix test --failed                         # Re-run only failures from last run
mix test --seed 12345                     # Reproduce a specific run order
```

**DI stubs for OS processes:**

Tests must not spawn OS processes during concurrent (async) execution. The BEAM's `erl_child_setup` has a race condition that causes EPIPE errors under concurrency. Modules that shell out (`Minga.Git`, `Minga.Project.FileFind`, `Minga.Project.ProjectSearch`) use a backend behaviour pattern so tests can inject stubs:

- `Minga.Git` → `Minga.Git.Backend` behaviour, `Minga.Git.Stub` in tests (configured in `config/test.exs`)
- `Git.Stub` is ETS-backed and configurable per-test via `Git.Stub.set_root/2`, `set_status/2`, etc.
- Tests that genuinely need OS processes must be `async: false` with `@moduletag timeout:` to prevent hangs.

### Zig

See `zig/AGENTS.md` for the full Zig developer guide. Quick reference:

- `zig fmt` for all formatting, `mix zig.lint` must pass
- Doc comments (`///`) on all public functions
- Explicit error handling, no `catch unreachable` outside tests
- `std.log` for debug output, never write to stdout (that's the Port channel)

### Logging and the `*Messages*` Buffer

Minga has a `*Messages*` buffer (viewable via `SPC b m`) that acts as the editor's runtime log, similar to Emacs's `*Messages*`. Use it liberally to surface information that helps users understand what the editor is doing and to aid debugging when things go wrong.

**When to log to `*Messages*`:**
- State transitions the user should know about: file opened, file saved, LSP server connected/disconnected, agent session started, config reloaded.
- Errors and warnings that don't warrant a hard failure: clipboard write failed, formatter returned non-zero, file watcher couldn't watch a path.
- Diagnostic context: which LSP server was chosen for a buffer, why a filetype was detected a certain way, what config file was loaded.
- Performance-relevant events during development: parse times, highlight setup duration, port restart recovery.

**How to log (Elixir side):**

Use subsystem-aware `Minga.Log` instead of direct `Logger` calls: `NoDirectLoggerCheck` (EX9003).

Current subsystems: `:render`, `:lsp`, `:agent`, `:editor`, `:config`, `:port`, `:distribution`, `:ext`. To add one, follow `docs/recipes/new-log-subsystem.md`.

**Two-tier logging model:** These are two distinct tiers of the same pipeline, not competing mechanisms.

- **`Minga.API.message(text)`** is the unconditional tier. Use it for user-visible lifecycle events that should always appear in `*Messages*` regardless of log level settings: file open/save/close, config reload, format-on-save, editor startup. It publishes a log-message event without calling the Editor synchronously.
- **`Minga.Log.{level}(:subsystem, text)`** is the filterable tier. Use it for diagnostic output gated by per-subsystem log levels: LSP traces, render timing, debug context.

Decision rule: if the user would be confused by its absence, use `Minga.API.message/1`. If it's noise unless you're debugging, use `Minga.Log`.

**Zig side:** Use `std.log` for debug output. Parser protocol log events pass through `Minga.Parser.EventRouter` to the editor's highlight handler and appear in `*Messages*` with a `[PARSER/{level}]` prefix. Frontend log events are handled separately by `MingaEditor.Frontend.Manager`.

**Guidelines:**
- Keep messages concise and actionable. `"LSP: elixir-ls connected (pid 42031)"` is better than `"The language server process has successfully been started."`
- Include relevant context (file paths, server names, error reasons) so the user doesn't have to guess.
- Don't log per-keystroke or per-frame events to `*Messages*`. Those belong in the log file only (via `Minga.Log.debug`).
- When in doubt, log it. A message the user never reads costs nothing. A missing message when debugging costs time.

### Telemetry and Performance Debugging

The keystroke-to-render critical path is instrumented with `:telemetry` spans via `Minga.Telemetry`. When diagnosing performance issues or adding new instrumented code paths, use these spans instead of ad-hoc timing.

**Viewing timing data:** Set `:log_level_render` to `:debug` to see per-stage render timing in `*Messages*`. The `Minga.Telemetry.DevHandler` (always attached at startup) routes span durations through `Minga.Log.debug`.

**Available spans:**

| Event | Metadata | What it measures |
|-------|----------|------------------|
| `[:minga, :render, :pipeline]` | `window_count` | Full render frame |
| `[:minga, :render, :stage]` | `stage` atom | Individual render stage (layout, scroll, content, agent_content, chrome, compose, emit) |
| `[:minga, :input, :dispatch]` | | Keystroke dispatch through input router |
| `[:minga, :command, :execute]` | `command` atom | Named command execution |
| `[:minga, :port, :emit]` | `byte_count` | Protocol encoding + port write |
| `[:minga, :swap, :write]` | `stage` atom (`snapshot`, `prepare`, `publish`), `byte_count` on `prepare` | One stage of a buffer's swap file write |

**Adding new spans:** Use `Minga.Telemetry.span/3` (not raw `:telemetry.span/3`). It handles the metadata passthrough correctly for telemetry 1.3:

```elixir
result = Minga.Telemetry.span([:minga, :my_domain, :operation], %{key: :value}, fn ->
  do_expensive_work()
end)
```

For fire-and-forget measurements (no duration), use `Minga.Telemetry.execute/3`.

**Do not** add ad-hoc `System.monotonic_time` timing or `Minga.Log.debug` timing strings. Use telemetry spans so all performance data is structured and aggregatable.

See [CONTRIBUTING.md](CONTRIBUTING.md#performance-debugging-with-telemetry) for the full usage guide including custom handler examples.

### Benchmark results stay out of the tree

Commit the benchmark, not its results. A bench script under `bench/` (with any fixtures it needs in `bench/fixtures/`) is the reproducible part and belongs in the repository; so do the baselines and budgets CI reads, `bench/baselines/keystroke_latency.json` and `bench/latency_budgets.json`. Run output (samples, summaries, identity files, logs, captures, per-run folders) and write-ups of a measurement do not: they describe one machine on one day, nothing reads them after review, and they go stale with the next change to the measured path.

Put the numbers where the decision is made: the PR description for a change you ship, or a comment on the issue for a measurement or a rejected approach. Include the command that produced them and the baseline and candidate commits, so anyone can rerun the script. `.gitignore` ignores everything under `bench/` except top-level `*.exs` scripts, `latency_budgets.json`, `fixtures/` and `baselines/`; do not force-add run output past it.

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

## Rendering Architecture

The rendering pipeline builds a shared `Minga.RenderModel` and encodes it through `Minga.Frontend.Adapter.GUI` for both live frontends. The BEAM is the single authority for editor state and semantics; frontends render committed semantic models with a precisely bounded local-presentation layer (see "Ownership" below). See `docs/ARCHITECTURE.md#the-render-model-and-the-rendering-pipeline` for the pipeline and renderer-owned caches.

### Ownership: what the BEAM decides vs what frontends decide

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

New scrollable surfaces adopt the resident-store lifecycle (resident data plus a discardable local presentation offset) instead of inventing per-surface reconciliation. Do not reintroduce velocity-aware overscan prefetch. The windowed emit path survives only for wrapped buffers with folds or row decorations (#4518), buffers that show a block decoration, buffers over the residence budget, and the brief pre-promotion arming frame. It uses a fixed overscan, not velocity tiers. An unwrapped buffer with closed folds, virtual lines or decoration folds is resident: lay its rows out through `MingaEditor.RenderModel.Window.RowLayout`. An unwrapped resident store keeps a row for every line, a closed fold hides rows through the frame's hidden ranges, a fold change replaces only the header row, and ranks are never stored in editor state.

**Row fit is a presentation fact (ADR-0001).** The frontend computes how many rows fit (one floor: `content_pixels / (cell_height × line_spacing)`) and reports it; the BEAM lays out in the rows it is given and never derives row counts from pixel math or line spacing. Line spacing is a draw-time hint with zero BEAM-side layout influence. If a bug smells like "line height broke the layout," the real defect is a unit conversion on the wrong side of the process boundary or chrome double-booking. Read `docs/adr/0001-frontend-owns-row-fit.md` before touching viewport/row/geometry accounting, and do not reintroduce `effective_rows`-style derivation on the BEAM.

## Keymap Architecture

Minga follows the Neovim/which-key model: flat, explicit, debuggable. This is a deliberate choice over Emacs's deep keymap hierarchy. The guiding principle is transparency: when you press a key, you should be able to look at one scope module and know exactly what will happen. No invisible stacks of keymaps silently shadowing each other.

### Three rules

**1. The keymap is the single authority for "should this command run here."** If a key resolves to a command through the scope trie, the command runs. Period. Commands never contain internal guards that re-check whether the context is appropriate (no `no_agent_ui?` patterns). If a command shouldn't run in a context, don't bind it in that context's scope. The dispatch layer is the gate; commands trust their caller.

**2. Scopes are flat, explicit declarations.** Each scope module (`Keymap.Scope.Agent`, `Keymap.Scope.Editor`, etc.) declares its own trie. No automatic composition, no implicit inheritance, no minor-mode-style stacking. Shared bindings (SPC leader sequences, Ctrl+S) use bulk registration helpers that merge named binding groups into a scope's trie at compile time. A scope declares which groups it includes; the helper merges them. Scope-specific bindings override group bindings on conflict.

**3. Derived scope, not managed scope.** The active scope should follow from what's on screen (window content type, focused panel), not from a field that activation code manually sets and command code manually checks. When the scope is derived, you can't forget to set it and you can't forget to check it. (This is the target architecture. Today `workspace.keymap_scope` is still a manually managed field. Move toward derived scope when touching this code.)

### Why flat over composed

Emacs's keymap hierarchy is powerful but opaque. With 15 minor mode keymaps stacked, "why doesn't my keybinding work?" requires mentally simulating the entire stack. Neovim's ecosystem moved away from this toward explicit which-key registration because debuggability matters more than automatic composition. Minga makes the same bet: a slightly less flexible system that's transparent beats a powerful system that's invisible.

The tradeoff: scopes can't automatically inherit bindings from a parent scope. If the agent scope needs the same SPC leader keys as the editor scope, those bindings come in through a shared group, not through implicit fallback. The bulk registration helper makes this low-cost. The payoff: you can read one scope module and know exactly what keys do in that context. No surprises from implicit composition.

### What this means in practice

- **Adding a new keybinding:** Add it to the scope trie where it should be active. If it should work in multiple scopes, add it to a shared binding group.
- **Adding a new command:** Register it in the command provider. Bind it in the appropriate scope trie. Don't add context guards inside the command function.
- **Adding a new scope:** Create a new `Minga.Keymap.Scope.*` module implementing the `Minga.Keymap.Scope` behaviour. Declare its tries. Include shared groups for common bindings. Register it in `@builtin_scopes` in `lib/minga/keymap/scope.ex`.
- **Debugging "key does nothing":** Look at the active scope module's trie for that vim state. If the key isn't there, it's not bound. No need to trace through handler stacks or check command guards.

### Key grammar

Every built-in binding follows six rules (design principle 11):

1. **Mnemonic leader sequences first:** `SPC` + which-key group letter + action letter. Match Doom where Doom has a binding, and record each match or deliberate divergence in `test/fixtures/keymap/doom_conventions.tsv`.
2. **Vim grammar inside buffers.** Printable keys in a Vim normal state keep their Vim meaning.
3. **Single mnemonic letters only in special buffers** (conversation navigation, file tree, git status), never where letters type text.
4. **Modifiers only where letters must type text, and only established conventions:** ⌃J/⌃K list movement, ⌃V/⌃T/⌃Q in pickers, ⌥↩ in the composer, ⌃\ ⌃N to leave the terminal, ⌃. for the act menu. Never bind ⌃A ⌃E ⌃H ⌃W ⌃U ⌃K in a prompt, insert state, or the composer, except for list movement.
5. **macOS platform keys** (⌘S ⌘Z ⌘W ⌘Q ⌘. ⌘1 to ⌘4 ⌘[ ⌘], and ⌘↩ in the composer only) only as aliases of a binding without modifiers.
6. **Never** three-modifier chords, two of ⌃ ⌥ ⌘ together (⌃⌘, ⌥⌘, ⌃⌥), or function keys.

Also: one key has one meaning per scope, vim state and overlay (a focused Diff Review is its own context, see `docs/design/keys.md`), a command sits on two leader keys only when one is a declared alias, and every leader binding lives under a declared which-key group.

`test/minga/keymap/grammar_test.exs` enforces these rules with named rule ids through the pure classifier in `test/support/key_grammar.ex`, which also holds the rule 4 and 5 allow-lists and the leader aliases. Violations that existed when the guard landed are listed in `test/fixtures/keymap/grammar_baseline.tsv`. **Never add baseline rows;** fix the binding instead. When you fix a listed violation, remove its row: the test fails on stale rows.

## Mouse Support (first-class citizen)

Mouse support is not optional or secondary to keyboard input. Minga ships multiple frontends (macOS GUI via Swift/Metal, TUI via Go/Bubble Tea, Linux GUI via GTK4 planned), and all must handle mouse interactions properly. The bar is **Doom Emacs**: if Doom supports a mouse interaction, Minga should too.

### Architecture

Mouse events flow through the same protocol as keyboard events. Frontends encode wheel, divider, and other non-text mouse events as `mouse_event` messages (opcode `0x04`) with row, col, button, modifiers, event type, and click count. The BEAM decodes them in `MingaEditor.Frontend.Protocol` and dispatches them through `MingaEditor.Input.Router.dispatch_mouse/7`, which preserves active drag/resize ownership in `MingaEditor.Mouse.handle/7` or routes ordinary events through `MingaEditor.FocusTree` node bubbling. Editor body clicks and drags use presentation-aware `editor_text_event` messages and `MingaEditor.Mouse.handle_text_event/3`.

Key rules for mouse work:

1. **Mouse events must flow through `MingaEditor.Input.Router.dispatch_mouse/7` and the `MingaEditor.FocusTree` hit path for initial clicks, wheels, and ordinary routed events.** Active editor drag/release and resize drag/release keep their direct `MingaEditor.Mouse.handle/7` ownership so an in-progress drag is not retargeted. The file tree, picker, completion menu, and agent panel all need to intercept clicks in their regions. Add `handle_mouse_at_node/8` or legacy `handle_mouse/7` callbacks to `Input.Handler` implementations when building mouse-interactive UI components.

2. **Always pass modifiers through.** The `Editor.handle_info` clause for mouse events must pass modifiers to the mouse handler. Modifier+click combinations (Shift+click, Cmd+click, Ctrl+click) are meaningful interactions, not noise to discard.

3. **Use `MingaEditor.FocusTree` node context for routed surface hits and `Layout.get(state)` rects for surface-local geometry.** Every UI region has a computed rect from `MingaEditor.Layout`. Node-aware mouse handlers receive the hit node from `Input.Router`; once inside a surface, handlers may interpret local regions such as gutters, prompt bands, or modeline segments from the current layout. Never hardcode pixel/cell offsets.

4. **GUI and TUI may diverge on capture, but the BEAM handler is shared.** The Swift GUI captures `NSEvent.clickCount` natively. The Go TUI sends a click count of one, and the BEAM detects repeated clicks using timing and semantic target identity. The BEAM handler applies the same editing operations for both frontends.

5. **When adding new clickable UI elements** (panels, popups, modeline segments), always add mouse interaction alongside keyboard interaction. Don't ship a keyboard-only UI and plan to "add mouse later." Mouse is not a follow-up.

### Reference: what Doom Emacs supports

Use this as the minimum bar. If Doom does it, we should do it:

- Left click to position cursor
- Click + drag for visual selection
- Double-click to select word
- Triple-click to select line
- Scroll wheel (vertical)
- Middle-click paste
- File tree clicking (treemacs)
- Modeline segment clicking (doom-modeline)
- Shift+click to extend selection
- GUI: hover tooltips for diagnostics and LSP hover
- GUI: Cmd+click go-to-definition
- GUI: right-click context menu
- GUI: smooth trackpad scrolling

## Keeping Documentation Updated

When implementing features, completing planned work, or changing architecture:

- **`docs/ARCHITECTURE.md`** — Update when adding new process types, protocol opcodes, or changing supervision structure.

### Site and design docs stay in sync

The marketing site (`site/*.html`, served at mingacode.dev) teaches keys, state words, voice and the chrome model, so it drifts the moment those change elsewhere. A PR that changes keys, state words, voice or the chrome model updates `site/` in the same PR. Copy about a feature that has not shipped goes inside an element with `data-status="planned"` (optionally `data-since="v0.1.0"`); everything outside it is a claim about today's build. `python3 design/tools/site_check.py` enforces this in the site workflow: keys outside planned blocks must be in the shipped keymap, keys inside them must be in `docs/design/keys.md`, and feature phrases listed in `design/tools/site_claims.toml` need their code to exist. When a feature ships, move its copy out of the planned block in the same PR. The same pull request that ships, moves or removes a key updates the key reference (`docs/AGENTIC-KEYMAP.md`), which lists only keys that work today; `docs/design/keys.md` is the plan for where keys are going.

Every planned block shows the reader a label. `data-status` stays `"planned"`; the visible wording lives in `site/styles.css` only.

- **Pill.** A planned block draws an "In development" pill, or "In development · v0.1.0" when it carries `data-since`. A page that mixes shipped and unbuilt content uses a pill on each unbuilt item.
- **Banner.** A page that is wholly about an unreleased version (`learn/editing`, `learn/agents`) shows one `.status-banner` as the first child of `<main>` instead of a pill on every item. Its `<main>` carries `data-status="planned"` and `data-pill="off"`.
- **No silent blocks.** `data-pill="off"` hides the pill, so use it only on a block that sits under a banner or that holds its own pill, such as the Learn hub cards.

The check also reads two places a reader sees that are not page text:

- **Page metadata.** The `description`, `og:description` and `twitter:description` meta tags and every JSON-LD `description` follow the key and claim rules. They are claims about today's build unless `<head>` carries `data-status="planned"`. Mark the head only on a page that is wholly about an unreleased version.
- **Lab copy in TypeScript.** Lab captions, legends and step text live in the page HTML, where the check reads them. The check counts every leader sequence (`SPC` plus a key) and every phrase from `site_claims.toml` across `site/ts/src/**/*.ts`, comments included, and fails when a count is above the one in `design/tools/site_ts_copy_baseline.tsv`. A row is kind, value and one total count, so moving or renaming a lab file needs no baseline edit. **Never add baseline rows or raise a count;** move the copy into the page instead. When you move copy out of TypeScript, run `python3 design/tools/site_check.py --prune-ts-baseline`: the check fails on stale rows. This check runs only on a full run, with no page arguments.

### Documentation voice and style

All files in `docs/` follow the project's writing style (load the `writing` skill for the full guide). Before writing or rewriting a doc, read at least two existing docs (e.g., `CONFIGURATION.md`, `EXTENSION_API.md`, `BUFFER-AWARE-AGENTS.md`) to absorb the voice. Key rules:

- **Why before how.** Lead each section with the problem it solves, not the API signature. The reader should understand why they'd want this before they see the code.
- **Teach, don't list.** Write like an upperclassman showing a freshman around, not a generated API dump. Use progressive disclosure: simple case first, then layers of complexity.
- **Concrete examples that tell a story.** Every API section needs a copy-pasteable example that solves a real problem (org-mode TODO cycling, not `do_thing(x)`). Show the extension author's actual workflow, not abstract signatures.
- **Cross-reference related docs.** The docs form a connected web. For example, `CONFIGURATION.md` covers user-facing config, `EXTENSION_API.md` covers extension authoring and lifecycle boundaries, and `ARCHITECTURE.md` covers runtime ownership. Don't repeat what's covered elsewhere; link to it.
- **Short paragraphs, plain language, no em-dashes.** Same rules as everywhere else in the project.

If a doc reads like a dry API reference with no narrative, it needs a rewrite. The bar is: would someone switching from Emacs or Neovim feel welcomed and oriented by this page?

## Adding New Features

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
- **A change that moves a storyboard render:** accept it with `design/tools/storyboard/renders.py promote` ([Renders and baselines](docs/design/storyboard.md#renders-and-baselines)), then run the visual review before marking the PR ready: `docs/recipes/visual-review.md`
