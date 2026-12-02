---
name: minga-snapshot
description: Capture and verify Minga UI on macOS and the Go terminal frontend, from PreviewHost screenshots of SwiftUI chrome to live interaction checks. Use for "preview", "screenshot", "snapshot", "show me", "what does X look like", "drive", "live check", "reproduce a scroll bug", or when a rendering or interaction change needs visual proof.
---

# Minga Snapshot

Pick the smallest proof that covers the change, and use both frontends when the behavior is shared. Report fixture results, live interaction and real provider results separately, because each proves something different.

## Rendering and layout

### macOS chrome previews

Run `scripts/preview.sh <ViewName>` for one SwiftUI chrome view, `scripts/preview.sh --all` for every registered view, or `scripts/preview.sh --agent-workspace --wall-timeout 600` for the full workspace fixture. Set `PREVIEW_OUTPUT_DIR` to a private directory; without it the PNGs land in `macos/Tests/Snapshots/` inside the repo. `docs/recipes/capture-agent-workspace.md` has the capture and provenance rules.

Look at the PNG; the exit status says nothing about layout. PreviewHost is a small macOS app target that renders one view with mock state, captures the window to a PNG, and exits. It needs no BEAM, Metal renderer or protocol stack, so it builds fast, but it doesn't exercise live input.

The view names are the `case` labels in `PreviewRegistry.view(named:)` in `macos/Sources/PreviewRegistry.swift`, and the mock state lives in the `macos/Sources/PreviewRegistry+*.swift` files. To add a preview, add a `case` there with a private factory that builds realistic state and returns the view; `scripts/preview.sh` reads the registry, so there is no second list to update.

If a list view captures blank, it is probably lazy: lazy stacks inside a `ScrollView` can render zero rows in an offscreen capture. Add the view name to `eagerLayoutViews` in `macos/Sources/PreviewSnapshotPolicy.swift` and have the view honor its eager layout flag, as `FileTreeView` does with `usesPreviewEagerLayout`. Full-window views also need their size and capture mode in that policy file. Build errors from `xcodebuild` are surfaced directly; PreviewHost exits non-zero and names the failing step (window, bitmap, PNG encoding or file write).

### Go TUI

Follow "Capture actual terminal output" in `docs/CHARM_TUI.md` to build the candidate renderer and run `scripts/go_tui_capture.py`, then read the `.txt` or `.grid.json` at each relevant size. This runs the production renderer on recorded frames, so it proves the cells, not live BEAM interaction. The boot smoke proves only startup and sizing.

## Live interaction

Run the real frontend and BEAM from the candidate checkout, with a disposable profile or isolated HOME and XDG directories and uniquely marked test data. Touch only the test window or terminal you own. Try a normal and a narrow layout when placement or hit targets matter. Check the visible outcome, and when the change is about ownership or side effects, also check the BEAM outcome with a read-only observation; a delivered event or render acknowledgement proves neither.

- **macOS:** drive debug instances with `scripts/minga-drive`. For a live check, step by step, use its MCP server (`scripts/minga-drive mcp`; `docs/DRIVE-MCP.md` shows how to add it to Claude Code, pi, omp or Codex): launch an instance, `list_targets`, click or hover by target name such as `filetree/row:lib/ledger`, capture, quit. An alert, sheet or popover is reachable the same way: its controls are targets such as `alert/button:Cancel`, clicks land in its own window, and the capture shows it (`<D-q>` with a modified buffer and auto-save off raises the quit prompt). `drag` moves a real mouse from a target, point or cell to another, or by an offset; drag `editor/divider:vertical` to resize a split. One registered server drives every worktree: pass `checkout` to `launch` (an absolute path inside the worktree, its branch name or its ticket number) to run that worktree's build, and the instance builds and runs from there; `docs/DRIVE-MCP.md` has the details. For a check worth keeping, write a short script in the `test/drive/*.jsonl` format (launch, then key, text, scroll, click, drag or resize, then waitFrame, capture and assert), run it with `--instances N` when window sizes or timing matter, and read each capture's PNG and JSON. The instances run in the background with private profiles, so they never touch your screen or the user's. A script that reproduces a bug belongs in `test/drive/`, where it becomes the fix's regression check. The script format is in `scripts/minga-drive --help` and the "Driving many instances" section of `macos/AGENTS.md`. Use computer use only for what the driver cannot prove: trackpad gesture recognition and momentum before AppKit builds the event, input methods, and real activation or focus between apps. Then launch as described in `docs/recipes/capture-agent-workspace.md` and drive only the test window you own, bound to it by PID and window identity. Prefer window-targeted background input, and use foreground control only when the route under test needs it. Accessibility value writes don't count as keyboard input and accessibility activation doesn't count as a click. If the route you need is unavailable, report the blocker or ask a human to do it.
- **Go TUI:** launch `bin/minga` in a real PTY (not `mix minga` or the renderer alone), using a PTY driver or terminal that can send the keys and mouse events and capture the screen. A named, long-lived PTY session keeps the instance addressable across steps.

**Scripted agent checks on macOS:** When a conversation, Tasks or review check needs the agent to reply or edit files, pass an `agent` script to `launch`. The script is a list of turns with optional `reply`, `edits` and `done` fields. Each file can have one `create`, `write`, `edit` (with `old` and `new`) or `delete` operation per turn. The stand-in uses Minga's real tools, approvals and review without network access or credentials. See `docs/DRIVE-MCP.md` for the format and `test/drive/stand_in_agent.jsonl` for a runnable example.

Report what you tested (candidate, frontend, viewport, action, input route), what you expected and what you saw, and sanitized artifact paths. Say whether a failure came from permissions, the harness, the runner or the product, and report a blocked check as blocked, not passed.

A fixture proves local behavior only. Provider connectivity needs an authorized real request on a supported account. Keep real credentials, raw input traces and private transcripts out of evidence.

The masked API-key entry walkthrough for #3450 is in `references/api-key-walkthrough.md`.
