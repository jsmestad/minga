#!/usr/bin/env python3
"""Reuses TLA+ model results that main's CI already proved on the same input (#4845).

A TLC result depends only on a model's own files under specs/<protocol>/, on scripts/tlc (which pins the TLA+ version and the jar's checksum), on how the "TLA+ models" job runs it, and on the Java major version. The Elixir and Swift files a model's sources.txt lists only decide when CI looks at the model again; they are not inputs to TLC. So a model whose fingerprint matches one that main's CI proved has already been proved on this exact input.

    scripts/tla_results.py select --models "all" | "<protocol> ..." --results DIR [--github-output FILE]
        Prints each model it reuses with the run that proved it, and writes `run=<protocols to check>` (space-separated, maybe empty) to FILE.
    scripts/tla_results.py record --protocol NAME --log FILE --results DIR
        Writes NAME's record from a `scripts/tlc --models NAME` log in which every config of the model passed.

The cache only suggests which run proved a model; nothing in a record is believed on its word. A record is reused only when the GitHub API says its run is a ci.yml run of this repository on main (a push or the nightly) for the commit the record names, and that run's "TLA+ models" job succeeded, and the model's fingerprint at that commit, computed from git, equals the fingerprint now. A forged or stale record can therefore only claim something true. Anything that fails a check means the model runs.
"""

import argparse
import hashlib
import json
import os
import re
import subprocess
import sys
from collections import Counter
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
FORMAT = 2
WORKFLOW = ".github/workflows/ci.yml"
JOB = "tla-models"
JOB_NAME = "TLA+ models"
RUNNER_FILES = ["scripts/tlc", "scripts/tla_results.py"]
PASS = re.compile(r"^PASS (\S+\.cfg)(?:\s|$)")


def git(root, *args):
    return subprocess.check_output(["git", *args], cwd=root)


def tree(root, rev, paths):
    """Maps each tracked path under `paths` at `rev` to its blob id."""
    output = git(root, "ls-tree", "-r", "-z", rev, "--", *paths)
    entries = {}
    for line in output.split(b"\0"):
        if not line:
            continue
        meta, path = line.split(b"\t", 1)
        kind, blob = meta.split()[1:3]
        if kind == b"blob":
            entries[os.fsdecode(path)] = blob.decode()
    return entries


def protocols(root=ROOT, rev="HEAD"):
    return sorted({path.split("/")[1] for path in tree(root, rev, ["specs"]) if path.count("/") >= 2})


def job_block(workflow_text, job=JOB):
    """The text of one job in a workflow, so a change to how models are checked changes every fingerprint.

    Workflow-level `env` and `defaults` and the `changes` job are deliberately outside the fingerprint. A model reused on a run is never executed there, so they cannot turn into an unearned pass; and every main run selects every model, so main's records always come from a full check. The check step sets its own shell for the same reason.
    """
    lines = workflow_text.splitlines()
    start = next((i for i, line in enumerate(lines) if line == f"  {job}:"), None)
    if start is None:
        raise ValueError(f"{WORKFLOW} has no {job} job")
    end = len(lines)
    for i in range(start + 1, len(lines)):
        if re.match(r"^  [A-Za-z0-9_-]+:\s*$", lines[i]):
            end = i
            break
    block = lines[start:end]
    while block and (not block[-1].strip() or block[-1].startswith("  #")):
        block.pop()
    return "\n".join(block) + "\n"


def fingerprint(root, protocol, rev="HEAD"):
    """Hashes every input of one model at `rev`: its tracked spec files, the runner scripts and the job that runs them."""
    specs = tree(root, rev, [f"specs/{protocol}"])
    if not specs:
        raise ValueError(f"specs/{protocol} has no tracked files at {rev}")
    runner = tree(root, rev, RUNNER_FILES)
    digest = hashlib.sha256()
    for path, blob in sorted({**specs, **runner}.items()):
        digest.update(f"{path}\0{blob}\0".encode())
    job = job_block(git(root, "show", f"{rev}:{WORKFLOW}").decode())
    digest.update(f"{WORKFLOW}#{JOB}\0{job}".encode())
    return digest.hexdigest()


def expected_configs(root, protocol, rev="HEAD"):
    """The configs scripts/tlc checks for a model: the main <Name>.cfg and every checks/, bugs/ and findings/ config."""
    prefix = f"specs/{protocol}/"
    names = [path[len(prefix):] for path in tree(root, rev, [prefix.rstrip("/")])]
    top = set(names)
    mains = sorted(name for name in names if "/" not in name and name.endswith(".cfg") and name[:-4] + ".tla" in top)
    if not mains:
        raise ValueError(f"specs/{protocol} has no <Name>.tla with a matching <Name>.cfg")
    nested = [name for name in names if re.fullmatch(r"(checks|bugs|findings)/[^/]+\.cfg", name)]
    return sorted([mains[0], *nested])


