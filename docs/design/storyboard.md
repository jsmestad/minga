# Storyboard

Two frontends drift apart one reasonable local decision at a time. Prose specs and hand-drawn mockups do not stop that, because nothing fails when the code disagrees with them. Storyboard makes the design executable with one list of scenarios drawn by the real renderers on both frontends and checked for dead ends.

## Two tracks, one scenario list

**1. The design storyboard.** An inventory of every screen and state on both frontends, in [`scenarios.toml`](https://github.com/getminga/minga/blob/main/docs/design/scenarios.toml), each tagged:

- **designed**: a design board exists and follows these rules;
- **existing-only**: the screen exists in the app but has not been redesigned;
- **missing**: no design and no implementation.

Designed scenarios get a design-time flow map: every exit by key and by click. Missing scenarios get design boards, in batches, for both frontends. The boards are committed in [`design/boards/`](https://github.com/getminga/minga/blob/main/design/boards/README.md), and the inventory board shows every scenario as a grid, so gaps are visible as empty cells.

**2. The storyboard factory.** Fixtures build editor state through the BEAM using the same scenario IDs. On a Mac, PreviewHost draws the native frames and the Go renderer draws the terminal grids. Each scenario's design board shows the structure its rendered frame should have.

## Parity rule

Every scenario renders on both frontends, or is tagged platform-only with a written reason (for example, "Dock badge: macOS only; the TUI uses a desktop-notification escape code").

## The flow graph

Screens are nodes; keys and clicks are edges. The edges are not written by hand: the scope that is active in a scenario already lists every key that can fire there. An explorer starts the headless editor in each scenario, presses every available key, and classifies the resulting state back into a scenario id. A result it cannot classify is reported as an unaccounted-for screen.

The local inventory and the Storyboard suite check these invariants:

1. **Reachable.** Every scenario can be reached from a cold start by keyboard alone, and separately by mouse alone.
2. **Always a way out.** From any scenario, at most three presses of `esc` or `q` return to plain editing with focus restored to the window you came from.
3. **Every state has a next action.** Needs you, waiting, failed and done each offer at least one action wherever they appear; waiting says what it waits for and how long.
4. **Every error names its next step.** The semantic notice type requires a next action, so an error without one cannot be built.
5. **Empty states exist.** Every list surface has a defined zero case; an empty list never renders as blank space.
6. **No orphan keys.** Every key in a scope leads to a defined state, every which-key prefix has at least one child, and no binding is silently a no-op.
7. **Keyboard and mouse parity per edge.** Every transition has a key path and a click path, unless tagged keyboard-only with a reason (operators like `vah`).
8. **Interruptions do not strand you.** When something starts needing you during which-key, a drawer, the composer or the terminal, nothing steals focus, the new state is one step away, and your context survives.

A random key-walk property test runs on top: it presses keys from the current scope and asserts invariants 2 and 6 after every step.

## Running the inventory checks

The inventory lives in [`scenarios.toml`](https://github.com/getminga/minga/blob/main/docs/design/scenarios.toml). Three scripts in [`design/tools/storyboard/`](https://github.com/getminga/minga/tree/main/design/tools/storyboard) read it. They need Python 3.11 or newer and no packages.

```bash
python3 design/tools/storyboard/check.py
OUT_DIR=/tmp/minga-boards python3 design/tools/storyboard/inventory.py
OUT_DIR=/tmp/minga-boards python3 design/tools/storyboard/flowmap.py
```

### Keyboard first, then the mouse sweep

The storyboard is designed keyboard first: every scenario gets a best-in-class keyboard path before anyone designs its mouse path. Then each scenario gets a mouse sweep, case by case, choosing the click path that suits that screen. The sweep happens inside the storyboard, before a surface is accepted for building, never after it ships (AGENTS.md: mouse is not a follow-up).

`scenarios.toml` records which phase the design is in with `phase = "keyboard"` or `phase = "final"`. In the keyboard phase, `check.py` reports missing click paths (scenarios unreachable by clicks, and transient exits with a key but no click) as "pending mouse sweep" and does not fail on them. Pass `--final`, or set `phase = "final"`, to treat them as violations. Every other invariant fails in both phases.

The mouse sweep is done and the inventory is in the final phase: every scenario is reachable by click from a cold start, and a new screen without a click path fails the checker. The seven patterns are in [surfaces.md](surfaces.md#mouse).

```bash
python3 design/tools/storyboard/check.py           # uses the phase in scenarios.toml (final)
python3 design/tools/storyboard/check.py --final   # everything, including mouse gaps
```

### What the checker reports

`check.py` prints every violation of the flow invariants it can check from the inventory and exits with status 1 if there are any:

- exits that point at a scenario that does not exist;
- scenarios you cannot reach from a cold start by keys, and separately by clicks;
- dead ends: scenarios with no way back to a resting view within 3 presses of `esc` or `q` (or an exit marked `back`, such as `⌃\ ⌃N` in a terminal);
- lists without an empty state;
- transient surfaces with an exit that has a key but no click, or a click but no key, unless the exit says why with `keyboard_only`.

Scenarios that happen to you rather than places you go (errors, notifications, Minga asking a question) set `reached_by` and count as reachable. A list reaches its empty state the same way it is reached.

`inventory.py` draws every scenario as a tile, grouped by journey and coloured by status. `flowmap.py` draws the designed scenarios as a graph: each edge carries its keys, each node lists the keys that return to editing (⤺), and dead ends, scenarios without a mouse path and scenarios without a key path are marked. Both write `.dc.html` boards; `sh design/tools/rebuild_boards.sh` publishes them to `design/boards/` with the rest.

`check.py` also fails when a scenario's `boards` names a file that is not in `design/boards/`, so every designed scenario has an acceptance target an agent can open.

The checker is the design-time version of the flow-graph invariants above. The storyboard factory runs the same rules against the real editor.

## The storyboard factory

The factory checks the running editor. It lives in `test/support/storyboard/` and runs under `test/storyboard/` with the `:storyboard` tag. To rerun the Elixir checks on their own, build the native support binaries first and run the tagged suite.

```bash
mix native.build.support
mix test --only storyboard test/storyboard
```

**The registry.** `Minga.Test.Storyboard.Registry` has one entry per scenario id, one module per journey under `test/support/storyboard/scenarios/`. A built entry names its key path from the cold start (`reach`), a recognizer that classifies a semantic model as that scenario, and its design checks. A pending entry names the surface ticket that builds it; the suite prints the pending list and never fails on it. `registry_test.exs` fails when a designed id in `scenarios.toml` has no entry, or when an entry names an id the inventory does not have.

**The cold start.** The factory starts every scenario where `minga .` starts in a project with no saved session: the project home, `start.open_dir.home`, with the project's search module as recent file 1. Pressing `1` opens it in Normal mode, which is `edit.plain`, so the scenarios that edit a file reach it with `1` first.

**The project.** Renders of a seven-line file hide the layout and rendering bugs a working day shows, so every session copies a frozen fixture project, `test/fixtures/storyboard/project/`: a small Elixir and Go application with docs, tests, nested modules, lines longer than 150 columns, accented, CJK and emoji text, tabs and trailing whitespace. The start file opens where you left it, mid-file inside nested blocks, so the first frame already has a scrolled viewport, folds and deep breadcrumbs. Scenarios point at real lines with `Session.fixture_position/3` and `Session.fixture_edit/5`, which fail when the fixture no longer has the code they expect. The fixture is test data: it never tracks Minga's own sources, and `mix test` and Credo skip it. `Session.start/1` also starts a folder without project markers (`place: :folder`), a launch outside any project (`place: :outside`) and a project with a saved session (`restored: true`).

**The parser.** Every session runs the real tree-sitter parser, so structural motions, text objects, folds and highlighting behave as they do in the app, and a key that needs the syntax tree is never reported as doing nothing. `test/test_helper.exs` starts one shared `Minga.Parser.Manager` before any test runs (its Port is an OS process, which async tests must not spawn concurrently); each session registers its buffer with it and returns only once the highlights are applied. Build the parser with `mix native.build.support` before running the suite. Each session's buffer edits reach the shared parser through `Minga.Test.Storyboard.ParserRelay`, because every session keeps its own private events registry.

**Navigation.** Paging, jumps, scroll commands, the scroll margin, horizontal scroll, folds, search, diagnostics, the jump list and long lists each have an `existing-only` scenario in `Minga.Test.Storyboard.Scenarios.Navigation`. Each one renders, so its model carries the focused window's cursor and committed viewport, and its checks say where both land. `test/storyboard/scroll_test.exs` scrolls the same file by keys and by the wheel: `Session.wheel/2` sends the `scroll_batch` intent both frontends report, and `Session.presented/1` reads the rows the committed frame shows.

**Design checks.** `Minga.Test.Storyboard.Assertions` asserts against the semantic model by structure and token name, never by pixel: modeline segment order, which-key groups and counts, state words and colour roles from `Minga.Design.Tokens`, keys shown on transient surfaces, the open and focused surface, and the empty-state anatomy. A check that waits on a ticket is written with `Check.pending/3`; the suite runs it anyway and fails when it starts to pass, so the ticket that lands the surface turns it on.

**The flow explorer.** `Minga.Test.Storyboard.Explorer` presses every key the active trie offers from every built scenario (the Vim normal keys and every leader binding from `edit.plain`, every which-key child from a which-key scenario), plus the scenario's designed exits, each from a fresh editor. Keys come from the keymap, so they follow key moves. It classifies where each key lands, checks the way out within three presses of `esc` or `q` to a resting view (a `home = true` scenario, such as plain editing or the project home), and prints the screens it cannot classify. A random key walk (`key_walk_property_test.exs`) checks the way out and a defined state after every step. Violations that exist today are listed with their issue in `test/fixtures/storyboard/known_violations.tsv`; the list only shrinks.

**Reuse.** The factory is pure data in, semantic model out, so other suites (the frame renderer in #4036) drive the same scenarios and journeys:

```elixir
session = Minga.Test.Storyboard.Registry.drive("edit.whichkey.leader", rendering: :enabled)
model = Minga.Test.Storyboard.Session.model(session)
{:pending, _scenario, _issue, frames} = Minga.Test.Storyboard.Journeys.run(journey)
```

`Session.model/1` returns a `Minga.Test.Storyboard.Model` (the `Minga.RenderModel.UI` plus derived facts); `Journeys.run/2` returns the frames it saw, one per step, as far as the first pending surface.

## Run Storyboard on a Mac

Run Storyboard from the repository root before opening a PR that adds or changes a scenario or affects what it draws. Use a logged-in macOS session with Xcode, XcodeGen, Python 3.11 or later, and the project toolchains and dependencies in [Contributing](https://github.com/getminga/minga/blob/main/CONTRIBUTING.md#build-from-source).

```bash
scripts/check_storyboard
```

The command checks the scenario inventory in its final phase, runs the tagged Elixir suite, draws the terminal and macOS frames, verifies the expected frame files and layout sidecars, and runs the layout audit. It writes transcripts, frames and the audit report under `_build/storyboard`. Open `_build/storyboard/audit.md` for measurements and findings, then inspect the affected frames in `_build/storyboard/renders/` against their design boards. Record the command result and describe any visible changes by scenario and frontend in the PR. Storyboard uses the frames from this run directly, with no saved baseline.

**What renders.** Each built scenario renders in three themes (Catppuccin Frappé, astrodark and Catppuccin Latte). The terminal still renders at 80x24, 120x40 and 150x38. macOS uses one standard window, 1440×900 points, for palette coverage. A scenario gets a compact render only where the smaller window exercises a different layout: `search.buffer.no_results` at 480×800 in Frappé checks that the notice keeps the shortcut but drops its action label. `Minga.Test.Storyboard.Render` drives the scenario once per selected target and records the packets. The frontends replay them through their production decoders:

- the Go TUI in `go/tui/internal/ui/storyboard_render_test.go` writes a text grid with its style runs (every cell's colours and attributes);
- macOS, in PreviewHost's storyboard mode, hosts the production `ContentView` and Metal editor in a real window and writes a PNG plus an export of every anatomy part the chrome tags with `View.anatomyPart(_:)`: its frame, text and baseline in window points.

`chrome.tooltip` is a frontend replay: the BEAM records `edit.working`, then each renderer moves onto the needs-you segment, verifies the visible explanation and key, and verifies that moving away dismisses it. The headless flow graph still sees `edit.working`; tooltip visibility belongs to the frontend. PreviewHost captures the detached AppKit help window and places its actual pixels where the system drew it. The local check reports that it skips the native frames for this scenario by default. Run `scripts/check_storyboard --interactive-tooltip` when a change affects the native tooltip. Use a dedicated desktop with input permission because PreviewHost takes focus and moves the pointer.

`test/storyboard/render_test.exs` drives every scenario at every terminal size in every theme and checks that the grid stays the same when the colours change. The text grids and part exports provide measurements for the audit.

**The editor grid on macOS.** The BEAM lays out in the rows and columns the frontend reports (ADR-0001). `test/storyboard/macos_geometry.json` records that grid for each native window size. Sidebars take columns, and drawers and the minibuffer take rows. Each window's `chrome_grid` maps visible surfaces to the measured grid, for example `"tasks_drawer+minibuffer:2": {"rows": 28}`. Omit `cols` when the width stays the same. The capture resizes the editor to that grid, just as the frontend does in production. A missing combination fails `render_geometry_test.exs`; a wrong size fails native replay with the measured size. The terminal measures its own header, which is always one row.

A visible minibuffer adds its offered choice count to the key: `minibuffer:0` for typed input without choices, `minibuffer:2` for two choices, and so on. Append `:overflow` if the minibuffer shows a count of more results. The fixture records the measured grid for that presentation; it does not compute the native view’s height.

**The layout audit.** `design/tools/storyboard/audit.py` measures every rendered frame against [anatomy.md](anatomy.md), including token gaps, row pitch, alignment, clipping, truncation and macOS hit targets. A finding without an exception fails the local check. See [The layout audit](anatomy.md#the-layout-audit) for the rules and the exceptions file.

The native audit checks an empty picker's action labels and annotations separately. The picker has no exterior shadow, so the audit can exclude its panel from editor samples without excluding visible text around it.

The native audit samples the mode pill at the label's bounds, so its measurement covers the text ink without including the pill edges or a nearby panel's shadow.

## Visual review

Visual review is a look-back against the design boards. It can catch a surface that passes the layout audit and still reads badly, or one that tells a different story on each frontend. When the owner asks, or after the last pull request of a major ticket merges, two independent reviewers check the local frames against the boards and [anatomy.md](anatomy.md) using the [rubric](visual_rubric.md). A polish critic then runs once. See [Run the visual review](https://github.com/getminga/minga/blob/main/docs/recipes/visual-review.md) for the inputs and record format.

## Journey strips

The main journeys run as scripted flow tests that also emit a strip of frames for review:

- approve a request;
- review and keep a change;
- recover from a rate limit;
- a test fails, you ask Minga to fix it, then review the fix;
- open a file across a multi-file change;
- peek into a subagent and step through its siblings.

A broken step fails the local suite. Reviewers can read the strip frame by frame on both frontends. The journeys are scripted in `Minga.Test.Storyboard.Journeys`, each step a designed exit from `scenarios.toml`, and run in `test/storyboard/journeys_test.exs` up to their first pending surface.

## Codifying the vocabulary

The factory depends on the frontends drawing from the same vocabulary, so the vocabulary becomes generated code before the factory exists:

- **Design tokens** in one file, generated by `mix codegen` into Swift, Go and Elixir: colour roles, the six state words and their five shapes (glyph, word, colour, terminal glyph, accessibility label), twist variants, and voice strings. A guardrail test rejects hard-coded colours outside the generated files.
- **Marks** as source assets in [`marks/`](https://github.com/getminga/minga/tree/main/docs/design/marks), consumed by the macOS asset catalog and mapped to terminal glyphs in the tokens.
- **Keys** stay in the keymap code. `keys.md` and the which-key layout become generated from the scope tries, with tests for the rules in [keys.md](keys.md#rules).
- **Ordering decisions** move to the semantic model. For example, the BEAM sends modeline segments with priorities, and a frontend only drops the lowest priorities to fit its width, the same split as [ADR-0001](../adr/0001-frontend-owns-row-fit.md).

## Order of work

1. Record the design (ADR-0006 and these files).
2. Build the inventory and the design-time flow map; design the missing scenarios in batches.
3. Design tokens and code generation.
4. The storyboard factory: scenarios on both renderers, then the flow graph, then journey strips.
5. Surface-by-surface migration, each landing with its scenarios.
