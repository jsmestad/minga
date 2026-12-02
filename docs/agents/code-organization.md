# Code Organization: Modules and Shells

Directory tables, namespaces, and the shell plug-in point. The layer and ownership rules that every change must follow (Rules 1 to 3) stay in `AGENTS.md`.

## Rule 4: Module grouping (directories, not facades)

Directories under `lib/minga/` group related modules. Some have a top-level entry-point module (e.g., `Minga.Buffer` delegates to `Buffer.Process`), others don't (e.g., `core/` is just a collection of pure data structures). Both patterns are fine. The entry-point module is a convenience for callers, not an access-control gate.

The practical rule: **prefer the entry-point module when one exists**, because it gives you a stable API if the internals are reorganized. But reaching into `Buffer.Document` directly from `Editing.Motion` is fine when you need the data structure, not the GenServer. The Layer rules (Rule 1) are what actually prevent bad coupling, not module access.

Minga uses three namespaces: `Minga.*` for foundations and services, `MingaAgent.*` for agent services and pure Agent contracts, and `MingaEditor.*` for orchestration and presentation. Namespace alone does not identify purity. Credo keeps global foundations and Agent-internal levels distinct; `.reach.exs` mirrors global foundations and explicitly names additional pure Agent values. `test/minga/credo/reach_policy_test.exs` guards that runtime effects policy.

MingaAgent also has internal Agent Level 0/1/2 boundaries: pure contracts and values, runtime services and safety owners, then bundled integrations and presentation. See `docs/ARCHITECTURE.md#mingaagent-internal-levels` for the classification enforced by `DependencyDirectionCheck` (EX9001).

### Layer 0: `lib/minga/` (Minga.*)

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

### Layer 1: `lib/minga_agent/` (MingaAgent.*)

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

### Layer 2: `lib/minga_editor/` (MingaEditor.*)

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
