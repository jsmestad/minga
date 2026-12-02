#!/usr/bin/env python3
"""Tests for the queue-tested push detector: main's CI skips the suite only for commits the merge queue already
tested and recorded, and every push it cannot vouch for gets the full run.

Run: python3 -m unittest discover -s test/scripts -p 'queue_tested_push_test.py'
"""

import importlib.util
import json
import os
import shutil
import subprocess
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
SCRIPT = ROOT / "scripts/queue_tested_push.py"
SPEC = importlib.util.spec_from_file_location("queue_tested_push", SCRIPT)
detector = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(detector)

QUEUE = "gh-readonly-queue/main/pr-{}-0123abcd"
RUNS = "repos/o/r/actions/workflows/ci.yml/runs"

# Stands in for `gh api PATH`: answers from FAKE_GH_RESPONSES keyed by the path without its query, or fails.
FAKE_GH = """#!/usr/bin/env python3
import json, os, sys
assert sys.argv[1] == "api"
if os.environ.get("FAKE_GH_FAILURE"):
    sys.stderr.write("gh: " + os.environ["FAKE_GH_FAILURE"] + "\\n")
    sys.exit(1)
responses = json.load(open(os.environ["FAKE_GH_RESPONSES"]))
print(json.dumps(responses[sys.argv[2].split("?")[0]]))
"""


def git(repo, *command):
    # Ignore the developer's git config (hooks, signing, ignores) so the history is the same everywhere.
    env = dict(os.environ, GIT_CONFIG_GLOBAL=os.devnull, GIT_CONFIG_NOSYSTEM="1", GIT_AUTHOR_NAME="t",
               GIT_AUTHOR_EMAIL="t@example.com", GIT_COMMITTER_NAME="t", GIT_COMMITTER_EMAIL="t@example.com")
    return subprocess.run(["git", *command], cwd=repo, env=env, check=True, capture_output=True, text=True).stdout.strip()


def commit(repo, path, text="x"):
    target = Path(repo) / path
    target.parent.mkdir(parents=True, exist_ok=True)
    target.write_text(text)
    git(repo, "add", "-f", path)
    git(repo, "commit", "-q", "-m", f"change {path}")
    return git(repo, "rev-parse", "HEAD")


def queue_run(identifier, sha, number=1, status="completed", conclusion="success", branch=None, path=None, fork=False, attempt=1):
    return {"id": identifier, "head_sha": sha, "event": "merge_group", "status": status, "conclusion": conclusion,
            "run_attempt": attempt,
            "head_branch": branch or QUEUE.format(number), "path": path or ".github/workflows/ci.yml",
            "repository": {"id": 1}, "head_repository": {"id": 2 if fork else 1},
            "html_url": f"https://example.com/runs/{identifier}"}


def queue_gate(run):
    return {"name": "CI gate", "run_id": run["id"], "run_attempt": run["run_attempt"],
            "head_sha": run["head_sha"], "status": "completed", "conclusion": "success",
            "steps": [{"name": "Attest CI gate for release coverage", "status": "completed", "conclusion": "success"}]}


def gate_path(run):
    return f"repos/o/r/actions/runs/{run['id']}/attempts/{run['run_attempt']}/jobs"


def run_response(runs):
    return {"total_count": len(runs), "workflow_runs": runs}


def job_response(jobs):
    return {"total_count": len(jobs), "jobs": jobs}


def baseline_response(run, expired=False):
    return {"artifacts": [{"id": run["id"] * 10, "name": "storyboard-baselines", "expired": expired}]}


class History(unittest.TestCase):
    """A real repository: main at `before`, then the commits a push adds."""

    def setUp(self):
        directory = tempfile.TemporaryDirectory()
        self.addCleanup(directory.cleanup)
        self.repo = Path(directory.name)
        git(self.repo, "init", "-q", "-b", "main")
        self.before = commit(self.repo, "lib/a.ex", "a")
        self.responses = {}


