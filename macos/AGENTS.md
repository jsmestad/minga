# Minga macOS Client — Agent & Developer Guide

## What This Is

A native macOS GUI frontend for the Minga text editor. The BEAM (Elixir) process owns all editor logic: buffers, modes, commands, keymaps. This Swift process is a **renderer and input source only**. It receives structured data from the BEAM via a binary protocol on stdin, renders editor content with CoreText + Metal, renders chrome with native SwiftUI views, and writes keyboard/mouse/GUI events back to stdout.

The BEAM is the single source of truth. This process is deliberately "dumb."

## Architecture

```
BEAM (parent)                              Minga macOS (this process)
─────────────                              ────────────────────────────
Port.Manager  ──stdin ({:packet,4})──►  ProtocolReader (background thread)
                                              │
                                              ▼
                                        ProtocolDecoder (binary → RenderCommand enum)
                                              │
                                              ▼ (main thread)
                                        CommandDispatcher
                                        ├──► FrameState (cursor, gutter, grid metadata)
                                        └──► GUIState (SwiftUI @Observable sub-states)
                                              │                    │
                                              ▼                    ▼
                                   CoreTextMetalRenderer     SwiftUI Views
                                   (Metal: bg fills,         (native chrome:
                                    text textures,            tab bar, file tree,
                                    cursors, gutters,         picker, agent chat,
                                    split separators)         status bar, etc.)
                                              │                    │
                                              ▼                    ▼
                                        CAMetalLayer          NSWindow
                                        (editor surface)      (chrome overlays)

EditorNSView (keyboard/mouse/IME)
SwiftUI Views (clicks, text input)
      │
      ▼
ProtocolEncoder ──stdout ({:packet,4})──►  Port.Manager
```

### Data flow: BEAM → screen

1. **ProtocolReader** reads length-prefixed binary messages from stdin on a background thread
2. **ProtocolDecoder** parses bytes into `RenderCommand` enum cases (one enum per opcode)
3. **CommandDispatcher** routes each command: metadata goes to `FrameState`, chrome data goes to `GUIState` sub-states, content goes to `GUIWindowContent`
4. **CommandDispatcher** stages commands between `begin_frame` and `commit_frame`, then publishes the committed model atomically. The Metal renderer draws committed window content, and SwiftUI views reactively update from committed `@Observable` state.

### Data flow: user → BEAM

1. **EditorNSView** captures keyboard, mouse, and IME events
2. **SwiftUI views** capture GUI actions (tab clicks, file tree clicks, picker selection, etc.)
3. **ProtocolEncoder** encodes events as binary and writes to stdout
4. The BEAM's **MingaEditor.Frontend.Manager** decodes and dispatches

## Rendering Pipeline

The renderer uses **CoreText line textures** composited by Metal. This is NOT a cell-grid terminal emulator.

1. The BEAM sends `guiWindowContent` (opcode 0x80) with pre-styled text runs per visible line, one message per editor window per frame
2. **WindowContentRenderer** converts each row's styled runs into `NSAttributedString` → `CTLine` → bitmap textures, cached by content hash in **LineTextureAtlas**
3. **CoreTextMetalRenderer** draws the frame in passes:
   - Background fill quads (one per line, using run bg colors)
   - Block cursor background (before text so text shows on top)
   - Line texture blits (one textured quad per cached line)
   - Gutter fill and separator line
   - Beam/underline cursor overlay (after text)
   - Split separators (vertical and horizontal)
4. Selection highlights, search matches, and diagnostic underlines are overlay quads, not baked into text textures. This means selection changes don't trigger re-rasterization.

## Directory Layout

Start in `macos/Sources/`: `macos/Sources/Protocol/` owns wire types and codecs, `macos/Sources/Renderer/` owns CoreText and Metal rendering, and `macos/Sources/Font/` owns font loading. Views are grouped under `macos/Sources/Views/Shared/`, `macos/Sources/Views/Editor/`, `macos/Sources/Views/EditorChrome/`, and `macos/Sources/Views/Overlays/`; use the owning surface's State + View pair rather than assuming a flat Views directory. Protocol tests live in `macos/Tests/MingaTests/`, and `macos/project.yml` defines the generated Xcode project.

## Code Organization Rules

The same layering principles from the top-level AGENTS.md apply here, adapted for the Swift codebase:

### Dependencies flow one way

```
Protocol/  (Layer 0: pure data types, decoding, encoding)
    ↑
Renderer/  (Layer 1: Metal rendering, texture caching, command dispatch)
    ↑
Views/     (Layer 2: SwiftUI views, @Observable state, user interaction)
```

