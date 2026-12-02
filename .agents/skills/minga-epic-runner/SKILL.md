---
name: minga-epic-runner
description: Run a Minga epic or ticket queue as a software factory. Covers the outcome and state file, parallel tickets in worktrees, briefing workers, sorting findings, Minga's CI limits and the visual look-back. Use minga-ticket-runner for one ticket.
---

# Minga Epic Runner

You orchestrate; workers build. Each child ticket goes to one worker that ships it as one PR, and your job is to keep the epic's outcome in view, decide what runs when, judge what comes back, and keep going until every child is done.

## The method

Start by writing the epic's outcome sentence (what a user can do when the whole epic ships) and the list of child tickets into a state file. Re-read it whenever a worker reports, a PR merges, or you resume after a break; in a long run it is the only thing that keeps the outcome from getting buried.

Run independent tickets in parallel, each in its own worktree, and run dependent ones in order. Give every worker a self-contained brief: the ticket number, the outcome sentence, the worktree path, the skill to follow, and what to report back. When a result comes back, check it against the outcome rather than trusting the summary. Sort every finding the same way: fix it now if it breaks the outcome or is unsafe, drop it with a note if it is outside the outcome. Do not file follow-ups for things nobody needs. Record each decision and merge in the state file so a fresh session can resume from it.

If a `software-factory` skill is installed, it has a longer version of this method. This skill only needs the summary above plus the Minga specifics below.

## Scope

The epic's scope is the child tickets it planned. Issues added to the epic later, or carrying its label, are not in scope unless the person who asked for the run adds them. Keep the state file at `tmp/epic-<N>.md` in the checkout you orchestrate from; `tmp/` is gitignored.

## Worktrees and workers

Create each ticket's worktree with `scripts/create_worktree <branch>`, one at a time, because it copies build caches and must not run while another Mix or Expert command is active in the source or target checkout. Each worker owns its ticket through the `minga-ticket-runner` skill; tell it to use that skill rather than copying its steps. A fresh worktree needs `mix native.build.support` before tests that use the parser or native helpers.

Tell each worker to hand back its tested candidate before publishing. Start the one fresh reviewer as described in `docs/agents/validation.md` and relay the verdict to the same worker. The worker fixes any blockers and waits for acceptance before opening the PR, then owns its hosted checks. Do not ask the worker to start another reviewer.

Two Minga tickets are not independent when they change the same contract: a protocol message in `docs/protocol_schema.toml`, a shared render model struct, or a keymap scope. Run those in order.

## CI is the limit

Minga's hosted CI is slow and shared, and the macOS runners are the bottleneck. Keep 3 or 4 tickets in flight by default and add more only while PRs merge within about a day. A fix for a failure a PR didn't cause rides along as a separate commit in that PR, not as another PR, per `AGENTS.md`.

## Visual look-back

After the last PR of a major ticket merges (a child that adds or reshapes a visible surface), run `docs/recipes/visual-review.md` once. Use a local Storyboard run of the merged revision and select the scenarios the ticket touched. The review compares those frames with the design boards in `design/boards/`. Run the two reviewers and one critic round, and post the result with the recipe's `comment` command on the merged PR. Sort the findings like any other: where the build is wrong against the board, fix it in the next relevant child's PR or in a ticket that gets approved; drop the rest. Nothing is filed as a follow-up.

## Merging

Merge only when the request includes merging. `main` is protected, so every change goes through a PR. Confirm a merge with `gh pr view --json mergedAt`.
