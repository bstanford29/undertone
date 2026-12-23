import tempfile
import time
import unittest
from pathlib import Path
from unittest.mock import patch

from undertone import cleanup, config, dictionary, history, learning, review
from undertone.judge import Verdict


class ReviewTests(unittest.TestCase):
    """The models are faked: "BIG" drops "to be honest", the everyday model
    only does so once its prompt names the phrase."""

    def setUp(self):
        folder = tempfile.TemporaryDirectory()
        self.addCleanup(folder.cleanup)
        root = Path(folder.name)
        for target, name, value in (
            (history, "HISTORY_DIR", root), (history, "HISTORY_PATH", root / "history.sqlite"),
            (dictionary, "DICTIONARY_DIR", root), (dictionary, "DICTIONARY_PATH", root / "dictionary.yaml"),
            (config, "CONFIG_DIR", root), (config, "CONFIG_PATH", root / "config.yaml"),
        ):
            patcher = patch.object(target, name, value)
            patcher.start()
            self.addCleanup(patcher.stop)
        self.breaks = ""
        self.keep_alives = set()

    def add(self, raw, clean="", app="test.app"):
        return history.record(raw, clean or raw, 0, 0, 0, 0, "type", 1.0, app_bundle_id=app)

    def fake_model(self, system, raw, model, url, keep_alive, context=None, num_ctx=None):
        self.keep_alives.add((model, keep_alive))
        knows = '"to be honest"' in system
        if knows and self.breaks and self.breaks in raw:
            return raw.replace(self.breaks, "")
        if model == "gemma4:31b" or knows:
            return raw.replace(" to be honest", "")
        return raw

    def fake_judge(self, raw, clean, model, settings):
        lost = "invoice" in raw and "invoice" not in clean
        return Verdict(lost, "to be honest" in clean)

    def run_review(self):
        with patch.object(cleanup, "_call_ollama", side_effect=self.fake_model), \
                patch.object(review, "judge", side_effect=self.fake_judge):
            return review.run()

    def fill(self):
        for number in range(30):
            self.add(f"We need the invoice report number {number} to be honest for the team")

    def test_learns_a_filler_uses_it_and_undo_is_final(self):
        self.fill()
        result = self.run_review()
        self.assertEqual((result["outcome"], result["learned"]), ("learned", 1))
        [item] = review.active_profile()
        self.assertEqual((item.type, item.before), ("filler", "to be honest"))
        prompt = cleanup._prompt_for({}, review.with_profile(dict(config.DEFAULTS)), None)
        self.assertIn('"to be honest"', prompt)
        shown = review.list_items()["items"]
        self.assertEqual((shown[0]["type"], shown[0]["reason"]), ("filler", "review"))
        self.assertGreater(shown[0]["learned_at"], time.time() - 60)

        review.undo(shown[0]["id"])
        self.assertEqual(review.active_profile(), [])
        self.assertEqual(self.run_review()["learned"], 0)
        self.assertEqual(review.active_profile(), [])

    def test_a_model_the_app_uses_stays_loaded_as_configured(self):
        self.fill()
        config.CONFIG_PATH.write_text("ollama_keep_alive: -1\n")
        self.run_review()
        self.assertEqual(self.keep_alives, {("qwen3.5:latest", -1), ("gemma4:31b", -1)})

    def test_a_profile_that_loses_content_is_not_kept(self):
        self.fill()
        self.breaks = "invoice"
        self.assertEqual(self.run_review()["outcome"], "failed_test")
        self.assertEqual(review.active_profile(), [])

    def test_a_profile_that_breaks_an_ordinary_sentence_is_not_kept(self):
        self.fill()
        self.breaks = "so I ran it"
        self.assertEqual(self.run_review()["outcome"], "failed_test")

    def test_negations_numbers_and_names_are_never_fillers(self):
        for phrase in ("do not", "never", "at 9", "zzyzx", "one two three four five"):
            with self.subTest(phrase=phrase):
                self.assertFalse(review._is_filler_shape(phrase))
        self.assertTrue(review._is_filler_shape("basically"))

    def test_an_everyday_filler_needs_more_rows_and_a_smaller_share(self):
        pair = ("it was like really slow today", "It was like really slow today.", "It was really slow today.")
        keeps = ["I like the old layout better."] * 9
        [item] = review.find_fillers([pair] * 5, [pair[1]] * 5 + keeps)
        self.assertEqual((item.before, item.kind, item.seen), ("like", "like", 5))
        self.assertEqual(review.find_fillers([pair] * 4, [pair[1]] * 4), [])
        self.assertEqual(review.find_fillers([pair] * 5, [pair[1]] * 5 + keeps * 2), [])

    def test_an_opening_so_is_counted_only_where_it_opens(self):
        pair = ("so the report is late", "So the report is late.", "The report is late.")
        inside = ["It failed, so I ran it again."] * 40
        [item] = review.find_fillers([pair] * 5, [pair[1]] * 5 + inside)
        self.assertEqual((item.before, item.kind), ("so", "opening_so"))
        prompt = cleanup._prompt_for({}, review.with_profile(dict(config.DEFAULTS), [item]), None)
        self.assertIn('"so" at the start of a sentence', prompt)

    def test_examples_come_from_changes_of_mind_the_everyday_model_missed(self):
        raw = "Put it in the sidebar. No wait, let's put it in the top bar"
        better = "Let's put it in the top bar."
        self.assertEqual([item.type for item in review.find_examples([(raw, raw, better)])], ["example"])
        self.assertEqual(review.find_examples([(raw, better, better)]), [])
        trimmed = "We can put it in the sidebar over there if the team likes that"
        self.assertEqual(review.find_examples([(trimmed, trimmed, "We can put it in the sidebar if the team likes that.")]), [])

    def test_a_near_miss_of_a_known_name_is_suggested_once(self):
        dictionary.add_term("Velora")
        self.add("Please call the Valora team about the renewal today")
        self.run_review()
        [suggestion] = learning.list_suggestions()
        self.assertEqual((suggestion["produced"], suggestion["replacement"], suggestion["reason"]),
                         ("Valora", "Velora", "review"))
        self.assertEqual(dictionary.load_dictionary()["corrections"], {})
        learning.act(suggestion["id"], "ignore")
        self.run_review()
        self.assertEqual(learning.list_suggestions(), [])

    def test_a_learned_word_shows_its_date(self):
        row = self.add("Prea called")
        learning.act(learning.propose("Prea", "Priya", row, "test.app")["id"], "add")
        [item] = [item for item in review.list_items()["items"] if item["type"] == "word"]
        self.assertEqual((item["before"], item["after"], item["reason"]), ("Prea", "Priya", "edit"))
        self.assertIsNotNone(item["learned_at"])

    def test_due_needs_new_dictations_and_a_day(self):
        self.assertFalse(review.due())
        self.fill()
        self.assertTrue(review.due())
        reviewer = review.Reviewer(lambda: False, power=lambda: True, idle=lambda: 9999)
        with patch.object(review, "run", return_value={"outcome": "learned", "last_row_id": 30}):
            self.assertEqual(reviewer.run_once(), "learned")
        self.assertFalse(review.due(time.time() + 86400 * 2))  # nothing new since
        self.fill_more()
        self.assertFalse(review.due())
        self.assertTrue(review.due(time.time() + 86400 * 2))

    def fill_more(self):
        for number in range(30, 60):
            self.add(f"We need the invoice report number {number} to be honest for the team")

    def test_the_review_steps_aside(self):
        self.fill()
        for busy, power, idle, asked, expected in (
            (True, True, 9999, True, "interrupted"), (False, False, 9999, False, "interrupted"),
            (False, True, 5, False, "interrupted"), (False, False, 0, True, "learned"),
        ):
            reviewer = review.Reviewer(lambda: busy, power=lambda: power, idle=lambda: idle)
            with self.subTest(busy=busy, power=power, idle=idle), \
                    patch.object(cleanup, "_call_ollama", side_effect=self.fake_model), \
                    patch.object(review, "judge", side_effect=self.fake_judge):
                self.assertEqual(reviewer.run_once(asked=asked), expected)
        self.assertFalse(reviewer.running)

    def test_an_unreadable_profile_never_stops_dictation(self):
        with patch.object(review, "_connect", side_effect=OSError):
            self.assertEqual(review.with_profile({})["speech_profile"], [])


if __name__ == "__main__":
    unittest.main()
