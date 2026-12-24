import json
import tempfile
import time
import unittest
from pathlib import Path
from unittest.mock import patch

from undertone import cleanup, config, dictionary, history, learning, review


class ReviewTests(unittest.TestCase):
    """The model is faked: it reports ``self.says`` for every text that holds the heard words."""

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
        self.says = {"Valora": "Velora"}
        self.agrees = True
        self.calls = []

    def add(self, raw, app="test.app"):
        return history.record(raw, raw, 0, 0, 0, 0, "type", 1.0, app_bundle_id=app)

    def fake_model(self, system, raw, model, url, keep_alive, context=None, num_ctx=None, num_predict=None):
        self.calls.append((system, raw, model, keep_alive))
        if system == review.CONFIRM_PROMPT:
            yield json.dumps({"misheard": self.agrees})
            return
        found = [{"heard": heard, "meant": meant} for heard, meant in self.says.items() if heard in raw]
        yield "Here it is: "
        yield json.dumps({"misheard": found})

    def run_review(self):
        with patch.object(cleanup, "_stream_ollama", side_effect=self.fake_model):
            return review.run()

    def suggested(self):
        return [(item["produced"], item["replacement"], item["reason"]) for item in learning.list_suggestions()]

    def fill(self, start=0):
        for number in range(start, start + 30):
            self.add(f"Please send report number {number} to the Valora team")

    def test_a_repeated_mishearing_waits_for_the_user(self):
        self.add("Please call the Valora team about the renewal")
        self.add("The Valora contract is ready to sign")
        result = self.run_review()
        self.assertEqual((result["outcome"], result["studied"], result["found"]), ("found", 2, 1))
        self.assertEqual(self.suggested(), [("Valora", "Velora", "review")])
        self.assertEqual(dictionary.load_dictionary()["corrections"], {})

        learning.act(learning.list_suggestions()[0]["id"], "add")
        [item] = review.learned()["items"]
        self.assertEqual((item["heard"], item["term"], item["reason"]), ("Valora", "Velora", "review"))
        self.assertGreater(item["learned_at"], time.time() - 60)

    def test_once_is_chance_unless_the_name_is_known(self):
        self.add("Please call the Valora team about the renewal")
        self.assertEqual(self.run_review()["found"], 0)
        dictionary.add_term("Velora")
        self.assertEqual(self.run_review()["found"], 1)

    def test_a_finding_the_second_question_rejects_is_dropped(self):
        self.fill()
        self.agrees = False
        self.assertEqual(self.run_review()["outcome"], "nothing_new")
        self.assertEqual(self.suggested(), [])

    def test_an_ignored_or_known_fix_is_not_suggested_again(self):
        self.fill()
        self.run_review()
        learning.act(learning.list_suggestions()[0]["id"], "ignore")
        self.assertEqual(self.run_review()["found"], 0)
        self.assertEqual(self.suggested(), [])

    def test_only_sound_alike_names_in_the_text_are_plausible(self):
        text = "Ask Valora if their cash report is ready"
        for heard, meant, expected in (
            ("Valora", "Velora", True), ("cash", "Kash", True),
            ("their", "there", False),  # an ordinary word: grammar, not a name
            ("Valora", "Zzyzx", False),  # sounds like something else
            ("Velona", "Velora", False),  # not in the text
            ("Valora", "valora", False), ("", "Velora", False), ("Valora", 'Vel"ora', False),
        ):
            with self.subTest(heard=heard, meant=meant):
                common = lambda word, **_: word.casefold() in {"their", "there", "cash", "ask", "report"} and word != "Kash"
                with patch.object(dictionary, "is_common_word", side_effect=common):
                    self.assertEqual(review.plausible(heard, meant, text), expected)

    def test_the_model_hears_the_names_this_speaker_uses(self):
        dictionary.add_term("Undertone")
        for number in range(3):
            self.add(f"Today I asked Zentrixo about item {number}")
        self.says = {}
        self.run_review()
        names = self.calls[0][0].split("this speaker uses: ")[1].split("\n")[0].split(", ")
        self.assertIn("Undertone", names)
        self.assertEqual(names[-1], "Zentrixo")

    def test_an_unreadable_answer_is_not_a_finding(self):
        for answer in ("no idea", "{broken}", "[1]", '{"misheard": "Valora"}', '{"misheard": [1, {"heard": 2}]}'):
            with self.subTest(answer=answer), patch.object(cleanup, "_stream_ollama", side_effect=lambda *a, **k: (piece for piece in answer)):
                self.assertEqual(review.find_misheard("Ask Valora", [], config.load_config()), [])

    def test_a_model_the_app_uses_stays_loaded_as_configured(self):
        self.fill()
        config.CONFIG_PATH.write_text("ollama_keep_alive: -1\n")
        self.run_review()
        self.assertEqual({(model, keep) for _, _, model, keep in self.calls}, {("gemma4:31b", -1)})

    def test_only_a_local_model_reads_the_history(self):
        self.fill()
        config.CONFIG_PATH.write_text("ollama_url: http://example.com:11434\n")
        with self.assertRaises(ValueError):
            self.run_review()
        self.assertEqual(self.calls, [])

    def test_the_next_review_reads_only_new_dictations(self):
        self.fill()
        reviewer = review.Reviewer(lambda: False)
        with patch.object(cleanup, "_stream_ollama", side_effect=self.fake_model):
            reviewer.run_once(asked=True)
            self.add("One more note for the Valora team")
            reviewer.run_once(asked=True)
        self.assertEqual(review.learned()["last_review"]["studied"], 1)

    def test_a_long_gap_is_read_without_skipping_any(self):
        self.fill()
        reviewer = review.Reviewer(lambda: False)
        with patch.object(cleanup, "_stream_ollama", side_effect=self.fake_model), patch.object(review, "STUDY_ROWS", 10):
            reviewer.run_once(asked=True)
            self.fill(30)
            for _ in range(5):
                reviewer.run_once(asked=True)
        read = {raw for system, raw, _, _ in self.calls if system != review.CONFIRM_PROMPT}
        self.assertEqual(len(read), 60)

    def test_one_dictation_the_model_cannot_finish_does_not_end_the_review(self):
        self.fill()

        def stuck_on_one(system, raw, *args, **kwargs):
            if system != review.CONFIRM_PROMPT and "number 7 " in raw:
                yield "{"
                raise TimeoutError("Ollama stream exceeded 60 seconds")
            yield from self.fake_model(system, raw, *args, **kwargs)

        reviewer = review.Reviewer(lambda: False)
        with patch.object(cleanup, "_stream_ollama", side_effect=stuck_on_one):
            self.assertEqual(reviewer.run_once(asked=True), "found")
            self.assertEqual(review.learned()["last_review"]["studied"], 29)
            reviewer.run_once(asked=True)
        self.assertEqual(review.learned()["last_review"]["studied"], 0)  # not tried again every night

    def test_a_stuck_model_ends_the_review(self):
        self.fill()
        with patch.object(cleanup, "_stream_ollama", side_effect=TimeoutError) as asked:
            self.assertEqual(review.Reviewer(lambda: False).run_once(asked=True), "error")
        self.assertEqual(asked.call_count, review.MAX_TIMEOUTS_IN_A_ROW)
        self.assertTrue(review.due(time.time() + 7200))

    def test_a_second_question_that_times_out_is_not_a_yes(self):
        self.fill()

        def stuck(system, *args, **kwargs):
            if system == review.CONFIRM_PROMPT:
                raise TimeoutError
            yield from self.fake_model(system, *args, **kwargs)

        with patch.object(cleanup, "_stream_ollama", side_effect=stuck):
            self.assertEqual(review.run()["outcome"], "nothing_new")

    def test_the_answer_length_is_capped(self):
        with patch.object(cleanup, "_ollama_opener", side_effect=ConnectionError), \
                patch.object(cleanup, "_ollama_request", wraps=cleanup._ollama_request) as request:
            with self.assertRaises(ConnectionError):
                review.find_misheard("Ask Valora", [], config.load_config())
            with self.assertRaises(ConnectionError):
                list(cleanup._stream_ollama("system", "raw", "m", "http://localhost:11434"))
        self.assertEqual([call.args[8] for call in request.call_args_list], [review.MAX_ANSWER_TOKENS, None])
        body = json.loads(cleanup._ollama_request("s", "r", "m", "http://localhost:11434", -1, None, 4096, True, 512).data)
        self.assertEqual(body["options"]["num_predict"], 512)
        body = json.loads(cleanup._ollama_request("s", "r", "m", "http://localhost:11434", -1, None, 4096, True).data)
        self.assertNotIn("num_predict", body["options"])

    def test_a_small_backlog_is_still_due(self):
        self.fill()
        with patch.object(cleanup, "_stream_ollama", side_effect=self.fake_model), patch.object(review, "STUDY_ROWS", 25):
            review.Reviewer(lambda: False).run_once(asked=True)
        self.assertTrue(review.due(time.time() + 86400 * 2))

    def test_an_answer_in_progress_stops_when_the_user_is_back(self):
        self.fill()
        reviewer = review.Reviewer(lambda: False)
        closed = []

        def slow_answer(*_args, **_kwargs):
            try:
                yield "{"
                reviewer.step_aside()
                yield "never read"
                self.fail("the answer went on")
            finally:
                closed.append(True)

        with patch.object(cleanup, "_stream_ollama", side_effect=slow_answer):
            self.assertEqual(reviewer.run_once(asked=True), "interrupted")
        self.assertEqual(closed, [True])

    def test_older_dictations_are_read_on_later_nights(self):
        self.fill()
        reviewer = review.Reviewer(lambda: False)
        studied = []
        with patch.object(cleanup, "_stream_ollama", side_effect=self.fake_model), patch.object(review, "STUDY_ROWS", 20):
            for number in range(4):
                reviewer.run_once(asked=True)
                studied.append(review.learned()["last_review"]["studied"])
                if number == 0:
                    self.add("One more note for the Valora team")
        self.assertEqual(studied, [20, 11, 0, 0])
        read = [raw for system, raw, _, _ in self.calls if system != review.CONFIRM_PROMPT]
        self.assertEqual(len(read), len(set(read)))

    def test_due_needs_new_dictations_and_a_day(self):
        self.assertFalse(review.due())
        self.fill()
        self.assertTrue(review.due())
        reviewer = review.Reviewer(lambda: False, power=lambda: True, idle=lambda: 9999)
        with patch.object(review, "run", return_value={"outcome": "found", "first_row_id": 1, "last_row_id": 30}):
            self.assertEqual(reviewer.run_once(), "found")
        self.assertFalse(review.due(time.time() + 86400 * 2))  # nothing new since
        self.fill(30)
        self.assertFalse(review.due())
        self.assertTrue(review.due(time.time() + 86400 * 2))

    def test_the_review_steps_aside(self):
        self.fill()
        for busy, power, idle, asked, expected in (
            (True, True, 9999, True, "interrupted"), (False, False, 9999, False, "interrupted"),
            (False, True, 5, False, "interrupted"), (False, False, 0, True, "found"),
        ):
            reviewer = review.Reviewer(lambda: busy, power=lambda: power, idle=lambda: idle)
            with self.subTest(busy=busy, power=power, idle=idle), \
                    patch.object(cleanup, "_stream_ollama", side_effect=self.fake_model):
                self.assertEqual(reviewer.run_once(asked=asked), expected)
        self.assertFalse(reviewer.running)


if __name__ == "__main__":
    unittest.main()
