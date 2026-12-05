# Minga Architecture

What this design means when you use Minga: a slow language server or a busy agent does not freeze your typing, and when a language server, an agent session, an extension or the editor process crashes, Minga restarts it and your buffers stay as they were. Every frontend shows the same editor because one core decides what is on screen.

This page is for readers who want to know how a text editor built on process isolation and preemptive concurrency actually works. For the short tour, read [Architecture](https://mingacode.dev/architecture) on the site. This page is the full reference.

---

## The Big Idea

Most editors are single-threaded with shared state. Everything (buffers, rendering, input, plugins, AI agents) lives in one address space, contending for one event loop. When a background task does heavy work, your keystrokes queue up. When two things modify the same buffer, you get race conditions.

Minga splits the editor into **separate OS processes** with completely isolated memory: a BEAM process for all editor logic, and one or more frontend processes for rendering and input.

```mermaid
graph LR
    subgraph BEAM["BEAM (Elixir)"]
        ED2["Editor<br/>orchestration"]
        BUF["Buffer<br/>GenServers"]
        CMD["Commands &<br/>Keymaps"]
        MODE["Mode FSM<br/>normal/insert/visual"]
        RENDER["Renderer.Server"]
        PORT["Frontend.Manager"]

        ED2 <--> BUF
        ED2 <--> CMD
        ED2 <--> MODE
        ED2 --> RENDER
        RENDER --> PORT
        ED2 <--> PORT
    end

    subgraph SWIFT["Swift + Metal (macOS)"]
        SW_PROTO["Protocol<br/>decoder/encoder"]
        SW_CHROME["SwiftUI<br/>native chrome"]
        SW_RENDER["Metal<br/>editor surface"]
        SW_WIN["NSWindow"]

        SW_PROTO --> SW_CHROME
        SW_PROTO --> SW_RENDER
        SW_CHROME --> SW_WIN
        SW_RENDER --> SW_WIN
    end

    subgraph GTK["GTK4 (Linux, planned)"]
        GTK_PROTO["Protocol<br/>decoder/encoder"]
        GTK_CHROME["GTK4<br/>native chrome"]
        GTK_RENDER["Cairo/GL<br/>editor surface"]

        GTK_PROTO --> GTK_CHROME
        GTK_PROTO --> GTK_RENDER
    end

    subgraph GO["Go + Bubble Tea (TUI)"]
        EVLOOP["Event Loop"]
        GO_PROTO["Protocol<br/>decoder/encoder"]
        RENDER["Renderer<br/>semantic UI"]
        TTY["/dev/tty"]

        EVLOOP <--> GO_PROTO
        EVLOOP <--> RENDER
        RENDER <--> TTY
    end

    PORT -- "render commands + GUI chrome" --> SW_PROTO
    SW_PROTO -- "input events" --> PORT

    PORT -. "render commands + GUI chrome" .-> GTK_PROTO
    GTK_PROTO -. "input events" .-> PORT

    PORT -- "render commands + GUI chrome" --> GO_PROTO
    GO_PROTO -- "input events" --> PORT

    style BEAM fill:#1a1a2e,stroke:#6c3483,color:#fff
    style SWIFT fill:#1a2e1a,stroke:#1e8449,color:#fff
    style GTK fill:#2e1a1a,stroke:#844935,color:#fff
    style GO fill:#1a1a1a,stroke:#666666,color:#fff
```

All frontends communicate with the BEAM over the same binary protocol on stdin/stdout. They share no memory. The BEAM is the single source of truth for all editor state; frontends are "dumb" renderers and input sources. Every internal component (each buffer, the editor, the port manager, each future plugin) runs as its own lightweight BEAM process with its own state. They can't interfere with each other because the VM enforces the boundaries.

The "needs you" alert uses an out-of-band instruction with a kind and an opaque alert identity. The Editor decides when to alert: a task started needing you while the frontend reports that Minga is in the background. It withdraws the alert when the task stops needing you. The macOS app uses its bundle identity to post or remove the matching notification, and a click sends the identity back so the Editor opens the tasks drawer on that task. The terminal frontend rings its bell when the user asked for it. No conversation content crosses this notification boundary.

An opted-in source launch can start a [local task handoff socket](MCP.md#hand-a-task-to-a-running-source-build) in its Editor generation. The socket admits goals to that Editor and reads its in-memory receipts. The Session reports completion for the exact provider request before starting queued work; tools and approvals go through the same owners as tasks started in the editor. The socket does not publish a network endpoint or expose the editor command interface.

This isn't a workaround for a limitation. It's the whole point.

---

## Why the BEAM?

The Erlang VM (BEAM) was designed in the 1980s to run telephone switches: systems serving millions of concurrent connections that must stay responsive under load. Its design priorities map directly onto what a modern editor needs but has never had.

### Structural isolation through processes

Every buffer in Minga is its own BEAM process (a GenServer). Processes don't share memory. A buffer's state is only ever accessed by that buffer's process. Period.

```
Buffer.Supervisor (DynamicSupervisor, one_for_one)
├── Buffer "main.ex"     ← owns its own state
├── Buffer "router.ex"   ← completely independent memory
└── Buffer "schema.ex"   ← completely independent memory
```

This eliminates an entire class of bugs: data races, torn reads, iterator invalidation. When an AI agent edits line 200 of a file while you're typing on line 50, there's no race condition. Both edits arrive as messages to the buffer's GenServer, which processes them sequentially and atomically. The buffer's mailbox serializes all access naturally.

In a traditional editor, two things modifying the same buffer is a concurrency hazard. In Minga, it's just two messages in a queue.

Independent buffers can still compete for a filename. Both runtimes start a unique `Minga.Buffer.PathAdmission` registry that serializes admission of local file identities, including symlink spellings of a missing destination. The buffer holds its reservation until it finishes opening or adopting a path, or until the operation fails. Save As cannot replace another local buffer's live file identity. The reservation does not lock the filesystem against changes from outside the editor.

### True preemptive concurrency

This is the strongest technical differentiator. The BEAM runs a preemptive scheduler with reduction counting that guarantees every process gets fair CPU time. Your keystroke handling is a process. LSP communication is a process. An AI agent is a process. The scheduler ensures none of them can starve the others. But the Editor is a single mailbox: a synchronous call or long-running callback inside it delays every later key and frame until it returns. The Watchdog's stall sampler (`MingaEditor.Watchdog`) reports these waits at runtime.

This is qualitatively different from async/await or event loops. In Neovim, VS Code's extension host, or Emacs, "async" means cooperative multitasking: one thing runs at a time, and if it takes too long, everything else waits. The BEAM's scheduler preempts processes after a fixed number of reductions (roughly, function calls) regardless of whether they yield voluntarily.

The practical result: your typing is always responsive. Not because of careful async engineering, but because the VM enforces it at the scheduler level.

### Message passing over shared state

The Editor process never directly touches buffer memory. It sends messages:

```elixir
# Editor asks the buffer for its content
{content, cursor} = Buffer.Process.content_and_cursor(buffer_pid)

# Buffer process handles this in isolation
def handle_call(:content_and_cursor, _from, state) do
  {:reply, {Document.content(state.document), Document.cursor(state.document)}, state}
end
```

No locks. No mutexes. No "file changed on disk" dialogs. Just processes with private state communicating through well-defined messages.

### One Editor mailbox, focused value owners

`MingaEditor` is one GenServer and remains the single authority that serializes interactive editor state. Decomposing its state does not create a process per feature. Input ordering, shell changes, workspace transitions, renderer receipts, and lifecycle messages still pass through one mailbox, while immutable sub-structs give each behavior a narrow transition API.

The root `MingaEditor.State` contains 17 cohesive values:

| Root value | Owner | Responsibility |
|---|---|---|
| `workspace` | `MingaEditor.Session.State` | Active tab editing context: buffers, windows, mode state, search, file tree, mouse, hover, and agent UI. |
| `shell_runtime` | `MingaEditor.Shell.Runtime` | Active shell identity, implementation state, and exact-identity stash. |
| `frontend` | `MingaEditor.State.Frontend` | Transport, backend, capabilities, terminal viewport, pressure, input correlation, and what the frontend said about itself: whether it is in the foreground, and its terminal report. |
| `render` | `MingaEditor.State.Render` | Renderer connection, render correlation, messages, layout, focus, and cursor observations. |
| `parser` | `MingaEditor.State.Parser` | Parser pool name, per-program status, the shown buffers last sent, the presentation copy of each buffer's syntax, and face registries. It holds no parse correlation. |
| `agent_connection` | `MingaEditor.State.AgentConnection` | Agent provider configuration and ingest connection. |
| `interaction` | `MingaEditor.State.Interaction` | Editing model, keymap and option servers, and keystroke history. |
| `extension_surfaces` | `MingaEditor.State.ExtensionSurfaces` | Event, sidebar, and semantic-agent registries. |
| `buffer_lifecycle` | `MingaEditor.State.BufferLifecycle` | Buffer monitors and add context. |
| `git` | `MingaEditor.State.Git` | Remote and commit-generation correlation plus diff views. |
| `session` | `MingaEditor.State.Session` | Persistence, save timer, startup, pending quit, and test-command lifecycle. |
| `effect_scheduler` | `MingaEditor.EffectScheduler` | Process handle for bounded asynchronous resource work. |
| `feedback` | `MingaEditor.State.Feedback` | Notifications and operation feedback. |
| `lsp` | `MingaEditor.State.LSP` | LSP status, presentation, debounce, and operation correlation. |
| `remote` | `MingaEditor.State.Remote` | Remote sessions, status, and buffers. |
| `appearance` | `MingaEditor.State.Appearance` | Theme, font override, and cached native settings. |
| `pins` | `MingaEditor.State.Pins` | The current project's pinned files, in slot order. |

A leaf transition goes directly to its owner. The calling workflow may install the owner-produced result into the matching top-level root field, but it may not compute the transition itself or pass through a root wrapper. `MingaEditor.State` keeps only pure atomic transitions that span at least two root owners, such as theme plus parser synchronization, renderer receipt acceptance and projection, frontend observation reset, buffer lifecycle changes, tab snapshot and restore, and extension feature cleanup. Root query facades and broad tab or workspace function mappers do not exist; callers query the workspace, shell runtime, Git value, tab context, or tab bar that owns the data and use named identity-preserving transitions. `Minga.Credo.EditorStateOwnershipCheck` verifies these ownership and purity boundaries with an empty exception allowlist.

External work stays in the focused workflow that requested it. `MingaEditor.TabWorkflow` owns shell resolution, remote replay, session and transcript synchronization, timers, and modal presentation around the pure root tab transition. `MingaEditor.Handlers.BufferRegistry` creates buffer monitors and performs parser and logging cleanup around pure registration and removal transitions. `MingaEditor.FeatureStateWorkflow` resolves shell registrations before atomic cleanup, `MingaEditor.BufferFileIdentity` derives project-aware file references before identity-preserving tab and workspace rebinding, and `MingaEditor.Renderer.ReceiptProjection` purely projects an accepted receipt through its three value owners. Slow resource work uses typed `MingaEditor.Effect.Request` and `MingaEditor.Effect.Outcome` values through `MingaEditor.EffectScheduler`; the scheduler owns admission and worker lifecycle, while each originating workflow owns domain staleness, state application, feedback, and rendering. There is no universal effect dispatcher. See [ADR-0002](adr/0002-editor-state-transitions-have-explicit-owners.md) for the full ownership ledger and contributor rules.

Historical note (recorded 2026-10-29): #1403 established typed workspace snapshots instead of intermediate `Map.from_struct` conversions. Snapshot callers use `MingaEditor.Session.State.to_tab_context/1`; EX9006 prevents the raw-map pattern from returning.

### Per-process garbage collection

Each BEAM process has its own heap and its own garbage collector. When a buffer process GCs, it doesn't pause the editor or the renderer. A large file's buffer can collect its garbage without affecting the responsiveness of a small file you're actively editing.

Traditional editors in GC'd languages (VS Code/Electron, editors in Java or Go) have global GC pauses that cause visible input latency spikes. The BEAM's per-process GC eliminates this entirely.

### Supervision: graceful degradation

BEAM processes are organized into supervision trees that encode dependency relationships. When a component fails, its supervisor can restart it without affecting unrelated components.

### High-level overview

The top-level supervisor splits the system into four tiers. After the standard error holder described below, it starts `Minga.Extension.ContributionCleanup`, the serialized writer of source-cleanup callbacks that the shell registry and Foundation registries register while they start, and then `MingaEditor.Shell.Registry` as the serialized publisher that all shell selection paths depend on. Each tier is isolated so that a crash in one doesn't cascade into the others. `rest_for_one` means tiers restart in order: if the shell registry or Foundation restarts, everything below it restarts too. A Runtime crash does not touch Services, Buffers, Foundation, or the shell registry.

The very first child is `Minga.LoggerHandler.Supervisor`, a small `one_for_one` supervisor with one child, `Minga.LoggerHandler.StderrRedirect`. A terminal frontend moves `:standard_error` to the log file so nothing paints over the screen, and the process that opens the log file owns that device. The holder opens it, so an Editor crash leaves the redirect alone. It sits under its own supervisor because a child of a `rest_for_one` tree that restarts takes every later child with it.

```mermaid
graph TD
    SUP["Minga.Supervisor<br/><i>rest_for_one</i>"]

    SUP --> LOGSUP["LoggerHandler.Supervisor<br/><i>owns the standard error redirect</i>"]
    SUP --> CLEANUP["ContributionCleanup<br/><i>serialized cleanup-callback writes</i>"]
    SUP --> SHELLS["Shell.Registry<br/><i>serialized shell publication</i>"]
    SUP --> FOUND["Foundation.Supervisor<br/><i>config, keymaps, events, registries</i>"]
    SUP --> BUFSUP["Buffer.Supervisor<br/><i>one process per open file + git tracking</i>"]
    SUP --> SVC["Services.Supervisor<br/><i>LSP, extensions, diagnostics, agents</i>"]
    SUP --> RT["Runtime.Supervisor<br/><i>renderer, parser, editor orchestration</i>"]

    RT -. "stdin/stdout" .-> FE["Frontend Process<br/><i>Swift/Metal, GTK4, or Go/Bubble Tea</i>"]
    RT -. "stdin/stdout" .-> PARSER["Parser Process<br/><i>Zig + tree-sitter</i>"]

    style SUP fill:#6c3483,stroke:#4a235a,color:#fff
    style CLEANUP fill:#6c3483,stroke:#4a235a,color:#fff
    style SHELLS fill:#6c3483,stroke:#4a235a,color:#fff
    style FOUND fill:#6c3483,stroke:#4a235a,color:#fff
    style BUFSUP fill:#1a5276,stroke:#154360,color:#fff
    style SVC fill:#6c3483,stroke:#4a235a,color:#fff
    style RT fill:#b7950b,stroke:#9a7d0a,color:#fff
    style FE fill:#1e8449,stroke:#196f3d,color:#fff
    style PARSER fill:#1e8449,stroke:#196f3d,color:#fff
```

### Foundation tier

Stateless registries and configuration that everything else depends on. These rarely fail. `Config.ModelineSegments` owns the ETS table for user and extension-provided modeline segment renderers, so config reloads can replace those renderers without coupling extensions to the editor renderer. `Keymap.Scope.Registry` is the sole writer of keymap scope registrations; extensions and config reloads register scopes through it, while key resolution reads its published `:persistent_term` snapshot without a call.

```mermaid
graph TD
    FOUND["Foundation.Supervisor<br/><i>rest_for_one</i>"]
    FOUND --> LANG["Language.Registry"]
    FOUND --> EVENTS["Events"]
    FOUND --> OPTS["Config.Options"]
    FOUND --> SCOPES["Keymap.Scope.Registry"]
    FOUND --> KEYMAP["Keymap.Active"]
    FOUND --> HOOKS["Config.Hooks"]
    FOUND --> ADVICE["Config.Advice"]
    FOUND --> MODELINE["Config.ModelineSegments"]
    FOUND --> FT["Filetype.Registry"]

    style FOUND fill:#6c3483,stroke:#4a235a,color:#fff
```

### Buffer tier

One process per open file, plus per-buffer git tracking. `one_for_one` means each buffer is independent: one buffer crashing doesn't affect any other.

Quit must not wait on buffers that write swaps into another directory. Both the editor and headless runtimes start `Minga.Buffer.SwapRegistry` before `Minga.Buffer.Supervisor`. Each file buffer registers its own directory and current path by process. The quit command selects writers for its directory before calling them. A failed or expired release leaves the writer registered and its swap recoverable.

```mermaid
graph TD
    BUFSUP["Buffer.Supervisor<br/><i>DynamicSupervisor, one_for_one</i>"]
    BUFSUP --> B1["Buffer: main.ex"]
    BUFSUP --> B2["Buffer: router.ex"]
    BUFSUP --> B3["Buffer: schema.ex"]
    BUFSUP --> GB1["Git.Buffer: main.ex"]
    BUFSUP --> GB2["Git.Buffer: router.ex"]

    style BUFSUP fill:#1a5276,stroke:#154360,color:#fff
    style B1 fill:#2471a3,stroke:#1a5276,color:#fff
    style B2 fill:#2471a3,stroke:#1a5276,color:#fff
    style B3 fill:#2471a3,stroke:#1a5276,color:#fff
    style GB1 fill:#2471a3,stroke:#1a5276,color:#fff
    style GB2 fill:#2471a3,stroke:#1a5276,color:#fff
```

Minga's file tools use the same buffer owner as the editor. The owner checks the [live file revision](BUFFER-AWARE-AGENTS.md#how-a-write-stays-safe), waits for the user to save if needed, and records the attribution of a successful write.

### Services tier

Higher-level features that depend on Foundation and Buffers but are independent of the renderer. A git tracking crash restarts only Git.Tracker. An LSP server crash restarts only that client.

```mermaid
graph TD
    SVC["Services.Supervisor<br/><i>rest_for_one</i>"]
    SVC --> INDEP["Services.Independent<br/><i>one_for_one</i>"]
    INDEP --> GIT["Git.Tracker"]
    INDEP --> TASKSUP["Eval.TaskSupervisor"]
    INDEP --> CLIP["Clipboard<br/><i>ordered local system clipboard I/O</i>"]
    INDEP --> CMDREG["Command.Registry"]
    INDEP --> DIAG["Diagnostics"]
    INDEP --> RIXSUP["Session.ReviewIndex.Supervisor<br/><i>DynamicSupervisor</i>"]
    RIXSUP --> RIX["Session.ReviewIndex<br/><i>one per project: files with unreviewed Minga changes</i>"]
    SVC --> EXTREG["Extension.Registry<br/><i>declaration/status projection</i>"]
    SVC --> ARTGEN["Extension.ArtifactGenerationState<br/><i>persistent provenance</i>"]
    SVC --> ARTADM["Extension.ArtifactAdmission<br/><i>generation serializer</i>"]
    SVC --> LEASE["Extension.CodeLease<br/><i>callback work drain</i>"]
    SVC --> CALLBACKS["Extension.CallbackRegistry<br/><i>declarative callbacks</i>"]
    SVC --> INSTREG["Extension.InstanceRegistry<br/><i>stable process names</i>"]
    SVC --> ROOTSUP["Extension.RootSupervisor<br/><i>DynamicSupervisor</i>"]
    ROOTSUP --> ROOT1["Extension.Root: minga_git_extended (when enabled)<br/><i>rest_for_one</i>"]
    ROOT1 --> RTSUP1["RuntimeSupervisor<br/><i>temporary runtime children</i>"]
    ROOT1 --> INST1["Instance<br/><i>lifecycle authority</i>"]
    RTSUP1 --> EXT1["Extension runtime child"]
    ROOTSUP --> ROOT2["Extension.Root: user_extension<br/><i>rest_for_one</i>"]
    ROOT2 --> RTSUP2["RuntimeSupervisor"]
    ROOT2 --> INST2["Instance"]
    SVC --> AGENTREG["Agent contribution registries"]
    SVC --> ROUTEREG["InferenceRouteRegistry<br/><i>contributed model routes</i>"]
    SVC --> LOADER["Config.Loader"]
    SVC --> LSPSUP["LSP.Supervisor<br/><i>DynamicSupervisor</i>"]
    LSPSUP --> LSP1["LSP Client: elixir-ls"]
    LSPSUP --> LSP2["LSP Client: lua-ls"]
    SVC --> SYNC["LSP.SyncServer"]
    SVC --> PROJ["Project"]
    PROJ -. "one per active inventory" .-> DISC["Project.FileFind.Worker<br/><i>monitored, cancellable</i>"]

    style SVC fill:#6c3483,stroke:#4a235a,color:#fff
    style INDEP fill:#6c3483,stroke:#4a235a,color:#fff
    style ROOTSUP fill:#1a5276,stroke:#154360,color:#fff
    style ROOT1 fill:#6c3483,stroke:#4a235a,color:#fff
    style ROOT2 fill:#6c3483,stroke:#4a235a,color:#fff
    style INST1 fill:#884ea0,stroke:#6c3483,color:#fff
    style INST2 fill:#884ea0,stroke:#6c3483,color:#fff
    style RTSUP1 fill:#1a5276,stroke:#154360,color:#fff
    style RTSUP2 fill:#1a5276,stroke:#154360,color:#fff
    style EXT1 fill:#2471a3,stroke:#1a5276,color:#fff
    style LSPSUP fill:#1a5276,stroke:#154360,color:#fff
    style TASKSUP fill:#1a5276,stroke:#154360,color:#fff
    style RIXSUP fill:#1a5276,stroke:#154360,color:#fff
    style DISC fill:#1a5276,stroke:#154360,color:#fff
    style LSP1 fill:#2471a3,stroke:#1a5276,color:#fff
    style LSP2 fill:#2471a3,stroke:#1a5276,color:#fff
```

Each extension declaration gets one ordered root beneath `Minga.Extension.RootSupervisor`. The root starts its local `RuntimeSupervisor` before its permanent `Instance`, using `rest_for_one` so replacing the runtime supervisor also replaces the Instance only after an empty local runtime supervisor exists. An Instance crash leaves its own runtime supervisor in place, allowing the replacement Instance to adopt only that extension's local runtime. Runtime children never serve as lifecycle identities.

`Minga.Project` only starts recursive file inventory for an explicit directory workspace root. Root paths are canonicalized before authorization so symlink aliases cannot bypass broad-root protection. Each inventory runs in a monitored `Minga.Project.FileFind.Worker` that owns the external `git`, `fd`, or `find` process, bounds command output, and enforces a timeout for synchronous callers. Switching or closing the workspace, timing out, or stopping the Project service waits for the worker to terminate the external process tree.

### Runtime tier

The runtime tier handles rendering and user interaction. `rest_for_one` keeps the render path ordered: if Frontend.Manager fails, Renderer.Server and the Editor generation restart because both depend on the frontend port. If Renderer.Server fails, the Editor generation restarts because Editor holds the renderer pid. The generation is a `one_for_all` boundary around Editor, its effect scheduler, and supervised effect workers. An Editor crash therefore stops every old formatting or git mutation worker before replacement authority starts. Buffers remain outside this boundary, so undo history, cursor positions, and unsaved changes are preserved.

Credential input uses a private `ConnectionInput` task under the Editor generation's `EffectTaskSupervisor`. The Editor sends sealed input directly to this task, not through the effect scheduler or the renderer. The task can write only after the scheduled effect joins it and Session confirms that the original Editor registered it as the writer. The authorized task loads the model catalog before submitting the key, so first-time catalog parsing does not hold Session or block rendering. Canceling the join stops the task; detaching the original Session driver or canceling setup revokes its write authority. Session orders credential writes against those changes and sends a successful save notice after the connection snapshot for the resulting conversation.

```mermaid
graph TD
    RT["Runtime.Supervisor<br/><i>one_for_one</i>"]
    RT --> WD["Editor.Watchdog"]
    RT --> FW["FileWatcher"]
    RT --> EDSUP["Editor.Supervisor<br/><i>rest_for_one</i>"]
    EDSUP --> PARSER["Parser.Pool<br/><i>one_for_all, no restarts</i>"]
    PARSER --> PWORKERS["Parser.Worker × n<br/><i>one Port each</i>"]
    EDSUP --> PM["Frontend.Manager"]
    EDSUP --> RENDER["Renderer.Server"]
    EDSUP --> GEN["Editor.GenerationSupervisor<br/><i>one_for_all</i>"]
    GEN --> TASKS["EffectTaskSupervisor"]
    GEN --> EFFECTS["EffectScheduler"]
    GEN --> ED["Editor"]

    ED -. "typed effect requests" .-> EFFECTS
    EFFECTS -. "monitored async_nolink workers" .-> TASKS
    ED -. "bounded RenderIntent" .-> RENDER
    RENDER -. "focused RenderReceipt" .-> ED
    RENDER -. "render commands" .-> PM
    PM -. "stdin/stdout<br/>Port protocol" .-> FE["Frontend<br/><i>Swift/Metal, GTK4, or Go/Bubble Tea</i>"]
    PWORKERS -. "stdin/stdout<br/>Port protocol" .-> ZIG_P["minga-parser × n<br/><i>Zig + tree-sitter</i>"]

    style RT fill:#b7950b,stroke:#9a7d0a,color:#fff
    style EDSUP fill:#6c3483,stroke:#4a235a,color:#fff
    style PM fill:#b7950b,stroke:#9a7d0a,color:#fff
    style RENDER fill:#b7950b,stroke:#9a7d0a,color:#fff
    style GEN fill:#6c3483,stroke:#4a235a,color:#fff
    style TASKS fill:#1a5276,stroke:#154360,color:#fff
    style EFFECTS fill:#1a5276,stroke:#154360,color:#fff
    style ED fill:#b7950b,stroke:#9a7d0a,color:#fff
    style WD fill:#b7950b,stroke:#9a7d0a,color:#fff
    style FW fill:#b7950b,stroke:#9a7d0a,color:#fff
    style FE fill:#1e8449,stroke:#196f3d,color:#fff
    style ZIG_P fill:#1e8449,stroke:#196f3d,color:#fff
```

The parser runs as a pool of programs (`Minga.Parser.Pool`), so several files parse at once and a grammar that kills its program costs only the files on that program. The pool starts `clamp(div(System.schedulers_online(), 2), 1, 4)` workers, 4 on an 8-core Mac, or `config :minga, parser_pool_size`; tests run 1. Each `Minga.Parser.Worker` owns one `minga-parser` Port and handles its program's death or stall itself, by restarting the Port. The pool is `one_for_all` with no restarts: an Elixir crash in a worker loses every worker's registrations, so the pool stops and `rest_for_one` restarts the frontend, renderer and Editor after it, and the Editor registers and subscribes again. One idle program uses about 3 MB, each language it parses adds about 6 MB, and a tree is held only by the program that parsed it.

### Why this structure matters

The nested supervisors constrain blast radius. Losing your LSP connection doesn't affect editing. A plugin error doesn't corrupt your buffers. A filesystem watcher flake restarts only FileWatcher, not the renderer. The `rest_for_one` chains within Foundation and Services preserve real dependency ordering, including Events before Config subscribers and extension admission, callback, registry, and root authorities before Config.Loader, while preventing unrelated siblings from cascading into each other.

The system degrades in pieces rather than failing all at once. The BEAM was designed for telecom systems that run for years without downtime. The same supervision engineering applies here.

`Minga.LSP.Client` owns the protocol shutdown: it sends `shutdown`, waits for the reply, sends `exit`, and waits for the server, within one deadline. A native process guard owns cleanup when the Port closes, including when Minga is killed before its supervision tree can run. It leaves the LSP streams connected directly to the server. On Linux it adopts and reaps descendants that left the server's process group. On macOS it tracks descendants as they start, so it can still signal an observed child after its parent has exited. This includes the separate sessions that Expert starts.

---

## Why Native Frontends?

The BEAM is excellent at concurrency and isolation. It is terrible at putting pixels on screen. It has no concept of terminal modes, GPU rendering, or native window systems. Minga solves this by running frontends as separate OS processes that communicate with the BEAM over a binary protocol.

### Platform-native rendering and Semantic UI

Minga's frontends use the best native toolkit for their rendering surface, but they consume one BEAM-owned Semantic UI contract for shared visible UI:

- **macOS: Swift + Metal.** SwiftUI renders chrome (breadcrumb, file tree, status bar, popups) as native views. Metal renders the editor text surface with GPU-accelerated glyph rasterization via CoreText. This gives macOS users native scrolling, system fonts, trackpad gestures, and full accessibility support.
- **Linux: GTK4 (planned).** GTK4 widgets for chrome, Cairo or OpenGL for the text surface. Native Wayland/X11 integration, IME support, system theming.
- **Terminal: Go + Bubble Tea.** The terminal frontend is a semantic Charm/Bubble Tea client that renders the same Semantic UI models as native GUI clients, and it is the only terminal frontend. The launch path is BEAM-owned: Minga starts the editor core, spawns the Go renderer as a Port, and passes `MINGA_TTY` so Go can drive the real terminal while stdin/stdout remain the packet protocol. See [Charm TUI Renderer](CHARM_TUI.md).
- **Parser: Zig + tree-sitter.** Zig remains parser infrastructure (the `minga-parser` Port); it embeds the tree-sitter C grammars directly and stays in place regardless of the terminal frontend choice.

Each frontend is a "dumb" renderer and input source: it reads Semantic UI and protocol commands, draws them using its own surface primitives, and writes input events back to stdout. All editor state and product policy live in the BEAM.

### Why keep Zig for the parser?

Zig currently owns the tree-sitter parser process. It remains a good fit for that code while the parser is still implemented there because:

- **Compiles C natively:** tree-sitter grammars (written in C) compile as part of the Zig build with zero FFI overhead
- **No hidden allocations:** important for the parser's memory-sensitive hot loop
- **Single binary output:** no dynamic linking, no runtime dependencies

### Why not a NIF?

NIFs (Native Implemented Functions) run inside the BEAM process. A failure in a NIF takes down the entire Erlang VM: every buffer, every process, everything. This directly contradicts Minga's isolation model.

A Port is an OS-level process boundary. A frontend can crash completely, and the BEAM keeps running. The supervisor detects the Port died, restarts the Frontend.Manager, Renderer.Server, and Editor, then the Editor re-renders from buffer state. Your data stays intact because it lives in completely separate processes.

A frontend also says two things about itself after `ready`, each once: whether it is in the foreground (`frontend_foreground`: the terminal's window focus, or the macOS app's active state) and, for the terminal, which features its host terminal has (`terminal_report`). `Frontend.Manager` keeps the last of each for the connection and replays them after `ready` to a subscriber that registers late, so an Editor that restarts learns them again. The Editor keeps them on `MingaEditor.State.Frontend` and broadcasts `:frontend_foreground_changed` on each change; code below the editor layer subscribes to that event instead of asking the Editor. See [`PROTOCOL.md`](PROTOCOL.md#0x13-frontend_foreground).

A frontend that drives itself can ask when the BEAM has caught up with its input. It sends `input_barrier` with an input correlation sequence; the Editor handles it after every earlier event, because port events reach the Editor in the order the frontend wrote them, and renders a frame whose `commit_frame` echoes the sequence. The macOS debug driver's `waitFrame` (`scripts/minga-drive`, #4656) waits for that frame. See [`PROTOCOL.md`](PROTOCOL.md#0x5e-input_barrier).

---

## The Port Protocol

BEAM and the frontend communicate via `{:packet, 4}`: each message is prefixed with a 4-byte big-endian length, followed by a 1-byte opcode and opcode-specific binary fields. This is a simple, fast, zero-copy-friendly wire format.

The cell-paradigm render opcodes (`draw_text`, `set_cursor`, `clear`, the region commands) were retired in protocol_version 2, and `batch_end` was replaced by the begin/commit frame transaction in protocol_version 3 (#2219). All visible content now flows through Semantic UI opcodes (the `0x70`+ family; window/buffer content rides `gui_window_content` at `0x80` and up), bracketed by a frame transaction. Only transport-level framing (frame boundaries, cursor shape, title, window background, font, protocol_error) survives in the render-transport category.

The protocol has 20+ opcodes covering rendering, input, syntax highlighting, and diagnostics:

```mermaid
graph LR
    subgraph FrontendToBEAM["Frontend → BEAM"]
        K["0x01 Key Press<br/>codepoint::32, mods::8"]
        R["0x02 Resize<br/>width::16, height::16"]
        RDY["0x03 Ready<br/>width::16, height::16, capabilities"]
        M["0x04 Mouse<br/>row, col, button, mods, type, clicks"]
        GA["0x07 GUI Action<br/>tab click, tree click, etc."]
    end

    subgraph ParserToBEAM["Parser → BEAM"]
        HN["0x31 Highlight Names<br/>buffer_id, count, [len, name]"]
        HLS["0x41 Highlight Line Spans<br/>buffer_id, version, line_count, per line [count, records]"]
        PC["0x3F Parse Complete<br/>buffer_id, version"]
    end

    subgraph BEAMToFrontend["BEAM → Frontend"]
        BF["0x10 begin_frame<br/>frame_seq, base_frame_seq"]
        CF["0x11 commit_frame<br/>frame_seq, input_seq"]
        CS["0x15 Cursor Shape<br/>block/beam/underline"]
        TI["0x16 set_title"]
        WB["0x17 set_window_bg"]
        GUI["0x70+ Semantic UI<br/>tabs, tree, status, popups; 0x80+ window content"]
    end

    style FrontendToBEAM fill:#1a2e1a,stroke:#1e8449,color:#fff
    style ParserToBEAM fill:#2e2a1a,stroke:#b9770e,color:#fff
    style BEAMToFrontend fill:#1a1a2e,stroke:#6c3483,color:#fff
```

For the full specification with byte-level field descriptions, sequencing rules, and implementation guidance, see **[docs/PROTOCOL.md](PROTOCOL.md)**. For the Semantic UI opcodes historically named GUI chrome, see **[docs/GUI_PROTOCOL.md](GUI_PROTOCOL.md)**.

The subagent peek keeps the parent transcript and its result intact while the selected child keeps working. `0xAF` carries the pane geometry, sibling identities and composer state; `0xB0` carries the child's independent resident transcript. The frontend sends the displayed window and invocation token back with `subagent_peek_action` (`0x77`). The Editor resolves those against the live split and checks current focus before admitting keyboard activation or a composition commit. `MingaAgent.SessionManager` owns the child's lifetime and any isolated checkout. Closing the peek drops only the reader, not the child conversation or its work.

Completed single-file edits attach an admitted local source receipt to the exact transcript invocation. The resident `gui_agent_transcript` stream (`0x86`) carries the verified filename and an opaque source offer separately from retained tool output. Both frontends echo the message ID and offer with `agent_open_transcript_source` (`0x81`); the Editor revalidates the conversation, projection and current project before using the ordinary file opener. The frontend never supplies a local pathname.

Any process that implements the frontend behavior and speaks this protocol can serve as a Minga rendering backend. Frontend identity is opaque to product behavior; capabilities describe the surface and feature support. The macOS Swift frontend is the polish reference, the Go terminal frontend is the only terminal frontend, and GTK4 remains planned for Linux.

### The Render Model and the rendering pipeline

The BEAM does not paint cells. It builds a **semantic render model** (`Minga.RenderModel`) and hands it to per-frontend adapter encoders, which serialize it to the wire. Every live frontend (macOS GUI and Go TUI) decodes that model and draws it with its own native primitives. There is no shared cell grid, no styled-text-run IR sitting between editor state and the protocol, and no last-mile text-run translation on any frontend. The TUI decodes the same semantic models as the GUI; it is a semantic client, not a terminal-cell renderer (the legacy cell-grid TUI was removed in #2223).

The render path runs as an explicit pipeline whose stages narrow editor intent down to the literal product the adapters encode. The Editor and Renderer are separate BEAM processes with an explicit ownership boundary: the Editor sends a bounded `MingaEditor.RenderPipeline.Intent` containing window/buffer identities, observed versions, viewport/cursor/chrome state, and immutable semantic inputs. It never sends resident row stores, full document line lists, adapter caches, font registration, or acknowledgement state. `MingaEditor.Renderer.State` is the single writer for those values, with one `ResidentWindowState` per stable window/buffer pair. The Renderer returns only a `RenderReceipt` containing layout/focus/click-region and shell transitions plus frame correlation metadata; stale receipt sequences and replaced shell identities are side-effect free.

`Renderer.Server` also owns the fallback-font registry across frames. A render operation receives that immutable registry in `RenderPipeline.Input`, threads it through window composition and `Frontend.Emit.Context`, and returns the updated value with the pipeline output. `FontRegistry` alone allocates IDs and marks registrations as emitted. Emit writes pending `register_font` commands before any frame command can reference those IDs; recovery marks every allocated family pending again without changing its ID or order. No process-local or frontend-owned font allocation state participates in rendering.

The Renderer calls `Buffer.renderer_consume/2` once per monitored buffer in the intent on each prepare, including retries. The call advances the ChangeLog cursor and returns one atomic observation. Each matching resident window retains that version for qualified reads and applies the ordered deltas to durable logical-line identity and resident composition. Initial hydration, `:reset_required`, buffer replacement or restart, irreconcilable identity, or a global composition-context change performs one explicit full hydration in a fresh content epoch, then resumes delta consumption. Window close, buffer switch, reset, and exact monitored-buffer `:DOWN` all use the centralized `Renderer.State` cleanup path.

Authorship shares a Buffer observation with text, but has its own gutter revision. A Keep or commit can change marks without changing document bytes or producing an edit delta. The Buffer supplies the affected source bounds, and the Renderer sends the matching gutter patch against the last accepted frame. Frontends draw the committed facts, including zero-width deletion anchors, rather than inferring authorship from visible lines.

Keep freezes the exact pending units, then observes Git in a worker before the Buffer publishes its review checkpoint. The editor applies the reply only to the originating Vim context; a dependent dot repeat waits for that reply without holding other buffers. On Save, the Buffer binds evidence to the exact saved generation. A Git head notification only wakes the proof worker. The worker compares immutable first-parent blobs on the recorded branch, and the Buffer clears only proved source intervals, including intervals currently held by undo. Unavailable or ambiguous evidence leaves the mark intact.

```
RenderIntent + Renderer.State
   │  Content stage (RenderPipeline.Content)
   ▼  builds Minga.RenderModel.Window models per editor window
WindowContent carriers (RenderPipeline.WindowContent)
   │  Compose stage flattens them across all windows
   ▼
ComposedFrame (RenderPipeline.ComposedFrame)   ← the literal pipeline product (#2241)
   │  holds the flattened RenderModel.Window list + the single resolved RenderModel.Cursor
   ▼  RenderModel.Builder reads those two fields directly; Chrome/UI surfaces ride alongside
Minga.RenderModel
   │  Emit stage (Frontend.Emit)
   ▼
adapter encoders (Minga.Frontend.Adapter.GUI)  →  semantic protocol commands on the wire
```

Chrome and shared UI (breadcrumbs, file trees, status bars, which-key popups, completion menus, agent chat, popups) are not cells either. They are `Minga.RenderModel.UI.*` values built into the same render model and encoded as Semantic UI opcodes (the `0x70`+ family, such as the status bar at `0x76`, distinct from the `gui_window_content` buffer-rendering opcodes at `0x80` and up; see [docs/GUI_PROTOCOL.md](GUI_PROTOCOL.md)). Each frontend renders them as platform-native widgets or terminal widgets. The status bar resolves the same configured modeline segments for every semantic frontend, then ships styled segment data in the `gui_status_bar` payload so custom and hidden segments stay in sync across frontends.

The [Diagnostics drawer](GUI_PROTOCOL.md#0xb3-gui_diagnostics_drawer) sends one resident row list for a specific pane, buffer version and diagnostic publication. Moving selection updates metadata without resending the rows. A frontend click names the offer and row it displayed; the BEAM checks that source before it moves the cursor.

The [quickfix drawer](GUI_PROTOCOL.md#0xb5-gui_quickfix_drawer) is a view of the editor's one shared quickfix list (`MingaEditor.Quickfix`), never a copy. The list's identity is the drawer's offer, and each row's label is built once when the list is published. Visits go through `MingaEditor.QuickfixWorkflow`, the same path `]q` / `[q` take, so the list keeps working after the drawer closes.

Because the model carries character offsets, not pixel positions, the same model drives both monospaced and variable-width font rendering in GUI frontends: a monospaced frontend multiplies by cell width; a proportional frontend measures preceding characters to find the pixel X. The `measure_text` opcode handles the cases where the BEAM needs the frontend to measure precise display widths.

The agent composer reuses the editor text surface so that typing, wrapping, selection and input methods cannot disagree with a separate chrome renderer. `PromptBuffer` owns the editable draft. `PromptRenderWindow` projects it through `WrapMap` into the existing window-content transport as window 65534. The wrapped prompt uses the windowed lifecycle, not a resident store.

Frontends report their maximum inner text capacity through `agent_prompt_fit` (0x66), tagged with the committed `TextPresentation` identity. The BEAM chooses the line breaks, applies the eight-row limit and handles `agent_prompt_scroll` (0x67) against the same source identity. Swift draws through a transparent SwiftUI aperture using the existing Metal editor; Go uses its existing styled-row renderer. Drawing, pointer input, accessibility and IME use the same placement. Neither frontend owns an editable draft mirror or wraps raw prompt text. See the action payloads in [GUI_PROTOCOL.md](GUI_PROTOCOL.md).

The [conversation queue](GUI_PROTOCOL.md#0xae-gui_agent_queue) sends every waiting and recently removed row, not just the rows that fit. The Session serializes removal, placement and recall. The Editor owns focus and selection, and a frontend click names the displayed conversation and message revisions. Each frontend caps and scrolls the queue independently within the conversation, leaving space for the composer. The BEAM never computes that cap from pixels.

Agent writes do not replace what the user is reading. `EditTimeline` retains cumulative file changes in first-seen order, while `Preview` owns the explicitly selected review. An unrelated write leaves that selection unchanged. A write to the selected file freezes the last-good rows and scroll position and marks the review stale until the user chooses Review latest.

Review reuses ordinary resident window rows through the reference-only `{:agent_review, :semantic}` content kind. The BEAM composes and wraps immutable diff display lines; each physical display line is one line of the resident store, with its own rank and renderer-owned stable identity. No editable buffer, copied frontend diff model or frontend text-layout policy is introduced. Review actions carry a bounded offer bound to the original shell registration, workspace/session, tab, pane incarnation and selected source. Async acquisition uses the existing effect scheduler and applies only while its captured target remains current.

Review rows are syntax highlighted without parsing on the Editor or in a frame. Before each render submission the Editor plans the parses the selected review needs (`MingaEditor.Agent.ReviewHighlights`): one for the original text, which colors removed and context lines, and one for the post-image, which colors added lines. Each missing parse runs in a supervised task through `Minga.Parser.Manager.highlight_source/3` and returns to the Editor as `{:agent_review_highlight, key, result}`. Results are keyed by language and text digest, and spans travel to the Renderer packed in one binary. Until a result arrives, or when the file has no grammar, rows keep flat diff colors. Diff status is a gutter sign in the status color plus a background tint that spans the row to the pane edge.

Review reserves a stable one-column presentation margin without changing frontend-reported row fit. `ReviewLayout` owns the remaining text capacity; wrapping, viewport columns, text and clip rectangles, and text hit regions use that same capacity. Frontends draw scrollbar indicators in the declared margin without subtracting another text column or rewrapping the rows.

The changed-file timeline stays mounted while an Agent chat or Review body is active, including before the first file arrives. The BEAM assigns a fixed three-row terminal band above status and any visible minibuffer; native chrome reserves its fixed height outside the reported content grid. File count never changes this allocation.

Agent Help is an independent `Minga.RenderModel.UI.AgentHelp` value encoded through `gui_agent_help` (`0xAB`), so hiding Chat during Review does not remove Help. It overlays the fitted pane without changing editor row allocation or focus ownership. Frontends retain only discardable Help presentation scroll.

Ordinary deltas retain omitted panes. To retire a pane's content, geometry, cursor and accessibility together, the render pipeline checks which panes will actually emit before building resident buffer models. If a pane was removed, the pipeline selects a base-zero keyframe up front, so the remaining panes supply full rows even when their text did not change.

#### Resident-store history

Epic #2652 established resident navigable models plus discardable frontend-local presentation offsets. #2680 removed velocity-aware overscan. Normal-size soft-wrapped buffers also retain their BEAM-composed visual rows in Swift and Go. Unwrapped buffers with closed folds, virtual lines or decoration folds are resident too: each row carries the number of source lines it stands for, and the frontend keeps a row for every line, the lines a closed fold hides included. Each frame names the hidden row ranges, so a fold change replaces only the fold's header row whatever the fold's size (wire version 66), and a decoration change is a row splice. The fixed-overscan windowed path serves wrapped panes that have a closed fold, a virtual line or a decoration fold ([#4518](https://github.com/getminga/minga/issues/4518)), panes that show a block decoration, panes over the residence budget, and panes waiting for promotion. New scrollable surfaces reuse this lifecycle instead of defining their own reconciliation. See [Resident scrolling](https://github.com/getminga/minga/blob/main/docs/workstreams/resident-scroll.md).

[ADR-0005](adr/0005-frontend-owns-immediate-ui-feedback.md) sets the responsiveness target: present feedback from committed data on the next available frontend frame without waiting for a new BEAM decision. Soft-wrapped scrolling is its first application.

#### What survives of the DisplayList

`MingaEditor.DisplayList` still exists, but it is no longer "what's on screen". The cell-grid window carriers (`Frame`, `WindowFrame`) were removed in #2241, and the per-surface chrome painters (completion menu, hover/signature popups, modeline, tab bar, float popups) were deleted in #2311, because the semantic frontends render those surfaces natively. What remains is a small set of raw draw tuple types and `draw/4`, currently used by the GitExtended shell renderer. The nested `Overlay` type is a legacy carrier with no live producer; the semantic chrome path supplies an empty overlay list.

---

## Frame Transactions

A frame is atomic on the wire. The Emit stage brackets every frame's semantic and chrome commands between `begin_frame{frame_seq, base_frame_seq}` and `commit_frame{frame_seq, input_seq}` (`MingaEditor.Frontend.Emit`, epic #2219). The frontend decodes the commands into a staging model and atomically swaps it in only on `commit_frame`, so `View()` never paints a half-applied frame. `frame_seq` is the strictly monotonic global frame sequence; `input_seq` echoes the latest input correlation sequence so the frontend can resolve a keystroke-to-write latency sample.

**Keyframe-as-attach.** There is no separate keyframe opcode. A keyframe is just a transaction whose `base_frame_seq == 0`: it depends on no prior frame, so it carries full snapshots (every window as full `gui_window_content`, every chrome surface re-emitted, title and window background re-sent) instead of deltas against a base the client may never have seen. A keyframe is forced when the frontend sends `request_keyframe`, and it is also the first-frame state by construction (`last_emitted_frame_seq == 0`). Because a fresh client re-readies and any `ready` zeroes the emit cache, the first frame after any reconnect is full for free. This doubles as the attach handshake: a frontend that connects mid-session decodes one self-contained keyframe and is immediately consistent. See [Attach protocol](#attach-protocol-how-a-frontend-joins-a-running-session) for the daemon-scope details and the honest single-port limitation.

**Debounced resync.** Four conditions invalidate the in-flight frame on the frontend: truncation (a new `begin_frame` before the open transaction commits), seq mismatch, an unsizable/unknown opcode inside a transaction, and a base mismatch (a delta whose `base_frame_seq` names a frame the client never committed). On any of these the frontend discards its staged frame and sends `request_keyframe(last_good_frame_seq)`. The request is **debounced**: after an invalidation, every stale in-flight frame also fails its base check, so the Go model latches a `resyncPending` flag and sends exactly one keyframe request per resync window (`go/tui/internal/ui/model.go`), clearing it when a clean commit applies. The BEAM responds by setting `keyframe_pending?` and forcing the next frame to a keyframe (`MingaEditor.handle_info({:request_keyframe, _})`).

**The out-of-band allowlist.** A small set of commands is sanctioned to ride outside the transaction bracket. `set_title` and `set_window_bg` are side-channel writes the Emit stage sends only when they change (`send_title`/`send_window_bg`); if one happens to arrive inside an open transaction it still stages so the swap stays atomic, otherwise it applies directly. `protocol_error` is out-of-band by design: the BEAM rejected the frontend's handshake `protocol_version`, so it never enters a transaction; the frontend latches the reason and renders a blocking error surface. Everything else (semantic and chrome commands) is a protocol violation outside a transaction and triggers a resync rather than a partial paint.

**Frontend presentation between commits.** The BEAM owns semantic content, placement, stacking, and authoritative editor state. A frontend may apply cursor blink, spinners, smooth scroll, and local scrollback between commits. It must resolve pointer targets from the exact presentation it displays, including those local transforms. A committed frame is not proof that a native renderer has displayed it.

**Keyboard ownership.** The BEAM owns the focused surface and names it in each changed frame and every keyframe through [`gui_focus_owner`](GUI_PROTOCOL.md#0xaa-gui_focus_owner). Frontends own responder mechanics, not another focus derivation. The native focus policy resolves that committed owner with local lifecycle state, deferring during native modals, native text editing, IME composition, frontend-local text leases, and while a visible window is not key. Lifecycle events reapply the last committed fact. Go retains the same fact to resolve its focused component without a native responder chain. The shared focus corpus checks both frontends and the BEAM oracle; a production `ContentView` window replay checks the macOS applier and accessibility identity.

The [conformance corpus](https://github.com/getminga/minga/blob/main/test/conformance/corpus/README.md#focus-steps-native-keyboard-ownership-0xaa-3512) proves two distinct focus contracts alongside resident-scroll reconciliation. Ten native-only transcripts encode real `FocusOwnerEncoder` commands, then drive the public native lifecycle through a real offscreen AppKit window and assert the actual first responder. They cover activation, modal restoration, hierarchy updates, drops, pointer return, overlay visibility, local text leases, and late responder registration. Go enumerates each of those entries with the named skip reason `no native responder chain; keyboard owner is BEAM-routed`. Seven [shared focus transcripts](https://github.com/getminga/minga/blob/main/test/conformance/corpus/README.md#shared-focus-frames-3518) instead derive their owner from real BEAM editor state and execute the same encoded frame batches on Swift, Go, and the BEAM oracle. They additionally run through production `ContentView` and registered fields in the native window replay. Consumer flags distinguish the two contracts; shared entries never instantiate the bare lifecycle harness, and native events never enter a shared-frame decoder.

**Target contract.** A workflow that receives an explicit target acts on that target or returns `:target_mismatch`. Switching a tab or window does not authorize it to rediscover the subject from the new active state. Semantic activations decode to `MingaEditor.Target`, carrying the offered surface, intent, generation, and item ID through resolution and application. A stale or missing identity changes no editor semantics and forces an authoritative frontend resync. `ExplicitTargetCheck` (EX9015) rejects active-subject reads in targeted clauses and index-only GUI decoders; six documented exemptions preserve existing narrow workspace and window identities, not list positions.

**Frontend-local interaction state.** Semantic frontends are not dumb terminals. The BEAM owns the authoritative semantic model, durable editor state, placement, stacking, containment, and validation of committed actions. Frontends own zero-latency local interaction state when it can be resolved from the last committed semantic model and has no durable effect until activation. This is not about event frequency. It is about whether the interaction should feel instant without waiting for a BEAM render transaction.

Each frontend holds a single local-presentation container with one discard entry point, parameterized by transform kind. Two transform kinds exist:

- **Offset transforms** (smooth scroll): the frontend applies a local pixel or row/column offset on top of the BEAM's committed anchor. Discard on `reset_required` or anchor-key mismatch (the key is `{contentEpoch, layoutGeneration, anchorTop, anchorLeft}`; see `ScrollPresentation` in the protocol). The offset has no row identity; it shifts the viewport within the committed overscan bounds.
- **Identity transforms** (file-tree, completion, and picker selection): the frontend stores a source-owned `{generation, item_id}` over the BEAM's committed item model. Resolve by ID after same-generation reorder or refilter. Discard on generation change or `retained_item_miss`. A selection-only echo may advance the BEAM's committed selection without resending the full list and without erasing a retained local preview. The picker's preview moves only for the keys the BEAM lists in the `gui_picker` movement-keys section, which are the keys the `:picker` keymap scope resolves to one-row movement, so a frontend holds no picker key table of its own and a letter that types into the query never moves the highlight.

The shared code is the container and dispatch; the row-identity check is a capability of identity transforms, not a universal step. Applying `retained_row_miss` to scroll would be wrong because scroll has no row identity.

The frontend identifies the displayed text under the pointer; the BEAM decides what the interaction means. For editor text, each frontend reports a window ID, immutable text presentation ID, absolute row-store index, row ID, and row-local composed UTF-16 offset. Swift resolves that offset with the CoreText line used to draw the row. The TUI uses its terminal width and clipping rules. Neither frontend reconstructs source coordinates or applies selection semantics.

The renderer retains the source map for each admitted text presentation and publishes a protected, read-only interaction index. The editor reads this index directly, verifies the row identity, and converts the composed offset to a source UTF-8 byte position without waiting for the renderer mailbox. It validates the source version before changing the cursor or selection. Buffer edits invalidate old source positions; unrelated cursor, viewport, or chrome frames do not change the meaning of an already displayed row. Wrap indentation, expanded tabs, virtual text, folds, and Unicode correspondence belong to the retained source map.

`text_presentation_state` and `editor_text_event` use the same ordered input stream. A frontend marks a text presentation active when it becomes the presentation used for input, then discards it when no committed candidate, native attempt, or visible presentation can use it. Swift retains those references through Metal completion; the TUI switches them with its committed input model. The editor forwards lifecycle changes to the renderer in mailbox order, so retirement cannot overtake a prior pointer event. Mouse release always ends the gesture, even if its endpoint no longer resolves. Same-connection frame recovery and pending buffer replacement preserve the last visible lease until the frontend discards it; a real connection reset or monitored buffer termination clears the corresponding leases.

The renderer is the only writer of the interaction index. Immutable resident-store chunks are shared across presentation leases; an edit publishes only changed tree paths and chunks, while pointer lookup reads small rank headers and one bounded chunk. Lease and current-window references retain the required nodes. Activation exposes only fully published graphs, and lookup rechecks the active presentation before returning. A reader belongs to one renderer generation: connection reset clears its contents, renderer termination deletes its table, and either condition makes unresolved input fail closed.

Cursor movement, selection extension, multi-click selection, modifier semantics, and edits remain BEAM state transitions. The native frontend uses the same retained line geometry to draw the BEAM-resolved cursor and selection. It does not maintain a second authoritative selection.

File tree is the canonical example. The BEAM sends a presentation generation plus stable row IDs, paths, labels, icons, expansion state, git state, diagnostics, focus context, and inline editing state. The frontend may own transient row selection while the user navigates the already committed row model. On activation, the frontend sends the surface, intent, generation, and stable row ID. The BEAM resolves that identity against its current model and may resync if the generation or row is stale. Completion and picker use the same lifecycle while their focused state owners retain their typed payloads. Scroll remains an offset transform with its existing anchor-key lifecycle.

### Closed-loop frontend conformance

`mix conformance.gen` records shared transcripts for Swift, Go and the BEAM oracle. The synthetic store and input families still use `WindowEncoder`; the recovery family starts a real headless Editor plus a separate `Renderer.Server` with acknowledgements required and a capturing frontend `Manager`. Synchronous rendering retains the same acknowledgement lease as asynchronous rendering. A rejected frame, missing window or exact lease timeout therefore enters the actual renderer recovery path, not a second generator implementation.

`Renderer.RecoveryDecision` calculates the retry generation, sequence, keyframe requirement and targeted invalidation from immutable lease evidence. `RecoveryHandler` owns process effects. Renderer state is the sole wire-sequence authority: each of the six submission routes reserves once at mailbox admission, treating the caller's sequence as a lower bound. A retry reuses its unissued queued successor's identity or reserves the next counter value; resets retain the high-water mark. Receipts carry the effective wire sequence while the Editor's intent revision stays unchanged. Scoped epoch and pane-generation allocators make capture reproducible while production retains VM-wide allocation for those identities. Text-presentation IDs on this path come from the frame identity rather than the VM-global sequence source.

Connection continuity belongs to the surviving frontend Manager's existing output ledger, not a second sequence allocator. `Manager.reserve_recovery_context/1` atomically returns `{generation, next_frame_seq}`, deriving the floor from the highest admitted or applied wire sequence while reserving a generation and revoking retained old frames. The same generation floor rejects obsolete writes before enqueue or Port admission, and already fences late acknowledgements. Thus a write ordered before reservation is covered by the returned floor; one ordered after reservation cannot cross the wire. A replacement renderer seeds its local counter from this context, so its first frame is newer even when the previous renderer's local retries overtook the caller's sequence source. Later reservations only raise the local high-water mark and never renumber an already-created attempt. This is lifecycle-only IPC; normal per-frame reservation remains local to renderer state.

An explicit `recovery_reserver` supplies the complete `{generation, next_frame_seq}` result without consulting any Manager. The deterministic conformance driver uses that boundary; independent/headless renderers default to `{1, 1}`. Production acknowledgement-enabled renderers without an explicit callback reserve through their configured Manager.

The `framed` transcript kind carries an actual begin/commit batch, required transaction-result and last-committed expectations, resident rows, and cell-space pane rectangles. Swift uses the production decoded-frame dispatcher and Go the production transaction fixture. The BEAM re-decodes the recorded bytes and checks lineage, rows and geometry. Resize inputs first pass through the real Editor mailbox and then through real Layout; frontend-reported row fit remains authoritative under ADR-0001. Wheel-during-commit and click-after-settle steps exercise the input corpus's local-presentation and pointer seams.

Targeted recovery is recorded against a warmed, acknowledged two-pane base. The missed pane receives full content without changing generation or dropping the nonzero base; the sibling's rows and content epoch stay unchanged. Captured lifecycle side channels remain attached to their original delivery, including rejected frames, but are not repeated when an old frame is replayed as stale input. Both frontend runners check those background/title effects and every pane's row identities and epochs.

When the frontend rejects a transaction, it discards updates for every pane. The renderer keeps the acknowledged row and semantic bases plus any pending edits until the frame is acknowledged. A targeted retry can therefore replay changes for siblings from their acknowledged bases without refreshing unchanged panes.

Recovery responses are never hand-typed. `mix conformance.gen --check` generates twice, rejects nondeterministic output, and compares against committed bytes without rewriting them. The corpus format and exact status expectations are documented in `test/conformance/corpus/README.md`.

The approved recovery mutation check changes only the pure keyframe-generation decision from `lease.generation + 1` to `+ 2` inside a disposable committed-HEAD worktree. `scripts/check_conformance_recovery` requires focused decision-test and corpus-check failures for that generation mismatch, then replays actual mutant renderer bytes against unchanged baseline consumer expectations through the production Swift dispatcher. Explicit replay-directory injection and byte-for-byte `loadSteps` receipts prevent cached original fixtures from masquerading as a native kill. Passing native controls and a named `lastCommittedGeneration` failure in a real `.xcresult` are mandatory; build, launch, zero-test, missing-result, and unrelated failures remain inconclusive.

The literal force-intent-setter inverse remains a wire-equivalent survivor because frontend reset independently produces the same keyframe bytes. It has no claimed native kill. The native job collects the approved replacement evidence after ordinary unit tests, preserves its existing aggregate CI gate, and uploads commands, captured data, receipts, results, and actual generic-suite timing. See the [recovery evidence runbook](https://github.com/getminga/minga/blob/main/test/conformance/corpus/README.md#recovery-mutation-evidence) for prerequisites and Linux producer-only collection.

---

## Surface Placement Authority

The BEAM is the single authority for where every surface sits and which one wins when surfaces overlap. `MingaEditor.Layout.SurfaceRegistry` is a pure calculation (state in, placements out) that flattens the focus tree into an ordered list of placements, each carrying a `surface_id`, a `rect` (terminal cells), a `z` band, and a `hit_kind`. The list is ordered back-to-front by `z`, so a stable sort reproduces paint order and a reverse walk reproduces hit-test precedence. Because the registry projects the same focus tree that already drives mouse routing, the rect it emits for a surface *is* the rect every hit-test uses, by construction.

`Minga.Frontend.Adapter.GUI.SurfaceLayoutEncoder` emits `ctx.surface_placements` as `gui_surface_layout` inside the frame transaction. The frontend paints surfaces by `z` and derives mouse zones from their rectangles. The BEAM uses those same placements for stacking and containment. Every Go overlay corresponds to a focus-tree node with a BEAM-authoritative rectangle. `MingaEditor.Layout.OverlayBand` anchors float popups, extension panels, the observatory, notifications and extension overlays above the footer. The highest `z` wins the band. The edit timeline has its own persistent placement and does not compete for this space.

The registry owns surface *rects and z-order*, not every handler's interpretation of a click inside its surface. Editor text targets come from each frontend's displayed row geometry and the renderer's retained source maps. Legacy non-text mouse targets (including gutter and divider actions) remain in `MingaEditor.Mouse.HitTest`; the agent window's chat/preview/prompt sub-division stays in `Input.AgentMouse`; per-segment tab-bar and status-bar modeline click regions stay as render-time text-property spans. The registry places the tab-bar and status-bar surfaces; the handler interprets the click.

### The input rule

This is the design of record (recorded on epic #2330) for all surface input:

> **Clients resolve clicks on content they render and send semantic intents (`gui_actions`); the BEAM owns placement, stacking, and containment for registry-placed surfaces.**

A frontend hit-tests its own rendered content and emits an intent ("activate this completion identity", "notification N dismissed"), exactly the contract SwiftUI already uses (native hit-test to `gui_action`). One pipeline, one way of doing things, on every client. The BEAM does not re-derive what a click means on rendered content. It owns structure: which rect a surface occupies, which surface wins when rects overlap (stacking depends on editor state only the BEAM has), and containment, so a click that misses every interactive element of a placed surface is swallowed (`MingaEditor.Input.OverlaySink`) instead of falling through to the buffer underneath.

Worked examples. Completion menu, notifications (dismiss and action), observatory rows, edit-timeline entries, the float popup, and picker rows are client-resolved semantic interactions. The Go TUI tracks semantic click zones and emits the matching `gui_action`, while SwiftUI uses native hit-testing and accessible buttons. For completion, picker, and file-tree items, the source emits an opaque generation and per-item ID. The frontend returns that pair unchanged with the surface and intent. The BEAM rejects stale or wrong identities, then owns selection, confirmation, preview promotion, source callbacks, command dispatch, and failure behavior.

The shared Act menu commits an offer ID and named choices in `gui_act_menu`. A click echoes the offer and action IDs in `act_menu_action`; the BEAM checks that the offer still owns the input and that the captured target is still current. Opening the menu from a visible twist uses `review_ribbon_act`: the frontend returns the painted pane, gutter revision and exact source head, including a head pinned during scrolling. The renderer admits that revision and the buffer resolves the retained head to whole review units. It never substitutes the selection, caret or a nearby row. Typed chrome targets open the same menu with `act_menu_target`; the same admission rules for picker, file-tree and approval identities apply. A Finder or Terminal action sends `gui_file_location_action` only after the BEAM has accepted the captured file-tree item.

The Agent Stop control echoes the committed conversation and admitted request IDs with `agent_stop_turn`. Session checks both IDs before recalling any pending prompts or interrupting execution. The frontend and editor do not decide that an older request still owns the turn.

---

## Two-Tier Rendering

Rendering avoids redundant work on both sides of the protocol, with telemetry so the savings are observable rather than assumed.

**BEAM: renderer-owned retained rows and delta composition (#2287, #2742).** `MingaEditor.RenderPipeline.Classifier` tags each frame `:patch` or `:full`. Both paths run the same seven stages and emit the same transaction with the same encodings; the tag is observability, not a fork. Renderer-owned resident and row-retention state lets unchanged rows skip composition. Ordinary edits derive dirty/source ranges from ordered buffer `EditDelta` values and preserve durable row identity while the #2741 `RowDelta` encoder emits structural splices. Anything that changes how every row is composed or painted performs an explicit hydration/full replacement, after which the same resident state returns to deltas: a new composition context (wrap width or geometry, tab width, invisible-character display, theme, search highlights, or text decorations such as conceals and virtual text), a new palette (face registry, or the parser's capture names), a reset, an identity reset, or edits the store cannot follow (`MingaEditor.RenderModel.Window.ResidentBuild`). New highlight spans alone do not hydrate: the lines a parse result changed are restyled in place ([Highlighting and edits](#highlighting-and-edits)), and `bench/highlight_pipeline.exs` gates zero hydrations for its edits. A result that also changes the capture names, because it brings a new injected language, or that comes with conceal spans, which the buffer installs as new decorations, changes the palette or the composition context and still hydrates. Classification remains observability only, so a pessimistic label cannot change correctness.

**Go: composed-line cache (#2288).** The Go TUI memoizes each window body row's rendered string (`go/tui/internal/ui/line_cache.go`) so a window-content delta whose rows are mostly refs reuses the previously composed lines instead of re-running the lipgloss tree per row per frame. Correctness over cleverness: a cached line is returned only when every input that produced it (content hash, per-window context, and row index) is identical, so patched output is byte-identical to a from-scratch compose. Per-frame hit/miss counters feed the latency HUD and tests.

**Agent stream: coalescing ingest (#2289).** Agent token deltas can arrive at hundreds of messages per second. Delivered straight into the Editor mailbox, each runs a real buffer write and sits FIFO ahead of any queued keystroke (head-of-line blocking that jitters latency under streaming load). `MingaEditor.Agent.Ingest` sits between the session and the Editor as the Editor's subscriber, so deltas land in *its* mailbox. A new local session attaches Ingest inside `MingaAgent.Session.init/1`; only a supervisor-restarted session is subscribed afterwards. It forwards one `{:agent_stream_batch, ...}` per coalescing window using a leading + trailing edge strategy: the first delta after idle forwards immediately (time-to-first-token unchanged), then deltas within the window accumulate and flush as a single batch on a tick. Control events (status change, tool start/end, turn end) flush the pending batch ahead of themselves in order, so the Editor never sees a turn end before its trailing text.

**Opening an Agent session (#3934).** The Editor never waits for a session to start. Opening the Agent shows the tab and composer in the `:starting` chat state in the next frame, and `MingaEditor.Agent.SessionStart` sends one `:gen_server.send_request/2` to `MingaAgent.SessionManager`. The Editor owns that request: its reply, its monitor on the manager, and a start deadline. A failure, the manager's exit, or the deadline marks the starting tab failed and keeps the draft. The session's first event through Ingest is `{:session_start_attached, token}`, so the Editor binds the session at the earlier of that event and the reply and drops no event. The connection broadcast that reports a running provider ends `:starting`, and Send stays disabled until then. SessionStart hooks are notification-only and run in a supervised task, so a slow hook command never holds the session process. Once the first frame is dispatched, the model catalog preloads through `MingaAgent.ModelCatalog`, which runs one low-priority load and lets a start that arrives meanwhile join it, and `MingaEditor.LaunchWarmup` loads the rest of the editor's modules in the background (the release runs in interactive mode, so the first Agent open otherwise loaded and JIT-compiled its code inside the Editor). Only the start request, never the tab, waits for a cold catalog. Model resolution reuses a catalog index cached per catalog epoch.

---

## Life of a Keystroke

Here's what happens when you press `dd` (delete a line) in normal mode. The measured end-to-end keystroke latency is ~1ms locally (see [Latency](#latency-measured-not-asserted) for the committed baseline and the CI gate); the BEAM side of that round-trip is a small fraction of it.

```mermaid
sequenceDiagram
    participant FE as Frontend<br/>(Swift or Go TUI)
    participant PM as Frontend.Manager
    participant Ed as Editor
    participant Render as Renderer.Server
    participant Mode as Mode.Normal
    participant Buf as Buffer.Process

    FE->>FE: decode platform input event
    FE->>PM: key_press(0x01) via stdout

    Note over Ed,Mode: First 'd'
    PM->>Ed: {:key_event, :d}
    Ed->>Mode: handle_key(:d)
    Mode-->>Ed: {:pending, :operator_pending}
    Ed->>Ed: transition to OperatorPending

    Note over Ed,Buf: Second 'd'
    PM->>Ed: {:key_event, :d}
    Ed->>Mode: handle_key(:d)
    Mode-->>Ed: {:execute, :delete_line}
    Ed->>Buf: Operator.delete_line()
    Buf->>Buf: update gap buffer + push undo

    Note over Ed,Render: Render cycle
    Ed->>Render: bounded RenderIntent (ids, viewport, versions, semantic inputs)
    Render->>Buf: consume_edit_deltas(:renderer) once per changed buffer
    Render->>Render: fan out deltas; splice resident identity/rows; compose render model
    Render->>PM: begin_frame, gui_window_content (delta or full), commit_frame
    Render-->>Ed: focused RenderReceipt (layout/click/focus + frame metadata)
    PM->>FE: render commands via stdin
    FE->>FE: decode model, render to screen (Metal/terminal)
```

### Keymap Scopes

Different views need different keybindings. The agentic chat view repurposes `j`/`k` for scrolling, the file tree uses `h`/`l` for collapse/expand, and the normal editor uses the full vim mode FSM. Rather than maintaining parallel per-view handlers that manually pass keys through to the mode system, Minga uses **keymap scopes** to declare view-specific bindings as trie data.

```
Keystroke arrives
    │
    ▼
Input.Scoped checks keymap_scope on EditorState
    │
    ├─ :editor → passthrough (vim mode FSM handles everything)
    ├─ :agent  → resolve through Scope.Agent trie
    │     ├─ Found → execute command
    │     ├─ Prefix → store node, wait for next key
    │     └─ Not found → swallow (agent owns all keys)
    └─ :file_tree → resolve through Scope.FileTree trie
          ├─ Found → execute command
          └─ Not found → passthrough (vim mode FSM via buffer swap)
```

Each scope module implements the `Minga.Keymap.Scope` behaviour, declaring its keybindings as trie nodes per vim state (normal, insert). The `Input.Scoped` handler sits in the shell's surface handler list above the mode FSM and routes keys through the active scope before falling through to vim navigation.

Scopes are Minga's equivalent of Emacs major modes. A buffer's scope determines which keys are active, the same way `python-mode` or `magit-status-mode` provide buffer-type-specific keymaps in Emacs.

Historical note (recorded 2026-10-29): #1278 introduced bulk registration of named binding groups into each scope's trie. This keeps scopes flat and explicit while allowing shared leader sequences; scope-local bindings override group bindings on conflict.

---

### Mouse Event Routing

The Swift GUI and Go TUI resolve editor text against their displayed presentation. They send `editor_text_event` (`0x1E`) with the window, presentation, row identity, and composed UTF-16 offset. The editor resolves that target through the renderer-owned interaction index. `MingaEditor.Mouse.handle_text_event/3` applies shared cursor and selection operations after validating the source version.

```
Frontend pointer event
    │
    ├─ Editor text → frontend displayed-row hit test
    │     └─ editor_text_event → direct presentation/source index lookup
    │           └─ Mouse.handle_text_event → version-checked editing operation
    │                 ├─ single click → position cursor and start drag
    │                 ├─ double/triple click → select word/line and snap drag
    │                 ├─ Shift+click → extend selection
    │                 ├─ Cmd/Ctrl+click → goto definition
    │                 └─ middle click → paste register at position
    │
    └─ Wheel, divider, or legacy non-text surface → mouse_event (0x04)
          └─ Input.Router.dispatch_mouse → FocusTree path or captured resize
                ├─ node handler → handle_mouse_at_node/8
                ├─ legacy handler → handle_mouse/7
                └─ passthrough → parent node
```

The frontend captures the editor window for a text gesture. BEAM binds the drag anchor to the source buffer and version, so scrolling can update the presentation without carrying an old anchor into edited or replacement text. Release ends the gesture even when its target no longer resolves. Registered overlays retain priority over editor text in the frontend.

Each content-type handler interprets input against its own data model. Wheel events follow the surface under the pointer, independently of keyboard focus. The legacy buffer route remains available for non-semantic callers, but shipped frontends send displayed text targets for body clicks and drags.

The GUI supplies `NSEvent.clickCount`. The TUI supplies `click_count=1`, and BEAM detects repeated clicks using a timing window and semantic target identity. Buffer/version and window/row identity keep unrelated source presentations from sharing a click sequence.

Node-aware built-in FocusTree handlers implement `handle_mouse_at_node/8` directly when they need routed node context; they should not add coordinate-only `handle_mouse/7` wrappers that rebuild the tree and self-hit-test after the router has already selected a node. The `handle_mouse_at_node/8` and legacy `handle_mouse/7` callbacks are optional on `Input.Handler`. Router keeps `handle_mouse/7` as the legacy fallback for external or simple handlers without node context, including simple built-in handlers that do not need node metadata. Nodes without a mouse-capable handler pass through during FocusTree bubbling. This keeps keyboard-only handlers simple until they need mouse support.

Historical note (recorded 2026-10-29): #217 tracks the Doom Emacs mouse-support baseline across frontends. Mouse support remains a shared requirement, including selection, wheel scrolling, clickable chrome, and native GUI interactions.

---

## Latency: measured, not asserted

The architecture trades direct function calls for message passing across a process boundary, so latency is a thing we measure rather than assert. The committed baseline lives in `bench/baselines/keystroke_latency.json` (generated by `bench/keystroke_latency_baseline.exs`). The current numbers, end-to-end keystroke-to-write, p50 in microseconds:

| Scenario | p50 | p99 |
|----------|-----|-----|
| small_frame (single-line edit) | ~972µs (~1.0ms) | ~1221µs |
| large_frame (full repaint) | ~1145µs (~1.1ms) | ~1576µs |
| agent_stream (typing under an agent stream) | ~1223µs | ~3082µs |

These are local M1 reads. They are not a promise of a fixed ceiling, and they differ from CI runner reads: a GitHub hosted runner measured small-frame p50 *faster* than the M1 baseline on one run, yet inflated the tails by ~30% (#2298). Absolute numbers are machine-dependent, so the file ships honest measurements with a pointer, not an aspiration.

**The CI gate is relative, not absolute (#2290 / #2298).** Because hosted runners vary run-to-run, an absolute ceiling calibrated on one machine can never be both tight and stable. So on every `pull_request` CI run the workflow benches the PR's merge-base *and* the PR HEAD on the same runner in the same job, then requires `head <= base * (1 + tolerance)` per scenario per metric (`bench/check_latency_budgets.exs`, tolerances in `bench/latency_budgets.json`: p50 +10%, p99 +20%, looser for tails because tails are noisier even same-runner). Runner speed cancels out. Absolute ceilings survive only as loose catastrophic sanity bounds (~2x a healthy runner read) that catch a gross regression when the base bench is unavailable; they are not the gate.

`scripts/bench_keystroke_latency_ab` generates sources and builds the BEAM app once per measured revision in separate detached worktrees. The benchmark starts an editor generation with `HeadlessPort`, without starting the native parser or renderer. It alternates fresh BEAM instances for the samples and any confirmation rounds, checks the budgets from the prepared HEAD, and removes its worktrees without changing the caller's checkout.

When the lockfile, Mix project, toolchain pins, and configuration match, the runner copies base's compiled dependencies into HEAD. Mix validates the copy, and each revision still compiles its own Minga application.

---

## Syntax Highlighting Pipeline

Tree-sitter parsing runs in the Zig process to avoid sending parse trees across the protocol boundary. The BEAM controls *what* to parse and *how* to color it; Zig does the actual parsing. Each `Parser.Worker` is the only process that talks to its parser program: the Editor registers a buffer's language and queries with it, and it reads the buffer's text or edits from the buffer process itself.

**One program per buffer.** `Minga.Parser.Manager` is a stateless facade over the workers of the pool. A call about one buffer goes to worker `:erlang.phash2(buffer_pid, n)`, so a buffer reaches the same program for its whole life, across registrations, and no assignment table exists; a snippet highlight goes to the worker its canonical grammar name hashes to. Calls about the parser as a whole (subscribing, grammar loads, the dynamic-grammar setup, `:parser-restart`, eviction, the shown set) go to every worker. Every worker hears `:buffer_changed` and ignores buffers that are not registered with it. Two shown buffers share a program about one time in n; assignment lives only in `Manager.worker_for/2`, so it can change if a measurement shows imbalance.

**Files on screen first.** Each program parses one buffer at a time. Its scheduler (`Minga.Parser.ParseScheduler`) keeps two queues, one for buffers some window shows and one for the rest, and admits shown buffers first. The Editor sends the shown set (the active buffer and every buffer a window shows) with `Manager.set_visible/2` when a frame is submitted and the set has changed. The set moves buffers that are already queued, so after a session restore the file on screen is parsed before files that were queued before the windows were known, and a restarted program parses shown files first.

```mermaid
sequenceDiagram
    participant Ed as Editor
    participant Buf as Buffer
    participant Parser as Parser.Worker
    participant Zig as minga-parser
    participant Render as Renderer.Server
    participant FE as Frontend

    Note over Ed: File opened, filetype detected
    Ed->>Parser: register_buffer (language, user queries)
    Parser->>Buf: request_sync_snapshot(:full)
    Buf-->>Parser: the whole text
    Parser->>Zig: 0x20 set_language, query setup, 0x21 parse_buffer
    Note over Zig: parse from nothing, run the full highlight query

    Zig->>Parser: 0x31 highlight_names
    Zig->>Parser: 0x41 highlight_line_spans (the result's spans, by line)
    opt the result has conceal spans
        Zig->>Parser: 0x3A conceal_spans
    end
    opt the result has injected regions, or has just lost them
        Zig->>Parser: 0x34 injection_ranges
    end
    opt the language has a fold query
        Zig->>Parser: 0x36 fold_ranges
    end
    Zig->>Parser: 0x3F parse_complete
    Parser->>Buf: names, line spans, conceals, injected regions, fold ranges and completion, tagged with the parse
    Buf->>Ed: buffer_syntax_changed (records, fold ranges, edits since)

    Note over Ed,Buf: The user types
    Buf->>Ed: buffer_changed (edit delta, sequence)
    Ed->>Ed: splice the line store through the edit
    Buf->>Parser: buffer_changed (sequence)
    Parser->>Buf: request_sync_snapshot(since the last parse)
    Buf-->>Parser: the edit deltas
    Parser->>Zig: 0x26 edit_buffer
    Note over Zig: incremental reparse of the outer tree, then the full highlight query
    Zig->>Parser: the same messages as for parse_buffer, ending with 0x3F parse_complete
    Parser->>Buf: each result
    Buf->>Ed: buffer_syntax_changed

    Note over Ed,Render: Next render frame
    Ed->>Render: render intent with the buffer's highlight
    Render->>Render: rebuild only the candidate lines whose row hash changed
    Render->>FE: gui_window_content rows (spans carry per-segment colors)
    FE->>FE: decode model, render colored text
```

The same parse can stop early: a time budget, a parser that dies, or an edit the parser cannot apply. [When the parser fails](#when-the-parser-fails) covers those paths, and [PROTOCOL.md](PROTOCOL.md#0x26-edit_buffer) has the messages of each.

Bundled grammars are compiled into the Zig binary (`zig/build.zig`). Queries are embedded via `@embedFile`, compiled when a language is first used, and cached for the parser process lifetime. Production support binaries use Zig's `ReleaseSafe` mode, which keeps runtime safety checks without the Debug allocator overhead.

Users can override queries by placing `.scm` files in `~/.config/minga/queries/{lang}/highlights.scm`.

### Highlighting and edits

An editor colors code on every keystroke, so the obvious design recomputes only what the keystroke changed. Minga tried that, and it produced wrong colors. The design that ships recomputes everything the parser can afford, sends the result one line at a time, and narrows the work on the BEAM by comparing results instead of predicting them. This section follows a keystroke through that design.

#### A buffer registers on file events, and every registration reparses

The Editor registers a buffer with `Parser.Manager` only on a file event: the buffer was opened, its file type or path changed, its help content was replaced, or its queries were reloaded (`:reload_highlights`). Each registration installs a fresh, empty highlight for the buffer (`MingaEditor.HighlightSync.setup_for_buffer/1`), so each registration must be followed by the parse that fills it. The worker makes that one step: every registration, including one with the configuration the buffer already has, starts the buffer's parser state over, tells the buffer process its syntax starts over for the new registration, and schedules a full parse in the same call. A reset and the parse that refills it cannot come apart ([#4552](https://github.com/getminga/minga/issues/4552)). A registration also turns syntax back on for a buffer the parser could not handle (see [When the parser fails](#when-the-parser-fails)), so the parse it schedules is what settles the fresh highlight.

Nothing else registers. Making a buffer active, a frontend connecting, and a restore rebuilding the windows each ensure a buffer: they register it only when it has no highlight yet (`MingaEditor.HighlightSync.request_buffer_ensure/2`). A frontend connecting and a restore ensure every buffer a window shows, not only the active one (`MingaEditor.HighlightSync.ensure_shown_buffers/1`). A GUI Editor defers each ensure with an `{:ensure_highlight, buffer}` message that names its buffer, so ensures queued in one batch register each buffer once. So a reconnecting frontend keeps the colors it had, and a restarted Editor, which has no highlights, registers every buffer it shows again and they are parsed again. Motions never register: `%`, `y%`, `d%` and the structural motions ask the parser for an answer, and a buffer the parser does not know is answered `nil` at once. A file type with no grammar unregisters the buffer and drops what its parses produced, so a plain-text buffer costs the parser nothing, and switching back is a new registration.

#### The parser keeps trees, not results

The parser keeps no highlight results between parses. For each buffer it keeps the text, the syntax tree, the trees of the buffer's injected languages, and the injection ranges of its last highlight. Every edit runs an incremental reparse of the outer tree and then the full highlight query over the whole tree. `edit_buffer` makes the reparse cheaper; it never makes the query smaller.

The reason is correctness. An earlier version queried only the edited lines again and reused the cached spans of every other line. Each defect of that shortcut returned spans that differed from a full parse of the same text ([#4454](https://github.com/getminga/minga/issues/4454), [#4471](https://github.com/getminga/minga/issues/4471)), because a quote or a comment opener on one line can change the meaning of lines far below it. Correctness must not depend on reuse being exact. `zig/src/highlight_equivalence_test.zig` guards this rule: it applies generated edits to a fixture for every grammar and compares each incremental result with a parse from nothing of the same bytes.

#### One record per line

A result travels as `highlight_line_spans`: for every line of the text, one record for every span that touches the line, clipped to it (`Minga.Language.Highlight.LineSpans`). A string that runs over three lines has a record on each of them. Columns count from the start of the line, so a line's bytes describe that line's syntax input completely. A line whose highlighting did not change has the same bytes in two results, wherever an edit moved it. [PROTOCOL.md](PROTOCOL.md#0x41-highlight_line_spans) has the layout.

#### The buffer owns its syntax

A parse result is for the text of one buffer change sequence, and only the buffer process knows the text at every sequence. So the parser worker sends every output of a buffer's parse (capture names, line spans, injected regions, conceals, fold ranges, parse completion, and syntax turned off) straight to the buffer process (`Minga.Buffer.deliver_syntax/2`), and the buffer alone decides which result is current (`Minga.Buffer.Syntax`). The buffer is the single authority for a buffer's line records, injection ranges, conceals and fold ranges; the Editor holds no parse correlation and handles no parse event, only the buffer's publications. It orders results by registration generation, then by the sequence the parse read and the parse version: a result of a foreign generation, or one parsed from an older sequence than the accepted one, never changes the buffer's colors, and a result from the same or a newer sequence is never dropped ([#4562](https://github.com/getminga/minga/issues/4562)). The buffer keeps the accepted records at the sequence they were parsed from. It does not move them through its own edits: nothing in the buffer paints them, and a keystroke costs the buffer no syntax work.

Whenever a result, capture names, a completed parse, a cleared syntax or a reset changes its syntax, the buffer publishes `%BufferSyntaxEvent{buffer, syntax, deltas}` on `:buffer_syntax_changed`. `deltas` are the buffer's edits from the records' sequence to its sequence now, from its change log, or `:unavailable` when the log no longer has them. A result older than the text is therefore carried forward through the edits made while it was parsed, instead of being dropped as stale.

#### Injected regions, conceals and fold ranges come from the buffer

The injected regions of a parse (which embedded language is where), its tree-sitter conceals and its fold ranges describe the text that parse read, so the buffer takes them with the same rule as the records: only from the parse whose records it holds, before that parse completes ([#4568](https://github.com/getminga/minga/issues/4568), [#4569](https://github.com/getminga/minga/issues/4569)). The parser always sends a parse's line spans first and its completion last. It sends injection ranges only when the parse has some or has just lost them, conceals only when it has some, and fold ranges only when the language has a fold query, so a parse that completes without sending one of them has none, and its completion withdraws the ones an earlier parse sent. A new registration, an unregistration, syntax turned off and a parser restart withdraw all three.

The injected regions are not published and do not follow edits. They keep the sequence of the text they describe, and a question about the text now is answered by mapping its position back through the change log to that sequence (`Minga.Buffer.Syntax.injected_language_at/4`). Comment toggling is the only consumer: `gc` asks the buffer for the language at the first toggled line (`Minga.Buffer.language_at_line/2`), so it comments a moved embedded block with the block's own comment syntax even before the next parse of the edited text arrives. A large Markdown file can have tens of thousands of regions; the mapping costs one walk of the edits since the parse, per toggle, never per keystroke.

The buffer places the conceals in its own `:ts_conceal` decoration group. Conceals parsed from older text are carried through the edits made since, and one an edit touched is dropped; with those edits gone from the log, none is placed until the next parse. Placed conceals then follow edits like every decoration. A completed parse without conceals, syntax turned off, a new registration, an unregistration and a parser restart remove the group. Each change publishes `:buffer_conceals_changed` with only the buffer, so the Editor draws a frame when a window shows it; prettify-symbol conceals and other decoration groups are untouched.

Fold ranges are published with the records. Taking them publishes nothing at once: the parse's completion, which follows them, publishes them, so they cost no publication of their own. Each range keeps the parse it came from, so a publication of a later parse's records, whose own ranges have not arrived yet, still says which text the ranges describe. The Editor's copy of the syntax follows the ranges through each buffer change, one follower per buffer, and carries a publication's ranges through its edits to the copy's sequence as it carries the records (`Minga.Buffer.Syntax.adopt/3`). It takes them only when they belong to the publication's records, keeps its own when they come from an earlier parse or the publication cannot be aligned, and empties them when the publication has none. Every window that shows the buffer folds by the copy's ranges, so a new split or a tab switch has them at once, and a file type change shows no range of the old language: the new registration starts the copy empty. A window keeps only the user's closed folds and the ranges an extension gave it (`Minga.API.set_fold_ranges/2`), and `MingaEditor.HighlightSync.fold_ranges/2` is the one place that combines them with the parser's. When the copy's ranges change, each window showing the buffer fits its closed folds to them, matching by first and last line, and a frame draws the new fold marks (#4314). Ranges a completed parse settled close the folds they name and open the rest for good. Withdrawn ranges (a new registration such as `:reload_highlights` or a save under a new path, a parser restart, syntax off) say nothing about which ranges exist, so they only suspend the window's closed folds (`MingaEditor.Window.reconcile_folds/3`): a suspended fold is drawn open and hit by nothing, because the window's fold map holds only folds a current range names, and it follows edits until the next completed parse closes it again if it reports the same range. A tab switch fits the windows it restores the same way. The copy keeps its ranges at the last buffer change it heard, the change the windows' folds have followed, even when its line store took a publication carried further. A copy with no change to go by (the buffer's first copy, or one after eviction or an Editor restart) guesses the buffer's change at publication, and its ranges count as settled only once it hears that change, so an edit racing its first parse can suspend a closed fold but never drop it. One case keeps closed folds without a current range: evicting a hidden buffer's copy leaves its windows' closed folds in place, following edits, and the first parse after the buffer is shown again reconciles them.

#### Finding the lines that changed

The Editor keeps a presentation copy of each buffer's records in a line store (`MingaEditor.UI.Highlight`). It adopts each publication by carrying the published records through the publication's deltas to its own sequence and comparing them with its store line by line, as binaries (`MingaEditor.UI.Highlight.adopt/3`), and each line carries the revision that last changed it. A publication ahead of the copy, because a `:buffer_changed` the buffer queued before it has not reached the Editor yet, is held until the copy follows the edits up to it, and dropped if the copy passes them. A publication the copy cannot align leaves the copy as it is: it never blanks colors for lack of deltas. A publication with no records (a new registration, syntax off, a freed buffer) repaints every line without syntax. The renderer's resident build (`MingaEditor.RenderModel.Window.ResidentBuild`) keeps a cursor into that history and asks for the lines changed since the cursor. Those lines are the candidates.

For each candidate, the renderer computes the hash its rows would be painted from now and compares it with the hash its stored rows were painted from. Only rows whose hash differs are rebuilt and sent. Candidates may over-report: a store keeps only the newest stamp of each line, so a line that changed and changed back is still a candidate. They never miss a line whose records changed. The row hash is the final arbiter, so a candidate whose row would look the same costs a hash and nothing more.

#### Following edits before the result arrives

A parse result arrives after the keystroke that caused it, often after the frame that shows the keystroke. Until it arrives, the Editor paints the edited text with the records it already has, and it must never paint a line with another line's records.

So the Editor's copy follows each edit as the buffer publishes it (`LineSpans.edit/2`):

- A pure line split (an insertion that contains a line break) and a pure join (a deletion across one line break that inserts no line break) are followed exactly. Records move with their text, and a span the split cuts continues on both sides.
- Every line that an edit inserts inside a span carries a continuation record for that span, so a line typed inside a string or a block comment paints as part of it.
- An edit inside one line keeps the line's old records as a stand-in. Their columns do not shift.

This is a stand-in, not a prediction. Between an edit and its result, the edited lines are painted from the previous result carried through the edit, and a word whose text changed can keep its old color for that moment. The next result corrects it.

The copy decides nothing about which result is current. It only places what the buffer published on the text it has: a copy that has no store yet takes the publication carried to the buffer's sequence then, and skips the buffer changes up to that sequence that arrive later. Following each edit costs the Editor the same as before; each accepted result costs one publication, a copy of the buffer's syntax, and one carry over the edits made while it was parsed.

The renderer can also build a frame before the Editor has handled the buffer event that moves the store. That frame paints from the store carried through the edits it has not yet followed (`MingaEditor.UI.Highlight.following/3`), which the renderer reads from its own record of the buffer's recent edits (`MingaEditor.Renderer.EditHistory`). If those edits are unavailable, the frame paints the text without syntax records, never with another line's.

#### Injected languages

An Elixir doc string is Markdown, a Markdown file's fenced block is the language its info string names, and that block can hold its own doc strings. The parser highlights every level. Each language's `injections.scm` finds the regions it embeds; each region (or every region of one pattern that sets `injection.combined`, within one host) is an injected layer, a tree parsed over just those ranges. The parser then runs that layer's own injection query on its tree, and so on, one depth at a time, until a depth finds nothing or reaches `max_injection_depth` (8) in `zig/src/highlighter.zig`. A language injects itself only once in a row, so a Rust macro inside a macro's token tree is not another layer. One highlight builds at most `max_nested_layers` (10,000) layers at depth 2 or deeper; past that, deeper layers and those near the end of the file are left uncolored. The time budget covers every depth.

A span's `layer` is its depth: 0 for the file's own language, 1 for what it embeds, 2 for what that embeds. The painter's rule that a higher layer wins makes the innermost language win wherever two overlap, and text no embedded language colors keeps its host's color, so a doc string's prose stays the documentation color while its inline code is Markdown's. Semantic tokens sit at layer 65,535, above every depth. `injection_ranges` lists the regions innermost first, so the language at a position, which comment toggling asks the buffer for, is the first region that holds it.

A region's ranges are the content nodes of one query match (Elixir's escapes and interpolations split a string into several nodes, and they stay one Markdown document) clipped to the ranges of the layer it was found in, so a nested region never reads bytes its host left out. The query property `injection.dedent` (Minga's own) leaves out each line's heredoc indentation, as Elixir does, so a doc string in a nested module is not one indented code block; Neovim reads such a doc string as code. A layer's spans are clipped to its ranges too. `injection.include-children` is not read: a content node's whole range is injected, its children included.

Each buffer keeps its injected trees between edits, at every depth ([#4487](https://github.com/getminga/minga/issues/4487), [#4524](https://github.com/getminga/minga/issues/4524)). An edit moves them and marks the ones it touched; the next highlight keeps a tree whose language and ranges it finds again untouched and without a syntax error, and parses every other layer from nothing, never from its old tree. Ranges are positions in the document, so a nested layer that an edit did not touch is kept even when its host was parsed again. Typing in Elixir code parses no injected layer; typing in a doc paragraph parses that doc string's Markdown and the paragraph's inline Markdown. `bench/highlight_pipeline.exs` gates both counts.

Injected trees follow the outer tree: each edit is applied to them in the same order. On the next highlight, a region that no edit touched keeps its tree, but only when that tree has no syntax error, because error recovery depends on where the region starts in the file. A region that an edit touched is parsed from nothing, never from its old tree. Tree-sitter's incremental reparse is not always equal to a parse from nothing, and the inline Markdown grammar shows the difference even on input without errors ([#4509](https://github.com/getminga/minga/issues/4509)). A full parse, an edit the parser cannot apply, a stopped parse, a language change and closing the buffer discard every injected tree.

#### Text objects and symbols are asked for

A parse does not compute text object targets or document symbols. The structural motions (`]f`, `[t`, `]a` and the rest) and the symbol picker ask for them with `request_textobject_target` (0x42) and `request_document_symbols` (0x43) when the user presses the key. The buffer's `Parser.Worker` holds each request until the parser has every edit made before it, so a motion pressed right after typing sees the edit ([#4477](https://github.com/getminga/minga/issues/4477)). The Editor waits for the answer, as it does for `vif` and `%`, so keys typed after the motion apply at the moved cursor.

#### Semantic tokens are a second store

A language server can color what a grammar cannot, such as which identifiers are types and which are parameters. Its semantic tokens are a second per-line store beside the parser's (`MingaEditor.UI.Highlight.SemanticLayer`), with its own capture names. `MingaEditor.State.LSP` owns one per buffer, and the renderer attaches it to the buffer's highlight for painting. Semantic records paint at layer 65,535 (`Minga.LSP.SemanticTokens.layer/0`), above every parser layer at any depth of embedded language, so they win where the two overlap.

Tokens are requested when the language server has the text they are for, not when a parse finishes ([#4483](https://github.com/getminga/minga/issues/4483)). `Minga.LSP.Client` publishes `:lsp_document_synced` after every notification that changes the server's copy of a buffer's document: the first open, an open queued until the server was ready, the open a replacement client sends after a restart, and every change. The event names that text by buffer change sequence and carries the server's token legend. For a buffer a window shows, `MingaEditor.SemanticTokenSync` asks the buffer's primary client for tokens for exactly that text; a hidden buffer keeps its latest synced state and asks when a window shows it again. A shown buffer with no synced state recorded, as after an Editor restart while its language clients stayed up, asks its primary client to announce the document again (`Minga.LSP.Client.announce_document/2`), which sends the server nothing. The client sends the request only while the server still holds that text and otherwise answers `:stale_document`, so a request never depends on how it is ordered with changes sent by other processes. `MingaEditor.State.LSP` tracks one request per buffer by reference and change sequence, never by buffer version, which repeats after an undo. A newer synced state cancels a request still waiting, and a buffer change past the request's text settles it, so only the answer for the newest text the server holds is taken.

That answer is converted where the text lives. The Editor packs the tokens, and the buffer's process turns each token's character columns into byte columns of its line at the request's change sequence (`Minga.Buffer.request_lines/5`) and sends the packed records back as a message, so the Editor neither copies the text nor waits. A buffer that has moved past that sequence answers `:stale` and nothing is painted. The buffer sends the records before any later change, so the layer has followed every change up to that sequence and none after it, and the records are compared with the layer line by line, like a parse result: an answer repaints only the rows whose tokens changed. The layer's names only grow, so a new response leaves the parser's names and palette alone. Between responses the tokens follow edits through the same `LineSpans.edit/2`; a token on an edited line keeps its columns, off by the edit's width, until the answer. A frame whose text the layer cannot be placed on, because the edits since the layer's text are unavailable or the layer is ahead of the text, leaves the layer out of that frame and paints the parser's records alone. Tokens are dropped when no server supplies them: the primary client's synced state carries no legend, or the client that supplied them exits.

#### Replacing a buffer's content

The stores can only follow a change that arrives as an edit, so a buffer publishes even whole-text replacements as edits. A reload, an agent write the buffer adopts (`Minga.Buffer.accept_saved_content/2`), and a replacement of generated content each know the text before and after. The buffer describes the changed regions as edits (`Minga.Buffer.DocumentChange`) and publishes one edit per region, as it does for undo and redo. Text identical to the old text is no edit. When the version changed anyway, the buffer publishes one zero-width edit at the start of the document, which every consumer follows as an edit that changed nothing.

A change too large to describe, and opening another file in the same buffer, publish an unknown change instead. There is nothing to follow, so the parser's store and the semantic layer empty, the lines paint without syntax, and the next parse result and token response fill them again. The parser receives the whole text for that result.

### When the parser fails

Grammars are C code running inside the parser process, so a generated or hostile file can crash it or keep it busy forever. One such file should cost that file its colors, not the session's ([#4476](https://github.com/getminga/minga/issues/4476)).

**Knowing what the parser was doing.** Each `Parser.Worker` writes every unit of work (a buffer's parse, a request, a snippet highlight, a setup command, a closed buffer) as its own frame followed by a barrier frame: a `query_language_at` for a buffer ID that is never registered, which the parser always answers after everything written before it. `Minga.Parser.InFlight` keeps the units in the order they were written, and a barrier answer removes the oldest. The parser reads frames in order and handles one command at a time, so the oldest unanswered unit is exactly what it was doing when it died. The barrier is needed because some commands answer nothing, `request_indent` answers nothing for a missing buffer, and a command the parser cannot decode ends its frame.

**Too slow.** Every buffer parse, request and snippet highlight is written with a time budget (`Minga.Parser.Budgets`): a `set_budget` command right before the command it covers, which lasts until the end of that frame. The parser checks the budget's deadline, on a monotonic clock that stops while the machine sleeps (`CLOCK_UPTIME_RAW` on macOS, `CLOCK_MONOTONIC` on Linux), from tree-sitter's progress callbacks, which `ts_parser_parse_with_options` calls every 100 parse actions and `ts_query_cursor_exec_with_options` every 100 steps of a query's tree walk, and every 16th injected layer. Every parse and every query that grows with the document is covered: the outer tree and each injected layer, highlights, injections, injected highlights, folds, indent, text objects and symbols. Work that runs past the deadline stops, and the parser answers `budget_exceeded` in place of `parse_complete` or the request's answer. A parse writes its highlights as soon as the highlight queries finish and runs the fold query after them, so highlights never wait for folds: a parse stopped before its highlights were complete sends nothing else, and one stopped in the fold query has sent its highlights but sends no folds. Either way the worker's syntax-off signal follows on the same path and clears what the buffer took. A stopped parse drops that buffer's trees, injected trees and injection ranges, because `edit_buffer` has already patched the source the parse would have described; the worker sends a full parse next time. The parser resets its tree-sitter parser, so the next buffer's parse does not resume the stopped one, and reads the next command: no other buffer's tree is touched. Measured on the fault corpus's deep nesting, a stop lands 0 to 45 ms after the deadline. The defaults are 2 seconds for a parse and 1 second for a request or a snippet; the slowest human-written file measured, a 7,000-line Markdown fixture, takes 129 ms cold.

**What the parse budget costs large files.** A parse with all its queries runs at about 1.6 MB a second for Markdown and 4 to 5 MB a second for code on an Apple M-series laptop, so with the 2 second default a file above roughly 3 MB of Markdown or 8 MB of code, less on a loaded machine, is shown without syntax highlighting. Before budgets such a file was highlighted after blocking every buffer's parsing for seconds on every edit, and one that took more than 10 seconds was killed by the stall timer. Files above `:max_file_size` (10 MB by default) never reach the parser. To highlight larger files, raise the budget with the worker's `:parse_budget_ms` start option or the `:parser_budgets` application setting (`config :minga, parser_budgets: [parse_budget_ms: 5_000]`); the request and snippet budgets take `:request_budget_ms` and `:snippet_budget_ms`. These are not user options in `CONFIGURATION.md` yet.

**Stopped answering.** The unit at the head of that record has a stall timer: 10 seconds, or the unit's time budget plus 5 seconds when that is later, so the timer never fires on work that is still inside its budget and raising a budget raises the stall deadline of the work it covers. The 5 seconds cover how late a stop can land, freeing the stopped buffer's trees and the barrier, on a loaded machine. Once the parser reports `budget_exceeded` for the head unit it has proved it is alive, so that unit's timer goes back to the plain 10 seconds; if the parser then dies or stops answering before the unit's barrier, it is restarted plainly, because the stop was already handled. When it fires, the worker kills the parser's OS process by pid (`Minga.Parser.OsProcess`) and closes the Port. Closing the Port alone only closes stdin, which a parser stuck in an external scanner or a grammar initializer never reads again. A budget cannot stop that work: no progress callback runs inside an external scanner, inside the lexing of one token, inside a grammar initializer or `ts_parser_set_language`, or while a query compiles, so the stall timer stays. The stall timer is also the only cover for `request_match_item` (`%`) and `request_structural_nav`: they walk the tree without a query, so the parser never checks their budget.

**Syntax off.** A file the parser cannot handle loses only its own colors, the way Helix and Emacs give up on a file they cannot handle. One failure is enough evidence: a parse that runs past its budget, a parser death or stall during the file's parse, or a second parse in a row that the parser ends without `parse_complete` turns that file's registration to syntax off (`Minga.Parser.BufferRegistration`). A file with syntax off is not parsed, its requests are answered `nil` without reaching the parser, and the buffer is sent `{:unavailable, generation}`: it withdraws its syntax (`Minga.Buffer.Syntax.clear_syntax/2`) and publishes that, so the editor shows the buffer without colors rather than with frozen ones. `*Messages*` names the file once.

An edit does not turn syntax back on: every edit of a huge file would hold the parser for the full budget again. A new registration does, so reopening the file, `:reload_highlights`, changing its file type, or saving it under a new path parses it again, and so does `:parser-restart`. Eviction may drop a registration with syntax off; the next file event registers it again with syntax on.

Syntax off is a distinct signal, not an empty parse result: a parse result is accepted or dropped by the sequence it was parsed from, and the signal clears for the registration's generation whatever the sequences say. The buffer's store keeps its sequence, so its next real result is accepted by the usual rules, and the publication of a store with no records repaints every line of the editor's copy whatever edits it carries. Everything else the old parses produced goes with the syntax records: the buffer drops its tree-sitter conceals, its injected regions and its fold ranges with them, and its prettify conceals go when the editor adopts the withdrawn syntax (`MingaEditor.Handlers.HighlightHandler`), so a plain-text buffer neither folds nor hides characters because of a parse it no longer has.

**One program at a time.** Everything in this section happens inside one worker of the pool. A program that dies or stalls costs only the files registered with it: its worker sends `{:parser_crashed, index, buffers}` and, once a new program runs, `{:parser_restarted, index, buffers}`, and the editor resets the parser versions and injected regions of only those buffers. Files on the other programs keep their colors and injected regions and are not parsed again. The editor keeps a status per program and the status bar shows the worst one.

**A death during a parse.** The file's syntax is turned off and its program restarts. Every other file on that program is parsed again, and after `{:parser_restarted, index, buffers}` each of its files with syntax off is told its syntax is off. The file is not sent to the new parser, so a file that kills the parser on every parse causes exactly one restart.

**Past the budget.** Work that ran past its budget is attributed the same way, to the head of the record, but the parser lives on, so nothing restarts. A stopped parse turns syntax off for its file and the editor is told at once; the next queued buffer is admitted, and the file's waiting requests are answered `nil`. `*Messages*` says the parse took longer than the budget and how to raise it. A stopped request is answered `nil`, and a stopped snippet `:unavailable`.

**Requests and snippets.** A structural request (`%`, text objects, indent, symbols) or a snippet highlight (a hover popup, an agent chat code card, a diff review) that runs past its budget or kills the parser answers "nothing": `nil` for a request, `:unavailable` for a snippet. Nothing is remembered, so the next request for the same buffer or the next snippet with the same text is tried again. A death on one is a plain restart.

**Restarts.** Every other death, with nothing in flight or on setup such as a grammar load, is a plain restart. The worker restarts the parser after 100 ms, doubling up to 5 s between consecutive failures (`Minga.Parser.PortState`). Only a successful parse resets the backoff, so a parser that keeps dying backs off even though each restart succeeds. There is no limit on restarts, and no state disables highlighting for every file. After a restart every file on that program with syntax on is parsed again.

**A missing parser binary.** When the parser binary cannot be found, the worker schedules no retry. Subscribers are sent `{:parser_unavailable, index}`, including one that subscribes later, such as the editor at startup. The status bar shows "Parser failed" when any program cannot start, and `*Messages*` says why once: at startup and on `:parser-restart`, when every worker checks together, only worker 0 logs the warning, and a worker whose own scheduled restart finds the binary gone logs it for itself. Only `:parser-restart` tries the binary again; one that still finds no binary does the same and schedules nothing.

**Setup survives restarts.** Every worker remembers every `load_grammar` and the dynamic-grammar configuration and sends them to each restarted parser before any buffer is parsed, so buffers on a user-installed grammar keep highlighting when another file causes a restart. Only worker 0 announces a load; the other workers send it as a mirror, whose answer, loaded or failed, is not announced, so `*Messages*` names a grammar once however many programs run. A grammar loaded again after a restart is not announced again; a failure to load it again is. Setup that kills a parser is forgotten by that worker, so its next parser does not die on it.

**A closed Port.** A write that finds the Port closed attributes nothing: the Port's exit status or exit signal is still in the mailbox behind every answer the Port delivered, and the failure is attributed when that message arrives.

**Busy is not dead.** The Port opens with `busy_limits_port: :disabled`, so a burst of large frames queues instead of making the next write fail. What can queue is bounded by the worker's own admission: one parse at a time, plus the requests and snippets of callers blocked on their answers. A dead parser is reported by its exit status, or by the Port's exit signal when a write meets a parser that has just died; the worker traps exits so that signal cannot take its registrations down with it.

**Linked processes.** Trapping exits must not hide the death of a process a worker is linked to, such as the events registry partition that holds its `:buffer_changed` subscription. The worker stops with that reason, which stops the whole pool. `MingaEditor.Supervisor` is `rest_for_one`, so the frontend, renderer and Editor restart after it and the Editor registers its buffers again. Syntax off lives in each worker's registry and is forgotten, so a file that kills the parser can cost one more restart; that is rare, and it is better than a worker that silently stops parsing.

**Known limits.** When a Port fails with an exit signal (a write that met a parser that had just died), its last answers are not guaranteed to arrive before the signal. A lost barrier answer blames the unit before the one the parser died on; that can turn syntax off for the wrong file, which reopening it or `:parser-restart` turns back on. A snippet that kills the parser is not remembered, so each hover on the same hostile block costs one restart. The backoff does not space these out while a buffer is open, because the reparse after each restart succeeds and resets it to 100 ms; an agent reply that streams such a block highlights it again on every delta, restarting the parser every 100 to 200 ms until the reply finishes.

**Shutdown.** The worker's `terminate/2` runs on an orderly stop (`System.stop/1`, supervisor shutdown) and when one of its callbacks raises, and it kills a parser that still has work in flight before it closes the Port; an idle parser exits on its own when stdin closes. A BEAM that is killed outright (SIGKILL, `:erlang.halt/1`) or a worker that is killed with `:kill` runs no `terminate/2`. A parser stuck in grammar code at that moment never reads its closed stdin and keeps running until something outside the editor kills it; nothing on the BEAM side can cover that case.

---

## Buffer Architecture

Each buffer is a GenServer wrapping a gap buffer, the classic data structure used by Emacs since the 1980s. Text is stored as two binaries with a "gap" at the cursor position. Insertions and deletions at the cursor are O(1). Only the text on one side of the gap changes. Moving the cursor is O(k) where k is the distance moved, but since most movements are small (next word, next line), this is fast in practice.

```mermaid
graph TD
    subgraph Document["Gap Buffer Internals"]
        direction LR
        BEFORE["before: &quot;Hello&quot;"]
        GAP["◄ cursor ►"]
        AFTER["after: &quot;, world!&quot;"]
        BEFORE --- GAP --- AFTER
    end

    subgraph Operations["O(1) Operations"]
        INS["Insert 'X' at cursor<br/>before → &quot;HelloX&quot;<br/>after unchanged"]
        DEL["Delete before cursor<br/>before → &quot;Hell&quot;<br/>after unchanged"]
    end

    Document --> Operations

    style Document fill:#1a1a2e,stroke:#6c3483,color:#fff
    style Operations fill:#1a2e1a,stroke:#1e8449,color:#fff
```

### Byte-indexed positions

All positions in Minga are `{line, byte_col}`, byte offsets within a line, not grapheme indices. This was a deliberate choice:

- **O(1) string slicing:** `binary_part/3` with byte offsets is a direct pointer operation. Grapheme indexing requires O(n) scanning.
- **Tree-sitter alignment:** tree-sitter returns byte offsets natively. No conversion needed for syntax highlighting.
- **ASCII fast path:** for ASCII text (>95% of code), byte offset equals grapheme index. Zero overhead for the common case.

Grapheme conversion happens only at the **render boundary**, when converting cursor position to screen column. This runs only for visible lines (~40–50 per frame), which is negligible.

### Unsaved text across a crash

An editor that loses your last hour of typing to a crash or a dead battery is not an editor you trust. Every file buffer in an interactive editor keeps its unsaved text in a swap file, and the next start of the same project gives it back.

**Writing.** Five seconds after the last edit, a dirty file buffer copies its text once and hands it to a worker process. The worker writes a temporary file in the swap directory (`~/.local/share/minga/swap`, or `$XDG_DATA_HOME/minga/swap`) and the buffer renames it into place. Nothing happens per keystroke, and while you edit, the file write runs in the worker, not in the buffer process. Each stage emits a `[:minga, :swap, :write]` telemetry span (`snapshot`, `prepare`, `publish`). A buffer that an agent tool opens goes through the same path (`Minga.Buffer.ensure_for_path/3`), so an edit nobody has reviewed yet is kept the same way as your own.

**What it covers.** Auto-save (`:auto_save_delay_ms`, 1 second by default) writes the file itself one second after the last edit, so with the default settings the file is the protection and a crash loses what was typed since the last pause of 1 second. The swap file is the protection when auto-save is off (`0`) or cannot finish a save: a crash then loses what was typed since the last pause of 5 seconds. Both timers start again with every edit. [What a crash can lose](CONFIGURATION.md#what-a-crash-can-lose) has the table.

**Who writes.** Every local file buffer in a VM that runs an interactive editor (`Minga.Session.buffer_swap_dir/0`), including a new buffer that gets its file name later with `:w name`. A headless editor, a benchmark, a storyboard run and a gateway-only runtime write no swap files, because nothing would recover them and a later real session would "recover" text that no user typed.

**Who owns a swap file.** Recovery leaves a swap alone while the run that wrote it is alive. Each swap file records a `Minga.Session.Instance`: the process id and the start time the OS reports for that process. Another running process owns the record only if both match, and a zombie process owns nothing. Everything else is the text of a run that is gone, and is eligible for recovery (`Minga.Session.Swap.owner_alive?/2`).

**When a swap file leaves the disk.** A swap file is the only copy of its text, so it is removed in these cases and no others:

- the buffer is saved or closed;
- you quit, with or without saving (`:q`, `:qa!`, `:cq`, the quit prompt, the native quit): a quit is your decision about every open buffer, so `Minga.Buffer.release_swaps/1` removes this run's swap files before the VM stops;
- a buffer takes the text over at the next start and has written its own swap file (`Minga.Buffer.adopt_recovered_text/3`; this one write runs in the buffer process, once per recovered file);
- a startup scan finds that the file on disk already holds the same text.

A crash, a `kill`, a lost frontend or a power cut is not a decision, so the swap files stay. A swap file is never removed for its age, and a swap whose file no longer exists is still recovered into a buffer for that path.

**Recovery.** Opening a project picks up where the last run stopped in one step (`MingaEditor.Session.Recovery`, applied by `MingaEditor.Handlers.SessionRestore.resume/2`): the saved session comes back first, then each swap file's text goes into its buffer, and one notice says what was restored and what was recovered. Only the swap files of the opened project are recovered, matched by canonical path so a symlinked project root finds them. A file of another project that the saved session reopens gets its unsaved text back too, because the session brings that file to the screen. An editor started on one file (`minga lib/foo.ex`) recovers that file only. Unsaved text of another project is never recovered into this one: it stays on disk, a `*Messages*` line says how many files are waiting, and `Minga.Session.recoverable_projects/1` lists where.

**Recovered text is shown, not saved.** A buffer that takes recovered text is unsaved, and auto-save leaves it alone until you edit or save: otherwise the text would be written over the file a second after it appears.

**Nothing waits unseen.** `SPC q u` lists every swap file whose text is waiting: text of another project, of a project whose directory is gone, or text that was held back. Each row names the project and the file, when the text was written and how many lines differ. Selecting a row puts the text into a buffer for its file, even when the file or its directory no longer exists. The act menu (`⌃.`) also offers to discard it, after a prompt that names the file, says how many lines go, and says that it cannot be undone (`MingaEditor.UI.Picker.UnsavedTextSource`).

**Newer text is never replaced unasked.** A buffer that already has unsaved changes refuses recovered text. A file that was written after its swap holds newer text than the swap, so that swap is held back: it stays on disk, a `*Messages*` line names the file, and the list above is where you recover or discard it.

**A buffer that crashes while the editor keeps running** writes its swap from `terminate/2` and announces `:buffer_crashed`. The editor reopens the file with the text (`MingaEditor.Session.CrashRecovery`), and the new buffer owns the same swap file. The same holds without the editor's help: a buffer that starts for a file whose crashed buffer left a swap in this run takes that text when it starts, so a later edit, close or quit never destroys text that nobody has seen.

---

## Git Integration

Git awareness runs as a lightweight per-buffer process (`Minga.Git.Buffer`) under `Buffer.Supervisor`. When the editor opens a file that lives inside a git repository, it spawns a `Git.Buffer` that:

1. Detects the git root via `git rev-parse --show-toplevel`
2. Fetches the HEAD version of the file via `git show HEAD:<path>`
3. Splits both the HEAD version and current buffer content into lines
4. Diffs them in pure Elixir using `Minga.Core.Diff.diff_lines/2`, with direct hunks for empty sides and Myers comparisons otherwise
5. Produces a hunk list and a sign map (line number → `:added` | `:modified` | `:deleted`)

The sign map feeds the gutter renderer. Each line gets a 2-character sign column showing `▎` for added/modified lines and `▁` for deleted lines. Diagnostics never take the sign column: they are underlines in the text and, on macOS, marks on the scrollbar, which the gutter command carries as the document's diagnostic overview (`docs/GUI_PROTOCOL.md`, 0x7B).

Git paths resolve filesystem aliases before deriving the repository-relative path, so a symlinked project does not turn a tracked file into an apparent new file. New and removed files bypass Myers entirely: their single addition or deletion hunk takes linear work instead of building a quadratic diff workspace.

This design avoids shelling out to `git diff` on every keystroke. The diff runs entirely in-memory against cached base content. Git commands refresh the base at buffer open, save, and explicit git operations. This matters for AI agent scenarios where edits arrive in rapid bursts.

When a hunk is staged, the `Git.Buffer` re-fetches HEAD content to rebase its diff. Reverting a hunk splices the original lines back into the buffer content.

The `Git.Buffer` processes are supervised under `Buffer.Supervisor` alongside the buffer processes themselves. If a git buffer crashes, it doesn't affect editing. The gutter simply stops showing signs for that buffer until the process restarts.

---

## What This Enables

The two-process, isolation-based architecture isn't just about resilience. It opens up possibilities that traditional editors can't easily achieve:

### Runtime customization: the Emacs inheritance

One of the most powerful things about Emacs is that it's a living, mutable environment. You can change any behavior at runtime (redefine a function, tweak a variable, override a keybinding) and the editor adapts immediately without restarting. This is what makes Emacs endlessly customizable: the editor isn't a fixed binary, it's a runtime you reshape while you use it.

Minga inherits this philosophy through the BEAM. Every component in the editor is a running process with mutable state. You can reach into any process and change its behavior at runtime, not by patching global variables, but by sending it a message that updates its state.

**This is the key insight: BEAM processes are living, isolated environments with their own state.** Each buffer process carries its own configuration. You don't need a global settings dictionary with special "buffer-local override" lookup chains. You just change the state inside that buffer's process. Global config stays untouched. Other buffers stay untouched.

```elixir
# Change tab size for just this one buffer, at runtime
Buffer.Process.set_option(buffer_pid, :tab_size, 2)

# The buffer process updates its own state. That's it.
# No global config mutated. No other buffers affected.
def handle_call({:set_option, key, value}, _from, state) do
  {:reply, :ok, put_in(state.options[key], value)}
end
```

This maps directly to how Emacs buffer-local variables work, but with stronger guarantees. In Emacs, buffer-local variables are a layer on top of a global symbol table, and the interaction between `setq`, `setq-local`, `make-local-variable`, and `default-value` is notoriously confusing. In Minga, the separation is structural: each process *is* its own namespace. There's no mechanism for one buffer to accidentally mutate another's state because processes don't share memory. The isolation isn't a convention you have to follow. It's enforced by the VM.

The natural resolution order for any setting:

```
Buffer.Process state     (highest priority: runtime overrides for this buffer)
    ▼ falls through to
Filetype defaults       (conventions, e.g. Go uses tabs, Python uses 4 spaces)
    ▼ falls through to
Editor global defaults  (user's base config: tab_size, theme, scroll_off)
```

Each layer lives in a different process. Setting a buffer-local override is a message to that buffer's GenServer. Setting a filetype default updates the Filetype.Registry process. Changing a global default updates the Editor process. No locks, no synchronization, no invalidation callbacks. Just processes with state and a clear lookup order.

This extends beyond simple options. Keybindings, mode behavior, auto-pair rules, highlight themes: anything that lives in process state can be customized per-buffer at runtime. Open a Markdown file and want different keybindings? That buffer's process holds its own keymap overlay. Working in a monorepo where one subdirectory uses different formatting? Those buffers carry their own formatter config. The process model makes "buffer-local everything" the default architecture, not a special case bolted on later.

The BEAM can replace running code, but Minga deliberately does not use that capability for extension or user-module updates. Runtime disable and restart keep admitted modules resident, while changed source activates only in a fresh Minga OS process. This trades ad hoc same-VM replacement for one artifact owner and predictable callback cleanup.

### Code updates

Configuration data can be re-evaluated in the running editor, but compiled user modules and extension artifacts belong to the current BEAM generation. Editing either source makes config reload report that a restart is required. Git extension updates are staged on disk for the next process and never replace active code.

### Distributed editing

BEAM processes can communicate across machines transparently. Two Minga instances could theoretically share buffers over the network using the same GenServer protocol they use locally. This is how Erlang was designed to work.

### Plugin isolation

Future plugins will run as supervised BEAM processes. A misbehaving plugin is confined to its own process tree. It can't corrupt buffer state, block your input handling, or interfere with other plugins, because it doesn't share memory with any of them. If it fails, its supervisor restarts it and you see an error message instead of a degraded editing experience.

### Agentic AI integration

AI coding agents (tools like Claude Code, Cursor, Aider, and Copilot) work by spawning external processes: LLM API calls, shell commands, file rewrites, tool invocations. These processes are inherently unpredictable. API calls time out. Shell commands hang. File operations conflict with what you're editing. An agent might try to write to a buffer you're actively modifying.

In a traditional editor, these workloads fight for the same event loop as your typing. A long-running API call can cause UI jank. Concurrent buffer modifications create race conditions. And you have limited visibility into what the agent is actually doing at any moment.

Minga's architecture was *designed* for exactly this kind of workload:

- **Each agent session runs as its own supervised process tree.** Agent processes are separate from buffers, other sessions and the editor core. Local sessions in the same project share its real files.

- **The BEAM's preemptive scheduler prevents CPU starvation across processes.** ✅ The scheduler guarantees every process gets CPU time. But the Editor is a single mailbox: a synchronous call or long-running callback inside it delays every later key and frame until it returns. The Watchdog's stall sampler reports these waits at runtime.

- **Process monitoring enables real-time observability.** ✅ The editor monitors agent processes and reflects their status in the UI: running, waiting for API response, applying changes, failed. You can inspect an agent's state with `:sys.get_state(agent_pid)` without stopping it.

- **Concurrent agents are free.** ✅ Want to run a code review agent on one buffer while a refactoring agent works on another? Those are just processes. The BEAM was built to run millions of them. There's no thread pool to tune, no async runtime to configure, no event loop to worry about blocking.

- **Each file has one write owner.** The editor and native provider use `MingaAgent.ProjectView.direct/1`. Reads see unsaved buffer text when available. After approval, the buffer checks the revision, parks the request while user edits are unsaved, and atomically writes the file and its attributed edit. This works even without an open window; the turn takes a lease on the buffer it writes.

- **Commands see the project on disk.** Shell commands, builds and tests share the project's working tree and its build directories. The command runner takes the project root separately from its working directory, which can be a subdirectory. A multi-file tool writes one buffer at a time and reports partial completion rather than rolling back earlier files.

- **Review tracks authorship.** A per-file checkpoint persists unreviewed changes and the project's derived review index includes unopened files. Keep updates the record without writing the file; Reject writes the result of removing Minga's edit while preserving the user's work. Quitting does not gate or discard these live writes.

Most editors are trying to retrofit agent support onto architectures that assumed a single human operator making sequential edits. Minga's process model treats "external thing wants to modify a buffer" as a first-class operation, because that's literally how the editor itself works internally. See [Buffer-Aware Agents](BUFFER-AWARE-AGENTS.md) for the design rationale and prior art analysis.

### Concurrent background work

LSP communication, file indexing, git operations: these run as separate BEAM processes without blocking the editor. The BEAM's preemptive scheduler ensures no single process can starve another of CPU, even under heavy load. This is qualitatively different from async/await in single-threaded runtimes. However, the Editor GenServer is still a single sequential mailbox; a blocking call inside it stalls input until it returns. The Watchdog's stall sampler detects and reports these cases.

---

## Semantic render and command path

Render and command code does **not** branch on `Capabilities.gui?`. Every live frontend (the macOS GUI and the Go TUI) advertises `semantic_ui` in its `ready` handshake and takes a single semantic path: the BEAM builds a semantic render model (`Chrome.GUI`, `Layout.GUI`, the `RenderModel.UI.*` builders) and the frontend renders it natively. There is no cell path left to branch against.

Historical note (recorded 2026-10-29): #2223 removed the legacy Zig cell-grid TUI, leaving Zig as parser infrastructure. #2235 deleted the BEAM-side cell chrome/layout builders (`Chrome.TUI`, `Layout.TUI`, `tree_renderer.ex`, and `sidebar_renderer.ex`). #2236 removed the cell renderer from `picker_ui.ex` while retaining its picker orchestration API (`open/3`, `handle_key/3`, `close/1`, `refresh_items/1`, and `update_picker/2`); the semantic `RenderModel.UI.PickerBuilder` consumes that state. `ProtocolGUI.encode_gui_*` remains only as a byte-for-byte parity oracle, not a path for adding shared chrome.

Historical note (recorded 2026-10-29): #2113 established the Semantic UI cross-frontend inventory. Changes to chrome model fields must reach both the macOS SwiftUI client and the Charm/Go TUI, including schema, adapter, decoder, and rendering coverage.

**The predicate is `Capabilities.semantic_ui?`, not `gui?`.** `gui?` (true only for `frontend_type: :native_gui`) remains available for genuinely native-window-only concerns that are not render/command dispatch: native-renderer config (line spacing, cursor animation), GUI defaults (absolute line numbers), the native-window title, GUI-only key bindings, and the GUI settings-panel config push. Do not use `gui?` to gate semantic chrome or semantic-capable features (e.g. the BEAM observatory, which the Go TUI renders), or you will strand the Go TUI.

**Command dispatch is single-path.** Shared chrome commands (bottom panel, message tray) live directly in their command module with no `Commands.Foo.GUI` / `Commands.Foo.TUI` submodules and no `Frontend` behaviour. The chrome and layout builders call `Chrome.GUI` / `Layout.GUI` unconditionally.

---

## Design Principles

These guide what we build and how:

- **GUI-first, TUI-capable.** Design for native GUI frontends (Swift/Metal, GTK4) first. The TUI is a capable fallback, like Emacs's terminal mode, not the primary target.
- **Fault tolerance over speed.** The BEAM's supervision model means crashes are recoverable events, not catastrophes.
- **Process isolation.** Editor and renderer processes own their mutable state independently. The renderer may publish immutable interaction data through a protected ETS table with one writer and generation-scoped readers. Renderer failure invalidates those readers; it never transfers editing authority. Frontends remain separated from the BEAM by the protocol.
- **Vim grammar, modern UX.** Modal editing with discoverable leader-key menus.
- **Elixir for logic, platform-native rendering.** The BEAM handles everything a text editor needs to think about. Swift/Metal, Go/Bubble Tea, and the planned GTK4 frontend handle everything a display needs to draw; Zig is parser infrastructure, not a display.
- **Test everything.** Property-based tests for data structures, snapshot tests for UI, integration tests for the full pipeline.
- **Convention over configuration.** Minga ships working defaults for everything: theme, keybindings, tab width, formatters, LSP servers. A fresh install with no config file should feel like Doom Emacs on day one. Your `config.exs` is a diff, not a manifest; it contains only what you've changed. Defaults are inspectable (`:set` shows current values, `SPC h k` shows bindings and whether they're defaults or overrides) and never hidden so deep that users can't find them.
- **Core vs. extension.** If a Doom Emacs user installs Minga with zero configuration, would they expect this feature to work? If yes, it ships built-in. If it's a power-user addition, a niche workflow, or a matter of taste, it's an extension. Built-in features that touch only public APIs should be architected as if they were extensions (clean boundary, no internal coupling) so extraction is possible later. See `docs/AUTHORING_EXTENSIONS.md` for the full philosophy.

---

## Three-Namespace Architecture

Minga's Elixir code is split into three namespaces that enforce dependency direction at the module level. Dependencies flow downward only: Layer 0 never imports from Layer 1 or 2, Layer 1 never imports from Layer 2.

```
Layer 0: Minga.*          (pure foundations + stateful services)
Layer 1: MingaAgent.*     (AI agent runtime)
Layer 2: MingaEditor.*    (editor presentation + orchestration)
```

This isn't just organization for readability. A credo check (`Minga.Credo.DependencyDirectionCheck`) enforces these boundaries at compile time. Every `mix credo` run catches violations.

Reach checks runtime effects separately from dependency direction. Its `.reach.exs` policy rejects classified side effects in the pure foundations and in explicitly listed Agent contracts. Use Erlang iodata primitives for byte conversion and sizing in these modules; Reach classifies the entire Elixir `IO` module as I/O. Unknown calls are not proof of purity. The policy explicitly rejects calls to `Minga.Log` from these modules, even when Reach cannot infer the effect.

**Layer 0 (`lib/minga/`)** contains everything the editor needs to function as a runtime: buffer management, language detection, config system, events, LSP client, git operations, project management, and the parser protocol. These modules have zero knowledge of how information is presented to users.

**Layer 1 (`lib/minga_agent/`)** contains the AI agent runtime: session management, tool registry and execution, the API gateway, and the live project view. Agent code depends on Layer 0 (it reads buffers, uses events, calls into the config system) but never imports from MingaEditor.

**Layer 2 (`lib/minga_editor/`)** contains the editor UI: the Editor GenServer, rendering pipeline, the Traditional shell, input handling, themes, and all presentation logic. This layer consumes everything from Layers 0 and 1.

The practical benefit: `Minga.Runtime.start/1` boots Layers 0 and 1 without any frontend. Agent sessions run, tools execute, buffers exist, all without a single pixel rendered. External clients connect through the API gateway and interact with a fully functional runtime.

## MingaAgent Internal Levels

Historical note (recorded 2026-10-29): epic [#2075](https://github.com/getminga/minga/issues/2075) introduced the second dependency map inside the agent platform. The top-level namespace rule still applies: `MingaAgent.*` must not depend on `MingaEditor.*`. The internal rule answers a more specific question: when provider, tool, MCP, and UI integrations become optional packs, which agent modules are safe to import from which other agent modules?

Dependencies flow downward only:

```
Agent Level 0: contracts, value types, and safety interfaces
Agent Level 1: runtime services, registries, and core safety execution
Agent Level 2: bundled integrations, adapters, and agent presentation surfaces
```

**Agent Level 0** contains pure contracts and payloads. These modules define shapes and safety interfaces but do not start processes, look up extension contributions, read credentials, execute tools, or render UI. Current examples: `MingaAgent.Provider`, `MingaAgent.Provider.Spec`, `MingaAgent.Tool.Spec`, `MingaAgent.Event`, `MingaAgent.Message`, `MingaAgent.ToolCall`, `MingaAgent.TurnUsage`, `MingaAgent.Redaction`, `MingaAgent.Hooks.*Payload`, `MingaAgent.MCP.ServerConfig`, `MingaAgent.MCP.Tool`, `MingaAgent.RuntimeState`, `MingaAgent.Subagent.Handle`, `MingaAgent.ToolApproval.Preview`, `MingaEditor.Agent.SlashCommand.Command`, the contributed model route contract `MingaAgent.InferenceRoute` with its values `InferenceRoute.Spec`, `InferenceRoute.Model`, `InferenceRoute.ConversationRef`, `InferenceRoute.Status`, `InferenceRoute.Reporter`, and the request and response values (`Request`, `Message`, `ToolCall`, `ToolDeclaration`, `Options`, `Credential`, `Response`, `Event`, `Usage`), and the compile-time declaration DSL in `Minga.Extension.Agent`.

`MingaAgent.Tool.Output` and its nested modules are also Agent Level 0. They represent completeness, selected ranges, source revisions, retained references, and image attachments without reading files or contacting a store. Tool calls, events, hooks, and snapshots carry these same facts.

**Agent Level 1** contains core runtime services and source-owned safety boundaries. These modules may depend on Level 0, but they must not depend on bundled packs or presentation modules. Current examples: `MingaAgent.Session`, `MingaAgent.SessionManager`, `MingaAgent.SessionMetadata`, `MingaAgent.SubagentContext`, `MingaAgent.Supervisor`, `MingaAgent.Runtime`, `MingaAgent.Config`, `MingaAgent.ContextArtifact`, `MingaAgent.Retry`, `MingaAgent.ProviderRegistry`, `MingaAgent.InferenceRouteRegistry`, `MingaAgent.Providers.Native.InferenceRouteStream`, `MingaAgent.Providers.Native.InferenceRouteRequest`, `MingaAgent.Providers.Native.InferenceRouteResponse`, `MingaAgent.ProviderResolver`, `MingaAgent.Tool.BundledSources`, `MingaAgent.Tool.Context`, `MingaAgent.Tool.Registry`, `MingaAgent.Tool.Executor`, `MingaAgent.ToolRouter`, `MingaAgent.ProjectView`, `MingaAgent.Credentials`, `MingaAgent.Hooks.Dispatcher`, `MingaAgent.Hooks.Registry`, `MingaAgent.MCP.Registry`, `MingaAgent.MCP.ServerRegistry`, `MingaAgent.Skills.Registry`, `MingaAgent.EventLog`, `MingaAgent.Gateway.*`, `MingaAgent.RemoteAPI`, `Minga.Extension.CodeLease`, and the extension-facing runtime facade `Minga.Extension.AgentAPI`.

Retained output has a separate `MingaAgent.ArtifactSupervisor` subtree with a `:rest_for_one` strategy: the durable `ArtifactQuota` owner starts before the unique record registry and the dynamic store supervisor. `ArtifactStores` opens one `ArtifactStore` per durable session record on demand. Each store owns its private blobs, indexes, integrity proofs, delivery records, and pins; quota admission precedes storage growth. Session or store process exit is not data expiry. See [Session recovery](SESSION-RECOVERY.md) for retention, explicit deletion, and recovery failure semantics.

**Agent Level 2** contains code that adapts the core runtime into a concrete integration or user-facing agent surface. Current examples live under `MingaEditor.Agent.*`, including `MingaEditor.Agent.UIState`, `MingaEditor.Agent.Events`, `MingaEditor.Agent.View.*`, `MingaEditor.Agent.DiffReview`, `MingaEditor.Agent.DiffSnapshot`, `MingaEditor.Agent.SlashCommand`, and `MingaEditor.Agent.SemanticUI.Registry`. Bundled integration examples now include `MingaAgent.ToolPacks.ReadOnly`, which contributes `find`, `grep`, `list_directory`, and `fetch_url` through the source-owned tool registry, and `MingaAgent.ToolPacks.LSP`, which contributes diagnostics, navigation, symbol, rename, and code-action tools while the core LSP services keep owning workspace state. `MingaAgent.ProviderPacks.Native` contributes the existing `native` provider declaration through the source-owned provider registry as `{:bundle, :native_provider}` while `MingaAgent.Providers.Native` keeps turn orchestration, retry, cost, compaction, approval, tools, and event normalization. `MingaAgent.Providers.Native.ReqLLMAdapter` remains the ReqLLM seam inside that native provider: it owns request options, model/provider translation, stream decoding, and ReqLLM message compatibility. A contributed model route enters through one adapter clause on `provider: :contributed`; the route only supplies streams, and its differences live as data in `ModelSelection.Policy`. `InferenceRouteRequest` and `InferenceRouteResponse` translate between ReqLLM values and the route's Minga-owned `Request` and `Event` values, so no ReqLLM type crosses the route contract. See [Model routes](EXTENSION_API.md#model-routes). Semantic agent UI packs contribute existing `Minga.RenderModel.UI.*` values through the source-owned semantic UI registry, so render and input hot paths read cached render-model data instead of extension callbacks. Git/MCP packs are target Level 2 modules as they are extracted by later #2075 child tickets. Today, several mutating built-in tools remain Level 1 until their context-bound execution boundaries land.

The custom Credo check `Minga.Credo.DependencyDirectionCheck` enforces both maps. It flags Agent Level 0 references to Level 1 or 2 and Agent Level 1 references to Level 2. The check intentionally uses prefix lists so later extraction tickets can move a module group from Level 1 to Level 2 without rewriting the check.

Safety-critical ownership does not move to optional packs. Credentials, approval, plan-mode refusal, retry, cost, compaction, session orchestration, event and message types, `MingaAgent.ToolRouter`, changesets, buffer forks, edit boundaries, and extension callback code leases stay in Level 0 or Level 1.

### Agent conversation persistence and recovery

`MingaAgent.Session` is the sole writer of a session's lossless ReqLLM continuation and its separate display transcript. Native providers receive an immutable `MingaAgent.Session.Request` snapshot and return a versioned outcome; they do not own a second mutable conversation. `MingaAgent.SessionStore` persists the completed continuation boundary, display entries and their stable identities, branches, pins, usage, provider selection, and memory snapshot together. Display-only transformations such as collapsing thinking do not alter the next request.

`MingaAgent.Session.Transcript` is the pure canonical display-source owner. Active
order lives only in an Erlang `:array`; derived ID/tool occurrence indexes preserve
source-order targeting (including all duplicate tool-call occurrences). Each entry
carries creation, content and latest-change revisions. A `:gb_trees` index stores
one latest-revision/ordinal key per live entry, with no old payload journal.
Append, streamed-tail replacement and targeted updates use indexed paths.

`Session.transcript_since/2` is one atomic source query. `:snapshot` returns ordered entries and full pin membership. An equal cursor returns `:unchanged` without entry traversal. An older same-generation cursor returns `Transcript.Changes` with coalesced current affected entries in ordinal order. Creation revisions distinguish appends from existing-entry revisions. Collapse and preview changes do not advance content revisions.

The delta carries only the latest pin fact for each affected active ID. It includes unpins and a positive fact when a previously pinned ID first becomes active. A new ID without a fact starts unpinned. The revision index seeks past older pin records instead of scanning the unchanged membership. Reset drops the pin index; the replacement snapshot includes the canonical pins. Usage and timestamp retain separate change flags.

Entry discovery costs O(log M + K), with O(K log K) ordering and O(K log M) indexed fetches for K changed entries in M retained entries, plus processing of changed payloads. Discovery of Q pin facts costs O(log M + Q). Explicit snapshot and list queries for providers, persistence and frozen branches remain O(M).

The Session runtime supplies a nonce to the pure constructor. Structural branch,
compaction, restore/load and clear/reset transitions advance an exact generation
and revision, including load into the same PID. Foreign, reset and future cursors
return named reset outcomes with a replacement snapshot; malformed cursors are
rejected. GenServer exits and timeouts propagate normally. Runtime cursors and
indexes never enter durable serialization.

The Editor owns one derived transcript projection per workspace. A weighted binary tree keeps source order, visible line counts and the pinned prefix; a stable message ID locates its source ordinal. Each leaf stores its own line classification and styled content. An ordinary update copies only paths for the changed entries and pin facts. It does not classify or style unchanged entries. An unpinned reading position stays with the same entry and local line when surrounding entries change.

The Editor installs `Transcript.Changes` and its cursor together without a second Session read. It never waits on the Session for them: a stream batch or a committed message change sends one read with `:gen_server.send_request/2`, and the Session answers into the Editor's mailbox (`MingaEditor.Agent.TranscriptSync`). One read is out at a time; asks that arrive meanwhile mark it dirty, so a burst of batches costs one more read when the reply lands. A reply installs only while its Session is active, no arrival is pending and the projection still sits at the cursor the read started from; otherwise it is dropped. A reply dropped because the cursor moved is read again; for a Session the user left, or one still arriving, the switch or the arrival owns the next read. A replacement carries the changed-file counts and an invalid cursor answers with a reset, so one read is always enough. Ordered tab arrival uses the same update path. A reset installs one replacement and retires actions offered by the previous generation. If a Session is unavailable, the workspace continues to publish its last good transcript without live row controls. The connection notice and transcript are independent, so a reconnect to the same installed projection does not reset its presentation identity. Theme changes restyle the installed display without querying Session. Remote sessions still use explicit full reads. This index does not change the frontend wire format.

A composer send and a stop use the same rule (`MingaEditor.Agent.TurnRequest`). The Editor sends the request with `:gen_server.send_request/2` and keeps one record per request, bound to the workspace it was pressed in. While a send is out, that composer counts the pressed text as taken, so a later press waits in line behind it and never sends the text again. The answer is applied to that composer in front or in a background tab: a send that went removes only the text it took, and a refused send keeps the text and reports the reason. The request monitors the Session, so a Session that exits ends the send with its text kept. A Session on another node is asked by a worker under the effect scheduler.

The Session does not wait for its provider either. Before a turn starts, the native provider must fit the model's fixed instructions and tools into its context, and for the Apple on-device model that means counting tokens in a helper process that takes seconds to start. The provider counts in a monitored process of its own, one per prefix, and keeps the result. It starts the count when a driver attaches, so a first message normally finds it ready. A composer send that arrives while the count is running is admitted, not refused: the provider answers `{:pending, token}`, the Session records the send (`TurnExecution`'s `:admitting`) and reports the turn as working, with the stop and queue targets the turn will carry, and the Editor's request stays out. When the provider reports `{:prefix_preview_ready, token, reply}`, the Session starts the turn and answers `{:sent, queue_target}`. The Editor installs that target before it runs a press that waited behind the send, so a second press queues into the new turn even when the Session's own target event arrives later. Stop during admission answers the send as stopped and keeps the draft; the count goes on, so the next send finds it. A count that fails, or does not finish within 20 seconds, ends the admission with the Session in its failed state, the draft kept, and one line that says to try again. Synchronous callers (`Session.send_prompt/2`, used by other clients) still wait, for at most 3 seconds, and are then refused while the count continues.

The retained transcript does not cross the Editor-to-Renderer boundary inside the render intent. Each submission carries a `MingaEditor.Renderer.TranscriptUpdate`: a seed of the keyed display, an unchanged marker, or the exact ordered display changes since the revision last sent to that renderer process. The Editor computes the changes by comparing its last submitted projection with the current one; shared tree paths compare by identity, so a one-entry update inspects one path. `Renderer.Server` admits every update in mailbox order, before frames are coalesced, into a disposable resident root (`MingaEditor.RenderModel.UI.AgentChatResident`). Each frame attempt carries the immutable root for its own revision, so a superseding composer frame still shows a superseded transcript change, and a retried attempt keeps its own rows and controls. The root keeps cached exact wire weights in an indexed sequence, so the byte-capped newest suffix is one descent, and only changed entries and exactly affected approval or retained-output rows are converted and sized. An update with the wrong identity or revision is rejected without mutation; the renderer keeps its last good root and asks the Editor for a seed. A frontend recovery resets only the frontend's committed base and re-emits from the existing root without a Session query. The GUI adapter still enumerates and encodes the selected resident suffix; making that sparse is a separate wire change.

Each branch snapshot retains both model messages and display-boundary identities. Switching branches restores both values, so later branches cannot inherit boundaries from another branch. Legacy display-only records remain unchanged until an explicit import; the importer reconstructs only portable user and assistant text, records `:legacy_reconstructed` provenance, and omits unavailable attachment data rather than fabricating it. Tool calls and system entries remain readable in the preserved display record but do not become model history.

Tool recovery is a separate effect protocol, not a second conversation log. Persistent sessions checkpoint the exact assistant tool-call group before execution, save each call's admission before dispatch, and save the exact result before reporting completion. An admitted call without a saved result is indeterminate after restart and is never replayed automatically. Non-persistent sessions retain these checkpoints only in Session memory and have no restart guarantee. EventLog receipts remain audit evidence; they do not replace the Session-owned continuation.

Managed restart is a generation boundary for admitted native effects. `SessionManager` monitors each attached provider and its admitted tool workers, and does not start a replacement Session until both the provider and all registered workers exit. Native providers also drain and await their workers before an orderly exit, so a recovered Session cannot classify an effect as interrupted while the old effect is still running.
See [Session Recovery](SESSION-RECOVERY.md) for the save, restart, interruption, and explicit legacy-import behavior.

Ordinary and retained Agent shell output use the same demand-driven byte transport. `MingaAgent.Tools.Shell.OutputReader` grants one bounded read from a private FIFO at a time. Retained output waits for `ArtifactStore` to admit the previous bytes before requesting more.
The FIFO reader never starts or signals the command. The operation's linked Port owns a native helper that keeps the process-group leader's identity until the FIFO reader confirms EOF and the shell has exited.
Timeout or loss of the controlling Port stops the process group with TERM followed by KILL. This does not contain descendants that deliberately leave the group.
Quota, storage, reader and deadline failures retain only the durably admitted prefix and report an incomplete capture.
See [Remote Agents](REMOTE_AGENTS.md#recover-complete-shell-output) for paged retrieval after compaction and session reload.

### Extension lifecycle, artifact, and callback ownership

Every declared extension has one stable `Minga.Extension.Instance` mailbox that serializes eager start, lazy or deferred activation, stop, failure rollback, runtime exit, restart, and unload. The runtime child PID is an observed implementation detail. `Minga.Extension.Registry` is only the compatible declaration and status projection: `Instance` publishes the current PID, status, module, manifest, and error from its tagged phase, while callers never consult registry lifecycle fields to decide the next transition. `Minga.Extension.Supervisor` remains the compatible public facade for bulk prerequisites and the existing start, stop, list, and deferred APIs, but routes individual lifecycle requests to the Instance without caller-side restart polling or retries.

Each `Minga.Extension.Root(name)` is a `rest_for_one` supervisor whose first child is a local `Minga.Extension.RuntimeSupervisor(name)` and whose second child is the permanent Instance. The runtime supervisor handles child mechanics only. It forces every runtime child spec to `:temporary`; the Instance preserves and interprets the extension's original `:permanent`, `:transient`, or `:temporary` restart policy exactly once. Runtime exits arrive through the Instance monitor, so replacement publication and restart telemetry are event-driven. If an Instance crashes, its replacement may adopt only the sole child of its own local runtime supervisor. If that supervisor crashes, `rest_for_one` stops the old Instance and starts a new Instance against a new empty runtime supervisor.

The lifecycle order is explicit and owned rather than inferred from registry snapshots:

| Transition | Owner | Order |
|---|---|---|
| Start, eager or lazy | `Minga.Extension.Instance` | prepare or reuse the admitted artifact; remove any lazy stub; validate options and run `init/1`; start the temporary runtime child; register source-owned contributions and callback leases; publish `:running`; acknowledge callers |
| Failed start | `Minga.Extension.Instance` | publish `:stopping`; quiesce callback admission and drain leases; ask the Editor finalizer to cancel source work; run source-filtered unload callbacks when a token exists; terminate any runtime child; remove contributions once; publish `:load_error`; acknowledge with the original diagnostic or cleanup wrapper |
| Explicit stop or source disable | `Minga.Extension.Instance` | publish `:stopping`; quiesce and drain leases while Editor effect cancellation runs; run unload callbacks; close unload admission; terminate the runtime child; remove contributions and callback registrations once; publish `:stopped`; acknowledge waiters |
| Terminal runtime exit | `Minga.Extension.Instance` | interpret the declared restart policy; either start one replacement child and publish it, or run the same quiesce, finalization, cleanup, and terminal publication order with distinct normal-exit or crash diagnostics |
| Config reload | `MingaEditor.EffectScheduler`, then `Minga.Config.Loader` | serialize one typed reload effect; reject changed user-module or extension source; ask every Instance to stop; reset config-owned registries; re-evaluate data declarations without recompiling resident modules; ask the same Instances to start from admitted artifacts; apply one Editor outcome |
| Git update and rollback | `Minga.Extension.Updater` | stage the accepted checkout for the next OS process; restore the previous checkout if staging fails; emit restart-required state; never stop, compile, or replace the active artifact |

`Minga.Extension.ContributionCleanup` is the only upward-dependency seam for source cleanup. It removes core registries directly and invokes registered higher-layer cleanup callbacks without enumerating extension manifests a second time. `MingaEditor.Extension.SourceFinalizer` is retained only as that layer-safe Editor endpoint adapter. It owns no lifecycle state: the Instance owns correlation and ordering, while the adapter casts a request to the Editor, waits outside the Instance mailbox, and returns the acknowledgement to the Instance-owned bounded transition worker.

Source resolution, artifact identity, and runtime admission are separate boundaries. Module, Hex/application, and bundled trusted-application declarations adopt verified resident application inventories. Resolved Git and path declarations compile from bounded immutable snapshots, and deterministic JSON is the fallback only when a path contains no Elixir source. All paths converge on one immutable current-generation artifact containing the module, manifest, owned modules, normalized child spec, and declared restart policy. Artifact admission owns code provenance for the BEAM generation; the Instance owns whether that admitted artifact has a stub, is starting, running, stopping, failed, or stopped.

Lazy command races and deferred work call the same Instance mailbox as eager startup. A lazy stub captures the admitted artifact, concurrent triggers join one start, and deferred work verifies the captured declaration identity before activation. Stop joins concurrent callers, queues a start that arrives during finalization, and retains explicit retry state if safe cleanup cannot complete. Editor-owned effect cancellation, unload callbacks, and presentation cleanup are requested by cast and acknowledged asynchronously, so the Editor never blocks its mailbox waiting for an Instance that is itself waiting for Editor finalization.

Runtime stop, disable, and restart keep admitted modules resident. Source edits and Git updates only report pending restart state; they do not compile, purge, or replace live code in the current VM. The same rule applies after lazy admission and after failure cleanup. A fresh BEAM process is the only activation boundary for changed code.

Path and Git source is copied from verified regular-file descriptors into a bounded private snapshot, and that same immutable snapshot supplies both the cache key and a standalone disposable compiler OS process. Standard output and error cross only a bounded, discarded byte Port; extension source shares no ETF-capable host control channel. Compiler reports use bounded descriptor-verified UTF-8 files. A separate standalone validator process structurally parses untrusted BEAM atom tables and compressed Attr/LitT ETF against a private artifact snapshot before semantic decoding. Inflation is streaming and bounded, actual and declared sizes must agree, every external term is consumed exactly, and atom/decompressed totals are enforced per artifact and inventory. `Minga.Extension.ArtifactInventory` receives bounded binary metadata before the host creates module atoms or loads code: module identity and filenames must agree, duplicate emissions and symlink/non-regular entries are rejected, cache manifests must be complete, and artifact count, per/total bytes, atoms, manifest bytes, and reserved host atom headroom are limited. This isolates host validation; trusted extension execution still has the OS user's filesystem and network authority. `Minga.Extension.ArtifactAdmission` then claims the full set atomically for one source. Host/application and cross-extension collisions fail before any artifact is loaded. Cache hits and misses use this same admission path.

After initial configuration loading, artifact admission seals the BEAM generation against first-time source activation; already admitted sources remain restartable. Pending attempts are owned by monitored processes. A unique token serializes claim through load and commit, dead waiters are removed, and owner death before loading transfers only to a verified live waiter with a fresh token and monitor. Once loading may have begun, owner death permanently fails the VM generation rather than reopening authority under possibly loaded code. `Minga.Extension.ArtifactGenerationState` owns provenance across admission-service restarts and refuses to restart empty if that generation state is lost. Artifact claims last for the BEAM OS-process generation. Runtime stop, disable, lazy activation, and restart retain loaded code and use only the exact artifact admitted for that source. Source edits and Git updates stage work for a fresh process and emit restart-required events; they never purge, recompile, or replace active extension code. A failed initial partial load unloads only modules loaded by that attempt and releases only its newly acquired source claim. Trusted OTP application modules are explicitly adopted rather than overwritten, and deterministic JSON modules claim their provenance before the one allowed `Module.create/3` path.

`Minga.Extension.CodeLease` separately records agent-facing callback work. A provider, tool worker, hook runner, or MCP config builder leases the extension module while it may still call that code; the lease is released explicitly or automatically when the owner exits. Leases and source-owned registries support bounded disable and cleanup, not live code replacement. Agent-facing contributions are stored in source-owned registries (`MingaAgent.ProviderRegistry`, `MingaAgent.InferenceRouteRegistry`, `MingaAgent.Hooks.Registry`, `MingaAgent.MCP.ServerRegistry`, `MingaAgent.Skills.Registry`, `MingaEditor.Agent.SlashCommand.Registry`, and `MingaEditor.Agent.SemanticUI.Registry`) so cleanup removes one source without rescanning manifests or disturbing another source.

Runtime editor callbacks have a stricter seam. `Minga.Extension.CallbackInvoker` admits only active `{:extension, name}` sources and normalizes extension exceptions, throws, exits, unavailable code, and malformed adapter returns into explicit failures. Commands, event handlers, modeline segments, picker sources, sidebar MFAs, and extension-owned typed effect execution callbacks all use that result contract. Effect execution stays in scheduler workers, so containment produces an explicit failed outcome without moving slow extension work into the Editor process. Core and built-in callbacks bypass the invoker, so their defects keep normal OTP crash and supervision behavior instead of becoming silent fallbacks.

`Minga.Extension.CallbackRegistry` stores extension callbacks only. `:editor_action` is priority-ordered first match, and only a successful `:not_matched` advances to the next handler. `:buffer_saved` is priority-ordered fan-out that retains each successful state transition and continues after reporting a failure. `:source_unload` is a source-filtered fan-out authorized by the quiescing source's unload token; it preserves earlier state, reports failures, and finishes before callback registrations are removed. Lifecycle `init/1` and schema callbacks remain outside this runtime seam because they execute during loading, not from the Editor callback surfaces.

---

## State Scope: Daemon-Singleton vs Per-Editor

Minga runs as a daemon: one BEAM process is one Minga server, and frontends (TUI, GUI) plus API clients are peers connected to it. The shape mirrors `emacs --daemon` with multiple `emacsclient` connections. This is the lens to use when deciding where new state belongs.

**The diagnostic.** When a piece of state needs a home, ask: in `emacs --daemon` with two `emacsclient` connections open against the same server, would the user expect two of these or one? The answer dictates ownership.

- **One per server → daemon-singleton.** Lives under `Minga.Foundation.Supervisor` (or an equivalent BEAM-level supervisor in the runtime tree). Available in `Minga.Runtime.start/1` headless mode without any editor running. Not parameterized through `EditorState`. Tests work around the singleton by asserting on tagged or otherwise observable behaviour, not by adding a per-editor parameter.
  - Examples: the `*Messages*` buffer, the on-disk log file path, registered-name foundation services like `Minga.Popup.Registry` and `Minga.Config.Advice`, the agent supervisor, the API gateway listener.
- **One per editor → per-editor state.** Lives in `EditorState` (or in a struct it owns). Where a globally registered server backs the state in production, threading the server's identity through `EditorState` via the **explicit-server-parameter pattern** (see `AGENTS.md:556-558`) lets each test's `EditorCase` use an isolated instance via `start_supervised!`.
  - Examples: the keymap server (`Minga.Keymap.Active`, threaded via #1445), the options server (`Minga.Config.Options`, threaded via #1448), the events registry (planned: #1450), buffer/window/mode/cursor state, tab bar, file tree state, the per-tab agent UI.

**Why the daemon-singleton path doesn't get the parameter pattern.** The explicit-server-parameter pattern exists to give tests isolated copies of state that *should be* one-per-editor in user terms but happens to be backed by a globally-registered server. Applying it to genuinely server-scoped state (one `*Messages*` buffer per Emacs daemon, one log file per process) gets the user model wrong: tests would assert on a per-editor scope that production cannot deliver. Worse, it commits the codebase to a multi-instance model that costs complexity for no user benefit.

**Why the per-editor path doesn't get collapsed to a foundation singleton.** Conversely, daemon-singleton placement is wrong for state the user expects to differ per buffer or per frame. A keymap is conceptually attached to a buffer/mode, so `Keymap.Active` is per-editor even though only one Editor process exists in production today.

**The boundary case.** If you find yourself reaching for "let's make this per-editor so the test can isolate it" on state that has Emacs daemon semantics, the test is the thing to change, not the state. Tag your log entries, scope your assertions to observable signals you triggered, or accept `:heavy` quarantine. Adding a per-editor parameter to genuinely shared state is a one-way door: every future caller has to thread the parameter, every future client has to pick which instance to talk to, and the daemon model erodes.

This rule is the diagnostic the test-isolation epic (#1456) used to decide which singletons get migrated to the explicit-server-parameter pattern (Keymap.Active, Config.Options, Events registry, Git.Tracker, Config.Hooks) versus which stay as foundation singletons that tests work around (`*Messages*`, Popup.Registry, Config.Advice).

### Attach protocol: how a frontend joins a running session

The daemon model implies frontends come and go while the server keeps running, so a newly-connected frontend needs a way to learn the current screen without replaying the whole session. The mechanism is the keyframe, and it doubles as the attach handshake (epic #2219).

**`request_keyframe(0)` is the attach handshake.** Every emitted frame is a transaction bracketed by `begin_frame{frame_seq, base_frame_seq}` and `commit_frame{frame_seq, input_seq}`. `base_frame_seq == 0` means keyframe: the transaction depends on nothing, so it carries full snapshots (every window as full `gui_window_content`, every chrome surface re-emitted, title and window background re-sent) instead of deltas against a frame the client never saw. A frontend that connects mid-session sends `request_keyframe(last_good_frame_seq)` on first contact; the editor sets `keyframe_pending?` and forces the next frame to a keyframe (`MingaEditor.Frontend.Emit`: a keyframe drops the adapter delta caches so nothing references a prior base). The attaching client decodes that one self-contained transaction and is immediately consistent with the session's committed state.

**Reconnect keyframes by construction too.** The `:ready` handler calls `EditorState.reset_frontend_render_state/1`, which zeroes `caches.last_emitted_frame_seq`. Because `Emit` treats `last_emitted_frame_seq == 0` as a keyframe, the first frame after any `ready` is full by construction, even without an explicit `request_keyframe`. So both "a fresh client re-readies" and "an existing client asks for a keyframe after a decode invalidation" converge on the same full-frame recovery path.

**Limitation, stated honestly: the keyframe is GLOBAL, not per-client.** Today one Editor emits to one transport (`MingaEditor.Frontend.Manager` is opaque single-Port transport, and the prototype keeps it that way). When any client requests a keyframe, the *next global frame* becomes a full frame; there is no per-client delta base, so attach cost does not scale down with client count and one client's attach forces a full frame for whatever transport is currently attached. The attach prototype (child #2269) demonstrates the protocol end to end over this single-port lifecycle (a second client takes over the port, sends `request_keyframe(0)`, and decodes to state equivalent to the first client's last committed frame; the first client's committed state is untouched because the keyframe is global). **Per-client delta divergence, fan-out of one frame to many simultaneous transports, and per-client base tracking are deferred to the daemon epic.** When that work lands, each connected client will own its own delta base and the emitter will fan a single logical frame out to all of them, with keyframes scoped to the client that asked.

---

## Headless Runtime

`Minga.Runtime.start/1` boots the BEAM supervision tree without any frontend or editor process. Foundation services (events, config, keymaps), buffer management, application services (git, LSP, diagnostics), and the agent supervisor all start normally. What's missing: no `MingaEditor.Supervisor`, no frontend Port, no rendering pipeline.

This is the entry point for headless use cases: CI pipelines running agent sessions, external tools that need Minga's buffer and language infrastructure, or test harnesses that want the full runtime without rendering overhead.

Pass `gateway: [port: 4820]` to also start the API gateway (see below).

---

## API Gateway

External clients connect to Minga through a WebSocket + JSON-RPC 2.0 gateway. The gateway exposes `MingaAgent.Runtime` (the stable public API for the agent runtime) to any client that speaks WebSocket: IDE extensions, CLI tools, web dashboards, CI pipelines.

The gateway starts on-demand via `MingaAgent.Runtime.start_gateway/1` (or automatically when the headless runtime boots with `gateway: true`). Default port: 4820.

**Request/response** uses standard JSON-RPC 2.0:

```json
{"jsonrpc": "2.0", "method": "session.start", "params": {}, "id": 1}
{"jsonrpc": "2.0", "result": {"session_id": "session-1"}, "id": 1}
```

Available methods: `runtime.capabilities`, `runtime.describe_tools`, `runtime.describe_sessions`, `session.start`, `session.stop`, `session.prompt`, `session.abort`, `session.list`, `tool.execute`, `tool.list`.

A client that stops a turn should name the turn it means. A Stop pressed for one turn can arrive after that turn ended and a queued prompt started the next one, and an unnamed abort would stop the newer turn. `session.list` reports each session's running turn as `active_request_id`; pass it to `session.abort` as `request_id` and only that turn stops. If the turn already ended, the call returns an error and the newer turn keeps running. Without `request_id`, `session.abort` stops whatever the session is running:

```json
{"jsonrpc": "2.0", "method": "session.abort", "params": {"session_id": "session-1", "request_id": "kq3...Zf"}, "id": 2}
```

**Event streaming** pushes domain events as JSON-RPC notifications (no `id` field). When something happens in the runtime (session stopped, buffer saved, log message), connected clients receive it immediately:

```json
{"jsonrpc": "2.0", "method": "event.buffer_saved", "params": {"path": "lib/foo.ex"}}
```

The gateway does NOT expose rendered state or chrome opcodes. API clients get semantic queries (`describe_tools`, `describe_sessions`), not display lists. The macOS and TUI frontends keep their binary Port protocol for zero-overhead frame rendering. These are different abstraction levels serving different clients.

See `lib/minga_agent/gateway/` for the implementation: `Server` (Bandit listener), `Router` (Plug), `WebSocket` (WebSock handler), `JsonRpc` (pure dispatch), `EventStream` (event subscription + formatting).

---

## Trade-offs

Honest accounting of what this architecture costs:

| Trade-off | Why we accept it |
|-----------|-----------------|
| **Serialization overhead** (every render frame crosses a process boundary) | Frames are semantic and delta-encoded inside a transaction, so a typical keystroke emits only the rows that changed, not a full repaint. Even a full keyframe is a few KB; steady-state editing is well under that. Trivial for a pipe, and the two-tier caches keep both sides from re-doing the work. |
| **Multiple binaries to ship** (Elixir release + platform frontend + parser) | Standalone TUI archives ship a native Mix release with its runtime and helper binaries. The macOS GUI embeds a Mix release in its `.app` bundle. The Go terminal frontend and Zig parser run as Ports. |
| **BEAM startup time** (the Erlang VM isn't instant) | ~200ms cold start. Acceptable for an editor you keep open. |
| **Memory overhead** (the BEAM VM has a baseline footprint) | ~30MB for the VM + processes. Comparable to Neovim with plugins. |
| **Latency floor** (message passing adds microseconds vs direct function calls) | Measured end-to-end keystroke latency is ~1.0–1.1ms p50 locally (`bench/baselines/keystroke_latency.json`), below human perception. The relative CI gate keeps it from regressing. See [Latency](#latency-measured-not-asserted). |

None of these are deal-breakers. The isolation, concurrency, and observability more than compensate.
