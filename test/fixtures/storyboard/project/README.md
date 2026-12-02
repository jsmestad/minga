# Ledger

Plain-text accounting for teams that keep their books next to their code. Ledger reads journal files from a workspace, finds postings fast, and runs your checks before a close.

## Getting started

Install Elixir 1.18 or newer and Go 1.24 or newer, then fetch the dependencies:

```sh
mix deps.get
mix test
cd tui && go build ./...
```

## What is inside

- `lib/ledger/search/`: project search over journals, backed by ripgrep with a grep fallback.
- `lib/ledger/workspace/`: workspace roots and the rules that authorize a recursive scan.
- `lib/ledger/tasks/`: test runner detection for every language in the workspace.
- `tui/`: the terminal client, written in Go.

## Searching journals

Search takes a pattern and optional ripgrep flags after ` -- `:   

```elixir
{:ok, root} = Ledger.Workspace.Root.directory("~/books")
{:ok, matches, _truncated?, :visible} = Ledger.Search.ProjectSearch.search("invoice_total -- -g *.ledger", root)
```

Each match carries the file, line, column and text. Text stays UTF-8 throughout, so a posting such as `Café Crème 東京駅 ☕` comes back exactly as written.

## Contributing

1. Open an issue that describes the problem.
2. Keep pull requests small and include a test.
3. Run `mix format` and `mix credo --strict` before you push.
