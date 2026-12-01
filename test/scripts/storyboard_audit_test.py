"""Tests for the storyboard layout audit (#4036, AC 5): the scales it reads and the rules it applies.

Run: python3 -m unittest discover -s test/scripts -p 'storyboard_audit_test.py'
"""

import importlib.util
import json
import sys
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / "design/tools/storyboard"))
SPEC = importlib.util.spec_from_file_location("audit", ROOT / "design/tools/storyboard/audit.py")
audit = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(audit)

FRAME = {"scenario": "s", "frontend": "macos", "theme": "t", "size": "1440"}


def part(name, x, y, w, h, **extra):
    return {"part": name, "frame": [x, y, w, h], **extra}


class ScaleTest(unittest.TestCase):
    def test_the_scale_comes_from_the_token_sources(self):
        scale = audit.Scale()
        self.assertEqual(scale.mac("whichKeyColumnGap"), 24)
        self.assertEqual(scale.cols("whichKeyColumnGap"), 3)
        self.assertEqual(scale.cols("whichKeyKeyToLabel"), 1)
        self.assertEqual(scale.cols("whichKeyMarginCols"), 0)
        self.assertEqual(scale.rows("whichKeyInsetV"), 0)
        self.assertEqual(scale.row_pitch, 24)
        self.assertEqual((scale.text_contrast, scale.glyph_contrast), (4.5, 3.0))


