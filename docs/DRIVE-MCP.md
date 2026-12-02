# Driving Minga.app from an agent over MCP

`scripts/minga-drive mcp` is a Model Context Protocol server that lets an agent in any MCP-capable harness drive isolated debug Minga.app instances live. The agent launches an instance, clicks and types in it by naming what's on screen (`filetree/row:lib/ledger`, `picker/item:project_search.ex`), and gets back a capture of what the window shows. It is the live counterpart of the script runner, `scripts/minga-drive run`, and both share one launcher and one socket client, so a step that works in one works in the other.

Each instance is the worktree's debug build with its own private profile and project copy. It takes input in its own window, never the shared pointer or keyboard focus, and it never comes to the front, so you can keep typing while an agent drives one or several instances. Two agents can each run their own server at the same time for the same reason.

This server is unrelated to `docs/MCP.md`, which covers Minga's own agent connecting to MCP servers as a client.

## Add the server to a harness

Run these from the Minga checkout or worktree you want the agent to drive; the server drives the debug app of the checkout its script lives in. The first `launch` builds the debug app and the BEAM, which can take several minutes, so build once beforehand and register the server with `--no-build`:

```bash
scripts/minga-drive run test/drive/open_by_target_name.jsonl   # builds, then proves the driver works
```

Without `--no-build`, the server rebuilds at the first launch of each session, which keeps the app current with your edits at the cost of a slow first call. Rebuild with `mix swift.build` (see `macos/AGENTS.md`) after changing Swift code either way.

**Claude Code**

```bash
claude mcp add minga-drive -- "$PWD/scripts/minga-drive" mcp --no-build
```

The entry is local to this checkout by default; `--scope user` makes it available everywhere, and `--scope project` writes it to the checkout's `.mcp.json`.

**Codex**

```bash
codex mcp add minga-drive -- "$PWD/scripts/minga-drive" mcp --no-build
```

Codex stops a tool call after 60 seconds by default, and a cold launch can take longer. In `~/.codex/config.toml`, add `tool_timeout_sec = 300` to the `[mcp_servers.minga-drive]` table that command writes.

**omp**

omp reads MCP servers from `.omp/mcp.json` in the project, `~/.omp/agent/mcp.json` for every project, and a Claude-style `.mcp.json` in the project root. Add:

```json
{
  "mcpServers": {
    "minga-drive": {
      "command": "/absolute/path/to/minga/scripts/minga-drive",
      "args": ["mcp", "--no-build"]
    }
  }
}
```

**pi**

pi before 0.99 has no MCP support of its own. Install the adapter with `pi install npm:pi-mcp-adapter`, restart pi, and add the same `mcpServers` entry as for omp to the project's `.mcp.json`; the adapter reads it. From pi 0.99, `pi mcp add` registers a stdio server directly (`pi mcp add --help`).

## Tools

| Tool | What it does |
|---|---|
| `launch` | Starts an instance and waits for its first frame. Optional: `copy` (project path to a repository-relative or absolute file or folder), `files` (project path to text), `open` (a project file; without it the project folder opens), `width` and `height` (points), `config` (lines for the instance's `config.exs`). Returns the instance id. |
| `list_targets` | Every clickable thing a pointer reaches right now, each with its name, role and frame. `all: true` adds covered targets with what covers each. |
| `click`, `hover`, `scroll` | Aim with `target` (a name from `list_targets`), `x` and `y` (window points, top-left origin) or `row` and `col` (a cell of the active editor pane). |
| `act` | Any other `minga-drive` action: `key` (Vim notation, such as `<Space>ff`), `text`, `wheel`, `resize`, `waitFrame`, `targets`. |
| `capture` | The window PNG as an image, and JSON with the anatomy parts, accessibility tree, targets, and each editor pane's buffer, visible rows and scroll position. Files stay in the instance's output folder. |
| `quit`, `list_instances` | Ends an instance or lists the running ones. Closing the server quits every instance it started. |

Input tools wait for the editor to handle the input and present the frame before they return, so the next `capture` or `list_targets` sees the result. Pass `settle: false` to skip that wait.

Give the project copy a marker such as `mix.exs` or `.git`; without one, the file tree and the picker have no project to show.

## Target names

A name is `surface/role:label`. It describes what the thing is, never where it sits, so it stays the same across frames and window sizes:

- `filetree/row:lib/ledger`: a file tree row, by its path in the project.
- `picker/item:project_search.ex`: a picker result, by its label.
- `activitybar/button:File Tree`, `modeline/button:Normal mode`: a button, by the surface that holds it and its accessibility label.
- `editor/pane:report.ex, pane 1`: an editor pane, by the label the editor reads aloud.

When several targets share a name, each gets `#1`, `#2` and so on, top to bottom, then leading to trailing.

A target action resolves the name against the window as it is when the action runs and sends a real mouse event at the target's centre, through Minga's own hit testing, so mouse bugs stay catchable. If no target has the name, or something else covers the centre (a picker over the file tree, say), the action fails with that reason and sends nothing.

Names come from the window's accessibility tree and the anatomy parts the chrome tags (`macos/Sources/Driver/DriverTargets.swift`). A view becomes a well-named target by having an accessibility label, and an accessibility identifier when the label alone doesn't say what it is: the file tree row's identifier carries its path. Go TUI instances are not drivable yet.

## Output

Each instance writes to `tmp/drive/mcp-<time>-<pid>/instance-<n>/` (or the folder `--out` names): every capture's PNG and JSON, `transcript.jsonl` with every request and reply, `minga.log`, and the editor's own logs. The profile and project copy are deleted when the instance quits.
