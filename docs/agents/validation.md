# Local Validation and the Hosted Merge Gate

What to run before opening a PR, what CI owns, and how acceptance review works. `AGENTS.md` summarizes the rules. This guide covers how to handle test failures and worktrees.

## Local validation and hosted merge gate

**Before opening or updating a PR:** review your own diff and run the smallest local checks that prove the change and its affected callers. For Elixir, use scoped tests for behavior changes and the appropriate static check for mechanical changes, such as `mix compile --warnings-as-errors` for type or signature changes. Include the applicable native, protocol, and visual evidence. Run [Storyboard locally on a Mac](../design/storyboard.md#run-storyboard-on-a-mac) when the change affects a Storyboard scenario or its render. Fix known failures before publishing. For touched `.ex` files, check that public functions have `@spec`, modules have `@moduledoc`, and required struct fields have `@enforce_keys`. Run `mix zig.lint` when `.zig` files change.

In a fresh worktree, run `mix native.build.support` before the first test that needs the parser or native helpers. Rebuild when the native inputs or toolchain change. A test skipped because a binary is missing is not coverage.

**Ordering:** run focused checks, then request acceptance review before starting any optional full local suite. Publish the reviewed candidate so hosted CI can run. `make done` is optional for reproducing integration failures or investigating broader risk, not a prerequisite to review, commit, or push.

**Before merging:** verify acceptance and all required hosted checks on the exact PR head. Keep the applicable local frontend and visual evidence with the PR. A green local run or checks from an earlier head do not substitute for hosted results. Do not repeat acceptance review on an unchanged diff.

In a coordinated queue, run independent tickets in parallel in separate worktrees. Wait for prerequisites to merge before starting dependent work. Once a candidate has been reviewed and published, leave it alone unless a check or reviewer finds a blocker.

`make lint` runs the local static checks without the test suite. Use it when multiple static checks are relevant; use the individual check when only one is needed. It reports each stage independently, with logs for failures and for compile warnings. Dialyzer and Reach are skipped if compilation fails. Branches with no Elixir-relevant changes skip the compile chain, Reach, and ExDNA. The gate requires the Elixir version pinned in `.tool-versions`.

`make done` runs the fast lint stages, then `mix test.llm`, and then `mix swift.build` and the `MingaTests` bundle when any file under `macos/` or `docs/protocol_schema.toml` changed. Lint, changed-file Credo, and the Swift gate share one change detector: branch changes against the merge-base with `main`, staged changes, unstaged changes, and untracked files. Set `CREDO_CHANGED_BASE_REF` to compare against another base. Both Swift stages report a skip reason when no macOS input changed or `xcodebuild` is unavailable. Swift test failures name the failing tests and retain the xcresult bundle and logs in a printed temporary directory; set `MINGA_DONE_DIR` to choose that directory (use a fresh directory for each run).

**Leave the broad checks to CI by default.** Use `make lint.full`, classic Dialyzer, full strict Credo, or Reach smells locally only to reproduce a corresponding CI failure or investigate a specific risk. Use `mix test.llm` for a local non-heavy suite with a compact failure report.

**Expected one-time costs, do not interrupt them:** changing `mix.exs` or `mix.lock` forces a full recompile (about 60s); a `mix.lock` or toolchain change also cold-starts incremental Dialyzer (about 3 minutes). Run `mix codegen` after changing the protocol schema, language aliases, design tokens (`docs/design_tokens.toml`), or generator code, and commit the changed generated sources. Ordinary Elixir compilation does not generate these sources. Two Elixir installs on `PATH` (for example Homebrew ahead of asdf) make every shell switch a full recompile; the toolchain must be the one in `.tool-versions`.

**Swift harness tests:** `test/minga_editor/integration/gui_protocol_test.exs` runs only when `priv/minga-test-harness` exists and is newer than every Swift source it compiles. A missing binary excludes the module silently; a stale one excludes it with a one-line notice, so failures there are never noise from a stale binary. The flip side: a change to `docs/protocol_schema.toml` regenerates `macos/.generated/protocol/*.swift`, which makes the harness stale and drops the encoder/decoder round-trip coverage locally. When you touch the protocol schema or a `Minga.Frontend.Adapter.GUI` encoder, run `mix swift.harness` and then the module, or you will first learn about drift in CI.

**First diff before advisors.** When a ticket has Developer Notes or clear acceptance criteria, implement the first working diff before calling advisory subagents unless there is a hard trigger: unresolved architecture choice, unclear test layer for risky behavior, security/privacy boundary, cross-platform contract decision, or the user explicitly asks for upfront advice. Before any pre-implementation advisory call, write: `Pre-implementation advisor needed because: ...`. If you cannot give a concrete hard-trigger reason, skip the subagent and implement first.

**Elixir craftsmanship.** Use the [Minga Elixir review skill](../../.agents/skills/minga-elixir-review/SKILL.md) as part of the same review when `.ex` or `.exs` files change. Craftsmanship advice alone does not block a merge. It does not require another reviewer or CI job.

**Before opening a PR: one acceptance reviewer, one verdict.** After focused checks pass, the session running a single ticket starts a fresh `reviewer` (or a general-purpose subagent if `reviewer` is unavailable). In a coordinated queue, the orchestrator starts that reviewer after the worker hands back its tested candidate, so the worker does not need to spawn a reviewer. Pass the worktree, comparison base, tested commit or working-tree diff, and check results. Give the reviewer a brief like this:

```text
Review the focused checks and the diff for this pull request. Ticket: #{N}. Outcome: {the ticket's outcome sentence}. Compare BASE_SHA to HEAD_SHA, or to the working tree if uncommitted, including new files. Report correctness gaps on the paths the outcome uses, and skip style.
```

Use the PR's actual comparison base, not the name of an unrelated or stale local branch. For a published PR, give the reviewer its exact head SHA.

The reviewer verifies acceptance criteria, hard project rules, validation evidence, and merge safety. It should not be used after every fresh-eyes fix, every amend, every rebase, or every small cleanup. If it returns BLOCKED, fix the listed blockers. The session that started the review, either the orchestrator or the standalone ticket owner, requests one targeted re-review limited to those blockers. Do not request another broad review unless the fix materially changes architecture, API contract, security surface, data model, or acceptance scope.

Reviewer must not block solely because `test-advisor` was not consulted when Developer Notes, acceptance criteria, or nearby tests already prescribe a reasonable test strategy. Block for missing coverage, weak tests, failing validation, unsafe behavior, or explicit hard project gates, not missing advisory evidence.

## Handling test failures

When a test fails, you have exactly two options:
1. **Fix the code** so the test passes.
2. **Fix the test** if it's genuinely wrong (outdated assertion, testing removed behavior).

You do NOT have the option to:
- Claim the failure is "flaky" and move on. If it's flaky, fix the flakiness.
- Claim "not caused by my changes." If it fails on your branch, it's your problem. Prove it by running the test on `main` if you believe it's pre-existing.
- Re-run and hope it passes. If it failed once, understand why before re-running.
- Treat a passing focused check as a substitute for a required hosted check.

A failure your diff did not cause is still a delivery blocker. Reproduce it on `main`, then fix it in a separate commit in the same PR when the fix is small and you are authorized to make it. Do not open another PR or file a follow-up issue. If the fix is large or your harness or permissions prevent it, stop and report the reproduction to the owner so someone authorized can resolve it. Do not publish a new revision as ready or bypass the failing check.

## Worktree setup and cleanup

All feature branches use git worktrees. This keeps the main checkout clean and lets multiple agent sessions work on different features concurrently without stepping on each other.

**Starting work:**

1. Create the worktree and branch with the helper script:
   ```bash
   scripts/create_worktree <branch-name>
   ```
   A new branch starts from the latest `origin/main` (the helper fetches first), so it never starts from a stale local `main`.
2. Do all work inside the created worktree under `../minga-worktrees/`. The agent's working directory must be set to the worktree, not the main checkout.
3. The helper clones compatible build caches. See [Worktree build caches](#worktree-build-caches) for what it copies and how to rebuild when it skips the clone.
4. Run the helper from any Minga checkout, but only when no Mix or Expert command is active in the source checkout, the primary checkout, or target worktree. Cloning build caches while they are being written can produce confusing compile, Dialyzer, or Expert failures.
5. Zig builds share one local cache outside the worktrees. `mix native.build.support`, `mix zig.lint`, and the Zig benchmarks set `ZIG_LOCAL_CACHE_DIR` to `${XDG_CACHE_HOME:-$HOME/.cache}/minga/zig-local` unless the variable is already set, so a new worktree does not build its own per-worktree Zig cache (about 1.6 GB each before this change). Zig's cache is content-addressed and file-locked, so concurrent builds from different worktrees are safe. Set `ZIG_LOCAL_CACHE_DIR` to use another directory; CI sets it to a directory it caches.

**After the PR is merged:**

1. `scripts/create_worktree` runs `scripts/prune_worktrees --yes --quiet` before it creates a worktree, so finished worktrees are removed automatically. A pruning failure prints a warning and does not stop the new worktree. Set `MINGA_SKIP_PRUNE=1` to skip it.
2. To clean up by hand, run `scripts/prune_worktrees` for a dry run, then `scripts/prune_worktrees --yes` to remove clean eligible worktrees with finished PRs. For any remaining worktree without an open PR, including closed or merged PRs and detached HEADs, opt into stale cleanup with `scripts/prune_worktrees --stale-days` (default 3 days), review the candidates, then pass `--yes`. A worktree qualifies if its HEAD activity and dirty changes are older than the stale period, regardless of the PR's merge time. Staged changes are dated using the Git index, and deletions are dated using the nearest remaining parent directory. Stale removal moves the checkout and its worktree Git metadata into a recovery directory under the common Git directory and protects the original HEAD and saved index objects from pruning. It discards known ignored build caches, Expert indexes, Xcode DerivedData, and temporary artifacts from completed recovery directories, including older recoveries; tracked and nonignored files stay in recovery. It also removes stale orphaned Expert caches and global Minga DerivedData for missing workspaces or missing workspace metadata, including duplicate debug apps. To clear the shared Minga Zig cache and the remaining worktrees' Expert and Xcode caches, stop builds and Expert, then add `--shared-caches` (review with a dry run first). Active tools prevent eviction of their live caches. The installed application is never touched. Inspect the recovered checkout and delete the remaining recovery directory manually if you no longer need it. The script keeps the primary checkout, current worktree, locked worktrees, worktrees with open PRs, and worktrees containing other registered worktrees (remove the nested worktrees first). Without an authenticated `gh` it removes nothing. Local branches are kept.
3. Pull main in the primary checkout: `cd <your-main-checkout> && git pull origin main`

## Worktree build caches

The helper clones `deps/`, `_build/dev`, `_build/test`, and Expert's `.expert/build/` cache into the new worktree when `mix.lock` matches, which keeps first-run Mix commands, Dialyzer, and Expert fast. Other `_build` environments (`prod`, `highlight_bench`, Storyboard builds) are not cloned; a worktree that needs one builds it. The clone is copy-on-write where the filesystem supports it: `cp -cR` on macOS APFS, and `cp -R --reflink=auto` on Linux, which shares blocks on Btrfs, XFS with reflinks, bcachefs, and OpenZFS 2.2+ and falls back to a plain copy on ext4. `rsync` is the last resort. The caches cost almost no disk until a build rewrites them. The helper never hard-links, because builds rewrite files in place and a shared inode would let one worktree corrupt another's build. Incremental Dialyzer PLTs are seeded only from the primary checkout. Each cloned PLT is a private, mutable file in the new worktree; feature worktree caches never flow back into the primary checkout or into other feature worktrees. A stale primary seed remains correct because Dialyzer compares current BEAM hashes and analyzes changed modules, but the first analysis may take longer. The helper intentionally skips Expert's project indexes because they are large and worktree-specific. If the helper skips the clone, run `mix deps.get` and let the worktree rebuild normally.