class RuleTest(unittest.TestCase):
    def setUp(self):
        self.audit = audit.Audit(audit.Scale())

    def which_key(self, pitch=24, gap=8, inset=12):
        panel = part("whichKey.panel", 100, 100, 400, 200)
        parts = [panel]
        for row in range(3):
            y = 130 + row * pitch
            parts.append(part("whichKey.entryKey", 100 + inset, y, 7, 14, baseline=y + 11))
            parts.append(part("whichKey.entryLabel", 100 + inset + 7 + gap, y, 60, 14, baseline=y + 11))
        return parts

    def rules(self):
        return {(f["part"], f["rule"]) for f in self.audit.findings}

    def test_a_which_key_panel_on_the_anatomy_passes(self):
        audit.which_key(self.audit, FRAME, self.which_key(), mac=True)
        self.assertEqual(self.audit.findings, [])

    def test_row_pitch_gap_and_inset_are_measured(self):
        audit.which_key(self.audit, FRAME, self.which_key(pitch=22, gap=6, inset=10), mac=True)
        self.assertEqual(self.rules(), {("whichKey.entry", "entry pitch"), ("whichKey.entry", "key to label"),
                                        ("whichKey.panel", "inset")})

    def test_a_label_cut_without_an_ellipsis_fails(self):
        parts = self.which_key()
        parts[2]["truncated"] = True
        audit.which_key(self.audit, FRAME, parts, mac=True)
        self.assertIn(("whichKey.entryLabel", "truncates with …"), self.rules())

    def test_contrast_is_measured_against_the_targets(self):
        self.assertEqual(audit.contrast("#000000", "#ffffff"), 21.0)
        self.assertLess(audit.contrast("#949cbb", "#c6d0f5"), 4.5)

    def test_one_finding_per_rule_keeps_every_value(self):
        for value in (22, 23, 22):
            self.audit.check(FRAME, "p", "r", 24, value)
        self.assertEqual(len(self.audit.findings), 1)
        self.assertEqual(self.audit.findings[0]["actual"], [22, 23])


    def test_the_modeline_inset_gap_and_hit_targets_are_measured(self):
        parts = [part("modeline", 0, 870, 1440, 22), part("modeline.control", 10, 870, 26, 22),
                 part("modeline.segment", 120, 872, 50, 18), part("modeline.segment", 174, 872, 80, 18)]
        audit.modeline(self.audit, FRAME, parts, mac=True)
        self.assertEqual(self.rules(), {("modeline", "leading inset"), ("modeline.segment", "gap between segments"),
                                        ("modeline", "hit target at least one row pitch"),
                                        ("modeline.control", "hit target at least one row pitch")})

    def test_tui_cells_are_judged_against_text_and_glyph_targets(self):
        with tempfile.TemporaryDirectory() as tmp:
            frame = Path(tmp) / "tui-t-4x2.txt"
            frame.write_text("# size: 4x2\n## text\nab\n~\n## styles (row start-end fg bg attrs)\n"
                             "0 0-1 #777777 #888888 -\n1 0-0 #000000 #ffffff -\n")
            audit.tui_contrast(self.audit, {**FRAME, "frontend": "tui"}, frame)
        self.assertEqual(self.rules(), {("text", "contrast")})
        self.assertEqual(self.audit.findings[0]["pair"], "#777777 on #888888")

    def test_faint_cells_are_judged_halfway_to_their_surface(self):
        with tempfile.TemporaryDirectory() as tmp:
            frame = Path(tmp) / "tui-t-4x1.txt"
            frame.write_text("# size: 4x1\n## text\nab\n## styles (row start-end fg bg attrs)\n0 0-1 #000000 #ffffff faint\n")
            audit.tui_contrast(self.audit, {**FRAME, "frontend": "tui"}, frame)
        self.assertEqual(self.audit.findings[0]["pair"], "#7f7f7f on #ffffff")

    def test_act_menu_shortcut_is_text_and_the_backdrop_is_still_audited(self):
        with tempfile.TemporaryDirectory() as tmp:
            frame = Path(tmp) / "tui-t-5x1.txt"
            frame.write_text("# size: 5x1\n## text\na=──b\n## styles (row start-end fg bg attrs)\n"
                             "0 0-4 #aaaaaa #ffffff -\n")
            audit.tui_contrast(self.audit, {**FRAME, "frontend": "tui"}, frame, (1, 0, 3, 1))
        self.assertEqual(self.rules(), {("text", "contrast"), ("actMenu.text", "contrast")})
        inside = next(f for f in self.audit.findings if f["part"] == "actMenu.text")
        self.assertEqual(inside["expected"], 4.5)

    def test_act_menu_cannot_pass_with_unequal_buttons_or_unmeasured_text(self):
        frame = {**FRAME, "scenario": "minga.act_menu"}
        parts = [part("actMenu.panel", 40, 80, 400, 160),
                 part("actMenu.title", 48, 84, 150, 18, text="48 lines"),
                 part("actMenu.filter", 400, 84, 35, 18, text="Filter"),
                 part("actMenu.label", 65, 117, 74, 18, text="Keep"),
                 part("actMenu.decision", 50, 110, 182, 65),
                 part("actMenu.decision", 240, 113, 182, 62)]
        samples = [{"part": p["part"], "text": p["text"], "inks": ["#000000"], "bg": "#ffffff"}
                   for p in parts if p.get("text") and p["part"] != "actMenu.label"]
        audit.act_menu(self.audit, frame, parts, samples, mac=True)
        self.assertEqual(self.rules(), {("actMenu.label", "pixels sampled"), ("actMenu.decision", "aligned decisions")})

    def test_a_wide_character_takes_two_cells(self):
        self.assertEqual(audit.cells("a漢b"), ["a", "漢", "", "b"])

    def test_every_ink_under_a_macos_part_is_judged_and_the_cursor_is_left_out(self):
        export = {"samples": [{"part": "modeline.segment", "text": "main", "bg": "#ffffff", "inks": ["#000000", "#aaaaaa"]}],
                  "code": {"bg": "#ffffff", "inks": ["#0479ff"], "cursor": "#007aff"}}
        audit.mac_contrast(self.audit, FRAME, export)
        self.assertEqual([f["pair"] for f in self.audit.findings], ["#aaaaaa on #ffffff"])

    def test_a_macos_frame_without_pixel_samples_is_a_finding(self):
        audit.mac_contrast(self.audit, FRAME, {"samples": [], "code": {}})
        self.assertEqual(self.rules(), {("editor.code", "pixels sampled")})

    def test_a_fold_capsule_glyph_is_judged_at_the_glyph_target_and_its_count_at_the_text_target(self):
        export = {"samples": [
            {"part": "editor.foldCapsule", "text": "⋯", "bg": "#4e5369", "inks": ["#a0a8c8"]},
            {"part": "editor.foldCount", "text": "3 lines", "bg": "#303446", "inks": ["#838ba7"]},
        ], "code": {"bg": "#303446", "inks": ["#c6d0f5"], "cursor": "#007aff"}}
        audit.mac_contrast(self.audit, FRAME, export)
        self.assertEqual([(f["part"], f["expected"]) for f in self.audit.findings], [("editor.foldCount", 4.5)])
        self.assertGreater(audit.contrast("#a0a8c8", "#4e5369"), 3.0)

    def test_the_fold_capsule_ellipsis_is_a_glyph_in_the_terminal(self):
        with tempfile.TemporaryDirectory() as tmp:
            frame = Path(tmp) / "tui-t-3x1.txt"
            frame.write_text("# size: 3x1\n## text\n ⋯ \n## styles (row start-end fg bg attrs)\n0 0-2 #a0a8c8 #4e5369 -\n")
            audit.tui_contrast(self.audit, {**FRAME, "frontend": "tui"}, frame)
        self.assertEqual(self.audit.findings, [])

    def test_a_decoration_fold_capsule_needs_its_count_after_it_and_stays_in_its_row(self):
        frame = FRAME
        samples = [{"part": "editor.foldCapsule", "text": "⋯", "inks": ["#c6d0f5"], "bg": "#4e5369"},
                   {"part": "editor.foldCount", "text": "3 lines", "inks": ["#949cbb"], "bg": "#303446"}]
        capsule = part("editor.foldCapsule", 264, 126, 24, 12, text="⋯", fold="decoration")
        count = part("editor.foldCount", 296, 122, 56, 19, text="3 lines")
        audit.fold_summary(self.audit, frame, [capsule, count], samples, mac=True)
        self.assertEqual(self.audit.findings, [])

        audit.fold_summary(self.audit, frame, [part("editor.foldCapsule", 264, 118, 24, 12, text="⋯", fold="decoration"),
                                               part("editor.foldCount", 296, 122, 56, 19, text="3 lines")],
                           samples[:1], mac=True)
        self.assertEqual(self.rules(), {("editor.foldCapsule", "within its row"), ("editor.foldCount", "pixels sampled")})

    def test_a_window_fold_capsule_may_be_followed_by_its_closer_or_by_nothing_but_never_by_a_count(self):
        samples = [{"part": "editor.foldCapsule", "text": "⋯", "inks": ["#c6d0f5"], "bg": "#4e5369"}]
        capsule = part("editor.foldCapsule", 264, 126, 24, 12, text="⋯")
        closer = part("editor.foldCloser", 296, 122, 24, 19, text="end")
        audit.fold_summary(self.audit, FRAME, [capsule, closer], samples, mac=True)
        audit.fold_summary(self.audit, FRAME, [capsule], samples, mac=True)
        self.assertEqual(self.audit.findings, [])

        audit.fold_summary(self.audit, {**FRAME, "frontend": "tui"},
                           [part("editor.foldCapsule", 20, 4, 3, 1), part("editor.foldCloser", 24, 4, 3, 1),
                            part("editor.foldCount", 29, 4, 7, 1)], [], mac=False)
        audit.fold_summary(self.audit, FRAME, [part("editor.foldCloser", 10, 4, 3, 1)], [], mac=False)
        self.assertEqual(self.rules(), {("editor.foldCount", "on a window fold"), ("editor.foldCapsule", "part tagged")})

    def test_a_frame_without_a_fold_header_row_is_not_judged_by_the_fold_rules(self):
        audit.fold_summary(self.audit, FRAME, [], [], mac=False)
        self.assertEqual(self.audit.findings, [])

    def test_a_fold_header_row_without_its_capsule_or_a_decoration_capsule_without_its_count_after_it_is_a_finding(self):
        audit.fold_summary(self.audit, FRAME, [part("editor.foldCount", 10, 4, 7, 1)], [], mac=False)
        audit.fold_summary(self.audit, {**FRAME, "frontend": "tui"},
                           [part("editor.foldCapsule", 20, 4, 3, 1, fold="decoration"), part("editor.foldCount", 10, 4, 7, 1)],
                           [], mac=False)
        self.assertEqual(self.rules(), {("editor.foldCapsule", "part tagged"),
                                        ("editor.foldCount", "after a decoration fold's capsule")})

    def test_a_part_the_locator_could_not_find_is_a_finding(self):
        with tempfile.TemporaryDirectory() as tmp:
            out = Path(tmp)
            (out / "manifest.json").write_text(json.dumps({"scenarios": [{"id": "s", "status": "built"}]}))
            (out / "renders/s").mkdir(parents=True)
            (out / "renders/s/tui-t-4x1.parts.json").write_text(json.dumps(
                {"frontend": "tui", "theme": "t", "size": "4x1", "parts": [{"part": "modeline", "text": "NORMAL", "missing": True}]}))
            (out / "renders/s/tui-t-4x1.txt").write_text("# size: 4x1\n## text\n\n## styles (row start-end fg bg attrs)\n")
            findings = audit.run_audit(out, ["tui"])
        self.assertEqual([(f["part"], f["rule"]) for f in findings], [("modeline", "part located")])