class DecideTest(History):
    def setUp(self):
        super().setUp()
        self.saved = (detector.ROOT, detector.gh_api)
        detector.ROOT = self.repo
        self.requests = []

        def gh_api(path):
            self.requests.append(path)
            route, _, query = path.partition("?")
            response = self.responses.get(route)
            if route == RUNS and response is None:
                sha = dict(part.split("=", 1) for part in query.split("&"))["head_sha"]
                response = run_response(self.runs.get(sha, []))
            if isinstance(response, Exception):
                raise response
            if callable(response):
                return response()
            if response is None:
                raise detector.Undecided(f"no stub for {path}")
            return response

        detector.gh_api = gh_api

    def tearDown(self):
        detector.ROOT, detector.gh_api = self.saved

    def decide(self, head, runs):
        """Decides the push of before..head, answering each commit's merge_group runs from runs."""
        self.runs = runs
        return detector.decide("o/r", self.before, head)

    def with_evidence(self, runs, expired=False, present=True):
        for sha_runs in runs.values():
            for run in sha_runs:
                self.responses[gate_path(run)] = job_response([queue_gate(run)])
                self.responses[f"repos/o/r/actions/runs/{run['id']}/artifacts"] = (
                    baseline_response(run, expired) if present else {"artifacts": []}
                )
        return runs

    def test_a_push_of_one_queue_tested_commit_skips_the_suite(self):
        head = commit(self.repo, "lib/b.ex")
        tested, reason, runs = self.decide(head, self.with_evidence({head: [queue_run(7, head)]}))
        self.assertTrue(tested, reason)
        self.assertEqual([run["id"] for run in runs], [7])

    def test_a_push_of_several_queued_commits_needs_every_one_tested(self):
        first = commit(self.repo, "lib/b.ex")
        second = commit(self.repo, "lib/c.ex")
        runs = self.with_evidence({first: [queue_run(1, first, 10)], second: [queue_run(2, second, 20)]})
        tested, reason, _ = self.decide(second, runs)
        self.assertTrue(tested, reason)
        self.assertIn("all 2 pushed commits", reason)
        del runs[first]
        tested, reason, _ = self.decide(second, runs)
        self.assertFalse(tested)
        self.assertIn(f"{first[:12]} has no successful latest merge queue CI run", reason)

    def test_newer_pending_failed_or_cancelled_run_supersedes_older_success(self):
        head = commit(self.repo, "lib/b.ex")
        for status, conclusion in (("in_progress", None), ("completed", "failure"), ("completed", "cancelled")):
            old_run = queue_run(1, head)
            latest = queue_run(2, head, status=status, conclusion=conclusion)
            self.requests.clear()
            tested, reason, _ = self.decide(head, self.with_evidence({head: [old_run, latest]}))
            self.assertFalse(tested, (status, conclusion))
            self.assertIn("no successful latest merge queue CI run", reason)
            self.assertEqual(len(self.requests), 1)

    def test_a_newer_successful_run_can_supersede_an_older_failure(self):
        head = commit(self.repo, "lib/b.ex")
        runs = self.with_evidence({head: [queue_run(1, head, conclusion="failure"), queue_run(2, head)]})
        tested, _, found = self.decide(head, runs)
        self.assertTrue(tested)
        self.assertEqual(found[0]["id"], 2)

    def test_requires_one_successful_ci_gate_for_the_exact_attempt_of_the_queue_run(self):
        head = commit(self.repo, "lib/b.ex")
        run = queue_run(1, head, attempt=2)
        runs = self.with_evidence({head: [run]})
        gate = queue_gate(run)
        for jobs in ([], [gate, gate], [dict(gate, conclusion="skipped")], [dict(gate, status="in_progress")],
                     [dict(gate, head_sha=self.before)], [dict(gate, run_id=2)], [dict(gate, run_attempt=1)]):
            self.responses[gate_path(run)] = job_response(jobs)
            tested, reason, _ = self.decide(head, runs)
            self.assertFalse(tested, jobs)
            self.assertIn("did not pass CI gate", reason)
        self.responses[gate_path(run)] = job_response([gate])
        tested, reason, found = self.decide(head, runs)
        self.assertTrue(tested, reason)
        self.assertEqual(found[0]["run_attempt"], 2)

    def test_a_ci_gate_without_a_successful_release_attestation_requires_full_main_ci(self):
        head = commit(self.repo, "lib/b.ex")
        run = queue_run(1, head)
        runs = self.with_evidence({head: [run]})
        gate = queue_gate(run)
        attestation = gate["steps"][0]
        for steps in ([], [dict(attestation, conclusion="skipped")], [attestation, attestation]):
            self.responses[gate_path(run)] = job_response([dict(gate, steps=steps)])
            tested, reason, _ = self.decide(head, runs)
            self.assertFalse(tested, steps)
            self.assertIn("did not pass CI gate", reason)

    def test_partial_api_pages_cannot_prove_the_latest_run_or_a_unique_gate(self):
        head = commit(self.repo, "lib/b.ex")
        run = queue_run(1, head)
        runs = self.with_evidence({head: [run]})
        self.responses[RUNS] = dict(run_response([run]), total_count=101)
        tested, _, _ = self.decide(head, runs)
        self.assertFalse(tested)
        del self.responses[RUNS]
        self.responses[gate_path(run)] = dict(job_response([queue_gate(run)]), total_count=101)
        tested, _, _ = self.decide(head, runs)
        self.assertFalse(tested)

    def test_runs_off_the_queue_branch_from_a_fork_or_another_workflow_do_not_count(self):
        head = commit(self.repo, "lib/b.ex")
        for run in (queue_run(1, head, branch="feature"), queue_run(2, head, fork=True),
                    queue_run(3, head, path=".github/workflows/release.yml"),
                    queue_run(4, head, branch="gh-readonly-queue/release/pr-1-abc"),
                    dict(queue_run(5, head), head_sha="someone-else"), dict(queue_run(6, head), event="push"),
                    dict(queue_run(7, head), repository=None, head_repository=None)):
            tested, _, _ = self.decide(head, self.with_evidence({head: [run]}))
            self.assertFalse(tested, run)

    def test_a_queue_run_without_a_recorded_baseline_gets_the_full_run(self):
        head = commit(self.repo, "lib/b.ex")
        tested, reason, _ = self.decide(head, self.with_evidence({head: [queue_run(1, head)]}, present=False))
        self.assertFalse(tested)
        self.assertIn("recorded no storyboard-baselines", reason)
        tested, _, _ = self.decide(head, self.with_evidence({head: [queue_run(1, head)]}, expired=True))
        self.assertFalse(tested)

    def test_a_change_to_a_cache_input_main_saves_gets_the_full_run(self):
        for path in ("mix.lock", "mix.exs", ".tool-versions"):
            self.before = git(self.repo, "rev-parse", "HEAD")
            head = commit(self.repo, path, path)
            tested, reason, _ = self.decide(head, self.with_evidence({head: [queue_run(1, head)]}))
            self.assertFalse(tested, path)
            self.assertIn(path, reason)
        for path in ("config/test.exs", "go/tui/go.sum"):
            self.before = git(self.repo, "rev-parse", "HEAD")
            head = commit(self.repo, path, path)
            tested, reason, _ = self.decide(head, self.with_evidence({head: [queue_run(1, head)]}))
            self.assertTrue(tested, f"{path}: {reason}")

    def test_a_push_without_a_usable_previous_revision_gets_the_full_run(self):
        head = commit(self.repo, "lib/b.ex")
        runs = self.with_evidence({head: [queue_run(1, head)]})
        for before in ("", "0" * 40, "f" * 40):
            self.before = before
            tested, _, _ = self.decide(head, runs)
            self.assertFalse(tested, before)

    def test_a_push_that_rewrote_main_gets_the_full_run(self):
        old = commit(self.repo, "lib/b.ex")
        git(self.repo, "reset", "-q", "--hard", "HEAD~1")
        head = commit(self.repo, "lib/c.ex")
        self.before = old
        tested, reason, _ = self.decide(head, self.with_evidence({head: [queue_run(1, head)]}))
        self.assertFalse(tested)
        self.assertIn("rewrote main's history", reason)

    def test_a_merge_commit_pushed_directly_needs_its_own_queue_run(self):
        git(self.repo, "checkout", "-q", "-b", "side")
        side = commit(self.repo, "lib/side.ex")
        git(self.repo, "checkout", "-q", "main")
        commit(self.repo, "lib/b.ex")
        git(self.repo, "merge", "-q", "--no-ff", "-m", "merge", "side")
        head = git(self.repo, "rev-parse", "HEAD")
        # The side branch's commit was queue-tested elsewhere, but the merge commit main now points at was not.
        tested, _, _ = self.decide(head, self.with_evidence({side: [queue_run(1, side)]}))
        self.assertFalse(tested)

    def test_an_api_error_gets_the_full_run(self):
        head = commit(self.repo, "lib/b.ex")
        self.responses[RUNS] = detector.Undecided("gh api failed: HTTP 502")
        tested, reason, _ = detector.decide("o/r", self.before, head)
        self.assertFalse(tested)
        self.assertIn("cannot decide", reason)
        self.responses[RUNS] = lambda: run_response([{"id": "no-fields"}])
        tested, reason, _ = detector.decide("o/r", self.before, head)
        self.assertFalse(tested)


