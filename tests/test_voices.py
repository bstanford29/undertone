from __future__ import annotations

import hashlib
import json
import tempfile
import unittest
from pathlib import Path
from types import SimpleNamespace
from unittest import mock

from test_meeting import MeetingFixture
from undertone import meeting_ask, meeting_notes, voices
from undertone.meeting import MeetingService


def words(*items):
    return [SimpleNamespace(text=text, start=start, end=end) for text, start, end in items]


class PlaceTests(unittest.TestCase):
    def test_voices_are_numbered_as_heard_and_cut_at_pieces(self):
        found = voices.place([(0.0, 5.0, 7), (5.0, 14.0, 2)], [(0.0, 10.0), (10.0, 20.0)])
        self.assertEqual(found, [[(0.0, 5.0, 1), (5.0, 10.0, 2)], [(0.0, 4.0, 2)]])

    def test_a_cough_is_not_a_person(self):
        self.assertEqual(voices.place([(0.0, 0.6, 1), (1.0, 9.0, 2)], [(0.0, 10.0)]), [[(1.0, 9.0, 1)]])


class SplitTests(unittest.TestCase):
    def test_words_go_to_the_voice_speaking_then(self):
        heard = words(("can", 0, 1), ("you", 1, 2), ("send", 2, 3), ("it", 3, 4), ("yes", 5, 6), ("today", 6, 7))
        parts = voices.split_text("Can you send it? Yes, today.", [(0, 4.5, 1), (4.5, 8, 2)], heard, 8.0)
        self.assertEqual([(p["voice"], p["text"]) for p in parts], [(1, "Can you send it?"), (2, "Yes, today.")])
        self.assertEqual((parts[0]["start"], parts[-1]["end"]), (0.0, 8.0))
        self.assertEqual(parts[0]["end"], parts[1]["start"])

    def test_no_word_is_ever_lost_or_changed(self):
        text = "Well the Northwind renewal, uh, is 40% done. Okay? Great  thanks"
        for heard in ([], words(("something", 0, 1), ("else", 1, 2)),
                      words(("the", 1, 2), ("renewal", 2, 3), ("okay", 6, 7), ("thanks", 8, 9))):
            parts = voices.split_text(text, [(0, 5, 1), (5, 10, 2)], heard, 10.0)
            self.assertEqual(" ".join(p["text"] for p in parts).split(), text.split())

    def test_one_stray_word_does_not_change_the_voice(self):
        heard = words(("a1", 0, 1), ("b2", 1, 2), ("c3", 2, 3), ("d4", 3, 4))
        parts = voices.split_text("a1 b2 c3 d4", [(0, 1, 1), (1, 2, 2), (2, 4, 1)], heard, 4.0)
        self.assertEqual([p["voice"] for p in parts], [1])

    def test_a_last_word_timed_through_the_pause_stays_with_its_speaker(self):
        heard = words(("learned", 0, 1), ("from", 1, 5), ("okay", 5, 5.4), ("and", 5.4, 5.8))
        parts = voices.split_text("learned from. Okay. And", [(0, 1.5, 1), (2.5, 6, 2)], heard, 6.0)
        self.assertEqual([p["text"] for p in parts], ["learned from.", "Okay. And"])

    def test_unclear_audio_gives_no_parts(self):
        self.assertEqual(voices.split_text("hello", [], [], 3.0), [])


class InstallTests(unittest.TestCase):
    def test_only_the_expected_file_is_kept(self):
        with tempfile.TemporaryDirectory() as folder:
            folder = Path(folder) / "voices"
            good = (("m.onnx", "https://example.invalid/m", None, 100, hashlib.sha256(b"model").hexdigest()),)
            with mock.patch.object(voices, "MODELS", good):
                with self.assertRaises(RuntimeError):
                    voices.install(folder, fetch=lambda address, limit: b"other")
                self.assertFalse(voices.installed(folder))
                self.assertEqual(list(folder.iterdir()), [])
                voices.install(folder, fetch=lambda address, limit: b"model")
                self.assertTrue(voices.installed(folder))
                voices.install(folder, fetch=lambda address, limit: self.fail("downloaded twice"))


