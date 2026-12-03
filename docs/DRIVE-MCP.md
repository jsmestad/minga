# Driving Minga.app from an agent over MCP

`scripts/minga-drive mcp` is a Model Context Protocol server that lets an agent in any MCP-capable harness drive isolated debug Minga.app instances live. The agent launches an instance, clicks and types in it by naming what's on screen (`filetree/row:lib/ledger`, `picker/item:project_search.ex`), and gets back a capture of what the window shows. It is the live counterpart of the script runner, `scripts/minga-drive run`, and both share one launcher and one socket client, so a step that works in one works in the other.

Each instance is a checkout's debug build with its own private profile and project copy. It takes input in its own window, never the shared pointer or keyboard focus, and it never comes to the front, so you can keep typing while an agent drives one or several instances. Two agents can each run their own server at the same time for the same reason. [Out of the way](#out-of-the-way) explains how.

This server is unrelated to `docs/MCP.md`, which covers Minga's own agent connecting to MCP servers as a client.

## Add the server to a harness

Register the server once, from any Minga checkout. It drives its own checkout by default, and `launch` takes a `checkout` to drive any other worktree of the same repository (see [Drive another worktree](#drive-another-worktree)), so one registered server serves every agent and every worktree. Without `--no-build`, every `launch` runs the checkout's build steps first. The first build of a checkout can take several minutes, so build once beforehand; later builds are incremental and quick when nothing changed:

```bash
scripts/minga-drive run test/drive/open_by_target_name.jsonl   # builds, then proves the driver works
```

Because every launch builds, an instance launched after you change Swift or Elixir code runs the changed app, even when the server has been running for a long time. Register the server with `--no-build` only if you rebuild yourself, with `mix swift.build` (see `macos/AGENTS.md`), after each change; otherwise a launch runs whatever was built last.

Relaunching a checkout rebuilds it, so quit the older instances of that checkout first; a build under a running instance replaces the app it runs from.

**Claude Code**

```bash
claude mcp add minga-drive -- "$PWD/scripts/minga-drive" mcp
```

The entry is local to this checkout by default; `--scope user` makes it available everywhere, and `--scope project` writes it to the checkout's `.mcp.json`.

**Codex**

```bash
codex mcp add minga-drive -- "$PWD/scripts/minga-drive" mcp
```

Codex stops a tool call after 60 seconds by default, and a cold launch can take longer. In `~/.codex/config.toml`, add `tool_timeout_sec = 300` to the `[mcp_servers.minga-drive]` table that command writes.

**omp**

omp reads MCP servers from `.omp/mcp.json` in the project, `~/.omp/agent/mcp.json` for every project, and a Claude-style `.mcp.json` in the project root. Add:

```json
{
  "mcpServers": {
    "minga-drive": {
      "command": "/absolute/path/to/minga/scripts/minga-drive",
      "args": ["mcp"]
    }
  }
}
```

**pi**

pi before 0.99 has no MCP support of its own. Install the adapter with `pi install npm:pi-mcp-adapter`, restart pi, and add the same `mcpServers` entry as for omp to the project's `.mcp.json`; the adapter reads it. From pi 0.99, `pi mcp add` registers a stdio server directly (`pi mcp add --help`).

## Tools

| Tool | What it does |
|---|---|
| `launch` | Starts an instance and waits for its first frame. Optional: `checkout` (the worktree whose build to run; see below), `copy` (project path to a file or folder relative to that checkout, or absolute), `files` (project path to text), `open` (a project file; without it the project folder opens), `width` and `height` (points), `config` (lines for the instance's `config.exs`), `agent` (a scripted stand-in agent, below). Returns the instance id. |
| `list_targets` | Every clickable thing a pointer reaches right now, each with its name, role and frame. A which-key row also includes its displayed `keyHint`. `all: true` adds covered targets with what covers each. |
| `click`, `hover`, `scroll` | Aim with `target` (a name from `list_targets`), `x` and `y` (window points, top-left origin) or `row` and `col` (a cell of the active editor pane). |
| `drag` | Presses at `from`, moves with the button held to `to` or by `by` (`dx` and `dy` in window points), and releases there. `from` and `to` each take a `target`, `x` and `y`, or `row` and `col`. Optional: `button`, `modifiers`, `steps` (mouse-dragged events along the way, default 10). |
| `act` | Any other `minga-drive` action: `key` (Vim notation, such as `<Space>ff`), `text`, `wheel`, `resize`, `waitFrame`, `targets`, `placement` (see [Out of the way](#out-of-the-way)). A key with Command held goes to the menu bar first, as a keyboard's does, so `<D-q>` asks to quit and `<D-s>` saves. Keys after a Command key go one at a time to whatever is key then, and Quit's prompt only appears once the editor core answers, so send keys for the prompt in a later `act`, after `waitFrame`. |
| `capture` | By default, saves and returns the window PNG and detailed JSON. Use `format: "summary"` for presented panes, active buffer, viewport sizes, cursor, scroll position, open windows, and focus. A summary creates no capture files or image and omits visible text. `name` applies only to full captures. |
| `expect` | Checks the current presented state or a named full capture without sending input. Returns `passed`, the actual and expected values, and the evidence for the check. |
| `quit`, `list_instances` | Ends an instance or lists the running ones. Closing the server quits every instance it started. |
| `activate` | Activates a native file-panel control from `list_targets.nativeTargets`, including navigation controls. Does not send a mouse event. |
| `select` | Replaces the native Open panel selection without opening anything. Pass one exact file name as `target`, or several exact file names as `targets`. |
| `set_filename` | Sets the name in a native Save As or New Folder sheet without saving or creating anything. |

In a summary, `focus.window` names the window the driver routes keys to. `focus.committedResponder`, when present, is the editor core's last reported responder kind. `focus.control`, when available from AppKit, identifies the current native control separately. An instance's normal transcript records both kinds of capture.

Input tools wait for the editor to handle the input and present the frame before they return, so the next `capture` or `list_targets` sees the result. Pass `settle: false` to skip that wait.

CUA mode distinguishes tapping Space from holding it through another keypress. To enter its Windows leader group, pass `{"action":"keyChord","hold":"<Space>","tap":"w"}` as the `action` argument to `act`, then send a separate `key` action with `"keys":"v"` to split the editor to the right. `hold` takes one unmodified key and `tap` takes one different key without Command. Older builds that do not support `keyChord` reject the action without typing either key.

Give the project copy a marker such as `mix.exs` or `.git`; without one, the file tree and the picker have no project to show.

## Use MCP for everyday UI checks

Use `minga-drive` MCP for live exploration, reproduction, and verification. Launch an isolated instance, prefer named targets from `list_targets`, and use `expect` to check what changed. Use a full `capture` when you need visual evidence. Keep `minga-drive run` for repeatable, checked-in regressions and CI.

Call `expect` with the instance ID and the check you need:

- The active buffer: `{"instance":"1","that":"buffer","value":"report.ex"}`
- No open overlay: `{"instance":"1","that":"windows","value":[]}`
- The instance remains in the background: `{"instance":"1","that":"staysBehind"}`

For a before-and-after comparison, take a full `capture` named `before`, perform the action, then call:

```json
{"instance":"1","that":"viewport.cols","op":"<=","baseline":"before","plus":-20}
```

The default is to check the currently presented frame once, without polling or writing an image. Pass `capture: "before"` to check that named snapshot instead. Capture names are local to the instance. A completed check with `passed: false` is a mismatch, not a failed tool call.

## Out of the way

A driven instance is a background app. It never becomes the active app, so it never takes the keyboard or the front from the app you are typing in, at launch or on any action, and it shows in neither the Dock nor the app switcher. Its activation policy is `.prohibited` from before AppKit handles its launch, which closes every route to activation at once, including a click AppKit would otherwise answer by activating the app.

Its window opens tucked past the bottom-right corner of the right-most screen, and below the normal window level, so it sits behind every other app's windows even when AppKit orders it front. AppKit keeps part of a titled window on its screen, so a corner a few dozen points across stays there, behind everything; the rest is off the screen. The window still draws there, and `capture` still captures it, because the driver sends every event into the window itself and captures the window's own image. A move or resize puts it back in the corner at once, and an alert, sheet or popover moves with it, so none of them shows either. Every point the driver reports or takes is in window points, so where the window sits never shows in a script.

Because the instance is never active, SwiftUI does not refresh the menu bar's items for it, so before a key with Command held the driver brings the menu items up to date, as AppKit does before it opens a menu; `<D-o>` and `<D-s>` then find their items enabled.

The `placement` action reports the facts behind this: whether the instance is active, its activation policy, which app is frontmost now and was when the instance started, and for each window its frame in screen coordinates, how much of it is on a screen, whether it is key, and whether it is in front of a window of the frontmost app. In a script, `{"action": "assert", "that": "staysBehind"}` checks them all; `test/drive/stays_behind.jsonl` launches an instance while another app is frontmost, clicks, types, resizes and opens a sheet, and asserts after each step that the other app is still active and in front.

## Drive another worktree

`launch` runs the server's own checkout unless `checkout` names another worktree of the same repository, as `git worktree list` shows them. It takes any of three forms:

- An absolute path inside the worktree, or one starting with `~`, such as `/Users/me/code/minga-worktrees/feat-thing-4741/lib`.
- The worktree's branch name, such as `feat/thing-4741`.
- A ticket number, `4741` or `#4741`, which matches a worktree whose branch or folder name contains it as a whole number.

If nothing matches, or a ticket number matches more than one worktree, `launch` fails and lists the candidates, so the agent can name one by path or branch instead. The reply and `list_instances` show each instance's `checkout`.

The instance then runs entirely from that checkout: the server runs the build steps there (at every launch, and never twice at once for the same checkout, so a second launch waits for the first one's build), starts its `bin/lib/minga-mac`, and uses its `macos/DerivedData` app. With `--no-build`, a checkout without a built app makes `launch` fail with the commands that build it. Instances from different checkouts run side by side, and every other tool finds an instance by its id as before.

The driver itself, the code that talks to an instance's control socket, stays the server's own. That is fine while the socket protocol in the two checkouts agrees. A branch that changes the protocol (`macos/Sources/Driver/`) is driven with `scripts/minga-drive run` from its own worktree, or with a server started from that worktree.

## A scripted stand-in agent

Live checks of conversations, Tasks and review need an agent that answers on cue. Give `launch` (or a script's launch line) an `agent`, and the instance's agent sessions use the stand-in model `minga-drive:stand-in`, which plays the script with no network and no credentials. `agent` is a list of turns, or the path of a JSON file holding that list, relative to the checkout, absolute, or starting with `~`.

Each turn answers one prompt in a conversation, in order: the first prompt gets the first turn, the second prompt the second. Every field is optional:

```json
[
  {
    "reply": "Giving the notes a title.",
    "edits": [
      {"edit": "notes.md", "old": "TODO: fill in the title", "new": "# Stand-in title"},
      {"create": "lib/hello.ex", "text": "defmodule Hello do\nend\n"},
      {"write": "README.md", "text": "The whole new file.\n"},
      {"delete": "lib/unused.ex"}
    ],
    "done": "Titled the notes."
  }
]
```

- `reply` shows when the prompt arrives, and `done` after the edits have run.
- `edit` replaces text that occurs exactly once in the file, `write` replaces the whole file, `create` makes a new file, and `delete` removes one. Paths are project paths, and each file takes at most one edit per turn.
- A prompt past the end of the script gets a reply saying so.
- `write`, `edit` and `delete` need the whole file in one `read_file` result to get its revision, so a file too large for one read is refused, the same as for a real model.

The stand-in edits the way a model does: it reads each file it changes with `read_file`, then calls `write_file`, `edit_file` or `delete_file` with the revision that read reported (a `create` needs no read). Minga's own agent loop runs those calls, so they ask for approval under your `:agent_tool_approval` setting, and they show in the conversation, the Tasks drawer and review exactly as a real model's edits do. Add `"set :agent_tool_approval, :none"` to `config` to skip the approvals.

The stand-in exists only in dev builds, and only an instance started with the driver socket and a script runs it; a script the editor cannot parse stops the instance at startup, and its `minga.log` says why. `test/drive/stand_in_agent.jsonl` sends a prompt, approves the edit, publishes it, and captures the file and `*minga-review*`.

## Target names

A name is `surface/role:label`. It describes what the thing is, never where it sits, so it stays the same across frames and window sizes:

- `filetree/row:lib/ledger`: a file tree row, by its path in the project.
- `picker/item:project_search.ex`: a picker result, by its label.
- `modeline/button:Normal mode`: a button, by the surface that holds it and its accessibility label.
- `editor/pane:report.ex, pane 1`: an editor pane, by the label the editor reads aloud.

When several targets share a name, each gets `#1`, `#2` and so on, top to bottom, then leading to trailing.

- `alert/button:Cancel`, `sheet/button:Open`, `popover/button:Star`: a control in an alert, sheet or popover, which opens a window of its own over the editor window.
- `editor/divider:vertical`, `editor/divider:horizontal`: a split divider, which `drag` moves to resize the split.

Numbered names such as `#1` follow the current visual order, so they can refer to a different control after a list changes. For numbered controls the driver can identify individually, `list_targets` returns a `targetRef`. Pass it as the `target` value for a pointer action, including `from.target` or `to.target` for a drag. If the window changes or you list the targets again, an expired reference sends no input. The original names still work if you want to target the current position in the list.

A target action resolves the name against the window as it is when the action runs and sends a real mouse event at the target's centre, through Minga's own hit testing, so mouse bugs stay catchable. If no target has the name, or something else covers the centre (a picker over the file tree, say), the action fails with that reason and sends nothing.

## Alerts, sheets and popovers

An `NSAlert` shown as a sheet, a native file panel and a SwiftUI popover each open a window of their own over the editor window. `list_targets.windows` identifies those windows. Pointer targets under `targets` receive real events through hit testing. Keys go to the open sheet, a popover that takes the keyboard, or the editor. `capture` draws the overlays where they sit.

While an alert or sheet is open it takes every click, so targets behind it are covered. Native Open and Save panels run in a separate macOS service and do not take the driver's pointer or key events. Use the exact name and tool in each `list_targets.nativeTargets` entry. Activate a folder to navigate, then re-list the visible entries. To open a file, select it, re-list, then activate Open. To save a file, set the filename, then activate Save. You can activate the disclosure to expand the Save panel and choose a folder. Capture the window to confirm the result. These operations require the driver's launcher to have macOS Accessibility permission. To drive Minga's own quit prompt, see `test/drive/quit_prompt_cancel_discard.jsonl`.

Named file entries appear in the native panel's List view. If the panel is showing Icons or Columns, activate View Options, re-list, then activate the List menu item.

To reach an offscreen file, activate Next page or Previous page from `nativeTargets` and re-list. Each page overlaps the previous one so partially visible rows are not skipped. Activate Parent folder to go up one directory.

To create a folder from Save As, expand the panel if needed, activate New Folder, and re-list. Use `set_filename` on the folder name field, then activate Create or Cancel. The Save As controls become available again once the New Folder sheet closes.

If Save As warns that a file already exists, re-list targets and read `nativePrompt` to confirm the file. Pass the Cancel or Replace button's `targetRef` to `activate`. The reference is valid only for that listing and can be used once. Save itself never confirms the warning.

While a native alert or sheet is open, pointer actions cannot reach windows beneath it, even when given raw window points or editor cells. Editor cells still mean the editor, not a position in the sheet. To point into a sheet, use a reachable named target or window points inside it.

## Drag

`drag` sends a real press, mouse-dragged events and a release, so Minga's own hit testing decides what the press grabs. `test/drive/drag_split_divider.jsonl` drags `editor/divider:vertical` by `{"dx": -200}` to narrow the left pane, then to a point to widen it. Both ends resolve before the first event; the whole drag goes to the window the press lands in, as AppKit sends it.

Names come from the window's accessibility tree and the anatomy parts the chrome tags (`macos/Sources/Driver/DriverTargets.swift`). A view becomes a well-named target by having an accessibility label, and an accessibility identifier when the label alone doesn't say what it is: the file tree row's identifier carries its path. Go TUI instances are not drivable yet.

## Output

Each server creates a private directory under `tmp/drive/` or the parent directory you give with `--out`. The `output` path returned by `launch` points to that instance's copy of every capture's PNG and JSON, `transcript.jsonl`, `minga.log`, and the editor's own logs. The profile and project copy are deleted when the instance quits.
