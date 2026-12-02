# Elixir Testing

How Minga tests are written, layered, and synchronized. `AGENTS.md` keeps the short version; read this before adding or restructuring tests.

## Elixir Testing

- Test files mirror `lib/` structure: `lib/minga/buffer/document.ex` → `test/minga/buffer/document_test.exs`
- **Descriptive names**: `"deleting at start of line joins with previous line"` not `"test delete_before/1"`
- **Property-based tests** with StreamData for data structure modules
- **Edge cases always tested**: empty state, boundaries, unicode
- **Screen snapshot tests**: follow `docs/recipes/update-snapshots.md` after intentional UI changes and review every baseline diff before committing.

- **Test the public promise at the cheapest layer that proves it:** a pure function first, then a single GenServer, then `EditorCase` input wiring, then rendered output.
- **New test files use `async: true`.** Every `async: false` needs a comment on the line above that names the global resource that forces serialization.
- **No `Process.sleep/1` and no `Process.alive?/1` assertions.** Synchronize with `:sys.get_state/1`, `Process.monitor/1` plus `assert_receive {:DOWN, ...}`, or `Minga.Events` subscriptions. Do not assert on `:sys.get_state` fields when an `EditorCase` query helper exists.
- **Async tests must not spawn OS processes.** Use backend stubs such as `Minga.Git.Stub`.

### Sandi Metz-style test boundaries

Write tests against the public promise of the object at the cheapest useful layer. A good test should answer four questions before it asserts anything: what behavior is promised, who relies on that behavior, what is the cheapest layer that proves it, and would this fail after a refactor that kept the public behavior unchanged?

Think in clients, not implementation. The client of `Minga.Mode.*` is the input dispatcher, so mode tests should mostly assert emitted commands and transitions. The client of `Minga.Command.Parser` is command execution, so parser tests should assert parsed command values. The client of a protocol encoder is another process or frontend, so exhaustive wire-format compatibility tests are legitimate. The client of `Window.RenderCache` is the render pipeline, so render-cache tests may assert cache fields because the cache is the object under test.

Prefer behavior tests that read like documentation:

- `"linewise paste inserts full lines below the cursor"`
- `"operator-pending multiplies operator count by motion count"`
- `"parser preserves shell command arguments"`
- `"window invalidates cached draws when the viewport changes"`

Avoid tests that mostly prove the implementation stayed the same:

- Retesting the same command through pure function, command module, Editor GenServer, and rendered screen layers.
- One test per key, alias, status, or flag when one table-driven contract test is clearer.
- Full `EditorCase` tests for pure functions, parser behavior, mode FSM dispatch, or command-state behavior.
- `:sys.get_state` field assertions when a public query helper or visible outcome exists.
- Assertions on internal structs unless that struct is the unit under test.
- Test names like `"works"`, `"handles foo"`, or `"test function_name/2"`.

Exceptions are intentional, not loopholes:

- Protocol and wire-format suites may stay exhaustive because compatibility is the public contract.
- Core data structures (`Document`, interval trees, unicode helpers, folds, decorations) should use examples plus property tests when invariants matter.
- Render-cache and state-machine modules may assert internal fields when those fields are the public behavior of the unit under test.
- Integration smoke tests should stay thin and prove wiring only, not re-cover every behavior from cheaper layers.

When consolidating tests, preserve the public promise even if the raw test count drops sharply. If removing a test would make a future behavior regression invisible at every layer, keep or replace it. If a cheaper boundary already proves the promise, delete the duplicate heavier test.

### Test Layer Selection

Pick the lightest test layer that covers the behavior. Heavier tests are slower, flakier, and more sensitive to unrelated changes. Use this decision tree:

**1. Pure function?** (Motion, TextObject, Operator, Document operations) → Test the function directly with `Document.new()` + assertion. No GenServer, no Editor, no HeadlessPort.

```elixir
# ✅ Good: pure function test (microseconds, never flakes)
test "word_forward moves to start of next word" do
  doc = Document.new("hello world")
  assert Motion.word_forward(doc, {0, 0}) == {0, 6}
end

# ❌ Bad: booting 3 GenServers to test a pure function
test "w moves cursor to next word" do
  ctx = start_editor("hello world")
  send_keys_sync(ctx, "w")
  state = editor_state(ctx)
  assert state.workspace.buffers.active.cursor == {0, 6}
end
```

