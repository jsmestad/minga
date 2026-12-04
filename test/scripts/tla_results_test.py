"""Recorded TLA+ results are reused only when main's CI provably proved the exact same input (#4845)."""

import importlib.util
import io
import json
import os
import subprocess
import tempfile
import unittest
from pathlib import Path

SCRIPT = Path(__file__).resolve().parents[2] / "scripts/tla_results.py"
SPEC = importlib.util.spec_from_file_location("tla_results", SCRIPT)
tla = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(tla)

REPO = "getminga/minga"
# The scratch repositories ignore the developer's git config, hooks and signing.
GIT_ENV = dict(os.environ, GIT_CONFIG_GLOBAL=os.devnull, GIT_CONFIG_NOSYSTEM="1", GIT_TEMPLATE_DIR="")
WORKFLOW = """jobs:
  changes:
    name: Detect
  # Model-checks the TLA+ models.
  tla-models:
    name: TLA+ models
    steps:
      - run: scripts/tlc --all

  # The gate.
  ci-gate:
    name: CI gate
"""
LOG = """=== scroll: Scroll.cfg must pass
PASS scroll/Scroll.cfg (29 s)
=== scroll: checks/slice.cfg must pass
PASS scroll/checks/slice.cfg (3 s)
=== scroll: bugs/x.cfg must violate P
PASS bugs/x.cfg violates P as required (1 s)
=== scroll: no findings configs
"""


class FakeGitHub:
    """The runs the API knows about: run id -> (run fields, TLA+ job conclusion)."""

    def __init__(self):
        self.runs = {}
        self.calls = 0
        self.off_main = set()

    def add(self, run_id, sha, conclusion="success", **fields):
        run = {
            "path": ".github/workflows/ci.yml", "event": "push", "head_branch": "main", "head_sha": sha,
            "repository": {"full_name": REPO}, "head_repository": {"full_name": REPO},
        }
        run.update(fields)
        self.runs[str(run_id)] = (run, conclusion)

    def __call__(self, path):
        self.calls += 1
        if "/compare/" in path:
            sha = path.split("/compare/")[1].split("...")[0]
            return {"status": "diverged" if sha in self.off_main else "ahead"}
        parts = path.split("/")
        run_id = parts[parts.index("runs") + 1]
        if run_id not in self.runs:
            raise subprocess.CalledProcessError(1, ["gh", "api", path])
        run, conclusion = self.runs[run_id]
        if path.endswith("/jobs?per_page=100"):
            return {"jobs": [{"name": "Lint"}, {"name": "TLA+ models", "conclusion": conclusion}]}
        return run


