import sqlite3
import unittest

from undertone import cleanup, removed
from undertone.config import DEFAULTS


def kinds(raw, clean):
    return {segment["text"].strip(): segment["kind"] for segment in removed.segments(raw, clean) if segment["kind"]}


class RemovedTests(unittest.TestCase):
    CASES = (
        ("um so the the plan is uh ready", "The plan is ready.", {"um_uh": 2, "opening_so": 1, "repeats": 1}),
        ("Send it Tuesday, no wait, Wednesday", "Send it Wednesday.", {"changed_mind": 1}),
        ("Call John, I mean Jim, today", "Call Jim today.", {"changed_mind": 1}),
        ("It is, I mean, done", "It is done.", {"you_know": 1}),
        ("You know, it's like, done", "It's done.", {"you_know": 1, "like": 1}),
        ("Make it smaller or something so it fits", "Make it smaller so it fits.", {"trailing": 1}),
        ("We need to we need to ship", "We need to ship.", {"repeats": 1}),
        ("I was going to, can you resend it", "Can you resend it?", {"changed_mind": 1}),
        ("The draft is ready. So can you read it", "The draft is ready. Can you read it?", {"opening_so": 1}),
        ("Open um tail scale", "Open Tailscale.", {"um_uh": 1}),
        ("Nothing to remove here", "Nothing to remove here.", {}),
        ("", "", {}),
    )

    def test_counts_by_kind(self):
        for raw, clean, expected in self.CASES:
            with self.subTest(raw=raw):
                self.assertEqual(dict(removed.counts(raw, clean)), expected)

    def test_segments_join_to_the_raw_text(self):
        for raw, clean, _ in (*self.CASES, ("  um  hello\n\n world  ", "Hello world.", {})):
            with self.subTest(raw=raw):
                self.assertEqual("".join(s["text"] for s in removed.segments(raw, clean)), raw)
        self.assertEqual(kinds("Send it Tuesday, no wait, Wednesday", "Send it Wednesday."),
                         {"Tuesday, no wait,": "changed_mind"})

    def test_summary_skips_old_guarded_and_command_rows(self):
        db = sqlite3.connect(":memory:")
        db.execute("CREATE TABLE dictations (ts REAL, kind TEXT, guard_fired INTEGER, raw_text TEXT, clean_text TEXT)")
        row = ("um hello there", "Hello there.")
        db.executemany("INSERT INTO dictations VALUES (?, ?, ?, ?, ?)", [
            (1000.0, "dictation", 0, *row), (1000.0, "dictation", 1, *row),
            (1000.0, "command", 0, *row), (1000.0 - 8 * 86400, "dictation", 0, *row),
        ])
        result = removed.summary(db, 7, ["like"], now=1001.0)
        self.assertEqual(result["dictations"], 1)
        self.assertEqual([item["kind"] for item in result["kinds"]], list(cleanup.SPOKEN_KINDS))
        self.assertEqual(result["kinds"][0], {"kind": "um_uh", "count": 1, "kept": False})
        self.assertTrue(result["kinds"][1]["kept"])
        for days in (0, 367, True, "7"):
            with self.assertRaises(ValueError):
                removed.summary(db, days, [])


class KeepSpokenTests(unittest.TestCase):
    def test_a_kept_kind_takes_its_rules_and_examples_out_of_the_prompt(self):
        self.assertIn("or something", cleanup.TIDY_SYSTEM_PROMPT)
        prompt = cleanup.tidy_prompt(frozenset({"changed_mind"}))
        self.assertNotIn("Apply self-corrections", prompt)
        self.assertNotIn("no wait", prompt)
        self.assertIn("Leave these exactly as spoken: false starts and self-corrections.", prompt)
        for kind in cleanup.SPOKEN_KINDS:
            self.assertIn("{vocab}", cleanup.tidy_prompt(frozenset({kind})))
            cleanup.tidy_prompt(frozenset({kind})).format(vocab="Qwen")

    def test_kept_kinds_reach_the_fixed_rules(self):
        config = {**DEFAULTS, "keep_spoken": ["um_uh", "repeats", "changed_mind"]}
        self.assertFalse(cleanup.applies_self_corrections("medium", config))
        light = cleanup.clean_result("um no no wait", "light", {}, config)
        self.assertEqual(light["clean_text"], "Um no no wait.")
        self.assertEqual(cleanup.kept_kinds({"keep_spoken": ["bogus", "like"]}), {"like"})
        self.assertEqual(cleanup.kept_kinds({"keep_spoken": "like"}), frozenset())


if __name__ == "__main__":
    unittest.main()
