from __future__ import annotations

import io
import json
import sys
import unittest
from contextlib import redirect_stdout
from pathlib import Path
from unittest.mock import patch

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "bench"))

import eval_word_fixes
import scorecard
from undertone import cleanup, dictionary, history, learning


def fixing_model(heard, level, data, config):
    """A stand-in cleaner that fixes a word only when the dictionary knows it."""
    text = heard
    if "Priya" in data["terms"]:
        text = text.replace("Prea", "Priya")
    # Like the engine, six words or fewer never reach a model.
    return {"clean_text": text, "guard_fired": False, "model": "fixture" if len(heard.split()) > 6 else "light"}


class FakeOllama:
    """Stands in for the opener cleanup uses, answering /api/show with `shown`."""

    def __init__(self, shown):
        self.shown = shown

    def open(self, request, timeout=None):
        return io.StringIO(json.dumps(self.shown))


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

    def test_unrelated_text_must_come_out_with_the_words_that_went_in(self):
        left_alone = eval_word_fixes.left_alone
        raw = "we should keep more cash in the account"
        self.assertTrue(left_alone("We should keep more cash in the account.", raw))
        self.assertFalse(left_alone("We should keep more Kash in the account.", raw))
        self.assertFalse(left_alone("We should not keep more cash in the account.", raw))
        self.assertFalse(left_alone("We should keep more cash.", raw))

    def test_a_case_runs_the_real_learning_call_in_an_isolated_store(self):
        real_dictionary = dictionary.DICTIONARY_PATH
        config = {"cleanup_model": "fixture"}
        with patch.object(eval_word_fixes, "clean_result", fixing_model):
            learned = eval_word_fixes.run_case(
                {"id": "a", "kind": "one_word", "produced": "Prea", "fix": "Priya",
                 "again": ["Send the deck to Prea before Friday please.", "Send it to Prea."],
                 "unrelated": {"raw": "We did this in a prior year."}},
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
        # The short replays never reached a model, so the short checks repeat exactly.
        self.assertEqual(learned["used_model"], ["long", "unrelated"])
        self.assertEqual(eval_word_fixes.model_checks([learned, split, case_only]),
                         ["no_harm", "sticks_long", "whole_loop_long"])

    def test_a_fix_is_noticed_only_when_learning_says_learned_and_saves_the_word(self):
        with eval_word_fixes.isolated_store():
            with patch.object(learning, "auto_learn", return_value={"status": "disabled", "term": "Priya"}):
                self.assertEqual(eval_word_fixes.learn("Prea", "Priya"), (False, "learning answered disabled"))
            with patch.object(learning, "auto_learn", return_value={"status": "learned", "term": "Vercel"}):
                noticed, refusal = eval_word_fixes.learn("Versel", "Vercel")
            self.assertEqual((noticed, refusal), (False, "the fixed word did not reach the dictionary"))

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

    def test_failed_model_calls_are_counted(self):
        with patch.object(cleanup, "_call_ollama", side_effect=OSError("down")):
            failures = eval_word_fixes.count_model_failures()
            result = cleanup.clean_result(
                "Please send the long report to the whole finance team today.", "medium",
                {"terms": [], "replacements": {}}, {"cleanup_model": "fixture", "cleanup_fallback_model": ""},
            )
        self.assertTrue(result["guard_fired"])
        self.assertEqual(len(failures), 1)

    def test_history_mode_refuses_a_model_ollama_runs_elsewhere(self):
        with patch.object(cleanup, "_ollama_opener", return_value=FakeOllama({"details": {}})):
            eval_word_fixes.require_local_model("fixture", {})
        for shown in ({"remote_host": "https://ollama.example"}, {"remote_model": "fixture"}, []):
            with patch.object(cleanup, "_ollama_opener", return_value=FakeOllama(shown)):
                with self.assertRaises(SystemExit) as stopped:
                    eval_word_fixes.require_local_model("fixture", {})
            self.assertIn("no past dictation was sent", str(stopped.exception))

    def test_history_mode_never_writes_over_a_file_or_prints_a_broken_dictionary(self):
        with eval_word_fixes.isolated_store() as root:
            row = history.record("Send it to Prea today please.", "Send it to Prea today please.",
                                 0, 0, 0, 0, "type", 1.0, app_bundle_id=eval_word_fixes.APP)
            learning.auto_learn("Prea", "Priya", row, eval_word_fixes.APP, enabled=True)
            database = root / "history.sqlite"
            before = database.read_bytes()
            argv = ["eval", "--level", "light", "--history", str(database),
                    "--dictionary", str(root / "dictionary.yaml"), "--json", str(database)]
            with patch.object(sys, "argv", argv), self.assertRaises(SystemExit) as stopped:
                eval_word_fixes.main()
            self.assertIn("already exists", str(stopped.exception))
            self.assertEqual(database.read_bytes(), before)

            broken = root / "broken.yaml"
            broken.write_text("terms: [PrivateMarker\n  replacements: {")
            with self.assertRaises(SystemExit) as stopped:
                eval_word_fixes.read_dictionary(broken)
            self.assertNotIn("PrivateMarker", str(stopped.exception))

            report = root / "report.json"
            argv = ["eval", "--level", "light", "--history", str(database),
                    "--dictionary", str(root / "dictionary.yaml"), "--json", str(report)]
            with patch.object(cleanup, "_call_ollama", cleanup._call_ollama), patch.object(sys, "argv", argv):
                with redirect_stdout(io.StringIO()) as printed:
                    eval_word_fixes.main()
            self.assertNotIn("Prea", printed.getvalue() + report.read_text())


class ScorecardTests(unittest.TestCase):
    def test_only_a_line_a_model_scored_may_sit_one_case_lower(self):
        baseline = {"model a": [5, 10], "model b": [5, 10], "code": [5, 10], "up": [5, 10]}
        now = {"model a": [3, 10], "model b": [4, 10], "code": [4, 10], "up": [6, 10], "new": [0, 4]}
        self.assertEqual(scorecard.drops(now, baseline, {"model a", "model b"}), ["model a", "code"])

    def test_the_lines_a_model_scored_come_from_the_eval(self):
        # Short dictations skip the model today, so their lines get no allowance.
        word_fixes = {"model_checks": ["no_harm", "sticks_long", "whole_loop_long"]}
        self.assertEqual(
            scorecard.model_lines(word_fixes),
            {"Fix sticks, long dictation", "Whole loop, long dictation", "Unrelated text left alone",
             "Brain-dump tidy cases"},
        )

    def test_a_line_whose_cases_changed_or_vanished_cannot_be_compared(self):
        baseline = {"same": [7, 7], "fewer": [7, 7], "gone": [3, 4]}
        now = {"same": [7, 7], "fewer": [1, 6], "new": [1, 1]}
        self.assertEqual(scorecard.changed_cases(now, baseline), ["fewer", "gone"])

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