def passes_from_log(text, protocol, expected):
    """The PASS lines of a log in which each expected config passed exactly once and nothing failed."""
    lines = [line.strip() for line in text.splitlines()]
    if any(line.startswith("FAIL ") for line in lines):
        raise SystemExit("The log has a FAIL line; only a passing run is recorded")
    passes = [line for line in lines if PASS.match(line)]
    seen = Counter(PASS.match(line).group(1).removeprefix(f"{protocol}/") for line in passes)
    missing = sorted(set(expected) - set(seen))
    extra = sorted(set(seen) - set(expected))
    repeated = sorted(name for name, count in seen.items() if count > 1)
    if missing or extra or repeated:
        raise SystemExit(f"The log does not pass every config exactly once: missing {missing}, unexpected {extra}, repeated {repeated}")
    return passes


def java_major():
    """The major version of the java on PATH, such as "21"."""
    result = subprocess.run(["java", "-version"], capture_output=True, text=True, check=True)
    match = re.search(r'version "(\d+)(?:\.(\d+))?', result.stderr + result.stdout)
    if not match:
        raise RuntimeError("cannot read the Java version")
    major, minor = match.group(1), match.group(2)
    return minor if major == "1" and minor else major


def gh_api(path):
    return json.loads(subprocess.check_output(["gh", "api", path]))


def fetch_commit(root, sha):
    """Makes `sha` available locally; the checkout is shallow. Returns False when it cannot be fetched."""
    if subprocess.run(["git", "cat-file", "-e", f"{sha}^{{commit}}"], cwd=root, capture_output=True).returncode == 0:
        return True
    return subprocess.run(["git", "fetch", "--no-tags", "--depth=1", "origin", sha], cwd=root, capture_output=True).returncode == 0


class Verifier:
    """Checks a record's claimed producer against the GitHub API and git, caching per run and per commit."""

    def __init__(self, root, repository, api=gh_api, fetch=fetch_commit):
        self.root, self.repository, self.api, self.fetch = root, repository, api, fetch
        self.runs, self.commits, self.fetched = {}, {}, {}

    def run_problem(self, run_id, attempt, sha):
        key = (run_id, attempt, sha)
        if key not in self.runs:
            self.runs[key] = self._run_problem(run_id, attempt, sha)
        return self.runs[key]

    def _run_problem(self, run_id, attempt, sha):
        base = f"repos/{self.repository}/actions/runs/{run_id}/attempts/{attempt}"
        try:
            run = self.api(base)
            jobs = self.api(f"{base}/jobs?per_page=100").get("jobs", [])
        except (subprocess.CalledProcessError, OSError, ValueError, AttributeError) as error:
            return f"cannot read run {run_id}: {error}"
        facts = [
            (run.get("path") == WORKFLOW, f"run {run_id} is not {WORKFLOW}"),
            ((run.get("repository") or {}).get("full_name") == self.repository, f"run {run_id} is in another repository"),
            ((run.get("head_repository") or {}).get("full_name") == self.repository, f"run {run_id} built another repository's code"),
            (run.get("event") in ("push", "schedule"), f"run {run_id} is a {run.get('event')} run, not main's"),
            (run.get("head_branch") == "main", f"run {run_id} is on {run.get('head_branch')}, not main"),
            (run.get("head_sha") == sha, f"run {run_id} built {run.get('head_sha')}, not {sha}"),
        ]
        for ok, reason in facts:
            if not ok:
                return reason
        named = [job for job in jobs if job.get("name") == JOB_NAME]
        if len(named) != 1 or named[0].get("conclusion") != "success":
            return f"run {run_id}'s {JOB_NAME} job did not succeed"
        # A tag named main also reports head_branch "main", so the commit itself must be on main.
        try:
            status = self.api(f"repos/{self.repository}/compare/{sha}...main").get("status")
        except (subprocess.CalledProcessError, OSError, ValueError, AttributeError) as error:
            return f"cannot compare {sha[:12]} with main: {error}"
        if status not in ("ahead", "identical"):
            return f"{sha[:12]} is not on main"
        return None

    def fingerprint_at(self, protocol, sha):
        key = (protocol, sha)
        if key not in self.commits:
            if sha not in self.fetched:
                self.fetched[sha] = self.fetch(self.root, sha)
            if not self.fetched[sha]:
                self.commits[key] = None
            else:
                try:
                    self.commits[key] = fingerprint(self.root, protocol, sha)
                except (subprocess.CalledProcessError, ValueError):
                    self.commits[key] = None
        return self.commits[key]


