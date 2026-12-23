import unittest
from unittest.mock import patch

from undertone import cleanup, judge


class JudgeTests(unittest.TestCase):
    def ask(self, answer):
        with patch.object(cleanup, "_call_ollama", side_effect=answer if isinstance(answer, Exception) else [answer]):
            return judge.judge("um send it", "Send it.", "fixture", {})

    def test_reads_json_inside_other_text(self):
        self.assertEqual(self.ask('```json\n{"lost": false, "leftover": true}\n```'), judge.Verdict(False, True))

    def test_an_unreadable_answer_is_no_verdict(self):
        for answer in ("", "no", '{"lost": "no", "leftover": false}', '{"lost": false', TimeoutError()):
            with self.subTest(answer=answer):
                self.assertIsNone(self.ask(answer))


if __name__ == "__main__":
    unittest.main()