class TlaResultsTest(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.root = Path(self.tmp.name) / "repo"
        self.results = Path(self.tmp.name) / "results"
        for path, text in {
            ".github/workflows/ci.yml": WORKFLOW,
            "scripts/tlc": "#!/bin/sh\nTLA_VERSION=1\n",
            "scripts/tla_results.py": "# runner\n",
            "specs/scroll/Scroll.tla": "---- MODULE Scroll ----\n====\n",
            "specs/scroll/Scroll.cfg": "INIT Init\n",
            "specs/scroll/sources.txt": "lib/scroll.ex\n",
            "specs/scroll/checks/slice.cfg": "INIT Init\n",
            "specs/scroll/bugs/x.cfg": "\\* expect: P\n",
            "specs/scroll/variants/idea.cfg": "INIT Idea\n",
            "specs/live-edits/LiveEdits.tla": "---- MODULE LiveEdits ----\n====\n",
            "specs/live-edits/LiveEdits.cfg": "INIT Init\n",
        }.items():
            self.write(path, text)
        self.git("init", "-q")
        self.main_sha = self.commit()
        self.log = Path(self.tmp.name) / "scroll.log"
        self.log.write_text(LOG)
        self.github = FakeGitHub()
        self.github.add(100, self.main_sha)
        self.fetched = []

    def tearDown(self):
        self.tmp.cleanup()

    def write(self, path, text):
        target = self.root / path
        target.parent.mkdir(parents=True, exist_ok=True)
        target.write_text(text)

    def git(self, *args):
        return subprocess.run(["git", "-c", "user.name=t", "-c", "user.email=t@t", *args], cwd=self.root, check=True,
                              capture_output=True, text=True, env=GIT_ENV).stdout.strip()

    def commit(self):
        self.git("add", "-A")
        self.git("commit", "-q", "--allow-empty", "-m", "change")
        return self.git("rev-parse", "HEAD")

    def env(self, sha=None, run_id="100", attempt="1"):
        return {"GITHUB_REPOSITORY": REPO, "GITHUB_SHA": sha or self.main_sha, "GITHUB_RUN_ID": run_id,
                "GITHUB_RUN_ATTEMPT": attempt, "GITHUB_SERVER_URL": "https://github.com"}

    def record(self, java="21", **env):
        return tla.record("scroll", self.log, self.results, self.env(**env), root=self.root, java=java)

    def fetch(self, root, sha):
        self.fetched.append(sha)
        return tla.fetch_commit(root, sha)

    def select(self, models="all", java="21"):
        out = io.StringIO()
        verifier = tla.Verifier(self.root, REPO, api=self.github, fetch=self.fetch)
        run = tla.select(models, str(self.results), self.env(), root=self.root, java=java, verifier=verifier, out=out)
        return run, out.getvalue()

    def test_a_model_main_proved_on_the_same_input_is_reused_with_its_run(self):
        self.record()
        self.write("lib/scroll.ex", "a source file the model describes changed\n")
        self.commit()
        run, out = self.select()
        self.assertEqual(run, ["live-edits"])
        self.assertIn("REUSE scroll", out)
        self.assertIn("https://github.com/getminga/minga/actions/runs/100/attempts/1", out)
        self.assertIn("PASS scroll/checks/slice.cfg (3 s)", out)

    def test_the_run_a_record_names_must_be_mains_successful_ci_run_for_that_commit(self):
        cases = {
            "a pull request run": dict(event="pull_request", head_branch="feature"),
            "another branch": dict(head_branch="feature"),
            "another workflow": dict(path=".github/workflows/release.yml"),
            "another repository": dict(repository={"full_name": "someone/fork"}),
            "a fork's code": dict(head_repository={"full_name": "someone/fork"}),
            "another commit": dict(head_sha="c" * 40),
        }
        for name, fields in cases.items():
            with self.subTest(name):
                self.github.add(100, self.main_sha, **fields)
                self.record()
                run, out = self.select()
                self.assertIn("scroll", run)
                self.assertIn("run 100", out)
        with self.subTest("a tag named main whose commit is not on main"):
            self.github.add(100, self.main_sha)
            self.github.off_main.add(self.main_sha)
            run, out = self.select()
            self.assertIn("scroll", run)
            self.assertIn("is not on main", out)
            self.github.off_main.clear()
        with self.subTest("the TLA+ job failed"):
            self.github.add(100, self.main_sha, conclusion="failure")
            self.assertIn("scroll", self.select()[0])
        with self.subTest("the API does not know the run"):
            self.record(run_id="999")
            self.assertIn("scroll", self.select()[0])

    def test_a_forged_fingerprint_for_a_real_main_run_is_not_reused(self):
        # A pull request could plant a record that names a real, successful main run but claims today's broken model.
        self.write("specs/scroll/Scroll.cfg", "INIT Broken\n")
        broken = self.commit()
        forged = self.record()  # fingerprint of the broken model, but naming main's run and commit
        self.assertEqual(forged["sha"], self.main_sha)
        self.assertNotEqual(tla.fingerprint(self.root, "scroll", self.main_sha), tla.fingerprint(self.root, "scroll", broken))
        run, out = self.select()
        self.assertIn("scroll", run)
        self.assertIn(f"the model at {self.main_sha[:12]} does not match", out)

    def test_any_change_to_the_model_runner_or_job_runs_the_model(self):
        for path, text in [
            ("specs/scroll/Scroll.cfg", "INIT Init2\n"),
            ("specs/scroll/checks/other.cfg", "INIT Init\n"),
            ("scripts/tlc", "#!/bin/sh\nTLA_VERSION=2\n"),
            ("scripts/tla_results.py", "# runner 2\n"),
            (".github/workflows/ci.yml", WORKFLOW.replace("scripts/tlc --all", "TLC_WORKERS=1 scripts/tlc --all")),
        ]:
            with self.subTest(path=path):
                self.git("reset", "-q", "--hard", self.main_sha)
                self.record()
                self.write(path, text)
                self.commit()
                run, out = self.select()
                self.assertIn("scroll", run)
                self.assertIn("a different fingerprint", out)

    def test_other_jobs_and_unrelated_files_do_not_change_the_fingerprint(self):
        before = tla.fingerprint(self.root, "scroll")
        self.write(".github/workflows/ci.yml", WORKFLOW.replace("name: CI gate", "name: Gate").replace("# The gate.", "# Gate."))
        self.write("specs/live-edits/LiveEdits.cfg", "INIT Other\n")
        self.write("lib/scroll.ex", "x\n")
        self.commit()
        self.write("specs/scroll/states/scratch.bin", "untracked\n")
        self.assertEqual(tla.fingerprint(self.root, "scroll"), before)

    def test_a_renamed_config_changes_the_fingerprint(self):
        before = tla.fingerprint(self.root, "scroll")
        self.git("mv", "specs/scroll/bugs/x.cfg", "specs/scroll/bugs/y.cfg")
        self.commit()
        self.assertNotEqual(tla.fingerprint(self.root, "scroll"), before)

    def test_a_different_java_major_runs_the_model(self):
        self.record(java="17")
        run, out = self.select()
        self.assertIn("scroll", run)
        self.assertIn("Java 17, not 21", out)

    def test_missing_corrupt_or_malformed_records_run_the_model(self):
        cases = {
            "missing": None,
            "corrupt": "{not json",
            "not an object": "[]",
            "wrong protocol": lambda record: record.update(protocol="live-edits"),
            "unknown format": lambda record: record.update(format=1),
            "no commit": lambda record: record.update(sha="main"),
            "no run": lambda record: record.update(run_id="../../x"),
        }
        for name, change in cases.items():
            with self.subTest(name):
                path = self.results / "scroll.json"
                if change is None:
                    path.unlink(missing_ok=True)
                elif isinstance(change, str):
                    self.results.mkdir(exist_ok=True)
                    path.write_text(change)
                else:
                    record = self.record()
                    change(record)
                    path.write_text(json.dumps(record))
                self.assertIn("scroll", self.select()[0])

    def test_the_api_and_git_are_asked_once_per_run_and_commit(self):
        self.record()
        self.write("specs/live-edits/LiveEdits.cfg", "INIT Init\n")
        tla.record("live-edits", self.write_log("live-edits", "PASS live-edits/LiveEdits.cfg (1 s)\n"), self.results, self.env(),
                   root=self.root, java="21")
        self.assertEqual(self.select()[0], [])
        self.assertEqual(self.github.calls, 3)
        self.assertEqual(self.fetched, [self.main_sha])

    def write_log(self, name, text):
        path = Path(self.tmp.name) / f"{name}.log"
        path.write_text(text)
        return path

    def test_no_results_directory_runs_every_selected_model(self):
        self.record()
        out = io.StringIO()
        run = tla.select("scroll", "", self.env(), root=self.root, java="21", verifier=tla.Verifier(self.root, REPO, api=self.github), out=out)
        self.assertEqual(run, ["scroll"])
        self.assertEqual(self.github.calls, 0)

    def test_only_a_log_that_passes_every_config_exactly_once_is_recorded(self):
        cases = {
            "a fail line": LOG + "FAIL bugs/x.cfg passes: the model no longer catches this bug.\n",
            "a missing checks slice": LOG.replace("PASS scroll/checks/slice.cfg (3 s)\n", ""),
            "a missing bug config": LOG.replace("PASS bugs/x.cfg violates P as required (1 s)\n", ""),
            "a repeated config": LOG + "PASS scroll/Scroll.cfg (29 s)\n",
            "an unexpected config": LOG + "PASS variants/idea.cfg violates P as required (1 s)\n",
            "nothing": "nothing\n",
        }
        for name, text in cases.items():
            with self.subTest(name):
                self.log.write_text(text)
                with self.assertRaises(SystemExit):
                    self.record()

    def test_expected_configs_follow_what_scripts_tlc_checks(self):
        self.assertEqual(tla.expected_configs(self.root, "scroll"), ["Scroll.cfg", "bugs/x.cfg", "checks/slice.cfg"])

    def test_the_job_block_stops_before_the_next_job_and_its_comment(self):
        block = tla.job_block(WORKFLOW)
        self.assertTrue(block.startswith("  tla-models:\n"))
        self.assertIn("scripts/tlc --all", block)
        self.assertNotIn("The gate", block)
        self.assertNotIn("ci-gate", block)

    def test_unknown_models_are_refused(self):
        with self.assertRaises(SystemExit):
            self.select(models="scroll missing")

    def test_java_major_reads_old_and_new_version_strings(self):
        for text, major in [('openjdk version "21.0.5" 2024-10-15', "21"), ('java version "1.8.0_402"', "8")]:
            with self.subTest(text=text):
                original = tla.subprocess.run
                tla.subprocess.run = lambda *a, **k: subprocess.CompletedProcess(a, 0, "", text)
                try:
                    self.assertEqual(tla.java_major(), major)
                finally:
                    tla.subprocess.run = original


class RepositoryTest(unittest.TestCase):
    """The real repository's models and workflow satisfy what the script assumes."""

    def test_every_real_model_has_a_fingerprint_and_configs(self):
        for protocol in tla.protocols():
            with self.subTest(protocol):
                self.assertRegex(tla.fingerprint(tla.ROOT, protocol), r"^[0-9a-f]{64}$")
                self.assertTrue(tla.expected_configs(tla.ROOT, protocol))

    def test_the_real_job_block_is_the_tla_job(self):
        block = tla.job_block((tla.ROOT / ".github/workflows/ci.yml").read_text())
        self.assertIn("name: TLA+ models", block)
        self.assertIn("scripts/tla_results.py select", block)
        self.assertNotIn("name: CI gate", block)


if __name__ == "__main__":
    unittest.main()
