#!/usr/bin/env python3
"""Qualify a rolling candidate against the recorded verdict of its exact push CI attempt."""

import argparse
import json
import re
import subprocess


WORKFLOW = ".github/workflows/ci.yml"
VERDICT = "Release coverage"
RUN_BASELINE = ".github/rolling-release-run-baseline"


def api(path):
    return json.loads(subprocess.check_output(["gh", "api", path]))


def run_for_source(run, repo, source):
    return (run.get("path") == WORKFLOW and run.get("event") == "push" and run.get("head_branch") == "main"
            and run.get("head_sha") == source and (run.get("repository") or {}).get("full_name") == repo
            and (run.get("head_repository") or {}).get("full_name") == repo)


def require_coverage(repo, source, run_id, attempt, *, latest=False):
    if not re.fullmatch(r"[0-9a-f]{40}", source) or run_id < 1 or attempt < 1:
        raise ValueError("invalid source or CI attempt identity")
    root = f"repos/{repo}/actions"
    endpoint = f"{root}/runs/{run_id}/attempts/{attempt}"
    run = api(endpoint)
    if (not run_for_source(run, repo, source) or run.get("id") != run_id or run.get("run_attempt") != attempt
            or run.get("status") != "completed" or run.get("conclusion") != "success"):
        raise ValueError("expected successful protected-main push CI for the exact source and attempt")

    data = api(f"{endpoint}/jobs?per_page=100")
    jobs = data["jobs"]
    if data["total_count"] != len(jobs):
        raise ValueError("incomplete CI attempt job inventory")
    verdicts = [job for job in jobs if job.get("name") == VERDICT]
    if len(verdicts) != 1:
        raise ValueError("expected one release coverage verdict for the CI attempt")
    job = verdicts[0]
    if (job.get("head_sha") != source or job.get("run_id") != run_id or job.get("run_attempt") != attempt
            or job.get("status") != "completed" or job.get("conclusion") != "success"):
        raise ValueError("the exact CI attempt did not pass release coverage")

    if latest:
        data = api(f"{root}/workflows/ci.yml/runs?branch=main&event=push&head_sha={source}&per_page=100")
        if data["total_count"] != len(data["workflow_runs"]):
            raise ValueError("incomplete source CI run inventory")
        runs = [candidate for candidate in data["workflow_runs"] if run_for_source(candidate, repo, source)]
        newest = max(runs, key=lambda item: item["id"], default={})
        if newest.get("id") != run_id or newest.get("run_attempt") != attempt:
            raise ValueError("release coverage has been superseded")


def source_generation(source):
    history = subprocess.check_output(["git", "rev-list", "--first-parent", "refs/remotes/origin/main"], text=True).splitlines()
    try:
        return len(history) - history.index(source)
    except ValueError as error:
        raise ValueError("rolling source is not on protected main first-parent history") from error


def rolling_generation(source, workflow, run_number):
    # The first main revision with the baseline bounds the numbers issued by the old workflow.
    cutover = subprocess.check_output([
        "git", "log", "--first-parent", "--diff-merges=first-parent", "--diff-filter=A", "--no-patch", "-1", "--format=%H",
        workflow, "--", RUN_BASELINE,
    ], text=True).strip()
    if not cutover:
        return source_generation(source)
    baseline = int(subprocess.check_output(["git", "show", f"{cutover}:{RUN_BASELINE}"], text=True))
    if type(run_number) is not int or run_number <= baseline:
        raise ValueError("rolling release run must be after the cutover run baseline")
    ceiling = int(subprocess.check_output(["git", "rev-list", "--count", "--first-parent", cutover], text=True))
    return ceiling + run_number - baseline


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("repo")
    parser.add_argument("source")
    parser.add_argument("run_id", type=int)
    parser.add_argument("attempt", type=int)
    parser.add_argument("--latest", action="store_true")
    args = parser.parse_args()
    try:
        require_coverage(args.repo, args.source, args.run_id, args.attempt, latest=args.latest)
    except (KeyError, TypeError, ValueError, subprocess.CalledProcessError) as error:
        parser.exit(1, f"Release coverage unavailable: {error}\n")


if __name__ == "__main__":
    main()
