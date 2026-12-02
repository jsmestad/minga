#!/usr/bin/env python3
"""Decides whether a push to main only lands commits the merge queue already tested, so main's CI can skip the suite.

The merge queue runs CI on temporary gh-readonly-queue/main/ branches and fast-forwards main to those exact commits. Every commit added to main's first-parent history must have a successful latest merge_group CI attempt, an attested passing CI gate for that attempt, and a recorded storyboard baseline for that run.
The push must also leave the toolchain (.tool-versions) and the project and dependency set (mix.exs, mix.lock) unchanged because only main's full run saves their Dialyzer cache.
Main runs the full suite whenever evidence is missing, including when the latest merge group attempt is still in progress.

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
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
WORKFLOW = ".github/workflows/ci.yml"
QUEUE_BRANCH = "gh-readonly-queue/main/"
BASELINE_ARTIFACT = "storyboard-baselines"
CI_GATE_ATTESTATION = "Attest CI gate for release coverage"
# The queue merges at most five entries per push; a longer push did not come from it alone.
MAX_COMMITS = 20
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


def latest_queue_run(repo, sha):
    """This repository's newest merge_group CI run for exactly this commit, regardless of result."""
    data = gh_api(f"repos/{repo}/actions/workflows/ci.yml/runs?head_sha={sha}&event=merge_group&per_page=100")
    if data["total_count"] != len(data["workflow_runs"]):
        raise Undecided(f"the merge queue's CI runs for {sha[:12]} span multiple pages")
    runs = []
    for run in data["workflow_runs"]:
        repository_id = (run.get("repository") or {}).get("id")
        if (run.get("head_sha") == sha and run.get("event") == "merge_group" and run.get("path") == WORKFLOW
                and (run.get("head_branch") or "").startswith(QUEUE_BRANCH) and repository_id
                and (run.get("head_repository") or {}).get("id") == repository_id):
            runs.append(run)
    return max(runs, key=lambda run: run["id"], default=None)


def succeeded(entry):
    return entry.get("status") == "completed" and entry.get("conclusion") == "success"


def passed_ci_gate(repo, run):
    run_id = run["id"]
    attempt = run.get("run_attempt")
    if not isinstance(attempt, int) or attempt < 1:
        return False
    data = gh_api(f"repos/{repo}/actions/runs/{run_id}/attempts/{attempt}/jobs?per_page=100")
    gates = [job for job in data["jobs"] if job.get("name") == "CI gate"]
    if data["total_count"] != len(data["jobs"]) or len(gates) != 1:
        return False
    gate = gates[0]
    if (gate.get("run_id") != run_id or gate.get("run_attempt") != attempt
            or gate.get("head_sha") != run["head_sha"] or not succeeded(gate)):
        return False
    attestations = [step for step in gate.get("steps", []) if step.get("name") == CI_GATE_ATTESTATION]
    return len(attestations) == 1 and succeeded(attestations[0])


def recorded_baseline(repo, run):
    data = gh_api(f"repos/{repo}/actions/runs/{run['id']}/artifacts?name={BASELINE_ARTIFACT}")
    return any(artifact.get("name") == BASELINE_ARTIFACT and artifact.get("expired") is False
               for artifact in data.get("artifacts", []))


def decide(repo, before, head):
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
            run = latest_queue_run(repo, sha)
            if run is None or not succeeded(run):
                return False, f"{sha[:12]} has no successful latest merge queue CI run", []
            if not passed_ci_gate(repo, run):
                return False, f"the latest merge queue CI attempt for {sha[:12]} did not pass CI gate", []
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
        print(f"  {run['head_sha'][:12]}: {run.get('html_url', run['id'])}, attempt {run['run_attempt']}")
    if args.github_output:
        with args.github_output.open("a") as handle:
            handle.write(f"tested={'true' if tested else 'false'}\n")
    return 0


if __name__ == "__main__":
    sys.exit(main())