- **Protocol/** modules never import from `Renderer/` or `Views/`. They decode bytes into value types and encode events into bytes. Pure data transformation.
- **Renderer/** modules may use Protocol types (they consume `RenderCommand`, `GUIWindowContent`, etc.) but never import SwiftUI views or `@Observable` state. Exception: `CommandDispatcher` writes to `GUIState` sub-states because it's the bridge between protocol and views.
- **Views/** modules consume `@Observable` state objects and call `ProtocolEncoder` for user actions. They never decode protocol bytes or touch Metal directly.

### State ownership

Each SwiftUI chrome element follows the **State + View** pattern:

- `FooState.swift`: an `@Observable` class that holds the data. Updated by `CommandDispatcher` from protocol opcodes. The State is the **single writer**; views only read.
- `FooView.swift`: a SwiftUI view that reads from the State. Views never mutate state directly; user actions go through `ProtocolEncoder` to the BEAM, which sends back updated state.

This is the "dumb renderer" principle in practice: the view never decides what to show. It renders what the State says. The State never decides what data to hold. It stores what the BEAM sent.

`FrameState` (the renderer's per-frame grid metadata) follows the same rule: **`CommandDispatcher` is the single writer; views only read.** Most `FrameState` fields come straight from protocol opcodes. The one carve-out is the cell-grid dimensions (`cols`/`rows`): they are genuinely view-derived because they depend on the NSView's pixel size and font metrics, which the BEAM cannot know. Even so, the view does not write them directly. View-originated updates funnel through `CommandDispatcher.applyViewportResize(newCols:newRows:)`, and the dirty flag is cleared by `CommandDispatcher.markRendered()` after the view consumes a frame. With one writer, every `FrameState` mutation has one place to add logging, ordering checks, or BEAM coordination, regardless of whether the trigger is a protocol opcode or an AppKit event. The view still sends the `sendReady`/`sendResize` event itself, since that is a view-to-BEAM event, not a state write.

### GUIState is the container, not a god object

`GUIState` holds all sub-states as `let` properties (not a flat bag of fields). Each sub-state is independently observable. Adding a new chrome element means adding one State class, one View, and one `let` property on `GUIState`. No existing code changes.

### Keyboard focus

The BEAM's committed `gui_focus_owner` fact owns keyboard focus. `FocusResolution` projects that fact plus local modal, key-window, and native-text-editing state to a responder. `EditorFocusPolicy` is the only AppKit first-responder writer. Register a field, never focus it: an `NSViewRepresentable` registers its actual field with the injected `editorFocusPolicy`, unregisters only that instance at teardown, and reports native editing completion. Do not infer focus from picker/search/sidebar visibility or add an appearance-time focus grab.

Workspace rename and icon search are frontend-local text leases, not BEAM surfaces. Their existing SwiftUI focus bindings are counted, reasoned exceptions in `FocusWriterGuardrailTests`; the picker, search, and inline-edit fields have no exceptions. Preserve IME composition and leases when changing the pure resolver or policy. The shared `focus/` corpus exercises real commits and the production `ContentView` window replay proves responder and accessibility identity. Neither test requires Accessibility trust.

## Chrome tokens

Use the frontend scales in `Sources/Views/Shared/ChromeTokens.swift` instead of inventing a padding, gap, font size, or corner radius. They describe chrome, not editor cells. They do not read the theme, protocol state, or editor font.

### Spacing

| Token | Points | Intent |
|-------|--------|--------|
| `pixel` | 1 | Optical separation for compact badges and rules. |
| `hairline` | 2 | Badge internals and tight vertical rhythm. |
| `xs` | 4 | Tight inline groups and small control insets. |
| `sm` | 6 | Compact row gaps and vertical control padding. |
| `md` | 8 | Default control gaps and insets. |
| `lg` | 12 | Comfortable rows and panel insets. |
| `xl` | 16 | Separation between groups. |
| `xxl` | 20 | Section padding. |
| `panel` | 24 | Spacious empty-state and dialog insets. |
| `section` | 32 | Major section breaks. |

The 1pt optical and 24pt dialog steps preserve existing chrome, rather than forcing those surfaces onto a different layout. The earlier scale's names changed: old `sm/md/lg/xl/xxl` values map to new `md/lg/xl/xxl/section`. Re-map existing callers by value, not by name.

### Typography

Call `Typography.font(.body, weight: .semibold, design: .monospaced)` when a surface needs an explicit style. `Typography.monospacedSmall` is the shared 11pt, medium-weight, monospaced style for which-key keys, picker candidate labels, and completion labels. Match highlights keep that size and use semibold.

| Step | Points | Intent |
|------|--------|--------|
| `tiny` | 7 | Tiny toolbar disclosure and close glyphs. |
| `symbol` | 8 | Compact chevrons and sync arrows. |
| `micro` | 9 | Status glyphs and small badges. |
| `caption` | 10 | Counts, timestamps, and metadata. |
| `small` | 11 | Dense row labels and key columns. |
| `body` | 12 | Standard chrome text. |
| `emphasis` | 13 | Prompts and primary labels. |
| `title` | 14 | Panel titles and secondary markdown headings. |
| `toolbar` | 15 | Activity-bar symbols and prominent headings. |
| `heading` | 16 | Top-level hover documentation headings. |
| `illustration` | 20 | Empty-state symbols. |
| `action` | 24 | Primary prompt action symbols. |

The symbol and heading extensions preserve existing intentional sizes. Do not shrink an illustration to body text just to pass the guard. Named system text styles such as `.caption` remain available for native adaptive UI. AppKit and custom-font consumers use `Typography.Step.body.rawValue` for the same point scale. Text genuinely derived from runtime metrics goes through `Typography.relative(to:scale:weight:design:)`; it must remain derived, not become a local literal disguised as a runtime value.

### Radius

| Token | Points | Intent |
|-------|--------|--------|
| `accent` | 1 | Narrow active-row accent, not a card. |
| `sm` | 4 | Compact rows, badges, and fields. |
| `md` | 6 | Small panels and controls. |
| `lg` | 8 | Overlays and cards. |
| `xl` | 12 | Large cards and prompt capsules. |

### Source guard and preview evidence

`ChromeTokenGuardrailTests` scans `Sources/Views` for numeric literals anywhere inside balanced `.padding(...)`, `spacing:`, `.font(.system(size:...))`, and `cornerRadius` arguments. Ternaries, arithmetic, and nested wrappers do not bypass it. Metric constants are scanned through complete balanced initializers, including conditional result branches and multiline wrappers. Named `CGFloat` padding/spacing/inset/radius parameters retain their external call labels even when their internal names differ. The only allowed numeric token in guarded arguments is `0`, meaning no spacing. The migration allowlist is empty, and a stale or unexplained entry fails.

`Views/Editor` and `EditorScrollTrack.Metrics` are excluded. `ChromeTokens.swift` is the constant owner, not a consuming view. Frames, row heights, line spacing, editor-cell sizing, and scroll-track geometry keep their own metrics. For runtime layout, retain the arithmetic and replace point-valued offsets with tokens; counts and dimensionless ratios are not spacing steps.

On macOS with the pinned Xcode/XcodeGen and generated protocol sources, run `scripts/preview.sh --all` to capture every name in `PreviewRegistry.swift`. The command creates its ignored snapshot output directory and prints each generated image path; set `PREVIEW_OUTPUT_DIR` to choose another destination. One named preview still works. Extend a scale only with an intent and a before/after preview, rather than adding a literal or a per-view wrapper constant.

The **Chrome preview gate** in PR CI builds separate base and proposed checkouts on the same runner. Download its evidence with `gh run download <PR-CI-run-id> -n chrome-previews-<PR-number>`. The artifact contains original before/after PNGs, paged contact sheets, `pixel-change-manifest.json`, and a review summary. The original 45 registry entries are retained; 13 additional fixtures render independent chrome surfaces, a visible canonical workspace header, both timeline representations, and the non-default settings tabs. CI installs the same additional preview definitions, dispatch cases, screenshot sizes, and non-preview target membership exclusions in the base checkout without copying proposed production views. Registry extensions belong only to PreviewHost, alongside their owning registry. `baseline-fixture-supplement.json` records the limited setup.

To capture manually, run `gh workflow run chrome-previews.yml --ref <branch> -f base_ref=main`, then download `chrome-previews-<run-id>` from that workflow run. Pixel differences are review evidence, not a CI pixel gate. A failed real capture fails the workflow; it never substitutes a mock image.

The base must compile on the pinned SDK before its pixels can be compared. Use identical PreviewHost capture transport in both checkouts: read AppKit window identity and dimensions on MainActor, then keep non-Sendable ScreenCaptureKit objects inside the nonisolated capture operation. The baseline supplement records that transport's hash; production view sources remain separate.

`scripts/chrome_token_migration.json` records each intentional snap by original source line, its reason, derived runtime values, and the representative fixture covering each formerly unpreviewed surface. Registered parent fixtures cover the remaining child views. The pixel manifest reports observed changes separately from source-level candidate tokens. Review every changed preview and investigate any unexplained change before approval. Do not claim a preview is pixel-identical or approved before reading that evidence.

### Anatomy parts and storyboard renders

The storyboard renders every built scenario on macOS (see [storyboard.md](../docs/design/storyboard.md#renders-and-baselines)). PreviewHost's storyboard mode (`PreviewRegistry+Storyboard.swift`) replays the packets the BEAM recorded for a scenario through the production decoder, `CommandDispatcher`, `ContentView` and Metal editor, captures the window, and exports every view tagged with `.anatomyPart("surface.part", text:, font:)`. The export (frames, text and baselines in window points) is the macOS baseline and what the layout audit measures against `docs/design/anatomy.md`. It also carries the inks sampled from the captured pixels under the Act menu's text parts and a closed fold's capsule and count (`PreviewRegistry+StoryboardPixels.swift`), which the audit reads to tell that those parts drew visible text; those are not part of the baseline.

Tag each part a surface's anatomy names, with the anatomy's words (`whichKey.entryKey`, `modeline.segment`), on the view whose frame is the part. In the app the modifier changes nothing; it records only while `AnatomyPartRecorder.shared` is set. A new chrome surface is not done until its parts are tagged.

## Adding New Features

### New GUI chrome element (e.g., a new panel or overlay)

1. **Elixir side**: build the semantic model under `lib/minga_editor/render_model/ui/`, encode it under `lib/minga/frontend/adapter/gui/`, then add the opcode to `docs/protocol_schema.toml` and regenerate with `mix protocol.gen`. Follow the root guide's Semantic UI rule, not the legacy protocol parity encoders.
2. **Generated Swift opcodes**: use the generated opcode constant from `macos/.generated/protocol/ProtocolOpcodes.generated.swift`
3. **ProtocolDecoder.swift**: add the `RenderCommand` enum case and decoder
4. **FooState.swift**: create the `@Observable` state class with an `update(...)` and `hide()` method
5. **FooView.swift**: create the SwiftUI view that reads from the state
6. **GUIState.swift**: add `let fooState = FooState()` property
7. **CommandDispatcher.swift**: add the `case .guiFoo` handler that calls `guiState.fooState.update(...)`
8. **Wire it into the view hierarchy** in `MingaApp.swift` or the appropriate container view
9. **Tests**: add encode/decode round-trip test

### New GUI action (user interaction → BEAM)

1. **Schema first**: add the action to `docs/protocol_schema.toml`, then run `mix protocol.gen`
2. **Generated Swift opcodes**: use the generated `GUI_ACTION_FOO` constant from `macos/.generated/protocol/ProtocolOpcodes.generated.swift`
3. **OutboundAction.swift**: add one typed action case. Add a consumer-local closure or enum case to the leaf view that originates it, then translate that value at the composition boundary
4. **ProtocolEncoder.swift**: handle the new case in the exhaustive `send(_:)` encoding path, including an explicit rejection outcome when the payload cannot be encoded
5. **BEAM side**: add decoder clause in `lib/minga_editor/frontend/protocol.ex` and handler in the Editor
6. **SwiftUI view**: emit its consumer-local semantic action. Do not pass `ProtocolEncoder` or the full `OutboundAction` surface into a leaf view

### New render pass or Metal change

1. Modify `CoreTextMetalRenderer.swift` for the draw call
2. If new GPU data types are needed, add structs matching the MSL layout (check `MemoryLayout<T>.stride`)
3. Update `CoreTextShaders.metal` if shader changes are needed
4. Verify alignment: Swift `SIMD3<Float>` is 16-byte aligned to match MSL `float3`

Watch for these Metal and CoreText traps:

- `CGBitmapContext` has its origin at the bottom left (y up), while Metal textures start at the top left (y down). Bitmap row 0 in memory is the top of the image.
- `.bgra8Unorm_srgb` textures linearize on read and re-encode on write. Already-linear source data in an sRGB format gets gamma applied twice.
- CoreText renders premultiplied alpha in sRGB space and Metal blends in linear space. Linearizing premultiplied values darkens the edges of semi-transparent content.
- `setVertexBytes` silently fails above 4 KB. Use an `MTLBuffer` for larger arrays.

## Protocol Sync

Opcode constants are generated from `docs/protocol_schema.toml`.

- Regenerate with `mix protocol.gen`
- Generated Swift opcodes are written to `macos/.generated/protocol/ProtocolOpcodes.generated.swift`
- `Sources/Protocol/ProtocolConstants.swift` keeps the non-opcode constants
- `lib/minga_editor/frontend/protocol.ex` and `zig/src/protocol.zig` re-export the generated opcode values
- Generated opcode files are ignored build artifacts, not committed source

When adding or changing opcodes, edit the schema and regenerate instead of hand-editing the generated files.

**Common brittleness point:** GUI chrome opcodes encode fields positionally. Adding a field to the middle of an opcode breaks the Swift decoder. Always append new fields at the end. If you need to restructure a message, bump the opcode number and keep the old decoder for backward compatibility during development.

## Tech Requirements

- **Swift 6.0+** with strict concurrency
- **Metal 3.1+** (MSL 3.1), macOS 15.0+ deployment target
- **Xcode 26.0+** for building (Swift 6.2 or later: `MingaUI` uses default main-actor isolation and isolated conformances). The Metal shaders compile with the Metal Toolchain component that Xcode installs (Xcode Settings > Components); no `TOOLCHAINS` override is needed.
- Install the version pinned in `.xcodegen-version` with `scripts/install_xcodegen` (pass the installation directory as its argument). From the repository root, run `(cd macos && xcodegen generate)` and `mix swift.build` to build the Debug frontend.

## Development app identity

Use `bin/minga-mac` for a source GUI launch. It builds and starts the Debug renderer, which uses `com.minga.editor.dev` as its macOS app identity. Source launches disable AppKit and SwiftUI window restoration and restore the editor window from their own worktree profile.

The source renderer saves editor window geometry on normal quit, saves completed bottom-panel resizes under `$XDG_STATE_HOME`, and caches Metal pipelines under `$XDG_CACHE_HOME/com.minga.editor.dev`. Geometry is stored in the same state directory as the panel height. Resetting the worktree profile clears both and the cache. A Debug app launched outside the source profile uses its own app preference domain and `~/Library/Caches/com.minga.editor.dev` as the default cache.

To reach the macOS login keychain from a source GUI launch, for example to verify the Claude bridge with a `claude auth login` sign-in, run `MINGA_DEV_REAL_HOME=1 bin/minga-mac`. The launcher keeps the real `HOME` and passes the marker to `mix minga`, whose guard (`Minga.CLI.source_profile_env?/1`) accepts it. The `XDG_*` roots and `TMPDIR` stay in the worktree profile, so Minga's config, data, cache, and state stay isolated. Without the marker, `HOME` is the profile home. See `CONTRIBUTING.md` for the full source-profile contract.

Source GUI launches connect over stdin/stdout. A Debug app with an embedded core refuses to start it without an explicit development profile with six private roots. It uses `com.minga.dev` under the Darwin per-user temporary directory unless an explicit IPC parent is supplied. Release keeps its existing `com.minga.editor` identity, preferences, cache, and IPC defaults.

The accessibility runner supplies its per-run bundle ID, profile, and IPC parent. For an intentionally scoped helper invocation, pass `--runtime-parent /absolute/private/directory` immediately after its command, for example `minga-ipc probe --runtime-parent "$ipc_parent"`. It must match the app's `--minga-ipc-runtime-parent`. Without the option, the helper discovers the normal endpoint using Darwin's per-user temporary directory.

## Driving many instances

`scripts/minga-drive run SCRIPT --instances N` plays one script of user actions against N debug Minga.app instances at once, each with its own private profile and project copy, and writes what each window showed to a per-instance folder. Use it to check live behaviour, such as scrolling, across window sizes without computer use. The scroll-bug scripts in `test/drive/` are the examples; run `scripts/minga-drive --help` for the script format and assertions. `scripts/minga-drive mcp` serves the same instances to an agent live over MCP (`docs/DRIVE-MCP.md`).

The debug and test builds compile `Sources/Driver/` (`#if DEBUG`); a release build has none of it. When `MINGA_DRIVER_SOCKET` names a socket path, the app listens there and takes one JSON action per line:

- Input goes through `NSWindow.sendEvent` into the app's own window, so the window's responders, hit tests, SwiftUI buttons and gestures, and scroll handling run as for real input, and the instance never takes the pointer or keyboard focus. AppKit drops a first click into an inactive window, so the view a driven click lands on accepts the first mouse. Hover is the exception: AppKit tracks only the real pointer, so the driver sends tracking-area entered, moved and exited events to their owners itself.
- Pointer actions can name a `target` instead of a position. `DriverTargets` (`Sources/Driver/DriverTargets.swift`) is the one resolver for the `targets` action and every target action: it names the window's accessibility elements and actionable anatomy parts `surface/role:label`, resolves a name against the frame on screen, and fails without sending an event when nothing has the name or another element covers the target's centre. A driven instance asks for accessibility at startup (`DriverAccessibility.enable()`), because SwiftUI builds its accessibility elements only then. To give a view a good target name, give it an accessibility label, plus an identifier when the label alone doesn't say what it is (the file tree row carries `filetree-row-<path>`), and a rule in `DriverTargets.rules` when the identifier has a new prefix.
- A trackpad event carries its point delta as a whole number, as Quartz holds it. The `scroll` action splits a gesture into whole-point steps that each cross one row, and sends them 8 ms apart (`intervalMs`), about the rate a trackpad reports, so frames and the BEAM's echoes interleave with the gesture as they do for a real one.
- `waitFrame` sends `input_barrier` (see `docs/PROTOCOL.md`) and returns when a presented frame echoes it, no frame follows for the quiet period, and no local scroll or fold animation is still moving rows. A driven window presents while other windows cover it.
- An alert or sheet (`beginSheetModal`) and a popover each open a window of their own over the editor window. `DriverWindows` (`Sources/Driver/DriverWindows.swift`) lists those windows front to back in the window server's stacking order, leaving out the glass backdrop window a sheet gets on macOS 26. Targets, hit tests, pointer routing and capture walk all of them, so `alert/button:Cancel` is listed, reached and clicked in the alert's own window, and while an alert or sheet is open every target under it is covered. Keys go to an open sheet, else a popover that can be key, else the editor window. An AppKit control (an alert's button) tracks a press in a loop that reads the event queue, so the driver posts the rest of the click or drag to the queue before it sends the press.
- A key with Command held goes through the key window's and the main menu's key equivalents first, as `NSApplication.sendEvent` does for a keyboard, so `<D-q>` reaches Quit. From the first Command key on, a key action's keys are sent after the reply, one run loop turn each, because Quit holds the main thread in a modal loop until the prompt is answered and the main queue cannot drain inside one of its own blocks. Each key reaches whatever is key on its turn. Quit's prompt appears only once the editor core answers, which is usually after the next key's turn, so send keys meant for the prompt in a later action, after `waitFrame`.
- `drag` sends a press, mouse-dragged events along the line and a release to the window the press lands in. Split dividers are targets (`editor/divider:vertical`) from the editor's divider hit regions (`EditorNSView.dividerFramesForDriver`).
- `capture` writes the window's PNG (ScreenCaptureKit on the app's own window, Metal included, with any alert, sheet or popover window drawn over it where it sits) and a JSON file with the anatomy parts (`AnatomyExport`), the accessibility tree with SwiftUI's elements included, the targets, and each editor pane's buffer, committed anchor, local scroll offset and visible rows.

The driver cannot prove what happens before AppKit builds an event: the trackpad driver's gesture recognition and momentum, or an input method's composition. A small set of real computer-use checks stays for those.

## Agent Chat Workflow Regression Checks

A model-only scene cannot prove that the BEAM admitted the composer or that composer focus restores its keybindings after sidebar use. Run these checks in the ordinary native workspace. Use an existing completed conversation for scrolling; no new provider request is required.

1. Start in an Agent workspace without clicking the composer. Check that the model controls, transcript, empty composer and disabled Send button are present before the first focus action.
2. From a file tab, press `SPC a v` and stop. Check the header, conversation, empty composer and disabled Send on the first Agent frame. The workspace stays in Normal mode and the composer is not focused. Press `i` and check that the composer receives input in Insert mode.
3. Open a completed conversation longer than the viewport and type an unfinished draft with combining accents and wide characters. Open File Tree, click the composer, enter Insert mode if necessary, and append one character. Check that the character enters the draft rather than a sidebar command and that the original draft remains intact.
4. While the turn is idle, wheel away from the latest message. Check that Follow output is visible and enabled above the composer without shrinking the transcript viewport or leaving its lower half blank. Activate it and check that the latest message returns without changing the draft, caret or editing mode.
5. Repeat the scrolling check with the sidebar closed and with it open so the draft wraps. Use Toggle file tree in the status bar to close the sidebar; selecting the File Tree activity item focuses an already visible sidebar instead of hiding it. Check that Send remains visible and the draft can still be edited.

Retain full-window screenshots and external system accessibility observations for the visible controls and text. In-process traversal of SwiftUI accessibility objects is not a substitute for this workflow check. Record startup, focus, scrolling and draft preservation separately from streaming or performance qualification.

## Coding Standards

### Swift

- **Swift 6 concurrency model.** Use `@MainActor` (implicit in `MingaUI`), `Sendable`, and structured concurrency. No `@preconcurrency` escape hatches unless absolutely necessary. See the "Swift 6 Concurrency Patterns" section below for specific guidance.
- **camelCase** for all Swift properties and methods.
- **No force unwraps** except `Bundle.main.executableURL!` (guaranteed by the OS).
- **`final class`** for non-inheritable classes. Every class in this project should be `final`.
- **`guard` for early returns**, `if let` for happy-path bindings.
- **Doc comments (`///`)** on all public types and methods.
- **SIMD types** for GPU data: `SIMD2<Float>`, `SIMD3<Float>`. These match MSL alignment.

### Metal (MSL 3.1)

- `float3` for colors (16-byte aligned). Matches Swift's `SIMD3<Float>`.
- No `discard_fragment()`. Return `float4(0.0)` for transparent fragments to avoid tile-based deferred rendering penalties on Apple Silicon.
- Doc comments on shader functions explaining what each pass does.

### Testing

Build the shipping application with scheme `Minga`.

```bash
(cd macos && xcodebuild build -scheme Minga -configuration Debug -derivedDataPath DerivedData CODE_SIGNING_ALLOWED=NO)
scripts/test_macos_unit
```

Run the native unit entrypoint from the repository root after generating the Xcode project.
The `MingaUnitTests` scheme builds the existing `MingaTests` target for two execution contexts.
The canonical script first runs ordinary tests bare with explicit empty `TEST_HOST` and `BUNDLE_LOADER` build settings.
It then uses explicit hosted `build-for-testing` to restore/relink products and produce a fresh `.xctestrun`.
Verify the testing-graph settings and plan before running all 13 policy functions with `test-without-building` from a pinned policy copy.
Only accepted policy execution authorizes production-window focus replay in a separate process from a replay copy of that same input, with its original product root bound and suite selectors explicit.
The host owns AppKit launch and its normal event loop, never production startup or responder policy.
Query settings with `build-for-testing -showBuildSettings -json`, not the default build graph that omits testing-only targets.
For this scheme, require the observed format-1 top-level `MingaTests` plan and application-bundle `TestHostPath`; do not infer the plan host path from the executable-valued build setting.
Require resolved product/loader settings and actual runtime identity, not merely requested flags.
Keep the hosted build receipt and raw pre/post plan receipts; failed builds and missing, ambiguous, stale, or wrong-mode plans leave dependent runners explicitly unexecuted.
CI repeats the canonical unit lifecycle without clearing DerivedData and retains `conformance-pixel-evidence/unit-bundle/warm/results.json` to prove hosted-to-bare reuse.
Preserve aggregate failure when ordinary tests fail, even if later focused diagnostics pass.
Keep production `Minga.app` out of `TEST_HOST` and preserve its deep-codesigning safeguard.
Native-field AX replay requires application focus to equal the exact `field.cell` and `cell.controlView` to equal that production field; the shared field editor remains the separate responder assertion.
Use `--output-dir PATH` to retain the actual result summaries, test trees, logs, and `.xcresult` bundles.
Replay coverage requires all seven named passed argument nodes; global xcresult counts represent logical functions, not parameterized executions.

The same entrypoint then builds `MingaApprovalGeometry`, a plain Swift observer, and the existing `MingaTestHost` production-card fixture.
Its standalone products use a separate `DerivedData/ApprovalGeometry` build tree inside the macOS directory, so normal app packaging cannot remove the hosted `PlugIns/MingaTests.xctest` needed by later recovery and conformance replay.
The entrypoint rechecks previously qualified hosted products after geometry before reporting success.
It does not use an XCTest UI runner, provisioning profile, or Apple account.
Python alone launches and supervises both children through retained `Popen` handles, holds the host's stdin lifeline, and independently terminates and reaps each created process.
The collector receives an explicit host PID, executable, readiness file, run ID, width, and evidence directory; it acquires observations but never claims cleanup.
Before a foreground request, the observer validates the live application's executable, bundle, AX role and PID, plus the unique AX window's role, PID and run/window-specific accessibility identifier.
An inactive owned host receives at most one checked AX frontmost request through existing Accessibility authority; unsupported requests fail rather than retry.
Successful submission is not foreground proof: the observer still requires external AX frontmost state under the original deadline before global hit testing or capture.
Retain the initial state and request count, and require the same run-bound AX window before and after capture.
Python writes versioned launch/cleanup receipts from actual handles and wait return codes, never signals a PID read from JSON, and stops subsequent launches if lifecycle evidence or descriptor closure is incomplete.
Cancellation is recorded during geometry rather than raised across child creation, so cleanup still services both children.
The observer requires existing Accessibility and Screen Recording authorization; it never requests or changes permissions, and missing access fails the gate.
For each 220, 320, and 760 point workspace, retain actual external AX button names, frames, enabled state, press capability, and a system-wide center hit that resolves to that exact button or its descendant.
This is an AX hit-test oracle, not an assertion of XCUI `isHittable`.

Capture only the exact owned host PID/window through ScreenCaptureKit at native scale, including compositor chrome.
Keep compositor and AX window bounds separate; compositor borders need not appear in the AX frame.
The capture must contain its AX window, and external AX observations must remain unchanged across capture.
Retain the PNG, its ImageIO-decoded dimensions and byte hash, launch/readiness/cleanup receipts, and source/product manifests.
Python applies the geometry and artifact assertions and requires all three observed, captured, and passed widths.
These width counts remain separate from XCTest counts; missing, stale, corrupt, mismatched, or incomplete evidence fails rather than becoming a successful skip.

The shared conformance corpus can also assert editor-surface pixels.
`ConformanceTranscriptTests.Pixels` is serialized and renders the dispatcher's newly committed snapshot through the production Metal renderer, using the same offscreen factories/readback as the temporal suite.
Fixtures use Menlo 13, scale 1; cell Y coordinates include committed line spacing.
Region color and glyph-occupancy samples are composition evidence, never model-state gates or golden-image comparisons.
Rejected frames and accepted transactions that retain an older editor snapshot must not reuse that snapshot for pixels.

```bash
# From repository root, after generating the corpus/project:
MINGA_REQUIRE_METAL=1 python3 scripts/check_conformance_pixels --mutations
```

This is also the existing macOS Swift CI job's test command.
It runs the unit bundle, records warm focused conformance timings before/after the pixel suite, and checks isolated production-equivalent historical mutations.
See `test/conformance/corpus/README.md` for the schema, 0.02 squared-RGB tolerance, device-unavailable behavior, the 10-second increment budget, and the distinction between direct Metal evidence and production EditorNSView geometry/scroll regressions.
Background fill removal can legitimately survive because the production clear already has the same color; never fake a contrasting clear or report a build failure as a mutation kill.

### Swift 6 Concurrency Patterns

Swift 6 strict concurrency is enforced project-wide. The compiler must be able to prove actor isolation statically. When it can't, you have a design problem, not a compiler limitation.

**`MingaUI` is main-actor isolated by default.** The `MingaUI` target sets `SWIFT_DEFAULT_ACTOR_ISOLATION: MainActor` and `SWIFT_UPCOMING_FEATURE_INFER_ISOLATED_CONFORMANCES: YES`. Do not add `@MainActor` to `MingaUI` declarations; it is already the default. Mark a `MingaUI` type `nonisolated` only when it must be usable off the main thread: outbound protocol values (`OutboundAction` and its encoder protocol), `PortLogger`, frame identity values, and pure helpers such as `TextHighlighting` and `FrontendActionComposition`. Tests that exercise main-actor `MingaUI` types mark the test or suite `@MainActor` instead of making the type `nonisolated`. The app target and `MingaProtocol` keep the nonisolated default, so the decoder, reader, and encoder stay off the main thread; annotate main-actor code there explicitly.

**Isolated conformances, not `@preconcurrency`.** When a main-actor type conforms to a nonisolated protocol, write the isolation on the conformance: `extension EditorNSView: @MainActor NSTextInputClient`. Do not use `@Entry` for environment keys whose default value is main-actor isolated; declare the key with `: @MainActor EnvironmentKey`.

**Never use `MainActor.assumeIsolated`.** It's a runtime assertion that bypasses the compiler's static checking. If you need it, you've chosen an API that doesn't carry isolation information in its types. Pick a different API.

**NotificationCenter: use async sequences, not callback observers.** The callback-based `addObserver(forName:object:queue:)` returns a `@Sendable` closure. Even with `queue: .main`, Swift 6 can't prove the closure runs on the main actor. Use the async sequence instead:

```swift
// ❌ Bad: callback is @Sendable, can't access @MainActor properties
NotificationCenter.default.addObserver(
    forName: NSScroller.preferredScrollerStyleDidChangeNotification,
    object: nil, queue: .main
) { [weak self] _ in
    self?.handleStyleChange()  // compiler error: main actor-isolated
}

// ✅ Good: @MainActor Task gives the compiler static proof
observerTask = Task { @MainActor [weak self] in
    for await _ in NotificationCenter.default.notifications(
        named: NSScroller.preferredScrollerStyleDidChangeNotification
    ) {
        guard let self else { return }
        self.handleStyleChange()
    }
}
```

Store the `Task` handle and cancel it in `deinit` (or when the observation should stop). The `for await` loop exits naturally when `self` is deallocated via the `weak` capture.

**KVO: use `AsyncStream` or `values(for:)` over `observe(_:options:changeHandler:)`.** Same problem: the KVO change handler is `@Sendable`. Wrap it in a `@MainActor` Task with an `AsyncStream` if needed.

**Timer: use `Task.sleep` in a loop, not `Timer.scheduledTimer`.** The Timer callback has the same `@Sendable` issue. A structured concurrency loop is both safer and easier to cancel:

```swift
blinkTask = Task { @MainActor [weak self] in
    while !Task.isCancelled {
        try? await Task.sleep(for: .milliseconds(500))
        guard let self else { return }
        self.cursorVisible.toggle()
        self.setNeedsDisplay(self.cursorRect)
    }
}
```

**General rule:** if an API gives you a `@Sendable` closure and you need `@MainActor` access inside it, don't bridge with `assumeIsolated`. Find the structured concurrency equivalent of that API. AppKit and Foundation have async alternatives for nearly everything: `NotificationCenter.notifications(named:)`, `URLSession.data(from:)`, `Task.sleep`, `AsyncStream` for custom event sources.

## Logging

Use `PortLogger` for frontend diagnostics. It writes to the `com.minga.editor` unified logging subsystem and sends severity-tagged entries to the GUI subsystem in the Messages pane:

```swift
PortLogger.info("Window resized: \(cols)x\(rows) cells")
PortLogger.warn("Glyph atlas full, rebuilding")
PortLogger.report(.error, "Metal pipeline creation failed", to: rendererLogger, privateDetail: error.localizedDescription)
```

`PortLogger` keeps a bounded backlog while the core is unavailable and submits it after the first frame commits. Delivery to the pane is best effort; use Console if the core cannot receive logs. Use a category-specific `Logger` for diagnostics that need their own Console category. Pass sensitive details separately as `privateDetail`: unified logging redacts them, and the BEAM does not receive them. Keep signposts in unified logging only.

**What to log:** startup info (font, cell dims, scale), resize events, errors/warnings, resource lifecycle (atlas rebuilds, pipeline creation).

**What NOT to log:** per-frame or per-keystroke events, raw protocol data, anything that would flood `*Messages*` during normal editing.

## What This Process Should Never Do

- Parse or interpret text content
- Track editor mode (normal, insert, visual)
- Make decisions about what to display
- Buffer or throttle render commands (let the BEAM control frame pacing)
- Access the filesystem (except reading font files)
- Communicate with anything other than the BEAM via stdin/stdout
