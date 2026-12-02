# Code Organization: Modules and Shells

The dependency and ownership rules in the [root guide](../../AGENTS.md) apply to every change. Use this guide for exact boundaries, examples, module entry points, and the Shell architecture.

Minga's code is organized by **dependency direction** and **state ownership**, not by domain-driven design bounded contexts. The goal is a stable core that doesn't change when we experiment with different UX patterns (traditional editor, future shells). These rules are designed to be mechanically verifiable: you can check them by looking at imports and struct updates without understanding architectural philosophy.

## Rule 1: Dependencies flow one way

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

## Rule 2: State ownership (one writer per struct)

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

## Rule 3: Put shared decisions on their owner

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

## Rule 4: Module grouping (directories, not facades)

Directories under `lib/minga/` group related modules. Some have a top-level entry-point module (e.g., `Minga.Buffer` delegates to `Buffer.Process`), others don't (e.g., `core/` is just a collection of pure data structures). Both patterns are fine. The entry-point module is a convenience for callers, not an access-control gate.

The practical rule: **prefer the entry-point module when one exists**, because it gives you a stable API if the internals are reorganized. But reaching into `Buffer.Document` directly from `Editing.Motion` is fine when you need the data structure, not the GenServer. The Layer rules (Rule 1) are what actually prevent bad coupling, not module access.

Minga uses three namespaces: `Minga.*` for foundations and services, `MingaAgent.*` for agent services and pure Agent contracts, and `MingaEditor.*` for orchestration and presentation. Namespace alone does not identify purity. Credo keeps global foundations and Agent-internal levels distinct; `.reach.exs` mirrors global foundations and explicitly names additional pure Agent values. `test/minga/credo/reach_policy_test.exs` guards that runtime effects policy.

MingaAgent also has internal Agent Level 0/1/2 boundaries: pure contracts and values, runtime services and safety owners, then bundled integrations and presentation. See `docs/ARCHITECTURE.md#mingaagent-internal-levels` for the classification enforced by `DependencyDirectionCheck` (EX9001).

The tables group modules by directory. Use Rule 1 for their dependency boundaries.

### `lib/minga/` (Minga.*)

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

### `lib/minga_agent/` (MingaAgent.*)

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

### `lib/minga_editor/` (MingaEditor.*)

| Directory | Entry point | What lives here |
|-----------|------------|------------------|
| (root) | `MingaEditor` | Editor GenServer, commands, rendering, layout, viewport, windows |
| `shell/` | `MingaEditor.Shell` | Shell behaviour + implementation (Traditional) |
| `input/` | `MingaEditor.Input` | Input handler behaviour, shell overlay/surface handler producers, and all handler modules |
| `frontend/` | `MingaEditor.Frontend` | Frontend communication, protocol encoding, capabilities |
| `ui/` | `MingaEditor.UI` | Themes, faces, highlighting, picker, prompts, which-key |
| `session/` | `MingaEditor.Session.State` | Shared editing state across shells |
| `agent/` | `MingaEditor.Agent.Events` | Agent UI state, view renderers, slash commands |

## Shell architecture

The `MingaEditor.Shell` behaviour is the plug-in point for different UX models. Each shell owns its own layout, chrome, input routing, and rendering. The workspace (core editing state) is shared; the shell decides how to present it.

- `MingaEditor.Shell.Traditional`: tab-based editor with file tree, modeline, picker, agent panel

Shells should be as independent as possible. The ideal: a new shell can be built by implementing the Shell behaviour and using only Layer 0 + Layer 1 modules, without importing anything from another shell's implementation.