**2. Single GenServer operation?** (Buffer.Process insert, delete, undo) → Start the GenServer, call the function, assert. No Editor or HeadlessPort needed.

```elixir
# ✅ Good: test the GenServer directly
test "insert_text adds text at cursor" do
  {:ok, buf} = start_supervised({Minga.Buffer, content: "hello"})
  Minga.Buffer.insert_text(buf, " world")
  assert Minga.Buffer.content(buf) == "hello world"
end
```

**3. Input dispatch wiring?** (key X reaches command Y) → Use EditorCase with `send_key_sync` + `editor_state()`. Screen assertions are unnecessary here since you're verifying wiring, not rendering.

```elixir
# ✅ Good: verifying wiring through EditorCase
test "dd deletes current line" do
  ctx = start_editor("line one\nline two\nline three")
  send_keys_sync(ctx, "dd")
  assert buffer_content(ctx) == "line two\nline three"
end
```

**4. Rendered output?** (screen shows correct text after an action) → Use EditorCase with `send_key` + `assert_row_contains` or snapshot. This is the heaviest layer; use it only when verifying what the user actually sees on screen.

```elixir
# ✅ Good: verifying rendered output
test "status line shows mode after ESC" do
  ctx = start_editor("hello")
  send_keys_sync(ctx, "i")
  send_keys_sync(ctx, "<Esc>")
  assert_row_contains(ctx, last_row(ctx), "NORMAL")
end
```

**Reference patterns:** `test/minga/editing/motion/word_test.exs` (pure function tests), `test/minga/editing/text_object_test.exs` (pure text objects), `test/minga/mode/operator_pending_test.exs` (FSM dispatch without GenServer). These are the gold standard.

### `:sys.get_state` Usage in Tests

EditorCase tests must not assert on internal state fields via `:sys.get_state` unless the test is specifically verifying state machine transitions. Use EditorCase query helpers instead:

- `buffer_content(ctx)` instead of `:sys.get_state(editor).workspace.buffers.active.document |> Document.content()`
- `buffer_cursor(ctx)` instead of `:sys.get_state(editor).workspace.buffers.active.cursor`
- `editor_mode(ctx)` instead of `:sys.get_state(editor).workspace.editing.mode`
- `screen_row(ctx, n)` / `assert_row_contains(ctx, n, text)` for rendered output

`:sys.get_state/1` remains valid as a **synchronization barrier** (ensuring messages are processed before asserting). Just don't pattern-match on the returned state fields.

```elixir
# Good: synchronize, then query the public promise.
:sys.get_state(editor)
assert buffer_content(ctx) == "hello"

# Bad: couple the assertion to the Editor's internal layout.
assert :sys.get_state(editor).workspace.buffers.active == expected_buffer
```

**Running tests (prefer these aliases over raw `mix test`):**

Run the cheapest test that proves the change: a focused test file first, then `mix test.quick` when the change affects a broader area. Use `mix test --failed` only to iterate on an observed failure. Run the full local non-heavy suite only when focused tests cannot answer the question.

```bash
mix test.debug test/minga/foo_test.exs    # Focused edit-loop test, verbose and fast.
mix test.quick                            # Broad edit-loop check for stale tests only (--stale), stops at 5 failures.
mix test --failed                         # Re-run only previously failed tests while debugging.
mix test.llm                              # Optional local non-heavy suite. Module-level summary, stops at 5 failures.
mix test.llm test/minga/buffer/           # Scoped LLM-formatted test run.
mix test                                  # Full suite, default ExUnit output. Use for CI or to reproduce that exact CI command.
```

`mix test.llm` uses a custom formatter (`Minga.Test.LLMFormatter` in `test/support/llm_formatter.ex`) that outputs one line per module with the file path, and groups all failure locations at the end with copy-pasteable `mix test file:line` commands. No dots, no ANSI colors.

**Process synchronization in tests:**

