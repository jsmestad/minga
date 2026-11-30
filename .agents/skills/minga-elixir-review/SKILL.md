---
name: minga-elixir-review
description: Reviews Minga Elixir pull requests and audits ranges for clearer data flow, tagged results, exact identity, ordered traversal, and OTP state ownership. Use for PR acceptance or an explicit idiomatic Elixir audit.
---

# Review Elixir changes in Minga

Find places where a caller discards a fact it needs later, repeats a decision another module owns, or maintains bookkeeping that the data shape or an Elixir primitive can remove. The goal is code that makes the next operation obvious, not more pipes or fewer lines.

## Scope the review

- Start from the proposed Elixir diff (`.ex` and `.exs`) against its actual base. For an open PR, name the head SHA. Ignore generated files and skip the pass if no Elixir code changed.
- Treat the diff as the entry point, not the boundary. Read the whole touched module or file when a change introduces a second copy of a decision, adds a caller that must reconstruct a fact, or makes existing bookkeeping redundant. Follow the owner, affected callers, and tests into unchanged files if needed. Cite what the change exposed. Leave unrelated legacy cleanup out.
- For an explicit audit beyond one PR, start from the last completed audit head and inspect what changed on fresh `origin/main`. Check open PRs for overlapping work before recommending changes. Work by subsystem and report the inspected range and the strongest rejected candidates. This skill produces findings, not changes or PRs.
- Read the relevant `AGENTS.md` rules first, especially state ownership, tagged transitions, testing, and the local and hosted validation policy. This is a read-only review lens. Do not edit, run extra suites, or change a PR's GitHub state from this pass.
- Use an independent Elixir specialist to challenge substantial candidates in a broad audit before recommending them. For a routine PR review, use a specialist when available, otherwise ask the same questions yourself: what disappears, what observable behavior could change, and what test distinguishes the two? Do not add a second acceptance verdict.

## What to look for

Read [lessons from the audit PRs](references/audit-patterns.md) for decision rules, concrete examples, and rejected alternatives. Use it for broad audits and when the best shape is unclear in a PR.

1. **Carry the accepted value.** Pass the resolved target, revision, validated payload, or edit receipt forward. Do not replace it with a flag or display ordinal that makes the caller reconstruct it. Reuse facts within one observation; revalidate at asynchronous boundaries. Check duplicate IDs, ties, and stale requests.
2. **Choose the subject before the syntax.** Pipe real transformations of one value. A shared result-aware stage can transform `{:ok, value}` and forward `{:error, reason}` unchanged; keep success-only work inside the success clause. Use `with` for dependent fallible matches and keep earlier bindings in scope. Use `case` or explicit sequencing for recovery and cleanup. Do not invent a carrier or widen an API just to keep a pipe.
3. **Match the actual shape.** Use clause heads, patterns, and guards for genuine input constraints. Keep `if` for one predicate and `cond` for ordered predicates. Retain distinct absence, rejection, and failure outcomes, and preserve the first error when several checks could fail. Do not hide a Boolean in a wrapper to avoid `true <-`. Follow EX9016 and remove obsolete baseline entries when retiring legacy clauses.
4. **Model ownership and lifetimes separately.** Keep facts that are accepted and removed together on one owner. Do not merge a timer with work that can outlive it, a request reference with its generation, or presentation state with an outstanding operation. Trace acceptance, effects, replies, and installation before moving any of them. Standard OTP primitives earn their place only if they preserve ordering, deadlines, cancellation, and stale-message behavior.
5. **Compute the answer, not its intermediate list.** Look for lookup-then-lookup, sorter-then-winner, full snapshots for sparse reads, and rebuilding unchanged entries. Prefer keyed operations or direct ordered folds when they preserve misses, duplicates, ties, source order, and byte coordinates. Stop early only when later entries have no required observations or effects.
6. **Share the invariant, not every caller’s policy.** Share a calculation when callers need the same answer. Keep different failure, traversal, retention, or rendering policies separate. A one-pass rewrite is not an improvement if it adds unused work or needs to recreate the old ordering. Name the allocation or pass that disappears; do not claim a JIT or latency win without evidence.

## Work in distinct passes

Trace the values and exact errors across boundaries first. Then challenge the candidate changes against identity, ordering, and asynchronous lifetimes. Finally, look for unnecessary reads, traversal, or allocation. These are lenses within one acceptance review, not extra reviewer calls or CI jobs.

For a broad audit, revisit affected modules and callers after a refactor lands and changes their data shape or responsibilities. Refresh `origin/main`, check open PRs again, and review the new scope. Do not repeat the same search against unchanged code. Stop when a fresh pass over the affected scope yields no material candidates; do not claim the rest of the repo is exhausted.

## Report only what survives

Report every material opportunity in scope, not just the first easy win. Group repeated symptoms under one finding at the owner. Recommend the smallest coherent refactor, even if it spans several functions or files.

For each finding, cite the trigger and affected locations, what knowledge or work disappears, the behavior-preserving replacement and its owner, and a focused test that distinguishes the tempting rewrite from the current contract. Choose cases where both implementations might appear to work: two simultaneous failures, duplicate or stale identities, a tie at a byte boundary, a late reply during a newer request, or a write that committed before its checkpoint failed. Omit candidates that only make code shorter.

Use the existing review severity and output format. Treat craftsmanship improvements as advisory unless they expose a concrete correctness, safety, acceptance, coverage, or hard-rule violation. Do not turn unrelated legacy cleanup, a preference for pipes, a valid `cond`, or a missing specialist into a blocker. If nothing substantive survives, report `Elixir craftsmanship: no findings` in the review. Attach surviving findings to the normal review notes so the author can resolve or decline them before merge; do not post a second review or add a CI gate.