class MeetingVoiceTests(MeetingFixture):
    def meeting(self, **options):
        said = iter(["Can you send it? Yes, today.", "I will.", "Thanks both."])
        service = MeetingService(self.database, self.audio_root, transcribe=lambda path: next(said),
                                 summarize=lambda text: "- Done", **options)
        session_id = service.start("Review", started_at=1_800_000_000.0)["session_id"]
        for seq, (speaker, offset) in enumerate((("others", 0.0), ("me", 8.0), ("others", 9.0))):
            service.chunk(session_id, seq, str(self.source), speaker, offset, 8.0)
        return service, session_id

    def voiced(self):
        heard = words(("can", 0, 1), ("you", 1, 2), ("send", 2, 3), ("it", 3, 4), ("yes", 5, 6), ("today", 6, 7))
        service, session_id = self.meeting(
            separate=lambda pieces: [[(0, 4.5, 1), (4.5, 8, 2)], [(0, 8, 1)]], timed_words=lambda path: heard)
        service.end(session_id)
        return service, session_id

    def test_voices_wait_for_the_end_and_keep_the_text(self):
        service, session_id = self.meeting(separate=lambda pieces: [])
        with self.assertRaises(ValueError):
            service.find_voices(session_id)
        service, session_id = self.voiced()
        before = [chunk["text"] for chunk in service.get(session_id)["session"]["chunks"]]
        session = service.find_voices(session_id)
        self.assertEqual([chunk["text"] for chunk in session["chunks"]], before)
        self.assertEqual([[p["voice"] for p in c["voices"]] for c in session["chunks"]], [[1, 2], [], [1]])
        self.assertEqual(session["voice_names"], {})

    def test_names_reach_the_transcript_and_can_be_taken_away(self):
        service, session_id = self.voiced()
        service.find_voices(session_id)
        with self.assertRaises(ValueError):
            service.name_voice(session_id, 3, "Sam")
        session = service.name_voice(session_id, 1, "  Priya  ")
        self.assertEqual(session["voice_names"], {"1": "Priya"})
        content = service.export(session_id)["content"]
        self.assertIn("Priya: Can you send it?", content)
        self.assertIn("Voice 2: Yes, today.", content)
        self.assertIn("Me: I will.", content)
        self.assertEqual(service.name_voice(session_id, 1, "")["voice_names"], {})
        service.name_voice(session_id, 1, "Priya")
        self.assertEqual(service.find_voices(session_id)["voice_names"], {})

    def test_new_notes_and_answers_read_the_names(self):
        service, session_id = self.voiced()
        service.find_voices(session_id)
        service.name_voice(session_id, 1, "Priya")
        seen = []
        service.summarize = lambda text: seen.append(text) or "- Done"
        service.summarize_again(session_id)
        self.assertIn("[00:00] Priya: Can you send it? others: Yes, today.", seen[0])
        self.assertIn("me: I will.", seen[0])
        units = meeting_ask.select_evidence("What did Priya say?", service._meeting_text(session_id), 1_800_000_100.0)
        prompt = meeting_ask.question_input("What did Priya say?", units, 1_800_000_100.0)
        self.assertIn("Priya: Can you send it? Others: Yes,", prompt)
        self.assertEqual(next(u for u in units if u["seq"] == 0)["quote"], "Can you send it? Yes, today.")

    def test_a_first_export_after_naming_has_the_names(self):
        service, session_id = self.voiced()
        service.find_voices(session_id)
        service.name_voice(session_id, 1, "Priya")
        vault = Path(self.temporary.name) / "vault"
        vault.mkdir()
        note = Path(service.end(session_id, vault_path=vault)["note_path"])
        for _ in range(2):
            text = note.read_text(encoding="utf-8")
            self.assertEqual(text.count("**Priya**: Can you send it?"), 1)
            self.assertEqual(text.count("**Voice 2**: Yes, today."), 1)
            service.update(session_id, title="Renamed")

    def test_nothing_changes_without_voices(self):
        chunk = {"seq": 0, "offset_s": 0.0, "duration_s": 5.0, "speaker": "others", "text": "Hi."}
        self.assertEqual(meeting_notes.by_voice([chunk], {}), [chunk])
        self.assertEqual(meeting_notes.model_line(chunk, {"1": "Priya"}), "others: Hi.")


if __name__ == "__main__":
    unittest.main()
