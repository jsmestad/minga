#!/usr/bin/env python3
"""Decides whether a push to main only lands commits the merge queue already tested, so main's CI can skip the suite.

The merge queue builds each queued pull request as a commit on a gh-readonly-queue/main/... branch, runs CI on it as
a merge_group event, and fast-forwards main to those exact commits once their runs pass. Such a push adds nothing CI
has not seen, and the merge_group run already recorded the commit's storyboard renders. A push is queue-tested only
when every commit it adds to main's first-parent history has a successful merge_group CI run that recorded those
renders, and the push changes neither the toolchain (.tool-versions) nor the project and dependency set (mix.exs,
mix.lock), whose Dialyzer cache only main's full run saves. Anything else, including a push this
script cannot judge (an API error, a rewritten history, a merge group run still finishing after the wait), gets the
full run.

Usage, from the repository root, in CI only:

  python3 scripts/queue_tested_push.py --repo OWNER/NAME --before SHA --head SHA [--github-output FILE]

Writes tested=true or tested=false to --github-output and the reason to stdout. Always exits 0 on a decision, so a
failure to decide is a full run, never a failed one. Python 3.12+, standard library only; `gh` for the API.
"""

import argparse
import fnmatch
import json
import subprocess
import sys
import time
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
WORKFLOW = ".github/workflows/ci.yml"
QUEUE_BRANCH = "gh-readonly-queue/main/"
BASELINE_ARTIFACT = "storyboard-baselines"
# The queue merges at most five entries per push; a longer push did not come from it alone.
MAX_COMMITS = 20
# The queue reports a group's checks before GitHub marks the run completed; wait that out, then run the suite.
COMPLETION_WAIT_SECONDS = 180
ZERO_SHA = "0" * 40

# The toolchain, the project (mix.exs sets the PLT app list) and the dependency set. Every branch restores the Dialyzer PLT built from them from main's cache scope,
# and a merge group's cache is scoped to its temporary branch, so after a change to either main's full run rebuilds and
# saves it; otherwise each pull request would build a cold or outdated PLT until the nightly run. The compiled Linux
# test dependencies, keyed on config/ too, are saved by main's linux-test-deps-cache job instead.
CACHE_INPUTS = (".tool-versions", "mix.exs", "mix.lock")


class Undecided(Exception):
    """The push cannot be judged, so it gets the full run."""


def git(*command):
    result = subprocess.run(["git", *command], cwd=ROOT, capture_output=True, text=True)
    return result.stdout if result.returncode == 0 else None


def gh_api(path):
    result = subprocess.run(["gh", "api", path], cwd=ROOT, capture_output=True, text=True)
    if result.returncode != 0:
        raise Undecided(f"gh api {path} failed: {result.stderr.strip()}")
    try:
        return json.loads(result.stdout)
    except json.JSONDecodeError as error:
        raise Undecided(f"gh api {path} returned invalid JSON: {error}") from error


def pushed_commits(before, head):
    """The commits the push adds to main's first-parent history, newest first, or the reason it gets the full run."""
    if not before or before == ZERO_SHA or git("cat-file", "-e", f"{before}^{{commit}}") is None:
        return None, f"the push has no previous main revision in this checkout ({before or 'none'})"
    if git("merge-base", "--is-ancestor", before, head) is None:
        return None, f"the push rewrote main's history: {before[:12]} is not an ancestor of {head[:12]}"
    output = git("rev-list", "--first-parent", f"{before}..{head}")
    commits = (output or "").split()
    if not commits:
        return None, f"the push adds no commits after {before[:12]}"
    if len(commits) > MAX_COMMITS:
        return None, f"the push adds {len(commits)} commits, more than the merge queue lands at once"
    return commits, None


def cache_inputs_changed(before, head):
    output = git("diff", "--name-only", "--no-renames", before, head)
    if output is None:
        raise Undecided(f"cannot list the paths changed between {before[:12]} and {head[:12]}")
    return sorted(path for path in output.splitlines()
                  if any(fnmatch.fnmatchcase(path, pattern) for pattern in CACHE_INPUTS))


def queue_runs(repo, sha):
    """This repository's merge_group CI runs for exactly this commit, newest first."""
    data = gh_api(f"repos/{repo}/actions/workflows/ci.yml/runs?head_sha={sha}&event=merge_group&per_page=20")
    runs = [run for run in data.get("workflow_runs", [])
            if run.get("head_sha") == sha and run.get("event") == "merge_group" and run.get("path") == WORKFLOW
            and (run.get("head_branch") or "").startswith(QUEUE_BRANCH)
            and (run.get("head_repository") or {}).get("id") == (run.get("repository") or {}).get("id")]
    return sorted(runs, key=lambda run: run["id"], reverse=True)


def passing_queue_run(repo, sha, wait_seconds, sleep, clock):
    """The newest successful merge_group run for sha. Waits while one is still finishing, since the queue merges as
    soon as the required checks pass."""
    deadline = clock() + wait_seconds
    while True:
        runs = queue_runs(repo, sha)
        passed = [run for run in runs if run.get("status") == "completed" and run.get("conclusion") == "success"]
        if passed:
            return passed[0]
        if not any(run.get("status") != "completed" for run in runs) or clock() >= deadline:
            return None
        print(f"waiting for the merge queue's CI run of {sha[:12]} to finish", flush=True)
        sleep(15)


def recorded_baseline(repo, run):
    data = gh_api(f"repos/{repo}/actions/runs/{run['id']}/artifacts?name={BASELINE_ARTIFACT}")
    return any(not artifact.get("expired") for artifact in data.get("artifacts", []))


def decide(repo, before, head, wait_seconds=COMPLETION_WAIT_SECONDS, sleep=time.sleep, clock=time.monotonic):
    """(tested, reason, runs): whether every commit of the push was tested by the merge queue, why, and the runs."""
    try:
        commits, reason = pushed_commits(before, head)
        if commits is None:
            return False, reason, []
        changed = cache_inputs_changed(before, head)
        if changed:
            return False, f"the push changes {', '.join(changed)}, whose Dialyzer cache only main's full run saves", []
        runs = []
        for sha in commits:
            run = passing_queue_run(repo, sha, wait_seconds, sleep, clock)
            if run is None:
                return False, f"{sha[:12]} has no successful merge queue CI run", []
            if not recorded_baseline(repo, run):
                return False, f"the merge queue's CI run of {sha[:12]} recorded no {BASELINE_ARTIFACT}", []
            runs.append(run)
        noun = "commit" if len(commits) == 1 else "commits"
        return True, f"the merge queue tested all {len(commits)} pushed {noun}", runs
    except Undecided as error:
        return False, f"cannot decide, so main runs the full suite: {error}", []
    except Exception as error:  # noqa: BLE001 - an unexpected failure must still mean the full run, never a red one.
        return False, f"cannot decide, so main runs the full suite: {type(error).__name__}: {error}", []


def main(argv=None):
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.add_argument("--repo", required=True)
    parser.add_argument("--before", default="")
    parser.add_argument("--head", required=True)
    parser.add_argument("--github-output", type=Path)
    args = parser.parse_args(argv)
    tested, reason, runs = decide(args.repo, args.before, args.head)
    print(f"{'Skip' if tested else 'Run'} the suite on main for {args.head[:12]}: {reason}")
    for run in runs:
        print(f"  {run['head_sha'][:12]}: {run.get('html_url', run['id'])}")
    if args.github_output:
        with args.github_output.open("a") as handle:
            handle.write(f"tested={'true' if tested else 'false'}\n")
    return 0


if __name__ == "__main__":
    sys.exit(main())
