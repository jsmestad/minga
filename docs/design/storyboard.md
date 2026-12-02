# Storyboard

Two frontends drift apart one reasonable local decision at a time. Prose specs and hand-drawn mockups do not stop that, because nothing fails when the code disagrees with them. The plan is to make the design executable: one list of scenarios, drawn by the real renderers on both frontends, with checks for dead ends.

## Two tracks, one scenario list

**1. The design storyboard (now).** An inventory of every screen and state on both frontends, in [`scenarios.toml`](https://github.com/getminga/minga/blob/main/docs/design/scenarios.toml), each tagged:

- **designed**: a design board exists and follows these rules;
- **existing-only**: the screen exists in the app but has not been redesigned;
- **missing**: no design and no implementation.

Designed scenarios get a design-time flow map: every exit by key and by click. Missing scenarios get design boards, in batches, for both frontends. The boards are committed in [`design/boards/`](https://github.com/getminga/minga/blob/main/design/boards/README.md), and the inventory board shows every scenario as a grid, so gaps are visible as empty cells.

**2. The storyboard factory (after design tokens).** The same scenario ids become fixtures that build editor state through the BEAM. The macOS harness renders that state offscreen, and the Go TUI renders it to ANSI and then to an image. CI publishes a page with both frontends' renders and a visual diff against `main`.

The factory renders today's UI first, as a baseline. Each migration change then switches its scenarios to the new design, with the design board beside the rendered frame as its acceptance target.

## Parity rule

Every scenario renders on both frontends, or is tagged platform-only with a written reason (for example, "Dock badge: macOS only; the TUI uses a desktop-notification escape code").

## The flow graph

Screens are nodes; keys and clicks are edges. The edges are not written by hand: the scope that is active in a scenario already lists every key that can fire there. An explorer starts the headless editor in each scenario, presses every available key, and classifies the resulting state back into a scenario id. A result it cannot classify is reported as an unaccounted-for screen.

These invariants are checked in CI:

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

The design-time checker trusts the inventory; the factory checks the running editor. It lives in `test/support/storyboard/` (compiled in the test environment, so other suites can call it) and runs as `test/storyboard/`, tagged `:storyboard`, in the **Storyboard (Elixir)** CI job.

```bash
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

## Renders and baselines

The factory's semantic checks prove what a frame says. Renders prove what each frontend draws: every built scenario is drawn by the real renderers on both frontends, and those drawings, not the boards, are the baselines a pull request is compared against.

**What renders.** Each built scenario renders in three themes (Catppuccin Frappé, astrodark and Catppuccin Latte). The terminal still renders at 80x24, 120x40 and 150x38. macOS uses one standard window, 1440×900 points, for palette coverage. A scenario gets a compact render only where the smaller window exercises a different layout: `search.buffer.no_results` at 480×800 in Frappé checks that the notice keeps the shortcut but drops its action label. `Minga.Test.Storyboard.Render` drives the scenario once per selected target and records the packets. The frontends replay them through their production decoders:

- the Go TUI in `go/tui/internal/ui/storyboard_render_test.go` writes a text grid with its style runs (every cell's colours and attributes);
- macOS, in PreviewHost's storyboard mode, hosts the production `ContentView` and Metal editor in a real window and writes a PNG plus an export of every anatomy part the chrome tags with `View.anatomyPart(_:)`: its frame, text and baseline in window points.

`chrome.tooltip` is a frontend replay: the BEAM records `edit.working`, then each renderer moves onto the needs-you segment, verifies the visible explanation and key, and verifies that moving away dismisses it. The headless flow graph still sees `edit.working`; tooltip visibility belongs to the frontend. PreviewHost captures the detached AppKit help window and places its actual pixels where the system drew it. A normal macOS render skips this one scenario and reports the omission. `renders.py render-macos --interactive-tooltip` can take focus and move the pointer. Use it only on a dedicated desktop with input permission; storyboard CI uses a disposable macOS runner and captures all three themes.

`test/storyboard/render_test.exs` drives every scenario at every terminal size in every theme and checks that a theme changes colours, never the grid. It keeps no committed snapshot of its own: the TUI frame of the same session is the text grid the comparison reads. Images are for people; the text grids and part exports are what the comparison reads.

**The editor grid on macOS.** The BEAM lays out in the rows and columns the frontend reports (ADR-0001), so each macOS window size has its grid in `test/storyboard/macos_geometry.json`. The macOS renderer measures its own row fit and fails with the measured grid when the file disagrees, for example after a chrome change moves the editor's edges. Chrome around the editor changes that grid: the project home (`empty_state`) draws no tab bar or breadcrumb, so both frontends report a larger grid there (the TUI computes its home grid: one header row at every width); on macOS the file tree and Git status are a native sidebar beside the editor, and the tasks drawer, and the minibuffer prompt under it, are native views below it. Each window's `chrome_grid` maps the grid-changing chrome open at a scenario's reached frame, joined with `+` (`file_tree`, `git_status`, `tasks_drawer`, `tasks_drawer+minibuffer`), to the grid the window reports then, as `{"rows": 31}` or `{"cols": 125, "rows": 38}`; `cols` defaults to the window's columns. Once a scenario is reached, the capture resizes the editor to that grid, as the frontend's report does in production. A scenario that shows chrome a frontend draws natively beside or below the editor without an entry fails `render_geometry_test.exs`, which names the key to add.

**Baselines.** Main's renders are the baseline. Nearly every pull request changes the UI on purpose, so CI does not fail a change for being a change; it fails a change nobody explained. No pull request commits a baseline. When a pull request goes through the merge queue, the queue's CI run of its commit records that run's renders as the `storyboard-baselines` artifact, with the commit that drew them, and the next pull request compares with them. That commit is the exact commit `main` fast-forwards to, so `main`'s own run of it normally skips the suite and records nothing. A commit that reaches `main` any other way, or a push that changes a dependency or toolchain file whose cache only `main` saves, gets the full run on `main`, which records it. A frontend that run did not draw keeps the previous frames, because CI draws a frontend whenever one of its inputs changes. The nightly run draws every macOS frame and records them too, so a change in the macOS runner's fonts lands on `main`, not on the next pull request.

A pull request compares with the renders recorded for its base commit. The Storyboard job fetches a baseline once and passes the same artifact to the final comparison, so both jobs judge the same frames. CI accepts an older first-parent recording only if its source tree is identical to that of the base commit. If no compatible baseline is ready, the job fails immediately. Once the base's CI records the renders, rerun the failed jobs.

If a push never ran CI or its recording is gone, run the **Backfill a Storyboard baseline** workflow from protected `main` and pass the full base SHA. This workflow draws the terminal and macOS frames at that revision, checks their inventory and layout, and records the exact revision without an earlier baseline. It respects the native tooltip quarantine, so that frame may be absent until the quarantine ends.

```bash
gh workflow run storyboard-backfill.yml --ref main -f "source_sha=$BASE_SHA"
```

After the backfill succeeds, rerun a job whose checkout contains the backfill resolver. Runs created before that resolver reached `main` still use the old lookup and need a fresh workflow run. If a push is missing altogether, backfill the current main SHA as a starting baseline for the next push. The backfill supplies comparison frames only. Release coverage still comes from a successful protected-main CI run.


**Render changes.** A pull request lists every scenario it changes in its description, with the reason, under a `Render changes` heading:

```markdown
## Render changes

- `agent.chat.idle`: the progress line drops its trailing separator
- `chrome.tooltip` (macos only): AppKit draws the native tooltip one point lower
- `agent.*`: the agent header loses its bottom rule
```

An id may be a pattern, such as `agent.*`. A scenario that changed on one frontend only says which, with its reason on the same line: `(macos only)` or `(tui only)`. A pull request that changes no render says `None.` or leaves the section out. The job reads the description when it runs, so after editing it, rerun the **Storyboard renders** job; nothing else needs to run again.

In the merge queue, a queued group is judged by the same rules. Its renders carry every pull request queued ahead of it as well as its own, so the job reads the current description of each pull request in the group (`renders.py describe-merge-group`) and compares with the renders recorded for the group's base commit, which may be the group queued ahead of it. A merge group that passes records its renders as its commit's baseline.

**What fails.** The **Storyboard renders** job passes an explained change on its first run and fails when:

- renders change but the pull request touches no UI path (`UI_PATHS` in `renders.py`: the editor layer, render models, frontend encoders, themes, highlighting, the keymap, both frontends' sources, design tokens and the storyboard itself). A dependency bump or an LSP fix that moves a frame is an accident to find. When the path really draws the UI, add it to `UI_PATHS` in the same pull request;
- a changed scenario is not listed, or its line has no reason;
- a scenario changed on one frontend but not the other, without a reason for that frontend. A first compact render adds coverage and needs a line, but not a frontend;
- a built scenario's render is missing or outside its targets (a crash, or a scenario that failed to render);
- the layout audit has a finding without an exception.

When it fails on the description, the job summary and the pull request comment end with a `Render changes` section that lists every changed scenario, ready to paste with the reasons filled in. A listed scenario that did not change is a note, not a failure.

**The before-and-after page.** Every pull request gets one **Storyboard renders** comment that links the `storyboard-page` artifact and the job summary; the comment is updated in place on each run. The page starts with each changed scenario on both frontends: every changed frame before (main) and after (the pull request), and one frame of a frontend that did not change. Below that it shows every scenario, the journeys, the TUI text diffs and the audit report. Fork pull requests get a read-only token, so they find the same link in the job summary.

**The layout audit.** `design/tools/storyboard/audit.py` measures every rendered frame against [anatomy.md](anatomy.md): token gaps and row pitch, leading edges and baselines, clipping and truncation, macOS hit targets, and the same part measuring the same in every scenario. It reads its numbers from the token scales, never its own. The **Storyboard renders** job runs it and fails on a finding without an exception; see [The layout audit](anatomy.md#the-layout-audit) for the rules and the exceptions file.

The native audit checks an empty picker's action labels and annotations separately. The picker has no exterior shadow, so the audit can exclude its panel from the editor and breadcrumb samples without excluding visible text around it.

The native audit samples the mode pill at the label's bounds. It measures one text ink there, not the decorative pill edges or a nearby panel's shadow.

**Running it.** From the repository root, with the pinned Elixir and Go toolchains and `gh`:

```bash
python3 design/tools/storyboard/renders.py render        # transcripts and TUI frames in _build/storyboard
python3 design/tools/storyboard/renders.py render-macos  # macOS frames (macOS with Xcode only)
python3 design/tools/storyboard/renders.py baseline      # main's recorded renders in _build/storyboard-baseline
python3 design/tools/storyboard/renders.py diff --frontends tui --assume-unchanged macos --description pr.md
python3 design/tools/storyboard/renders.py page          # _build/storyboard/page/index.html, before and after
```

`baseline --ref <commit>` fetches the renders for another commit of `main`. `diff` without `--description` lists the changes without judging them; with a file holding the description you are about to publish, it applies the pull request rules. macOS frames come from CI, because the runner's fonts and SDK decide the exact frames, so a local run compares the TUI and assumes macOS unchanged.

**In CI.** The **Storyboard (Elixir)** job records transcripts and draws the TUI frames. An independent `xcode-27` job draws the macOS frames when a pull request or push changes native render inputs, a macOS-only input (the renderer's tools or the window grid), or the packets recorded for a macOS frame compared with the packets `main`'s renders were drawn from. The nightly CI run also draws all macOS frames. **Storyboard renders** compares both frontends with `main`'s renders, judges the pull request rules, writes the changed scenarios to the job summary, publishes the `storyboard-page` artifact, and on `main` records the next baseline. It is part of the CI gate.

## Visual review

Hard gates decide whether a pull request merges: the semantic checks, the conformance transcripts, the snapshots, the render rules and the layout audit. Visual review catches what they cannot, and never blocks. It is a look-back, not a per-PR step: when the owner asks, or after the last pull request of a major ticket merges, two independent reviewer agents check what shipped against each scenario's board and polish against [anatomy.md](anatomy.md), using the fixed [rubric](visual_rubric.md); a polish critic then runs once. Their verdicts are posted on the pull request as one "Visual review" comment with the number of changed scenarios reviewed. Each finding is fixed in that pull request or dropped; nothing is filed as a follow-up.

CI does not run agents, so the Minga ticket runner runs the review after CI has rendered the storyboard. The procedure, the inputs script and the record format are in [Run the visual review](https://github.com/getminga/minga/blob/main/docs/recipes/visual-review.md).

## Journey strips

The main journeys run as scripted flow tests that also emit a strip of frames for the storyboard page:

- approve a request;
- review and keep a change;
- recover from a rate limit;
- a test fails, you ask Minga to fix it, then review the fix;
- open a file across a multi-file change;
- peek into a subagent and step through its siblings.

A broken step fails CI; reviewers read the strip frame by frame on both frontends. The journeys are scripted in `Minga.Test.Storyboard.Journeys`, each step a designed exit from `scenarios.toml`, and run in `test/storyboard/journeys_test.exs` up to their first pending surface.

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
