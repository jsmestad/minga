# Add or modify an agent tool

File tools must see the user's open buffers and wait for a safe save before writing through them. Minga's changes stay marked for review after the write.

Agent tools live in `lib/minga_agent/tools/`. When adding or modifying a tool that reads or writes file content:

1. **File tools route through `MingaAgent.ToolRouter`.** Read through the live project view so the result includes unsaved text. Mutations call `conditional_mutate/4`; the buffer owner checks the expected source revision and writes the complete file change. An unavailable route is an error, never permission to write directly to disk. See [Buffer-aware agents](../BUFFER-AWARE-AGENTS.md#how-a-write-stays-safe) for revision checks, safe saves, and review.
2. **Do not reintroduce context artifact writing without a reader.** The old writer saved `.minga/context/session-summary-*` files that no code loaded. Add an explicit picker or loader before adding any new writer.
3. **Batch edits into a single call** rather than making N separate calls. One call means one undo entry and one version bump.
4. **Test the tool function** in its test under `test/minga_agent/tools/`. Assert observable content, attribution, and error behavior rather than mock forwarding.
5. **Declare the complete argument schema in `MingaAgent.Tool.Spec.parameter_schema`.** Canonical execution checks required fields, types, and constraints before constructing a context-bound callback, including tools adapted from ReqLLM. Schemas compile when declared; unresolved external references fail instead of fetching remote schemas. Valid SDK normalization and defaults remain available. Local atom-keyed arguments use a JSON validation view without changing generic callback values; ambiguous keys and non-JSON terms return argument errors.
6. **Declare the tool's scheduling effect with `effect:`.** The native provider runs adjacent calls to tools declared `effect: :read_only` concurrently and runs every other call alone, in the order the model sent them. A tool that declares no effect is scheduled as `:mutating` (or `:approval_required` when it asks for approval), so it never overlaps another call. Declare `:read_only` only when the tool changes nothing: no files, no session state, no processes. `Spec.new/1` rejects `:read_only` combined with a mutating capability such as `:mutate_project` or `:run_shell`. Then add the tool's name to the `@concurrent` or `@sequential` table in `test/minga_agent/tool/spec_effect_test.exs`; that test fails until every built-in is classified.

For example, a change to the edit tool uses:

```bash
mix test.debug test/minga_agent/tools/edit_file_test.exs
```

Use the corresponding read or write tool test for changes to those tools.
