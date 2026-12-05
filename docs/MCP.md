# MCP servers

Minga can attach multiple Model Context Protocol (MCP) servers to each native agent session. This is useful when your workflow spans separate local tools for files, GitHub, Linear, browsers, databases, or internal systems, and you want those tools to appear next to Minga's built-in file, shell, git, and LSP tools.

## Hand a task to a running source build

To keep editing while another local harness supplies the goal, opt in when you launch Minga from source on macOS or in a Go terminal. For example, from the Minga checkout:

```sh
MINGA_TASK_MCP=1 bin/minga +gui /absolute/path/to/project
# Or, in a terminal:
MINGA_TASK_MCP=1 bin/minga-go /absolute/path/to/project
```

Minga reports a **Task MCP descriptor** path in Messages. Configure the other harness to launch `scripts/minga-task-mcp --checkout /absolute/path/to/project --descriptor /absolute/path/from/minga.json` over stdio. Use the project root, not its source file or the path to a different Minga build. The descriptor is private to your OS account and names just that launch. Give the path only to a local harness you trust to start work and read the results; do not share the file or its contents.

`submit_task` takes a `goal` and a caller-generated UUID, `submission_id`. Keep that UUID if you need to check whether the same goal already started. `read_task` takes the returned `handle`. When it says `needs_you`, open Tasks in Minga to see what is waiting. The harness cannot answer an approval, resume a task, execute a tool directly, or send an editor command. Tool calls by the task still follow Minga's normal policy.

Disconnecting does not cancel work. `submission_expired` means that queued submission did not start. `submission_unknown` means the reply was lost and the task may have started. To reconcile, explicitly send the **same UUID and goal** to the **same launch** while the receipt is retained; the bridge never retries for you. A new UUID can create a second task.

Receipts do not follow later turns. The text is limited to 16 KiB, and `truncated` says when the receipt omitted text. A completed receipt separates the model's `result`, `observed_tools` text and `observed_checks`. Check counts and up to 32 foreground shell outcomes and exit codes come from the processes that ran, not from model prose or a clipped preview. An empty check list is not a pass.

Each launch retains up to 32 pending and 128 settled receipts. There is a separate limit of 160 live externally started conversations. A finished turn still occupies a conversation slot until the session and its running work stop; nothing is stopped to make room, and ordinary editor starts do not use these slots. Minga reports unknown or expired handles rather than starting the work again. Quitting the editor removes access to that launch.

The rest of this page describes the opposite direction: Minga using tools from a server you configure.

## Configure stdio servers

Set `:agent_mcp_servers` in your Minga config. The value is a list of maps. Each map has a stable display name, launch command, optional args, optional environment variables, and an optional `enabled` flag.

```elixir
Minga.Config.set(:agent_mcp_servers, [
  %{
    name: "workspace",
    command: "node",
    args: ["/Users/me/tools/workspace-mcp/server.js"],
    env: %{
      "WORKSPACE_ROOT" => "/Users/me/code/my-project",
      "API_TOKEN" => System.fetch_env!("WORKSPACE_MCP_TOKEN")
    }
  },
  %{
    name: "github",
    command: "npx",
    args: ["-y", "@modelcontextprotocol/server-github"],
    env: %{"GITHUB_PERSONAL_ACCESS_TOKEN" => System.fetch_env!("GITHUB_TOKEN")}
  }
])
```

`name` and `command` are required strings for enabled servers. `args` defaults to `[]`. `env` defaults to `%{}` and may use string or atom keys, but values must be strings. Server names must be unique because they become part of the provider-facing tool name.

Use `enabled: false` to keep a server in your config without launching it:

```elixir
Minga.Config.set(:agent_mcp_servers, [
  %{name: "workspace", command: "node", args: ["/Users/me/tools/workspace-mcp/server.js"]},
  %{name: "browser", enabled: false}
])
```

Disabled entries are ignored at session start, so you can leave incomplete or temporarily unavailable server configs in place while you work.

The native provider starts enabled servers when the agent session starts. Each server launches independently. For every healthy server, Minga speaks MCP over JSON lines on stdio, sends `initialize`, sends `notifications/initialized`, then calls `tools/list`. If one server fails, Minga adds a system error message naming that server and continues with built-in tools plus tools from the other healthy MCP servers.

## Tool names

MCP tool names are prefixed before they are sent to the LLM so they are safe and do not collide with built-ins or tools from another MCP server. A server named `workspace` with a tool named `find symbols` becomes:

```text
mcp_workspace__find_symbols
```

The prefix is based on the configured server name. Minga sanitizes characters that model providers do not allow in tool names. If two generated names still collide, Minga adds a numeric suffix to the later tool name.

Minga keeps the original MCP tool name internally. When the LLM calls `mcp_workspace__find_symbols`, Minga sends `tools/call` to the `workspace` MCP server with the original name, `find symbols`, and the arguments from the model.

MCP tools are treated as destructive by default when `:agent_tool_approval` is `:destructive`, so Minga asks before running them unless you add per-tool permissions.

## Worked example

The filesystem reference server is a good first smoke test because it exposes familiar file tools through MCP. Install Node.js, then point the server at the directory it is allowed to read and write:

```elixir
Minga.Config.set(:agent_mcp_servers, [
  %{
    name: "filesystem",
    command: "npx",
    args: ["-y", "@modelcontextprotocol/server-filesystem", "/Users/me/code/my-project"]
  }
])
```

At session start, Minga lists the server tools and exposes them with the server prefix. For example, a filesystem tool named `read_file` becomes `mcp_filesystem__read_file`. The model can call that tool during a normal agent turn. The result is appended as a normal tool result, just like Minga's built-in `read_file` or `grep`.

If one server exits halfway through the session, Minga adds a system message naming the MCP server and the reason. The provider stays alive, removes only that server's MCP tools from future LLM requests, and built-in tools plus other healthy MCP servers keep working.
