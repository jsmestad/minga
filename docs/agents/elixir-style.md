# Elixir Style

Detailed Elixir conventions beyond the mandatory rules in `AGENTS.md`: value modeling, tagged state, OTP dependency handling, module shape, dispatch, and the custom Credo checks.

## Common Elixir footguns

- **Lists don't support index access.** `mylist[0]` doesn't work. Use `Enum.at(mylist, 0)`, `hd/1`, or pattern matching.
- **Bind the result of block expressions.** Variables can't be rebound inside `if`/`case`/`with` and have the change leak out. Always bind: `state = if condition, do: new_state, else: state`.
- **Never nest multiple modules in one file.** It causes cyclic compilation dependencies. One `defmodule` per `.ex` file.
- **Don't use `String.to_atom/1` on user input.** Atoms are never garbage collected. Use `String.to_existing_atom/1` or keep it as a string.
- **Predicate functions end in `?`, not `is_`.** Reserve `is_` prefix for guard-compatible functions only.
- **`DynamicSupervisor` and `Registry` require names.** Always pass `name:` in the child spec: `{DynamicSupervisor, name: Minga.Buffer.Supervisor, strategy: :one_for_one}`.
- **Don't use map access syntax on structs.** `my_struct[:field]` doesn't work (structs don't implement Access). Use `my_struct.field` or pattern match.
- **`mix deps.clean --all` is almost never needed.** Don't nuke deps as a first troubleshooting step. Try `mix deps.get` or `mix compile --force` first.

## Values, lists, and structs

- **List append strategy depends on context.** When credo (or your instincts) flags a `list ++ [item]`, don't reflexively reach for `Enum.reverse([item | Enum.reverse(list)])`. That double-reverse is *worse* than `++` for a single append (two O(n) traversals vs one). Evaluate each case:
  - **Small, genuinely bounded list, infrequent appends** (e.g., UI indicator lines capped by terminal height): `list ++ [item]` is fine. Retained chat transcripts are not bounded by human interaction speed: streaming appends and keyed revisions must use indexed source storage, not copy an unchanged list prefix. The `AppendSingleItem` Credo check is advisory (`exit_status: 0`), not disabled.
  - **Accumulating in a loop/reduce** (building a list item by item): prepend with `[item | acc]` inside the loop, then `Enum.reverse(acc)` once at the end. This is O(n) total vs O(n²) for repeated `++`. This is the one case where the pattern is correct.
  - **Frequent insertion and removal at the ends**: use `:queue` for amortized O(1) end operations, such as FIFO consumption. Traversing the queue, converting it to an ordered list, and asking for its length are O(n).
  - **Never use `Enum.reverse([item | Enum.reverse(list)])`** as a substitute for `list ++ [item]`. It's strictly worse: same O(n) complexity, 2x the constant factor, and much harder to read.
- **Name a value when the name and fields help callers.** Use a struct when it owns construction, meaningful fields, or transitions that callers would otherwise reconstruct. Keep conventional tagged results, coordinates, small tuples, and local maps when their meaning is clear.
  - **Co-locate transitions on the owner.** Use operations such as `ToolCall.complete(tool_call, result)` and `ToolCall.abort(tool_call)` instead of making callers maintain the relationship between status, result, and error fields.
  - **`@enforce_keys` should list genuinely required fields, or be omitted entirely.** Don't add `@enforce_keys []` as documentation; it's noise. If a struct has fields that must always be provided at construction time (e.g., `id`, `name`), enforce those. If every field has a meaningful default, skip `@enforce_keys`.
  - **`| nil` belongs on the field or spec, not the type alias.** Write `@type approval :: ToolApproval.t()` and then `pending_approval: approval() | nil` on the field that can be nil. Baking nullability into the type alias hides it from every consumer.
  - **`@derive JSON.Encoder`** on any struct that gets serialized to disk or over the wire. Without it, `JSON.encode!/1` raises at runtime.

## Typespec example

```elixir
@type position :: {line :: non_neg_integer(), col :: non_neg_integer()}

@spec move(t(), :left | :right | :up | :down) :: t()
def move(%__MODULE__{} = buffer, direction) when direction in [:left, :right, :up, :down] do
  # ...
end
```

## Handling dead GenServer dependencies

When one GenServer (e.g., the Editor) holds a PID to another GenServer (e.g., an Agent Session) that might crash or stop independently, use the idiomatic OTP pattern: `Process.monitor` + `:DOWN` handler. Do not build wrapper modules, adapter layers, or blanket try/catch around every call site. The correct approach:

1. **Monitor the dependency.** Call `Process.monitor(pid)` when you store the PID. Store the monitor ref alongside it so you can `Process.demonitor(ref, [:flush])` cleanly when switching or clearing.
2. **Handle `:DOWN` in the dependent process.** Add a `handle_info({:DOWN, ref, :process, pid, reason}, state)` clause that clears the stale PID from state. Match on both the stored ref and PID to avoid swallowing unrelated `:DOWN` messages.
3. **Existing nil-checks become sufficient.** Once the monitor clears the PID, code like `if session == nil do ... end` correctly short-circuits on all subsequent calls.
4. **Targeted `catch :exit` only on user-facing hot paths.** There's a real (but narrow) race window: the dependency dies while you're mid-`GenServer.call`, before the `:DOWN` message is processed. Add `catch :exit, _` only on the specific functions where this race matters (e.g., "user presses Enter to send prompt"). Do not add catches to every call site; let the monitor handle the common case.
5. **Never build a "safe client" wrapper module** that mirrors another module's API with nil-handling and exit-catching added. That's just indirection. The monitor is the real fix; the wrapper hides the problem behind a layer that every caller must remember to use.

## Tagged state and transition APIs

Use tagged values to make valid lifecycle states and transitions explicit:

- **Dispatch on tagged values directly.** Public transition functions should pattern-match valid source tags in their own clauses. Do not derive `active?`, `empty?`, or another boolean only to forward into a same-named private function with one extra argument. Projection predicates are for callers, not internal transition dispatch.
- **Repeated unwrap-update-rewrap code is a representation smell.** Mutually exclusive facts belong in sum types; orthogonal facts belong together in one product. If several transitions extract nested tagged data and reconstruct it afterward, revise the tagged shape before adding helpers.
- **Use keyed collection primitives for keyed data.** For lists of fixed tuples, prefer `List.keyfind/3`, `List.keymember?/3`, and `List.keytake/3` over a query followed by another `Enum` traversal.
- **Keep lifecycle effects in operation-named workflows.** Pure transitions return the next owned value or a named domain outcome. The owning process performs external work in the corresponding workflow and installs the returned value afterward. Do not introduce generic effect lists or universal effect interpreters, and do not let effect helpers invoke transitions or choose the next owned value. Return fallible work as an explicit orchestration outcome so the caller can apply the appropriate success or failure transition.
- **Pipe successive transformations of one subject.** Infallible stages return the value directly. A shared result-aware stage can transform `{:ok, value}` and forward `{:error, reason}` unchanged. Function arguments are eager, so keep success-only work inside the success clause. Do not add a carrier or widen an API just to keep a pipe.
  See [`reverse_restored_messages/1`](../../lib/minga_agent/session/continuation.ex) for a shared result-aware stage.
- **Carry the domain fact the next step needs.** Pass a resolved path, selected item, or edit receipt rather than redoing the lookup or deriving the outcome from before-and-after state. Keep execution context out of a stage that only builds data.
- **Use `with` for dependent success matches.** Keep earlier bindings available where they are needed. Return meaningful failure reasons from the step that knows them, rather than having `else` reconstruct their origin. Use `case` or explicit sequencing for recovery, partial success, and mandatory cleanup.
- **Do not use `true <- predicate` in `with`.** Use a local `if` or `cond` for a boolean decision. When rejection needs a reason, return `:ok | {:error, reason}` and match `:ok <-`. Do not add a tagged result solely to satisfy lint. EX9016 rejects new literal `true <-` clauses in Credo's source scope. When removing a legacy clause, also remove the matching entry from `credo/checks/no_true_with_baseline.tsv`. Do not add entries.

Use `with` to check the prerequisites and a pipe to build the result:

```elixir
with {:ok, document} <- fetch_document(id),
     :ok <- authorize_edit(actor, document) do
  document
  |> apply_edit(changes)
  |> render_preview()
end
```

Keep standalone effects visible. Do not return an unchanged context from a notification or send just to extend a pipe.

**Table-test transitions across every tag.** Every public transition should cover each valid source tag, including rejected states. A newly added tag must fail visibly in focused tests instead of inheriting a boolean fallback.

## Module-Level Type Aliases

Name a type when it conveys domain meaning or makes a contract easier to read. Use `@typep` for local vocabulary and `@type` when callers need it. Repetition alone is not a reason to introduce or export an alias.

## Module Decomposition

Keep an entry point where it gives callers a stable API. Use `defdelegate` when a public boundary earns it, not to hit a line count.

In OTP callbacks, keep the message match, acceptance decision, process-owned effects, reply, and state installation together when their order explains the operation. Extract a deterministic rule to its value owner, or extract a complete workflow when its interface lets the reader skip the implementation. Moving blocking work into a helper does not move it off the mailbox.

## Protocols vs Behaviours

Use the right abstraction for the dispatch pattern. Getting this wrong creates boilerplate (protocol for one implementation) or loses compile-time guarantees (behaviour where a protocol fits).

- **Protocol** when you have a value and don't know its type at the call site. The caller writes `MyProtocol.do_thing(some_value)` and dispatch happens on the value's struct type. Examples: serialization, text access across different document types, rendering different content kinds.
- **Behaviour** when you know the contract and want to swap the implementation module. The caller writes `impl_module.do_thing(args)` where `impl_module` is chosen at configuration time or stored in state. Examples: git backend (`System` vs `Stub`), rendering backend (`MingaEditor.Frontend.Adapter`), storage adapters.
- **Neither** when there's only one implementation (just call the function directly) or when you're doing simple value validation (pattern match, don't wrap it in a protocol).

For a selected implementation module, declare optional behaviour callbacks and make sure the module is loaded before probing exports. Invoke only the first supported callback in the documented order, and evaluate a fallback only if selected. Use a protocol when dispatch is on the type of a value.

## Custom Credo Checks

Minga has project-specific Credo checks in `credo/checks/`. Use `make lint` to run changed-file checks locally when they help diagnose the change. CI runs the full project-wide checks.

| Check | ID | What it guards |
|-------|----|----------------|
| `DependencyDirectionCheck` | EX9001 | Dependencies flow down the editor and agent layers. |
| `NoProcessSleepCheck` | EX9002 | Production code must not call `Process.sleep/1`. |
| `NoDirectLoggerCheck` | EX9003 | Use subsystem-aware `Minga.Log`, not direct `Logger` calls (advisory). |
| `NoDirectStateMachineWriteCheck` | EX9004 | State-machine writes use the owning transition API. |
| `NoDirectModalOverlayWriteCheck` | EX9005 | Modal overlay writes use `MingaEditor.State.ModalOverlay`. |
| `NoRawWorkspaceSnapshotCheck` | EX9006 | Do not convert workspace structs to intermediate maps. |
| `CommandRegistrationCheck` | EX9007 | Parser, parsed types, dispatcher, and provider registration must agree. |
| `NoBlockingEditorCallCheck` | EX9008 | Move blocking calls off the Editor process. |
| `NoBlockingHandleInfoCheck` | EX9009 | Keep expensive synchronous work out of Editor `handle_info/2`. |
| `NoDelegateInEditorCheck` | EX9010 | Update editor callers instead of adding forwarding stubs (advisory). |
| `NoGlobalStateInTestCheck` | EX9011 | Isolate test state instead of mutating global resources (advisory). |
| `EditorStateOwnershipCheck` | EX9012 | Editor state values have one writer and pure owner APIs. |
| `NoEventBusBroadcastInTestCheck` | EX9013 | Do not broadcast on the global EventBus in tests. |
| `NoLossyGuiEncoderCheck` | EX9014 | GUI encoders must not silently truncate out-of-range values. |
| `ExplicitTargetCheck` | EX9015 | Targeted clauses cannot rediscover their subject from active state; GUI activations carry identity, not a list position. |
| `NoTrueWithCheck` | EX9016 | Rejects new literal `true <-` clauses in `with` without flagging generators in `for`. |