class ExceptionTest(unittest.TestCase):
    FINDING = {**FRAME, "part": "whichKey.entry", "rule": "entry pitch"}

    def test_an_exception_names_scenarios_frontend_part_rule_and_optionally_a_theme(self):
        base = {"frontend": "macos", "part": "whichKey.entry", "rule": "entry pitch"}
        self.assertTrue(audit.matches({**base, "scenario": "s"}, self.FINDING))
        self.assertTrue(audit.matches({**base, "scenario": ["x", "s"]}, self.FINDING))
        self.assertTrue(audit.matches({**base, "scenario": "*", "theme": "t"}, self.FINDING))
        self.assertFalse(audit.matches({**base, "scenario": "other"}, self.FINDING))
        self.assertFalse(audit.matches({**base, "scenario": "s", "theme": "latte"}, self.FINDING))

    def test_a_contrast_exception_excuses_only_its_colour_pairs(self):
        exception = {"scenario": "s", "frontend": "macos", "part": "text", "rule": "contrast", "theme": "t",
                     "pairs": ["#777777 on #888888"]}
        finding = {**FRAME, "part": "text", "rule": "contrast"}
        self.assertTrue(audit.matches(exception, {**finding, "pair": "#787878 on #888888"}))
        self.assertFalse(audit.matches(exception, {**finding, "pair": "#555555 on #888888"}))

    def test_each_listed_scenario_and_pair_that_excuses_nothing_is_stale(self):
        exception = {"scenario": ["s", "fixed"], "frontend": "macos", "part": "text", "rule": "contrast", "theme": "t",
                     "pairs": ["#777777 on #888888", "#111111 on #888888"]}
        finding = {**FRAME, "part": "text", "rule": "contrast", "pair": "#777777 on #888888"}
        stale = audit.stale_entries([exception], {0: [finding]}, ["macos"])
        self.assertEqual((stale[0]["unused_scenarios"], stale[0]["unused_pairs"]), (["fixed"], ["#111111 on #888888"]))
        self.assertEqual(audit.stale_entries([exception], {}, ["tui"]), [])

    def test_native_tooltip_quarantine_preserves_other_scenario_and_pair_checks(self):
        exception = {"scenario": ["chrome.tooltip", "edit.working"], "frontend": "macos", "pairs": ["#111111 on #888888"]}
        stale, = audit.stale_entries([exception], {}, ["macos"], quarantine_native_tooltip=True)
        self.assertEqual(stale["unused_scenarios"], ["edit.working"])
        self.assertEqual(stale["unused_pairs"], exception["pairs"])
        strict, = audit.stale_entries([exception], {}, ["macos"])
        self.assertEqual(strict["unused_scenarios"], exception["scenario"])

    def test_an_exception_without_a_reason_or_an_issue_is_rejected(self):
        with tempfile.TemporaryDirectory() as tmp:
            saved = audit.EXCEPTIONS
            audit.EXCEPTIONS = Path(tmp) / "x.toml"
            audit.EXCEPTIONS.write_text('[[exception]]\nscenario = "s"\nfrontend = "tui"\npart = "p"\nrule = "r"\nreason = "why"\n')
            try:
                with self.assertRaises(audit.Failure):
                    audit.load_exceptions()
            finally:
                audit.EXCEPTIONS = saved


if __name__ == "__main__":
    unittest.main()
