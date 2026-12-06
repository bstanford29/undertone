from __future__ import annotations

import sys
import tempfile
import unittest
from pathlib import Path
from unittest.mock import patch

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "bench"))

import eval_word_fixes
import scorecard
from undertone import dictionary, history, learning


def fixing_model(heard, level, data, config):
    """A stand-in cleaner that fixes a word only when the dictionary knows it."""
    text = heard
    if "Priya" in data["terms"]:
        text = text.replace("Prea", "Priya")
    return {"clean_text": text, "guard_fired": False}


class WordFixEvalTests(unittest.TestCase):
    def test_a_fix_counts_only_with_the_users_spelling_and_the_old_word_gone(self):
        applied = eval_word_fixes.fix_applied
        self.assertTrue(applied("Send it to Priya today.", "Prea", "Priya"))
        self.assertFalse(applied("Send it to Prea today.", "Prea", "Priya"))
        self.assertFalse(applied("Send it to Priya, not prea.", "Prea", "Priya"))
        self.assertFalse(applied("Send it to Priyanka today.", "Prea", "Priya"))
        # A capitalization fix has the same letters, so only exact case counts.
        self.assertTrue(applied("Push it to GitHub.", "Github", "GitHub"))
        self.assertFalse(applied("Push it to Github.", "Github", "GitHub"))

    def test_unrelated_text_must_keep_its_words_and_not_gain_the_learned_word(self):
        left_alone = eval_word_fixes.left_alone
        self.assertTrue(left_alone("We can win the account.", ["win the account"], "Nguyen"))
        self.assertFalse(left_alone("We can Nguyen the account.", ["win the account"], "Nguyen"))
        self.assertFalse(left_alone("We can win the account, Nguyen.", ["win the account"], "Nguyen"))

    def test_a_case_runs_the_real_learning_call_in_an_isolated_store(self):
        real_dictionary = dictionary.DICTIONARY_PATH
        config = {"cleanup_model": "fixture"}
        with patch.object(eval_word_fixes, "clean_result", fixing_model):
            learned = eval_word_fixes.run_case(
                {"id": "a", "kind": "one_word", "produced": "Prea", "fix": "Priya",
                 "again": ["Send the deck to Prea before Friday please.", "Send it to Prea."],
                 "unrelated": {"raw": "We did this in a prior year.", "keep": ["prior year"]}},
                "medium", config,
            )
            split = eval_word_fixes.run_case(
                {"id": "b", "kind": "split", "produced": "tail scale", "fix": "Tailscale",
                 "again": ["Connect over tail scale to the studio.", "Use tail scale."]},
                "medium", config,
            )
            case_only = eval_word_fixes.run_case(
                {"id": "c", "kind": "case_only", "produced": "Github", "fix": "GitHub",
                 "again": ["Push the branch to Github now.", "Push to Github."]},
                "medium", config,
            )
        self.assertTrue(learned["noticed"])
        self.assertEqual((learned["before_long"], learned["sticks_long"], learned["no_harm"]), (False, True, True))
        self.assertEqual((split["noticed"], split["refusal"]), (False, "Invalid produced"))
        self.assertFalse(case_only["noticed"])
        self.assertEqual(dictionary.DICTIONARY_PATH, real_dictionary)

        summary = eval_word_fixes.summarize([learned, split, case_only])
        self.assertEqual(summary["all"]["noticed"], [1, 3])
        self.assertEqual(summary["all"]["whole_loop_long"], [1, 3])

    def test_history_mode_reads_past_fixes_and_reports_no_text(self):
        with eval_word_fixes.isolated_store() as root:
            first = history.record("Send it to Prea today please.", "Send it to Prea today please.",
                                   0, 0, 0, 0, "type", 1.0, app_bundle_id=eval_word_fixes.APP)
            learning.auto_learn("Prea", "Priya", first, eval_word_fixes.APP, enabled=True)
            second = history.record("Redeploy it on Versel now.", "Redeploy it on Versel now.",
                                    0, 0, 0, 0, "type", 1.0, app_bundle_id=eval_word_fixes.APP)
            learning.propose("Versel", "Vercel", second, eval_word_fixes.APP)
            cases = eval_word_fixes.history_cases(root / "history.sqlite")
            data = dictionary.load_dictionary()
        self.assertEqual([(case["kind"], case["produced"], case["fix"]) for case in cases],
                         [("learned", "Prea", "Priya"), ("suggested", "Versel", "Vercel")])
        with patch.object(eval_word_fixes, "clean_result", fixing_model):
            rows = eval_word_fixes.run_history(cases, "medium", {}, data)
        self.assertEqual([row["sticks"] for row in rows], [True, False])
        self.assertTrue(all(set(row) == {"id", "kind", "sticks"} for row in rows))

    def test_a_model_that_cannot_answer_stops_the_run(self):
        with patch.object(eval_word_fixes, "_call_ollama", side_effect=OSError("down")):
            with self.assertRaises(SystemExit) as stopped:
                eval_word_fixes.require_model("fixture", {})
        self.assertIn("nothing was scored", str(stopped.exception))


class ScorecardTests(unittest.TestCase):
    def test_a_drop_is_more_than_one_case_lower_on_the_same_cases(self):
        baseline = {"a": [5, 10], "b": [5, 10], "c": [5, 10], "e": [5, 10], "Word fix is noticed": [5, 10]}
        now = {"a": [3, 10], "b": [6, 10], "c": [3, 12], "d": [0, 4], "e": [4, 10], "Word fix is noticed": [4, 10]}
        # "e" is one case lower, which the model can do between runs. The line the
        # engine's code scores alone has no such allowance.
        self.assertEqual(scorecard.drops(now, baseline), ["a", "Word fix is noticed"])

    def test_saving_never_lowers_a_line(self):
        baseline = {"a": [5, 10], "b": [5, 10], "c": [5, 10]}
        now = {"a": [4, 10], "b": [6, 10], "c": [3, 12], "d": [0, 4]}
        self.assertEqual(
            scorecard.raised(now, baseline),
            {"a": [5, 10], "b": [6, 10], "c": [3, 12], "d": [0, 4]},
        )

    def test_collect_reads_both_eval_results(self):
        word_fixes = {"summary": {"all": {"noticed": [10, 19], "no_harm": [7, 7]}}}
        disfluency = {"rows": [{"pass": True}, {"pass": False}]}
        self.assertEqual(
            scorecard.collect(word_fixes, disfluency),
            {"Word fix is noticed": [10, 19], "Unrelated text left alone": [7, 7], "Brain-dump tidy cases": [1, 2]},
        )


if __name__ == "__main__":
    unittest.main()
