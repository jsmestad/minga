"""Tests for the storyboard render gate: stale baselines, missing baselines and the parity rule (#4036).

Run: python3 -m unittest discover -s test/scripts -p 'storyboard_renders_test.py'
"""

import argparse
import importlib.util
import json
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
SPEC = importlib.util.spec_from_file_location("renders", ROOT / "design/tools/storyboard/renders.py")
renders = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(renders)


def macos_export(text, scale=2):
    return json.dumps({"scenario": "s", "theme": "t", "size": "1440", "window": {}, "grid": {}, "backing_scale": scale,
                       "parts": [{"part": "modeline.segment", "text": text, "frame": [0, 0, 10, 10]}], "elements": []})


class RenderGateTest(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        root = Path(self.tmp.name)
        self.out = root / "out"
        self.baselines = root / "baselines"
        (self.out / "renders" / "s").mkdir(parents=True)
        (self.baselines / "s").mkdir(parents=True)
        manifest = {"themes": ["a"], "targets": [{"frontend": "macos", "size": "1440"}, {"frontend": "tui", "size": "80x24"}],
                    "scenarios": [{"id": "s", "status": "built", "frontends": ["macos", "tui"]},
                                  {"id": "p", "status": "pending", "issue": 1, "reason": "later"}]}
        (self.out / "manifest.json").write_text(json.dumps(manifest))
        self.base = {}
        self.saved = (renders.BASELINES, renders.git_show, renders.resolve_ref, renders.macos_required)
        renders.BASELINES = self.baselines
        renders.git_show = lambda ref, path: self.base.get(path.name)
        renders.resolve_ref = lambda ref: ref
        renders.macos_required = lambda out, manifest, base: False

    def tearDown(self):
        renders.BASELINES, renders.git_show, renders.resolve_ref, renders.macos_required = self.saved
        self.tmp.cleanup()

    def write(self, where, name, text):
        (where / "s" / name).write_text(text)

    def add_compact_target(self):
        path = self.out / "manifest.json"
        manifest = json.loads(path.read_text())
        manifest["scenarios"][0]["extra_targets"] = [{"frontend": "macos", "theme": "a", "size": "480"}]
        path.write_text(json.dumps(manifest))

    def diff(self, frontends="tui,macos", assume_unchanged="", quarantine_native_tooltip=False):
        args = argparse.Namespace(out=self.out, frontends=frontends, base="main", check=True, github_output=None,
                                  assume_unchanged=assume_unchanged, quarantine_native_tooltip=quarantine_native_tooltip)
        status = renders.cmd_diff(args)
        return status, json.loads((self.out / "diff.json").read_text())

    def test_unchanged_renders_pass_and_pending_scenarios_are_listed_not_failed(self):
        for where in (self.out / "renders", self.baselines):
            self.write(where, "tui-a-80x24.txt", "grid")
            self.write(where, "macos-a-1440.json", macos_export("NORMAL"))
        self.base = {"tui-a-80x24.txt": "grid", "macos-a-1440.json": macos_export("NORMAL")}
        status, report = self.diff()
        self.assertEqual(status, 0)
        self.assertEqual(report["changed"], [])
        self.assertEqual(report["orphan_baseline"], [])
        self.assertEqual([p["scenario"] for p in report["pending"]], ["p"])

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

    def test_a_render_that_differs_from_its_committed_baseline_fails(self):
        self.write(self.out / "renders", "tui-a-80x24.txt", "new grid")
        self.write(self.baselines, "tui-a-80x24.txt", "old grid")
        status, report = self.diff(frontends="tui")
        self.assertEqual(status, 1)
        self.assertEqual(report["stale"][0]["file"], "tui-a-80x24.txt")

    def test_a_built_scenario_without_a_baseline_fails(self):
        self.write(self.out / "renders", "tui-a-80x24.txt", "grid")
        status, report = self.diff(frontends="tui")
        self.assertEqual(status, 1)
        self.assertEqual(report["missing_baseline"][0]["frontend"], "tui")

    def test_a_change_on_one_frontend_only_fails_the_parity_rule(self):
        for where in (self.out / "renders", self.baselines):
            self.write(where, "tui-a-80x24.txt", "new grid")
            self.write(where, "macos-a-1440.json", macos_export("NORMAL"))
        self.base = {"tui-a-80x24.txt": "old grid", "macos-a-1440.json": macos_export("NORMAL")}
        status, report = self.diff()
        self.assertEqual(status, 1)
        self.assertEqual(report["parity_violations"], [{"scenario": "s", "frontend": "tui"}])

    def test_a_platform_specific_reason_accepts_a_one_sided_change(self):
        for where in (self.out / "renders", self.baselines):
            self.write(where, "tui-a-80x24.txt", "new grid")
            self.write(where, "macos-a-1440.json", macos_export("NORMAL"))
        self.write(self.baselines, "promotion.json", json.dumps({"platform_specific": {"frontend": "tui", "reason": "cells only"}}))
        self.base = {"tui-a-80x24.txt": "old grid", "macos-a-1440.json": macos_export("NORMAL")}
        status, report = self.diff()
        self.assertEqual(status, 0)
        self.assertEqual(report["platform_specific"][0]["reason"], "cells only")

    def test_a_change_on_both_frontends_is_listed_and_passes(self):
        for where in (self.out / "renders", self.baselines):
            self.write(where, "tui-a-80x24.txt", "new grid")
            self.write(where, "macos-a-1440.json", macos_export("INSERT"))
        self.base = {"tui-a-80x24.txt": "old grid", "macos-a-1440.json": macos_export("NORMAL")}
        status, report = self.diff()
        self.assertEqual(status, 0)
        self.assertEqual(sorted(report["changed"][0]["frontends"]), ["macos", "tui"])

    def test_a_tui_only_change_fails_parity_when_macos_was_skipped_as_unchanged(self):
        for where in (self.out / "renders", self.baselines):
            self.write(where, "tui-a-80x24.txt", "new grid")
        self.write(self.baselines, "macos-a-1440.json", macos_export("NORMAL"))
        self.base = {"tui-a-80x24.txt": "old grid"}
        status, report = self.diff(frontends="tui", assume_unchanged="macos")
        self.assertEqual(status, 1)
        self.assertEqual(report["parity_violations"], [{"scenario": "s", "frontend": "tui"}])

    def test_a_baseline_without_a_render_fails(self):
        for where in (self.out / "renders", self.baselines):
            self.write(where, "tui-a-80x24.txt", "grid")
        self.write(self.baselines, "tui-a-150x38.txt", "gone")
        self.base = {"tui-a-80x24.txt": "grid"}
        status, report = self.diff(frontends="tui")
        self.assertEqual(status, 1)
        self.assertEqual(report["orphan_baseline"][0]["file"], "tui-a-150x38.txt")

    def test_coverage_requires_compact_frame_and_rejects_a_retired_size(self):
        self.add_compact_target()
        for where in (self.out / "renders", self.baselines):
            self.write(where, "macos-a-1440.json", macos_export("wide"))
            self.write(where, "macos-a-1280.json", macos_export("retired"))
        self.base = {"macos-a-1440.json": macos_export("wide")}
        status, report = self.diff(frontends="macos")
        self.assertEqual(status, 1)
        self.assertEqual([entry["file"] for entry in report["missing_render"]], ["macos-a-480.json"])
        self.assertEqual([entry["file"] for entry in report["unexpected_render"]], ["macos-a-1280.json"])
        self.assertEqual([entry["file"] for entry in report["orphan_baseline"]], ["macos-a-1280.json"])

    def test_first_compact_frame_is_reviewed_but_only_changes_to_existing_frames_require_parity(self):
        self.add_compact_target()
        for where in (self.out / "renders", self.baselines):
            self.write(where, "macos-a-1440.json", macos_export("wide"))
            self.write(where, "macos-a-480.json", macos_export("compact"))
            self.write(where, "tui-a-80x24.txt", "grid")
        self.base = {"macos-a-1440.json": macos_export("wide"), "tui-a-80x24.txt": "grid"}
        status, report = self.diff()
        self.assertEqual(status, 0)
        self.assertEqual(report["changed"][0]["frontends"], {"macos": [{"file": "macos-a-480.json", "kind": "new"}]})
        self.base["macos-a-480.json"] = macos_export("previous compact")
        status, report = self.diff()
        self.assertEqual(status, 1)
        self.assertEqual(report["parity_violations"], [{"scenario": "s", "frontend": "macos"}])

    def test_macos_must_draw_when_a_transcript_differs_from_its_promotion(self):
        transcripts = self.out / "transcripts" / "s"
        transcripts.mkdir(parents=True)
        (transcripts / "macos-a-1440.json").write_text(json.dumps({"digest": "new"}))
        self.write(self.baselines, "promotion.json", json.dumps({"macos": {"transcripts": {"macos-a-1440.json": "old"}}}))
        self.write(self.baselines, "macos-a-1440.json", macos_export("wide"))
        manifest = json.loads((self.out / "manifest.json").read_text())
        required = self.saved[3]
        saved_run = renders.subprocess.run
        renders.subprocess.run = lambda *a, **k: argparse.Namespace(returncode=0)
        try:
            self.assertTrue(required(self.out, manifest, "main"))
            self.write(self.baselines, "promotion.json", json.dumps({"macos": {"transcripts": {"macos-a-1440.json": "new"}}}))
            self.assertFalse(required(self.out, manifest, "main"))
            self.assertTrue(required(self.out, manifest, None))
            self.write(self.baselines, "macos-a-480.json", macos_export("retired compact"))
            self.assertTrue(required(self.out, manifest, "main"))
        finally:
            renders.subprocess.run = saved_run

    def test_macos_baselines_ignore_facts_about_the_machine(self):
        self.assertEqual(renders.comparable("macos", macos_export("x", scale=1)),
                         renders.comparable("macos", macos_export("x", scale=2)))
        self.assertNotEqual(renders.comparable("macos", macos_export("x")), renders.comparable("macos", macos_export("y")))

    def test_promote_records_the_commit_and_clears_a_stale_platform_tag(self):
        self.write(self.out / "renders", "tui-a-80x24.txt", "grid")
        self.write(self.baselines, "promotion.json", json.dumps({"platform_specific": {"frontend": "tui", "reason": "old"}}))
        saved = renders.commit_identity
        renders.commit_identity = lambda: "abc123"
        try:
            args = argparse.Namespace(out=self.out, macos=None, scenario=None, no_render=True, platform_specific=None)
            renders.cmd_promote(args)
        finally:
            renders.commit_identity = saved
        promotion = json.loads((self.baselines / "s" / "promotion.json").read_text())
        self.assertEqual(promotion["tui"]["commit"], "abc123")
        self.assertNotIn("platform_specific", promotion)
        self.assertEqual((self.baselines / "s" / "tui-a-80x24.txt").read_text(), "grid")

    def test_incomplete_native_promotion_leaves_existing_baselines_untouched(self):
        self.add_compact_target()
        self.write(self.out / "renders", "tui-a-80x24.txt", "new grid")
        self.write(self.out / "renders", "macos-a-1440.json", macos_export("wide"))
        self.write(self.baselines, "tui-a-80x24.txt", "old grid")
        self.write(self.baselines, "promotion.json", '{"scenario": "s"}')
        args = argparse.Namespace(out=self.out, macos=str(self.out), scenario=["s"], no_render=True, platform_specific=None)
        with self.assertRaisesRegex(renders.Failure, r"macos promotion targets: missing .*macos-a-480\.json"):
            renders.cmd_promote(args)
        self.assertEqual((self.baselines / "s" / "tui-a-80x24.txt").read_text(), "old grid")
        self.assertEqual((self.baselines / "s" / "promotion.json").read_text(), '{"scenario": "s"}')

    def test_promote_refuses_a_render_with_an_open_audit_finding(self):
        self.write(self.out / "renders", "tui-a-80x24.txt", "# size: 80x24\n## text\n\n## styles (row start-end fg bg attrs)\n")
        self.write(self.out / "renders", "tui-a-80x24.parts.json", json.dumps(
            {"frontend": "tui", "theme": "a", "size": "80x24", "parts": [{"part": "modeline", "text": "NORMAL", "missing": True}]}))
        args = argparse.Namespace(out=self.out, macos=None, scenario=None, no_render=True, platform_specific=None)
        with self.assertRaisesRegex(renders.Failure, "fail the layout audit"):
            renders.cmd_promote(args)
        self.assertFalse((self.baselines / "s" / "tui-a-80x24.txt").exists())

    def test_transcript_check_requires_every_declared_target_even_without_a_baseline(self):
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


if __name__ == "__main__":
    unittest.main()
