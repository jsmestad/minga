#!/usr/bin/env python3
"""Qualify a rolling candidate against the recorded verdict of its exact push CI attempt."""

import argparse
import json
import re
import subprocess


WORKFLOW = ".github/workflows/ci.yml"
VERDICT = "Release coverage"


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

    if latest and latest_attempt(repo, source) != (run_id, attempt):
        raise ValueError("release coverage has been superseded")


def latest_attempt(repo, source):
    if not re.fullmatch(r"[0-9a-f]{40}", source):
        raise ValueError("invalid source SHA")
    root = f"repos/{repo}/actions"
    data = api(f"{root}/workflows/ci.yml/runs?branch=main&event=push&head_sha={source}&per_page=100")
    if data["total_count"] != len(data["workflow_runs"]):
        raise ValueError("incomplete source CI run inventory")
    runs = [candidate for candidate in data["workflow_runs"] if run_for_source(candidate, repo, source)]
    if not runs:
        raise ValueError("no protected-main push CI for the exact source")
    newest = max(runs, key=lambda item: item["id"])
    return newest["id"], newest["run_attempt"]



def source_generation(source):
    history = subprocess.check_output(["git", "rev-list", "--first-parent", "refs/remotes/origin/main"], text=True).splitlines()
    try:
        return len(history) - history.index(source)
    except ValueError as error:
        raise ValueError("rolling source is not on protected main first-parent history") from error


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("repo")
    parser.add_argument("source")
    parser.add_argument("run_id", type=int, nargs="?")
    parser.add_argument("attempt", type=int, nargs="?")
    parser.add_argument("--resolve-latest", action="store_true")
    parser.add_argument("--latest", action="store_true")
    parser.add_argument("--print-generation", action="store_true")
    args = parser.parse_args()
    try:
        if args.resolve_latest:
            if args.run_id is not None or args.attempt is not None:
                parser.error("--resolve-latest takes only a repository and source SHA")
            run_id, attempt = latest_attempt(args.repo, args.source)
            require_coverage(args.repo, args.source, run_id, attempt, latest=True)
            print(run_id, attempt, source_generation(args.source))
        else:
            if args.run_id is None or args.attempt is None:
                parser.error("provide the CI run and attempt, or use --resolve-latest")
            require_coverage(args.repo, args.source, args.run_id, args.attempt, latest=args.latest)
            if args.print_generation:
                print(source_generation(args.source))
    except (KeyError, TypeError, ValueError, subprocess.CalledProcessError) as error:
        parser.exit(1, f"Release coverage unavailable: {error}\n")


if __name__ == "__main__":
    main()
