"""Tests for the visual review records (#4036, AC 6 to AC 8): the comment.

Run: python3 -m unittest discover -s test/scripts -p 'storyboard_review_test.py'
"""

import importlib.util
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
SPEC = importlib.util.spec_from_file_location("review", ROOT / "design/tools/storyboard/review.py")
review = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(review)

RECORD = {
    "scenarios": ["edit.plain", "edit.whichkey.leader"],
    "verdicts": [
        {"scenario": "edit.plain", "reviewer": "structure-1", "verdict": "pass", "notes": ""},
        {"scenario": "edit.plain", "reviewer": "structure-2", "verdict": "pass", "notes": ""},
        {"scenario": "edit.whichkey.leader", "reviewer": "structure-1", "verdict": "concern",
         "notes": "TUI 80x24: labels cut without …"},
        {"scenario": "edit.whichkey.leader", "reviewer": "structure-2", "verdict": "pass", "notes": ""},
    ],
    "critic": [
        {"round": 1, "items": [
            {"scenario": "edit.whichkey.leader", "part": "whichKey.entry", "issue": "rows are 22 pt", "suggested": "24 pt",
             "status": "declined", "reason": "owned by #4044"},
            {"scenario": "edit.plain", "part": "modeline", "issue": "0%% shows a doubled percent", "suggested": "0%",
             "status": "open"},
        ]},
    ],
}


class ReviewRecordTest(unittest.TestCase):
    def test_the_comment_records_the_count_both_reviewers_and_the_critic(self):
        body = review.comment_body(RECORD)
        self.assertIn("## Visual review", body)
        self.assertIn("Changed scenarios reviewed: **2**", body)
        self.assertIn("| `edit.whichkey.leader` | **concern**: TUI 80x24: labels cut without … | **pass** |", body)
        self.assertIn("1 round(s)", body)
        self.assertIn("never changes the merge decision", body)

    def test_the_comment_says_nothing_is_filed_as_a_follow_up(self):
        self.assertIn("none is filed as a follow-up", review.comment_body(RECORD))
        self.assertFalse(hasattr(review, "followup_entries"))

    def test_a_record_missing_a_verdict_or_a_scenario_is_refused(self):
        review.validate(RECORD)
        missing = {**RECORD, "verdicts": RECORD["verdicts"][:3]}
        with self.assertRaisesRegex(review.Failure, "edit.whichkey.leader needs one verdict"):
            review.validate(missing)
        with self.assertRaisesRegex(review.Failure, "differ from review.json"):
            review.validate(RECORD, {"scenarios": [{"id": "edit.plain"}]})
        too_many = {**RECORD, "critic": [{"round": n, "items": []} for n in (1, 2, 3, 4)]}
        with self.assertRaisesRegex(review.Failure, "stops after three"):
            review.validate(too_many)


if __name__ == "__main__":
    unittest.main()