class CommandTest(History):
    """The real script against a fake `gh`: it always exits 0 and writes its decision for the workflow."""

    def setUp(self):
        super().setUp()
        (self.repo / "scripts").mkdir()
        shutil.copy(SCRIPT, self.repo / "scripts/queue_tested_push.py")
        self.head = commit(self.repo, "lib/b.ex")
        bin_dir = self.repo / "fake-bin"
        bin_dir.mkdir()
        (bin_dir / "gh").write_text(FAKE_GH)
        (bin_dir / "gh").chmod(0o755)
        self.env = dict(os.environ, PATH=f"{bin_dir}:{os.environ['PATH']}",
                        FAKE_GH_RESPONSES=str(self.repo / "responses.json"))
        self.output = self.repo / "github_output"

    def run_script(self, **env):
        (self.repo / "responses.json").write_text(json.dumps(self.responses))
        result = subprocess.run(["python3", "scripts/queue_tested_push.py", "--repo", "o/r", "--before", self.before,
                                 "--head", self.head, "--github-output", str(self.output)],
                                cwd=self.repo, env=dict(self.env, **env), capture_output=True, text=True)
        self.assertEqual(result.returncode, 0, result.stderr)
        return self.output.read_text(), result.stdout

    def test_a_queue_tested_push_writes_tested_true(self):
        run = queue_run(7, self.head)
        self.responses[RUNS] = run_response([run])
        self.responses[gate_path(run)] = job_response([queue_gate(run)])
        self.responses["repos/o/r/actions/runs/7/artifacts"] = baseline_response(run)
        output, stdout = self.run_script()
        self.assertEqual(output, "tested=true\n")
        self.assertIn("Skip the suite on main", stdout)
        self.assertIn("https://example.com/runs/7", stdout)

    def test_a_failing_gh_writes_tested_false_and_still_succeeds(self):
        output, stdout = self.run_script(FAKE_GH_FAILURE="HTTP 502: Bad Gateway")
        self.assertEqual(output, "tested=false\n")
        self.assertIn("Run the suite on main", stdout)
        self.assertIn("HTTP 502", stdout)


if __name__ == "__main__":
    unittest.main()
