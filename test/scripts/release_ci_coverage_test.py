"""Protected push coverage is bound to the GitHub run and attempt that passed."""

from contextlib import chdir
import importlib.util
import os
import subprocess
import tempfile
import unittest
from pathlib import Path
from unittest.mock import patch

SCRIPT = Path(__file__).resolve().parents[2] / "scripts/release_ci_coverage.py"
SPEC = importlib.util.spec_from_file_location("release_ci_coverage", SCRIPT)
coverage = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(coverage)
REPO = "getminga/minga"
SOURCE = "a" * 40
ROOT = f"repos/{REPO}/actions"
RUN = f"{ROOT}/runs/100/attempts/2"
JOBS = f"{RUN}/jobs?per_page=100"
LATEST = f"{ROOT}/workflows/ci.yml/runs?branch=main&event=push&head_sha={SOURCE}&per_page=100"


class ReleaseCoverageTest(unittest.TestCase):
    def setUp(self):
        self.run = {
            "id": 100, "run_attempt": 2, "path": ".github/workflows/ci.yml", "event": "push", "head_branch": "main",
            "head_sha": SOURCE, "repository": {"full_name": REPO}, "head_repository": {"full_name": REPO},
            "status": "completed", "conclusion": "success",
        }
        self.job = {
            "name": "Release coverage", "head_sha": SOURCE, "run_id": 100,
            "run_attempt": 2, "status": "completed", "conclusion": "success",
        }
        self.responses = {RUN: self.run, JOBS: {"total_count": 1, "jobs": [self.job]}, LATEST: {"total_count": 1, "workflow_runs": [self.run]}}
        fetch = patch.object(coverage, "api", side_effect=self.responses.__getitem__)
        fetch.start()
        self.addCleanup(fetch.stop)

    def test_older_protected_revision_can_still_qualify_from_its_exact_attempt(self):
        coverage.require_coverage(REPO, SOURCE, 100, 2, latest=True)
        with patch.object(coverage.subprocess, "check_output", return_value=f"newer\n{SOURCE}\nroot\n"):
            self.assertEqual(coverage.source_generation(SOURCE), 2)
            self.assertEqual(coverage.source_generation("newer"), 3)
            with self.assertRaisesRegex(ValueError, "first-parent"):
                coverage.source_generation("side-branch")

    def test_green_outer_workflow_does_not_substitute_for_positive_coverage(self):
        for verdict in ("skipped", "cancelled", "failure"):
            with self.subTest(verdict=verdict):
                self.job["conclusion"] = verdict
                with self.assertRaisesRegex(ValueError, "did not pass release coverage"):
                    coverage.require_coverage(REPO, SOURCE, 100, 2)
        self.job["conclusion"] = "success"
        self.responses[JOBS]["jobs"].append(self.job)
        self.responses[JOBS]["total_count"] = 2
        with self.assertRaisesRegex(ValueError, "expected one release coverage verdict"):
            coverage.require_coverage(REPO, SOURCE, 100, 2)

    def test_unrelated_ci_producer_and_job_attempt_are_rejected(self):
        for key, value in (("head_repository", {"full_name": "fork/minga"}), ("head_sha", "b" * 40), ("event", "pull_request")):
            with self.subTest(key=key), patch.dict(self.run, {key: value}):
                with self.assertRaisesRegex(ValueError, "exact source and attempt"):
                    coverage.require_coverage(REPO, SOURCE, 100, 2)
        self.job["run_attempt"] = 1
        with self.assertRaisesRegex(ValueError, "did not pass release coverage"):
            coverage.require_coverage(REPO, SOURCE, 100, 2)

    def test_superseded_attempt_cannot_publish_but_retains_historical_provenance(self):
        self.responses[LATEST]["workflow_runs"] = [dict(self.run, run_attempt=3, status="in_progress")]
        with self.assertRaisesRegex(ValueError, "has been superseded"):
            coverage.require_coverage(REPO, SOURCE, 100, 2, latest=True)
        coverage.require_coverage(REPO, SOURCE, 100, 2)


class RollingGenerationTest(unittest.TestCase):
    def test_cutover_keeps_legacy_candidates_verifiable_and_assigns_numbers_by_release_run(self):
        self.enterContext(chdir(self.enterContext(tempfile.TemporaryDirectory())))
        self.enterContext(patch.dict(os.environ, GIT_CONFIG_GLOBAL=os.devnull, GIT_CONFIG_NOSYSTEM="1", GIT_TEMPLATE_DIR=""))

        def git(*args):
            return subprocess.check_output(["git", *args], text=True).strip()

        def commit(message):
            git("-c", "user.name=Test", "-c", "user.email=test@example.com", "commit", "-qm", message, "--allow-empty")
            return git("rev-parse", "HEAD")

        git("init", "-q", "-b", "main")
        previous = commit("old numbering")
        git("switch", "-qc", "numbering")
        marker = Path(".github/rolling-release-run-baseline")
        marker.parent.mkdir()
        marker.write_text("784\n")
        git("add", str(marker))
        commit("switch numbering")
        git("switch", "-q", "main")
        git("-c", "user.name=Test", "-c", "user.email=test@example.com", "merge", "-q", "--no-ff", "--no-edit", "numbering")
        cutover = git("rev-parse", "HEAD")
        git("update-ref", "refs/remotes/origin/main", cutover)

        self.assertEqual(coverage.rolling_generation(previous, previous, 784), 1)
        # CI can finish for an older source after the workflow itself has switched.
        self.assertEqual(coverage.rolling_generation(previous, cutover, 785), 3)
        current = commit("advance main")
        git("update-ref", "refs/remotes/origin/main", current)
        self.assertEqual(coverage.rolling_generation(current, current, 786), 4)
        self.assertEqual(coverage.rolling_generation(previous, cutover, 785), 3)
        with self.assertRaisesRegex(ValueError, "cutover run baseline"):
            coverage.rolling_generation(current, current, 784)


if __name__ == "__main__":
    unittest.main()