- **Use `start_supervised!/1`** to start processes in tests. It guarantees cleanup between tests.
- **Avoid `Process.sleep/1` in tests.** Use `:sys.get_state/1` as a synchronization barrier (ensures the process has handled prior messages), or `Process.monitor/1` + `assert_receive {:DOWN, ...}` to wait for process exit. Sleep is acceptable only in integration tests that interact with external OS processes.
- **Avoid `Process.alive?/1` in assertions.** It's a race condition. Monitor the process instead.
- **For timer-triggered callbacks** (e.g., `Process.send_after(self(), :timeout, 200)`), send the timer message directly in tests (`send(pid, :timeout)`) followed by `:sys.get_state/1`, instead of sleeping for the timer duration.
- **For async events** the test needs to wait for, use `Minga.Events.subscribe(topic)` in setup and `assert_receive {:minga_event, topic, payload}` after the action. Pin unique fields (e.g., `^dir`, `^buf`) to avoid matching events from concurrent tests.

**Test concurrency (`async: true` by default):**

All new test files must use `async: true` unless they have a documented reason for serialization. Every `async: false` must have a comment on the line above explaining the specific global resource that forces serialization.
Global-state isolation is checked by `NoGlobalStateInTestCheck` (EX9011); the serialization and synchronization rules below still apply.

Legitimate reasons for `async: false`:
- Mutates global state that cannot be parameterized (Application env, Logger config, global telemetry handlers, `persistent_term`)
- Spawns real OS processes (`System.cmd`, `Port.open`) that hit the BEAM's `erl_child_setup` EPIPE race
- Uses `capture_io(:stderr)` which replaces the global `:standard_error` registered process

These are NOT legitimate reasons for `async: false`:
- **HeadlessPort.** `Minga.Test.HeadlessPort` is a pure Elixir GenServer. It does not spawn OS processes, does not touch `:standard_error`, and is safe for concurrent use. Tests using `EditorCase` should be `async: true`.
- **"Tests are flaky when async."** That means the test has a synchronization bug. Fix the synchronization, don't serialize.
- **Global ETS table.** Parameterize the table (see below) instead of forcing serialization.

**ETS singletons must accept a table parameter:**

When a module uses a module-level `@table __MODULE__` ETS table, expose the table name as a parameter on all public functions (with `@table` as the default). Follow the pattern in `Minga.Config.Advice` and `Minga.Popup.Registry`: production callers pass no argument (uses the default), tests pass a private table name created via `start_supervised!` with a unique name.

**async: false submodules must live in separate files:**

Never embed an `async: false` module inside an `async: true` test file. ExUnit applies `async` at the module level. An `async: false` submodule drags the entire file into the sync queue. Extract to a separate file and keep `async: false` on the extracted module.

**Assert on content, not position:**

When testing UI state that can shift under concurrency (file tree entries, picker results, completion items), assert on presence or content, not index position. `FileTree.selected_entry(tree)` rescans the filesystem and can return a different entry if concurrent tests create/delete files. Use `assert Enum.any?(entries, fn e -> e.name == "target.txt" end)` instead of `assert Enum.at(entries, 3).name == "target.txt"`.

**Design for event-based synchronization:**

When production code performs an async operation that tests need to wait for, add a broadcast event via `Minga.Events` if one doesn't exist. Events like `:project_rebuilt` and `:command_done` have genuine production value (other subsystems react to them) and give tests a clean synchronization point. Don't force tests to poll with `Process.sleep` when an event would be the right production design anyway.

**Debugging test failures:**

```bash
mix test.debug test/minga/foo_test.exs    # One file, verbose names, stops at 3 failures
mix test.llm test/minga/foo_test.exs:42   # One test (line number)
mix test --failed                         # Re-run only failures from last run
mix test --seed 12345                     # Reproduce a specific run order
```

**DI stubs for OS processes:**

Tests must not spawn OS processes during concurrent (async) execution. The BEAM's `erl_child_setup` has a race condition that causes EPIPE errors under concurrency. Modules that shell out (`Minga.Git`, `Minga.Project.FileFind`, `Minga.Project.ProjectSearch`) use a backend behaviour pattern so tests can inject stubs:

- `Minga.Git` → `Minga.Git.Backend` behaviour, `Minga.Git.Stub` in tests (configured in `config/test.exs`)
- `Git.Stub` is ETS-backed and configurable per-test via `Git.Stub.set_root/2`, `set_status/2`, etc.
- Tests that genuinely need OS processes must be `async: false` with `@moduletag timeout:` to prevent hangs.
