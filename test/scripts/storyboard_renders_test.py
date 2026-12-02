"""Tests for the storyboard render gate (#4036, #4663): the comparison with main's renders, the pull request rules,
main's baseline record and the baseline lookup.

Run: python3 -m unittest discover -s test/scripts -p 'storyboard_renders_test.py'
"""

import argparse
import contextlib
import importlib.util
import io
import json
import sys
import tempfile
import unittest
import zipfile
from pathlib import Path
from unittest.mock import patch

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / "design/tools/storyboard"))
SPEC = importlib.util.spec_from_file_location("renders", ROOT / "design/tools/storyboard/renders.py")
renders = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(renders)

UI_CHANGE = ["lib/minga_editor/render_model/ui/modeline_builder.ex"]


def macos_export(text, scale=2, digest=None):
    data = {"scenario": "s", "theme": "t", "size": "1440", "window": {}, "grid": {}, "backing_scale": scale,
            "parts": [{"part": "modeline.segment", "text": text, "frame": [0, 0, 10, 10]}], "elements": []}
    if digest:
        data["transcript_digest"] = digest
    return json.dumps(data)


class RenderGateTest(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        root = Path(self.tmp.name)
        self.root = root
        self.out = root / "out"
        self.baseline = root / "baseline"
        (self.out / "renders" / "s").mkdir(parents=True)
        (self.baseline / "s").mkdir(parents=True)
        (self.baseline / "baseline.json").write_text(json.dumps({"commit": "base", "source": "artifact"}))
        manifest = {"themes": ["a"], "targets": [{"frontend": "macos", "size": "1440"}, {"frontend": "tui", "size": "80x24"}],
                    "scenarios": [{"id": "s", "title": "S", "status": "built", "frontends": ["macos", "tui"]},
                                  {"id": "p", "title": "P", "status": "pending", "issue": 1, "reason": "later"}],
                    "journeys": [], "strip_theme": "a"}
        (self.out / "manifest.json").write_text(json.dumps(manifest))
        self.paths = UI_CHANGE
        self.saved = (renders.resolve_ref, renders.macos_required, renders.changed_paths, renders.paths_between)
        renders.resolve_ref = lambda ref: ref
        renders.macos_required = lambda out, manifest, baseline, base: False
        renders.changed_paths = lambda base: self.paths
        renders.paths_between = lambda older, newer: []

    def tearDown(self):
        renders.resolve_ref, renders.macos_required, renders.changed_paths, renders.paths_between = self.saved
        self.tmp.cleanup()

    def write(self, where, name, text):
        (where / "s" / name).write_text(text)

    def both(self, tui, macos, base_tui="grid", base_macos="NORMAL"):
        self.write(self.out / "renders", "tui-a-80x24.txt", tui)
        self.write(self.out / "renders", "macos-a-1440.json", macos_export(macos))
        self.write(self.baseline, "tui-a-80x24.txt", base_tui)
        self.write(self.baseline, "macos-a-1440.json", macos_export(base_macos))

    def add_compact_target(self):
        path = self.out / "manifest.json"
        manifest = json.loads(path.read_text())
        manifest["scenarios"][0]["extra_targets"] = [{"frontend": "macos", "theme": "a", "size": "480"}]
        path.write_text(json.dumps(manifest))

    def diff(self, frontends="tui,macos", assume_unchanged="", quarantine_native_tooltip=False, description=None):
        path = None
        if description is not None:
            path = self.root / "description.md"
            path.write_text(description)
        args = argparse.Namespace(out=self.out, baseline=self.baseline, frontends=frontends, base="main", check=True,
                                  github_output=None, assume_unchanged=assume_unchanged, description=path,
                                  quarantine_native_tooltip=quarantine_native_tooltip)
        # The report goes to diff.md; keep it out of the test output, where its fixture lines read like a CI result.
        with contextlib.redirect_stdout(io.StringIO()):
            status = renders.cmd_diff(args)
        return status, json.loads((self.out / "diff.json").read_text())

    def test_local_frame_check_requires_complete_targets_and_sidecars_without_a_baseline(self):
        (self.baseline / "baseline.json").unlink()
        self.both("grid", "NORMAL")
        args = argparse.Namespace(out=self.out, quarantine_native_tooltip=False)
        with self.assertRaisesRegex(renders.Failure, "missing render sidecar"):
            renders.cmd_check_frames(args)
        self.write(self.out / "renders", "tui-a-80x24.parts.json", "{}")
        self.write(self.out / "renders", "macos-a-1440.png", "pixels")
        with contextlib.redirect_stdout(io.StringIO()):
            renders.cmd_check_frames(args)
        self.add_compact_target()
        with self.assertRaisesRegex(renders.Failure, "missing .*macos-a-480.json"):
            renders.cmd_check_frames(args)

    # -- the comparison

    def test_unchanged_renders_pass_and_pending_scenarios_are_listed_not_failed(self):
        self.both("grid", "NORMAL")
        status, report = self.diff(description="")
        self.assertEqual(status, 0)
        self.assertEqual(report["changed"], [])
        self.assertEqual([p["scenario"] for p in report["pending"]], ["p"])

    def test_without_a_description_a_change_is_reported_not_judged(self):
        self.both("new grid", "NORMAL")
        status, report = self.diff()
        self.assertEqual(status, 0)
        self.assertEqual(report["changed"][0]["frontends"], {"tui": [{"file": "tui-a-80x24.txt", "kind": "changed"}]})
        self.assertEqual(report["one_frontend"], [{"scenario": "s", "frontend": "tui"}])
        self.assertEqual(report["parity_violations"], [])

    def test_quarantine_only_excuses_the_absent_native_tooltip(self):
        manifest = self.out / "manifest.json"
        data = json.loads(manifest.read_text())
        data["scenarios"].append({"id": "chrome.tooltip", "status": "built"})
        manifest.write_text(json.dumps(data))
        _, strict = self.diff()
        status, scoped = self.diff(quarantine_native_tooltip=True)
        self.assertEqual(status, 1)
        skipped = {"scenario": "chrome.tooltip", "frontend": "macos", "file": "macos-a-1440.json"}
        self.assertIn(skipped, strict["missing_render"])
        self.assertEqual(scoped["missing_render"], [item for item in strict["missing_render"] if item != skipped])
        self.assertIn({"scenario": "chrome.tooltip", "frontend": "tui", "file": "tui-a-80x24.txt"}, scoped["missing_render"])
        self.assertEqual(len(scoped["quarantined"]), 1)

    def test_coverage_requires_compact_frame_and_rejects_a_retired_size(self):
        self.add_compact_target()
        self.write(self.out / "renders", "macos-a-1440.json", macos_export("wide"))
        self.write(self.out / "renders", "macos-a-1280.json", macos_export("retired"))
        self.write(self.baseline, "macos-a-1440.json", macos_export("wide"))
        self.write(self.baseline, "macos-a-1280.json", macos_export("retired"))
        status, report = self.diff(frontends="macos")
        self.assertEqual(status, 1)
        self.assertEqual([entry["file"] for entry in report["missing_render"]], ["macos-a-480.json"])
        self.assertEqual([entry["file"] for entry in report["unexpected_render"]], ["macos-a-1280.json"])
        self.assertEqual(report["changed"][0]["frontends"]["macos"], [{"file": "macos-a-1280.json", "kind": "removed"}])

    def test_first_compact_frame_is_a_change_but_only_changes_to_existing_frames_count_for_parity(self):
        self.add_compact_target()
        self.both("grid", "wide", base_macos="wide")
        self.write(self.out / "renders", "macos-a-480.json", macos_export("compact"))
        status, report = self.diff(description="## Render changes\n\n- `s`: adds the compact window\n")
        self.assertEqual(status, 0)
        self.assertEqual(report["changed"][0]["frontends"], {"macos": [{"file": "macos-a-480.json", "kind": "new"}]})
        self.assertEqual(report["one_frontend"], [])
        self.write(self.baseline, "macos-a-480.json", macos_export("previous compact"))
        status, report = self.diff(description="## Render changes\n\n- `s`: tightens the compact window\n")
        self.assertEqual(status, 1)
        self.assertEqual(report["parity_violations"], [{"scenario": "s", "frontend": "macos"}])

    def test_macos_baselines_ignore_facts_about_the_machine(self):
        self.assertEqual(renders.comparable("macos", macos_export("x", scale=1, digest="a")),
                         renders.comparable("macos", macos_export("x", scale=2, digest="b")))
        self.assertNotEqual(renders.comparable("macos", macos_export("x")), renders.comparable("macos", macos_export("y")))

    # -- the pull request rules

    def test_a_change_on_both_frontends_listed_with_a_reason_passes(self):
        self.both("new grid", "INSERT")
        status, report = self.diff(description="Intro.\n\n## Render changes\n\n- `s`: the modeline shows the mode\n\n## Tests\n")
        self.assertEqual(status, 0)
        self.assertEqual(report["unlisted"], [])
        self.assertEqual(report["changed"][0]["reason"], "the modeline shows the mode")
        self.assertIn("the modeline shows the mode", (self.out / "diff.md").read_text())

    def test_a_changed_scenario_that_is_not_listed_fails_and_suggests_the_section(self):
        self.both("new grid", "INSERT")
        status, report = self.diff(description="## Render changes\n\n- `other`: something else\n")
        self.assertEqual(status, 1)
        self.assertEqual([item["scenario"] for item in report["unlisted"]], ["s"])
        self.assertEqual(report["listed_unchanged"], [{"scenario": "other", "frontend": "both"}])
        self.assertIn("- `s`: why it changed", (self.out / "diff.md").read_text())

    def test_the_suggested_section_lists_every_changed_scenario_with_its_frontend(self):
        manifest = json.loads((self.out / "manifest.json").read_text())
        manifest["scenarios"].append({"id": "t", "title": "T", "status": "built", "frontends": ["macos", "tui"]})
        (self.out / "manifest.json").write_text(json.dumps(manifest))
        self.both("new grid", "INSERT")
        for where in (self.out / "renders", self.baseline):
            (where / "t").mkdir()
        (self.out / "renders" / "t" / "tui-a-80x24.txt").write_text("new grid")
        (self.baseline / "t" / "tui-a-80x24.txt").write_text("grid")
        for where in (self.out / "renders", self.baseline):
            (where / "t" / "macos-a-1440.json").write_text(macos_export("NORMAL"))
        status, report = self.diff(description="## Render changes\n\nNone.\n")
        self.assertEqual(status, 1)
        self.assertEqual(renders.suggested_listing(report),
                         ["## Render changes", "", "- `s`: why it changed", "- `t` (tui only): why it changed"])
        summary = (self.out / "diff.md").read_text()
        self.assertIn("- `s`: why it changed\n- `t` (tui only): why it changed\n```", summary)

    def test_a_missing_section_leaves_every_change_unlisted(self):
        self.both("new grid", "INSERT")
        status, report = self.diff(description="Fixes the modeline.\n")
        self.assertEqual(status, 1)
        self.assertEqual(len(report["unlisted"]), 1)

    def test_a_pattern_lists_every_scenario_it_matches(self):
        self.both("new grid", "INSERT")
        status, _ = self.diff(description="## Render changes\n- *: the modeline is one cell shorter\n")
        self.assertEqual(status, 0)

    def test_a_one_frontend_change_needs_a_reason_for_that_frontend(self):
        self.both("new grid", "NORMAL")
        status, report = self.diff(description="## Render changes\n\n- `s`: tighter modeline\n")
        self.assertEqual(status, 1)
        self.assertEqual(report["parity_violations"], [{"scenario": "s", "frontend": "tui"}])
        self.assertIn("- `s` (tui only): tighter modeline", (self.out / "diff.md").read_text())
        status, report = self.diff(description="## Render changes\n\n- `s` (macos only): wrong frontend\n")
        self.assertEqual(status, 1)
        status, report = self.diff(description="## Render changes\n\n- `s` (TUI only): terminal cells round the gap\n")
        self.assertEqual(status, 0)
        self.assertEqual(report["platform_specific"], [{"scenario": "s", "frontend": "tui", "reason": "terminal cells round the gap"}])

    def test_a_tui_only_change_needs_a_reason_when_macos_was_skipped_as_unchanged(self):
        self.write(self.out / "renders", "tui-a-80x24.txt", "new grid")
        self.write(self.baseline, "tui-a-80x24.txt", "grid")
        self.write(self.baseline, "macos-a-1440.json", macos_export("NORMAL"))
        status, report = self.diff(frontends="tui", assume_unchanged="macos", description="## Render changes\n- `s`: x\n")
        self.assertEqual(status, 1)
        self.assertEqual(report["parity_violations"], [{"scenario": "s", "frontend": "tui"}])

    def test_renders_that_change_in_a_change_without_ui_paths_fail_even_when_listed(self):
        self.paths = ["lib/minga/lsp/client.ex", "mix.lock"]
        self.both("new grid", "INSERT")
        status, report = self.diff(description="## Render changes\n\n- `s`: listed anyway\n")
        self.assertEqual(status, 1)
        self.assertEqual(report["no_ui_change"], ["s"])
        self.both("grid", "NORMAL")
        status, report = self.diff(description="")
        self.assertEqual(status, 0)

    def test_the_render_changes_section_ignores_comments_and_other_sections(self):
        listing = renders.parse_render_changes(
            "## Summary\n- `a.b`: not here\n### Render changes\n<!-- - `x`: template -->\n- `agent.chat` (macos only): sidebar\n"
            "* agent.* : every agent surface\n- `broken`\n- None\n## Checks\n- `c.d`: no\n")
        self.assertTrue(listing["present"])
        self.assertEqual(listing["entries"], [
            {"pattern": "agent.chat", "frontend": "macos", "reason": "sidebar"},
            {"pattern": "agent.*", "frontend": None, "reason": "every agent surface"}])
        self.assertEqual(listing["invalid"], ["- `broken`"])
        self.assertFalse(renders.parse_render_changes("")["present"])

    def test_the_ui_paths_cover_the_layers_that_draw_and_not_the_ones_that_do_not(self):
        self.assertTrue(renders.touches_ui(["macos/Sources/Views/Modeline.swift"]))
        self.assertTrue(renders.touches_ui(["go/tui/internal/ui/model.go"]))
        self.assertTrue(renders.touches_ui(["docs/design_tokens.toml"]))
        self.assertFalse(renders.touches_ui(["lib/minga/lsp/client.ex", "mix.lock", "docs/design/storyboard.md"]))

    def test_an_open_layout_audit_finding_still_fails(self):
        import audit  # noqa: PLC0415

        self.write(self.out / "renders", "tui-a-80x24.txt", "# size: 80x24\n## text\n\n## styles (row start-end fg bg attrs)\n")
        self.write(self.out / "renders", "tui-a-80x24.parts.json", json.dumps(
            {"frontend": "tui", "theme": "a", "size": "80x24", "parts": [{"part": "modeline", "text": "NORMAL", "missing": True}]}))
        self.assertEqual(audit.main(["--out", str(self.out), "--frontends", "tui", "--check"]), 1)

    # -- main's baseline

    def test_macos_must_draw_when_a_transcript_differs_from_the_baseline(self):
        transcripts = self.out / "transcripts" / "s"
        transcripts.mkdir(parents=True)
        (transcripts / "macos-a-1440.json").write_text(json.dumps({"digest": "new"}))
        self.write(self.baseline, "macos-a-1440.json", macos_export("wide", digest="old"))
        manifest = json.loads((self.out / "manifest.json").read_text())
        required = self.saved[1]
        saved_run = renders.subprocess.run
        renders.subprocess.run = lambda *a, **k: argparse.Namespace(returncode=0)
        try:
            self.assertTrue(required(self.out, manifest, self.baseline, "base"))
            self.write(self.baseline, "macos-a-1440.json", macos_export("wide", digest="new"))
            self.assertFalse(required(self.out, manifest, self.baseline, "base"))
            self.assertTrue(required(self.out, manifest, self.baseline, None))
            renders.paths_between = lambda older, newer: UI_CHANGE
            self.assertTrue(required(self.out, manifest, self.baseline, "later"))
            renders.paths_between = lambda older, newer: []
            self.write(self.baseline, "macos-a-480.json", macos_export("retired compact"))
            self.assertTrue(required(self.out, manifest, self.baseline, "base"))
        finally:
            renders.subprocess.run = saved_run

    def test_a_committed_baseline_from_before_main_records_keeps_its_digests_in_the_promotion(self):
        self.write(self.baseline, "promotion.json", json.dumps({"macos": {"transcripts": {"macos-a-1440.json": "d"}}}))
        self.write(self.baseline, "macos-a-1440.json", macos_export("wide"))
        self.assertEqual(renders.baseline_digests(self.baseline, "s"), {"macos-a-1440.json": "d"})

    def test_backfill_record_requires_the_audit_sidecar_and_mac_image(self):
        self.write(self.out / "renders", "tui-a-80x24.txt", "grid")
        self.write(self.out / "renders", "macos-a-1440.json", macos_export("native"))
        args = argparse.Namespace(out=self.out, baseline=self.root / "empty", dest=self.root / "next",
                                  commit="exact", frontends="tui,macos", verify_sidecars=True)
        with self.assertRaisesRegex(renders.Failure, "tui-a-80x24.parts.json"):
            renders.cmd_record(args)
        self.write(self.out / "renders", "tui-a-80x24.parts.json", "{}")
        with self.assertRaisesRegex(renders.Failure, "macos-a-1440.png"):
            renders.cmd_record(args)
        self.write(self.out / "renders", "macos-a-1440.png", "png")
        self.assertEqual(renders.cmd_record(args), 0)
        self.assertEqual(renders.load_baseline_info(args.dest)["commit"], "exact")
        self.assertEqual(renders.load_baseline_info(args.dest)["carried"], [])

    def test_record_keeps_the_frames_of_a_frontend_this_run_did_not_draw(self):
        self.write(self.out / "renders", "tui-a-80x24.txt", "new grid")
        self.write(self.baseline, "tui-a-80x24.txt", "grid")
        self.write(self.baseline, "macos-a-1440.json", macos_export("wide", digest="d"))
        self.write(self.baseline, "macos-a-1440.png", "png")
        (self.baseline / "gone").mkdir()
        (self.baseline / "gone" / "tui-a-80x24.txt").write_text("retired scenario")
        dest = self.root / "next"
        args = argparse.Namespace(out=self.out, baseline=self.baseline, dest=dest, commit="abc123", frontends="tui", verify_sidecars=False)
        renders.cmd_record(args)
        self.assertEqual((dest / "s" / "tui-a-80x24.txt").read_text(), "new grid")
        self.assertEqual((dest / "s" / "macos-a-1440.png").read_text(), "png")
        self.assertFalse((dest / "gone").exists())
        info = json.loads((dest / "baseline.json").read_text())
        self.assertEqual((info["commit"], info["drawn"], info["carried"]), ("abc123", ["tui"], ["macos"]))

    def test_record_keeps_a_quarantined_frame_when_its_frontend_drew(self):
        manifest = self.out / "manifest.json"
        data = json.loads(manifest.read_text())
        data["scenarios"].append({"id": "chrome.tooltip", "status": "built"})
        manifest.write_text(json.dumps(data))
        self.write(self.out / "renders", "macos-a-1440.json", macos_export("new"))
        (self.baseline / "chrome.tooltip").mkdir()
        (self.baseline / "chrome.tooltip" / "macos-a-1440.json").write_text(macos_export("tip"))
        self.write(self.baseline, "macos-a-1440.json", macos_export("old"))
        dest = self.root / "next"
        renders.cmd_record(argparse.Namespace(out=self.out, baseline=self.baseline, dest=dest, commit="c", frontends="tui,macos", verify_sidecars=False))
        self.assertEqual((dest / "chrome.tooltip" / "macos-a-1440.json").read_text(), macos_export("tip"))
        self.assertEqual((dest / "s" / "macos-a-1440.json").read_text(), macos_export("new"))

    def test_transcript_check_requires_every_declared_target(self):
        self.add_compact_target()
        directory = self.out / "transcripts" / "s"
        directory.mkdir(parents=True)
        (directory / "macos-a-1440.json").touch()
        (directory / "tui-a-120x40.json").touch()
        with self.assertRaisesRegex(renders.Failure, r"missing .*macos-a-480\.json.*tui-a-80x24\.json.*unexpected .*tui-a-120x40\.json"):
            renders.check_scenario_transcripts(self.out)
        (directory / "tui-a-120x40.json").rename(directory / "tui-a-80x24.json")
        (directory / "macos-a-480.json").touch()
        renders.check_scenario_transcripts(self.out)

    def test_the_page_shows_each_changed_frame_before_and_after(self):
        self.both("# size: 80x24\n## text\nNEW\n", "INSERT", base_tui="# size: 80x24\n## text\nOLD\n")
        self.write(self.out / "renders", "macos-a-1440.png", "after")
        self.write(self.baseline, "macos-a-1440.png", "before")
        self.diff(description="## Render changes\n- `s`: the mode word changes\n")
        renders.cmd_page(argparse.Namespace(out=self.out, baseline=self.baseline))
        page = (self.out / "page" / "index.html").read_text()
        self.assertIn("Before and after (1 changed)", page)
        self.assertIn("OLD", page)
        self.assertIn("NEW", page)
        self.assertEqual((self.out / "page" / "before" / "s" / "macos-a-1440.png").read_text(), "before")
        self.assertEqual((self.out / "page" / "after" / "s" / "macos-a-1440.png").read_text(), "after")


    def test_the_comment_links_the_page_and_gives_the_verdict(self):
        self.both("new grid", "INSERT")
        self.diff(description="")
        report = json.loads((self.out / "diff.json").read_text())
        body = renders.comment_body(report, "https://page", "https://run", "1", "0")
        self.assertTrue(body.startswith(renders.COMMENT_MARKER))
        self.assertIn("**1 changed scenario** against main at `base`; the render gate fails.", body)
        self.assertIn("[Before-and-after page](https://page)", body)
        self.assertIn("- `s`: why it changed", body)


class BaselineLookupTest(unittest.TestCase):
    def setUp(self):
        self.saved = (renders.git, renders.recorded_baselines, renders.has_committed_baselines,
                      renders.recorded_for)
        self.history = ["c3", "c2", "c1"]
        self.recorded = {}
        self.old_recordings = {}
        self.committed = set()
        renders.git = lambda *command: "\n".join(self.history) if command[0] == "rev-list" else None
        renders.recorded_baselines = lambda repo: dict(self.recorded)
        renders.has_committed_baselines = lambda sha: sha in self.committed
        renders.recorded_for = lambda repo, sha: self.old_recordings.get(sha)

    def tearDown(self):
        (renders.git, renders.recorded_baselines, renders.has_committed_baselines,
         renders.recorded_for) = self.saved

    def test_a_base_older_than_the_newest_recordings_is_found_through_its_run(self):
        self.recorded = {"newer": self.artifact("newer")}
        self.old_recordings = {"c3": self.artifact("c3")}
        self.assertEqual(renders.find_baseline("c3", "r")["commit"], "c3")

    def artifact(self, sha):
        return {"id": sha, "workflow_run": {"id": 1, "head_sha": sha}, "created_at": "2026-12-01T00:00:00Z"}

    def test_a_base_from_before_main_recorded_renders_uses_its_committed_baselines(self):
        self.committed = {"c3", "c2"}
        self.assertEqual(renders.find_baseline("c3", "r"), {"commit": "c3", "source": "git"})

    def test_the_base_commit_recording_wins_over_an_older_one(self):
        self.recorded = {"c3": self.artifact("c3"), "c1": self.artifact("c1")}
        self.assertEqual(renders.find_baseline("c3", "r")["commit"], "c3")

    def test_falls_back_to_the_newest_older_recording_when_the_base_will_not_record(self):
        self.recorded = {"c2": self.artifact("c2")}
        self.assertEqual(renders.find_baseline("c3", "r")["commit"], "c2")
        self.recorded = {}
        self.committed = {"c1"}
        self.assertEqual(renders.find_baseline("c3", "r"), {"commit": "c1", "source": "git"})
        self.committed = set()
        with self.assertRaisesRegex(renders.Failure, "no recorded storyboard baseline"):
            renders.find_baseline("c3", "r")

    def test_a_baseline_that_predates_ui_changes_on_main_is_flagged(self):
        with tempfile.TemporaryDirectory() as directory:
            baseline = Path(directory)
            (baseline / "baseline.json").write_text(json.dumps({"commit": "c2"}))
            saved = renders.paths_between
            try:
                renders.paths_between = lambda older, newer: ["docs/README.md"]
                self.assertFalse(renders.baseline_lags(baseline, "c3"))
                renders.paths_between = lambda older, newer: UI_CHANGE
                self.assertTrue(renders.baseline_lags(baseline, "c3"))
                self.assertFalse(renders.baseline_lags(baseline, "c2"))
            finally:
                renders.paths_between = saved


class CompatibleBaselineTest(unittest.TestCase):
    def fetch(self, dest, commit="base", paths=None, producer_id=42, declared_commit=None):
        artifact = {"id": 7, "workflow_run": {"id": 42}}
        resolution = {"source": "artifact", "commit": commit, "artifact": artifact}

        def download(_repo, _artifact, directory):
            (directory / "baseline.json").write_text(json.dumps({"commit": declared_commit or commit}))

        args = argparse.Namespace(ref="base", repo="owner/repo", dest=dest, require_compatible=True, github_output=None)
        with (
            patch.object(renders, "resolve_ref", return_value="base"),
            patch.object(renders, "find_baseline", return_value=resolution),
            patch.object(renders, "paths_between", return_value=paths),
            patch.object(renders, "recording_runs", return_value=[{"id": producer_id}]),
            patch.object(renders, "download_baseline", side_effect=download),
        ):
            return renders.cmd_baseline(args)

    def test_an_older_recording_requires_the_same_integrated_tree(self):
        with tempfile.TemporaryDirectory() as directory:
            dest = Path(directory) / "baseline"
            with self.assertRaisesRegex(renders.Failure, "no compatible storyboard baseline"):
                self.fetch(dest, commit="older", paths=["mix.lock"])
            self.assertEqual(self.fetch(dest, commit="older", paths=[]), 0)
            self.assertEqual(renders.load_baseline_info(dest)["commit"], "older")

    def test_untrusted_producer_and_wrong_embedded_commit_fail(self):
        with tempfile.TemporaryDirectory() as directory:
            dest = Path(directory) / "baseline"
            with self.assertRaisesRegex(renders.Failure, "not recorded by trusted CI"):
                self.fetch(dest, producer_id=43)
            with self.assertRaisesRegex(renders.Failure, "wrong source commit"):
                self.fetch(dest, declared_commit="other")

    def test_pinned_lookup_uses_the_exact_artifact_and_rejects_the_wrong_base(self):
        with tempfile.TemporaryDirectory() as directory:
            dest = Path(directory)
            args = argparse.Namespace(artifact_id="42", digest="a" * 64, ref="base", repo="owner/repo", dest=dest)
            with (
                patch.object(renders, "resolve_ref", return_value="base"),
                patch.object(renders, "download_baseline") as download,
            ):
                (dest / "baseline.json").write_text(json.dumps({"commit": "base", "ref": "other"}))
                with self.assertRaisesRegex(renders.Failure, "does not describe base"):
                    renders.cmd_pinned_baseline(args)
                (dest / "baseline.json").write_text(json.dumps({"commit": "base", "ref": "base"}))
                self.assertEqual(renders.cmd_pinned_baseline(args), 0)
                download.assert_called_with("owner/repo", {"id": "42", "digest": "sha256:" + "a" * 64}, dest)

    def test_download_verifies_the_archive_before_extraction(self):
        buffer = io.BytesIO()
        with zipfile.ZipFile(buffer, "w") as archive:
            archive.writestr("baseline.json", '{"commit":"base"}')

        def download(_command, **kwargs):
            kwargs["stdout"].write(buffer.getvalue())
            return argparse.Namespace(returncode=0)

        with tempfile.TemporaryDirectory() as directory, patch.object(renders.subprocess, "run", side_effect=download):
            dest = Path(directory)
            with self.assertRaisesRegex(renders.Failure, "failed archive digest verification"):
                renders.download_baseline("owner/repo", {"id": 7, "digest": "sha256:wrong"}, dest)
            self.assertFalse((dest / "baseline.json").exists())
            digest = renders.hashlib.sha256(buffer.getvalue()).hexdigest()
            renders.download_baseline("owner/repo", {"id": 7, "digest": f"sha256:{digest}"}, dest)
            self.assertEqual(renders.load_baseline_info(dest)["commit"], "base")


class BackfillLookupTest(unittest.TestCase):
    source = "a" * 40
    producer = "b" * 40

    def setUp(self):
        name = f"storyboard-baseline-backfill-{self.source}"
        self.artifact = {
            "id": 7, "name": name, "expired": False, "created_at": "2026-12-02T00:00:00Z",
            "workflow_run": {"id": 5, "head_sha": self.producer, "head_branch": "main",
                             "repository_id": 1, "head_repository_id": 1},
        }
        self.run = {
            "id": 5, "path": ".github/workflows/storyboard-backfill.yml", "head_sha": self.producer,
            "head_branch": "main", "event": "workflow_dispatch", "status": "completed", "conclusion": "success",
            "repository": {"id": 1}, "head_repository": {"id": 1},
        }
        responses = {
            f"repos/o/r/actions/artifacts?name={name}&per_page=100": {"artifacts": [self.artifact]},
            "repos/o/r/actions/runs/5": self.run,
        }
        api = patch.object(renders, "gh_api", side_effect=responses.__getitem__)
        api.start()
        self.addCleanup(api.stop)

    def test_exact_backfill_can_use_a_later_workflow_revision(self):
        def git(*args):
            if args[-1] == self.source:
                return f"{self.source}\nolder"
            return f"{self.producer}\n{self.source}\nolder"

        with (
            patch.object(renders, "git", side_effect=git),
            patch.object(renders, "has_committed_baselines", return_value=False),
            patch.object(renders, "recorded_baselines", return_value={"older": {"id": 8}}),
            patch.object(renders, "recorded_for", return_value=None),
        ):
            self.assertEqual(renders.find_baseline(self.source, "o/r"),
                             {"commit": self.source, "source": "backfill", "artifact": self.artifact})

    def test_unsuccessful_unrelated_or_fork_producer_is_rejected(self):
        replacements = (
            ("status", "in_progress"), ("conclusion", "failure"), ("event", "push"),
            ("path", ".github/workflows/ci.yml"), ("head_branch", "feature"),
            ("head_repository", {"id": 2}), ("head_sha", "c" * 40),
        )
        with patch.object(renders, "git", return_value=f"{self.producer}\n{self.source}"):
            for key, value in replacements:
                with self.subTest(field=key, value=value), patch.dict(self.run, {key: value}):
                    self.assertIsNone(renders.backfilled_for("o/r", self.source))
        with patch.object(renders, "git", return_value=self.source):
            self.assertIsNone(renders.backfilled_for("o/r", self.source))

    def test_wrong_embedded_source_cannot_pin_the_recording(self):
        with tempfile.TemporaryDirectory() as directory:
            dest = Path(directory) / "baseline"

            def download(_repo, _artifact, directory):
                (directory / "baseline.json").write_text(json.dumps({"commit": self.producer}))

            args = argparse.Namespace(ref=self.source, repo="o/r", dest=dest, require_compatible=True, github_output=None)
            found = {"commit": self.source, "source": "backfill", "artifact": self.artifact}
            with (
                patch.object(renders, "resolve_ref", return_value=self.source),
                patch.object(renders, "find_baseline", return_value=found),
                patch.object(renders, "download_baseline", side_effect=download),
            ):
                with self.assertRaisesRegex(renders.Failure, "wrong source commit"):
                    renders.cmd_baseline(args)


class RecordingSourcesTest(unittest.TestCase):
    """A merge group's run records the renders of the exact commit main fast-forwards to, so its recording counts as
    main's. A pull request's or a fork's run never does."""

    QUEUE = "gh-readonly-queue/main/pr-30-0123abcd"

    def setUp(self):
        self.saved = renders.gh_api
        self.responses = {}
        renders.gh_api = lambda path: self.responses[path.split("?")[0]]

    def tearDown(self):
        renders.gh_api = self.saved

    @staticmethod
    def artifact(identifier, sha, branch, created="2026-12-01T00:00:00Z", expired=False, fork=False):
        return {"id": identifier, "expired": expired, "created_at": created,
                "workflow_run": {"id": identifier, "head_sha": sha, "head_branch": branch, "repository_id": 1,
                                 "head_repository_id": 2 if fork else 1}}

    @staticmethod
    def ci_run(identifier, sha, event, branch, status="completed", path=".github/workflows/ci.yml", fork=False):
        return {"id": identifier, "path": path, "head_sha": sha, "event": event, "head_branch": branch,
                "status": status, "repository": {"id": 1}, "head_repository": {"id": 2 if fork else 1}}

    def test_recordings_from_main_and_the_merge_queue_count_and_others_do_not(self):
        self.responses["repos/o/r/actions/artifacts"] = {"artifacts": [
            self.artifact(1, "main-sha", "main"),
            self.artifact(2, "queued-sha", self.QUEUE),
            self.artifact(3, "pr-sha", "feature"),
            self.artifact(4, "fork-sha", self.QUEUE, fork=True),
            self.artifact(5, "expired-sha", self.QUEUE, expired=True),
            self.artifact(6, "other-queue-sha", "gh-readonly-queue/release/pr-1-abc"),
        ]}
        self.assertEqual(sorted(renders.recorded_baselines("o/r")), ["main-sha", "queued-sha"])

    def test_the_newest_recording_of_a_commit_wins_whichever_run_made_it(self):
        self.responses["repos/o/r/actions/artifacts"] = {"artifacts": [
            self.artifact(1, "sha", self.QUEUE, created="2026-12-01T00:00:00Z"),
            self.artifact(2, "sha", "main", created="2026-12-01T01:00:00Z"),
        ]}
        self.assertEqual(renders.recorded_baselines("o/r")["sha"]["id"], 2)

    def test_only_main_and_queue_ci_runs_supply_recordings(self):
        self.responses["repos/o/r/actions/runs"] = {"workflow_runs": [
            self.ci_run(1, "sha", "merge_group", self.QUEUE),
            self.ci_run(2, "sha", "push", "main"),
            self.ci_run(3, "sha", "pull_request", "feature", status="in_progress"),
            self.ci_run(4, "sha", "push", "main", status="in_progress", path=".github/workflows/release.yml"),
            self.ci_run(5, "sha", "merge_group", self.QUEUE, status="in_progress", fork=True),
            self.ci_run(6, "other", "push", "main", status="in_progress"),
        ]}
        self.assertEqual([run["id"] for run in renders.recording_runs("o/r", "sha")], [1, 2])

    def test_a_recording_beyond_the_newest_artifacts_is_found_through_the_queue_run(self):
        self.responses["repos/o/r/actions/runs"] = {"workflow_runs": [self.ci_run(7, "sha", "merge_group", self.QUEUE)]}
        self.responses["repos/o/r/actions/runs/7/artifacts"] = {"artifacts": [{"id": 70, "expired": False}]}
        self.assertEqual(renders.recorded_for("o/r", "sha")["id"], 70)


class MergeGroupDescriptionTest(unittest.TestCase):
    HEAD_REF = "refs/heads/gh-readonly-queue/main/pr-30-0123abcd"

    def setUp(self):
        self.saved = (renders.git, renders.gh_api, renders.gh_graphql)
        # The queue built g1 (#10), g2 (#20) and g3 (#30, this group) on top of base; g4 (#40) queued behind it.
        self.range = ["g3", "g2", "g1"]
        self.queue = [("g1", 10), ("g2", 20), ("g3", 30), ("g4", 40)]
        self.associated = {}
        self.bodies = {}
        self.queried = {}

        def git(*command):
            return "\n".join(self.range) if command[:2] == ("rev-list", "--first-parent") else None

        def gh_api(path):
            if path.startswith("repos/o/r/commits/"):
                return self.associated.get(path.split("/")[4], [])
            return {"body": self.bodies.get(int(path.rsplit("/", 1)[1]))}

        def gh_graphql(query, **variables):
            self.queried = variables
            nodes = [{"headCommit": {"oid": oid}, "pullRequest": {"number": number}} for oid, number in self.queue]
            return {"data": {"repository": {"mergeQueue": {"entries": {"nodes": nodes}}}}}

        renders.git, renders.gh_api, renders.gh_graphql = git, gh_api, gh_graphql

    def tearDown(self):
        renders.git, renders.gh_api, renders.gh_graphql = self.saved

    def test_the_group_holds_its_own_pull_request_and_the_ones_queued_ahead_of_it(self):
        self.assertEqual(renders.merge_group_pull_requests("o/r", "base", self.HEAD_REF), [10, 20, 30])
        self.assertEqual(self.queried, {"owner": "o", "name": "r", "branch": "main"})

    def test_a_pull_request_ahead_that_merged_and_left_the_queue_still_counts(self):
        self.queue = [("g3", 30)]
        self.associated = {
            "g1": [{"number": 10, "merged_at": "2026-12-01T00:00:00Z", "merge_commit_sha": "g1"}],
            # An open pull request that merely contains the commit is not part of the group.
            "g2": [{"number": 99, "merged_at": None, "merge_commit_sha": "x"}],
        }
        self.assertEqual(renders.merge_group_pull_requests("o/r", "base", self.HEAD_REF), [10, 30])

    def test_a_ref_that_is_not_a_merge_queue_ref_fails(self):
        with self.assertRaisesRegex(renders.Failure, "not a merge queue ref"):
            renders.merge_group_pull_requests("o/r", "base", "refs/heads/feature")

    def test_every_render_changes_section_in_the_group_is_judged_and_none_runs_on(self):
        self.bodies = {
            10: "Fixes a thing.\n\n## Render changes\n\n- `a.one`: first reason",
            20: None,
            30: "## Render changes\n\n- `b.two` (macos only): second reason\n\n## Testing\n\n- ran it",
        }
        description = renders.merge_group_description("o/r", [10, 20, 30])
        listing = renders.parse_render_changes(description)
        self.assertEqual([entry["pattern"] for entry in listing["entries"]], ["a.one", "b.two"])
        self.assertEqual(listing["invalid"], [])


if __name__ == "__main__":
    unittest.main()