def read_record(results, protocol):
    try:
        record = json.loads((Path(results) / f"{protocol}.json").read_text())
    except (OSError, ValueError):
        return None
    return record if isinstance(record, dict) else None


def reusable(record, protocol, current, java, verifier):
    """Returns why a record cannot be reused, or None when it can."""
    if record is None:
        return "no readable record"
    sha, run_id, attempt = record.get("sha"), record.get("run_id"), record.get("run_attempt")
    checks = [
        (record.get("format") == FORMAT, "an unknown record format"),
        (record.get("protocol") == protocol, "a record for another model"),
        (record.get("fingerprint") == current, "a different fingerprint"),
        (record.get("java") == java, f"Java {record.get('java')}, not {java}"),
        (isinstance(sha, str) and re.fullmatch(r"[0-9a-f]{40}", sha or ""), "no commit"),
        (isinstance(run_id, str) and run_id.isdigit() and isinstance(attempt, str) and attempt.isdigit(), "no run"),
    ]
    for ok, reason in checks:
        if not ok:
            return reason
    problem = verifier.run_problem(run_id, attempt, sha)
    if problem:
        return problem
    if verifier.fingerprint_at(protocol, sha) != current:
        return f"the model at {sha[:12]} does not match"
    return None


def select(models, results, env, root=ROOT, java=None, verifier=None, out=sys.stdout):
    """Returns the protocols that still need TLC, printing the ones it reuses."""
    known = protocols(root)
    wanted = known if models.strip() == "all" else models.split()
    unknown = [name for name in wanted if name not in known]
    if unknown:
        raise SystemExit(f"Unknown TLA+ models: {' '.join(unknown)}")
    java = java or java_major()
    verifier = verifier or Verifier(root, env["GITHUB_REPOSITORY"])
    server = env.get("GITHUB_SERVER_URL", "https://github.com")
    run = []
    for protocol in wanted:
        current = fingerprint(root, protocol)
        record = read_record(results, protocol) if results else None
        reason = reusable(record, protocol, current, java, verifier) if results else "recorded results are not used on this run"
        if reason is None:
            url = f"{server}/{env['GITHUB_REPOSITORY']}/actions/runs/{record['run_id']}/attempts/{record['run_attempt']}"
            print(f"REUSE {protocol} ({current[:12]}): proved on main at {record['sha'][:12]} by {url}", file=out)
            for line in record.get("passes", []):
                print(f"  {line}", file=out)
        else:
            print(f"CHECK {protocol} ({current[:12]}): {reason}", file=out)
            run.append(protocol)
    return run


def record(protocol, log, results, env, root=ROOT, java=None):
    if protocol not in protocols(root):
        raise SystemExit(f"Unknown TLA+ model: {protocol}")
    entry = {
        "format": FORMAT,
        "protocol": protocol,
        "fingerprint": fingerprint(root, protocol),
        "java": java or java_major(),
        "sha": env["GITHUB_SHA"],
        "run_id": env["GITHUB_RUN_ID"],
        "run_attempt": env["GITHUB_RUN_ATTEMPT"],
        "passes": passes_from_log(Path(log).read_text(), protocol, expected_configs(root, protocol)),
    }
    Path(results).mkdir(parents=True, exist_ok=True)
    target = Path(results) / f"{protocol}.json"
    partial = target.with_suffix(".json.partial")
    partial.write_text(json.dumps(entry, indent=2) + "\n")
    partial.replace(target)
    return entry


def main(argv=None):
    parser = argparse.ArgumentParser(description=__doc__.split("\n\n")[0])
    commands = parser.add_subparsers(dest="command", required=True)
    choose = commands.add_parser("select")
    choose.add_argument("--models", required=True)
    choose.add_argument("--results", default="")
    choose.add_argument("--github-output")
    write = commands.add_parser("record")
    write.add_argument("--protocol", required=True)
    write.add_argument("--log", required=True)
    write.add_argument("--results", required=True)
    args = parser.parse_args(argv)

    if args.command == "select":
        run = select(args.models, args.results, os.environ)
        if args.github_output:
            with open(args.github_output, "a") as handle:
                handle.write(f"run={' '.join(run)}\n")
        else:
            print(" ".join(run))
    else:
        entry = record(args.protocol, args.log, args.results, os.environ)
        print(f"Recorded {args.protocol} ({entry['fingerprint'][:12]}) with {len(entry['passes'])} passes")


if __name__ == "__main__":
    main()
