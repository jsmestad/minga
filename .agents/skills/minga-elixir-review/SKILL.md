---
name: minga-elixir-review
description: Reviews Minga pull requests that change Elixir for data flow, tagged outcomes, state ownership, collection work, and OTP lifecycle. Use during the repository's pre-PR review or for a focused audit of an existing PR.
---

# Review Elixir changes in Minga

Find places where a caller discards a fact it needs later, repeats a decision another module owns, or maintains bookkeeping that the data shape or an Elixir primitive can remove. The goal is code that makes the next operation obvious, not more pipes or fewer lines.

## Scope the review

- Review the proposed Elixir diff (`.ex` and `.exs`) against its actual base. For an open PR, name the head SHA. Follow touched callers, value owners, and tests only far enough to establish the contract. Ignore generated files. Skip the pass when there is no reviewed Elixir diff.
- Read the relevant `AGENTS.md` rules first, especially state ownership, tagged transitions, testing, and the local and hosted validation policy. This is a read-only review lens. Do not edit, run extra suites, or change a PR's GitHub state from this pass.
- If an Elixir specialist is available, have them challenge substantial candidates before recommending them: what disappears, which observable behavior might change, and what test would catch it? Otherwise ask those questions directly. Do not make a separate specialist or a second acceptance verdict mandatory.

## What to look for

1. **Carry the fact the next stage needs.** If admitting a refresh already finds and authorizes the live tree, return `{:current, live_tree, next_state}` rather than a flag that makes the caller find it again. If a render pass already has cached fragments, carry the hit into composition rather than probing the same cache twice. Keep the exact identity, revision, and owner attached to the fact.
2. **Pipe a real subject, not a bag of arguments.** Pipe successive transformations of one value. Use result-aware clauses when a shared stage can operate on `{:ok, value}` and pass `{:error, reason}` through unchanged. Keep success-only work inside the success clause; pipe arguments are eager. Use `with` for dependent fallible matches and `case` or explicit sequencing for recovery and cleanup. Do not add a carrier, widen an API, or wrap a predicate in `:ok` just to make the chain look uniform.
3. **Match shapes and keep boolean decisions local.** Match lifecycle tags, message forms, or value shapes in function heads or `case`. Use guards for real input constraints, `if` for one predicate, and `cond` for ordered predicates. A tuple of booleans often hides which decision owns the result. Do not introduce `true <-` in `with`; follow the existing EX9016 rule and remove matching baseline rows when deleting legacy clauses.
4. **Keep the decision with the data owner.** Look for callers reading another struct to reconstruct selection, valid transitions, or error precedence. Move the useful operation, not just the lines. Keep effects and their order visible at the process boundary. Use a struct only when its fields or transitions encode an invariant; do not impose field-count or callback-length rules.
5. **Remove real collection or lifecycle work.** Prefer a keyed operation when the key and exact miss behavior are already known. Reduce directly into the needed result if an intermediate list only exists to answer a narrower question. Keep separate traversals when they have different semantics, such as filtered filesystem search versus laying out cached rows with sibling guides. Consider standard OTP primitives when they remove real timer, monitor, or queue bookkeeping, but preserve timeout, cancellation, and stale-message behavior. Distinguish eliminated work from measured speed; no JIT or latency claims without evidence.

## Report only what survives

For each finding, give the changed location, the duplicated decision or work, the smallest behavior-preserving replacement and its owner, and a focused test that would fail if the contract changed. Include precedence and exact errors, stable IDs, ordering, and late messages when relevant. For example, verify that a wrong refresh token leaves the admitted request intact, that a matched request reports a reroot before a wrong result root, and that replay of the consumed request is stale.

Use the existing review severity and output format. Treat craftsmanship improvements as advisory unless they expose a concrete correctness, safety, acceptance, coverage, or hard-rule violation. Do not turn unrelated legacy cleanup, a preference for pipes, a valid `cond`, or a missing specialist into a blocker. If nothing substantive survives, report `Elixir craftsmanship: no findings` in the review. Attach surviving findings to the normal review notes so the author can resolve or decline them before merge; do not post a second review or add a CI gate.
