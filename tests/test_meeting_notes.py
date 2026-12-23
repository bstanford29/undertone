from __future__ import annotations

import json
import re
import unittest

from test_meeting import MeetingFixture
from undertone import meeting_notes as notes
from undertone.meeting import MeetingService


def chunk(seq, offset, speaker, text, duration=10.0):
    return {"seq": seq, "offset_s": offset, "duration_s": duration, "speaker": speaker, "text": text}


CHUNKS = [
    chunk(0, 0.0, "others", "The launch moves to the second week of March."),
    chunk(1, 0.4, "me", "Um, okay."),
    chunk(2, 10.0, "others", "Pricing stays flat until the renewal report is finished."),
    chunk(3, 20.0, "me", "I will send the renewal report on Friday."),
    chunk(4, 30.0, "me", ""),
]


class LinkTests(unittest.TestCase):
    def test_tags_leave_the_text_and_become_links(self):
        raw = (
            "## Key points\n- Launch moves to March [00:00] [n1]\n"
            "## Decisions\n- Pricing stays flat [00:10].\n"
            "## Action items\n- You send the renewal report [n2] [00:20, 00:10]"
        )
        summary, links = notes.link_summary(raw, "- launch date?\n\nrenewals", CHUNKS)
        self.assertEqual(
            summary,
            "## Key points\n- Launch moves to March\n"
            "## Decisions\n- Pricing stays flat.\n"
            "## Action items\n- You send the renewal report",
        )
        self.assertEqual([link["section"] for link in links], ["Key points", "Decisions", "Action items"])
        self.assertEqual([link["note"] for link in links], ["- launch date?", None, "renewals"])
        self.assertEqual([link["sources"] for link in links], [[0], [2], [3, 2]])

    def test_overlapping_speech_goes_to_the_closer_wording(self):
        chunks = [chunk(0, 5.0, "me", "Sounds good."), chunk(1, 5.2, "others", "Budget review is Tuesday.")]
        _, links = notes.link_summary("- Budget review on Tuesday [00:05]", "", chunks)
        self.assertEqual(links[0]["sources"], [1])

    def test_a_time_inside_a_chunk_finds_that_chunk(self):
        _, links = notes.link_summary("- Something vague [00:14]", "", CHUNKS)
        self.assertEqual(links[0]["sources"], [2])

    def test_invented_time_falls_back_to_wording_or_to_no_source(self):
        _, links = notes.link_summary(
            "- Pricing stays flat until renewal report [59:59]\n- Unrelated claim entirely [59:59]", "", CHUNKS
        )
        self.assertEqual([link["sources"] for link in links], [[2], []])

    def test_silent_chunks_are_never_a_source(self):
        _, links = notes.link_summary("- Quiet part [00:30]", "", CHUNKS)
        self.assertEqual(links[0]["sources"], [])

    def test_unknown_note_number_and_empty_sections_are_ignored(self):
        summary, links = notes.link_summary(
            "## Decisions\n- None noted.\n## Key points\n- Launch in March [00:00] [n9]", "one line", CHUNKS
        )
        self.assertIn("- None noted.", summary)
        self.assertEqual(len(links), 1)
        self.assertIsNone(links[0]["note"])

    def test_a_stray_none_noted_leaves_only_a_section_that_has_items(self):
        summary, links = notes.link_summary(
            "## Decisions\n- None noted.\n\n## Action items\n- You send v4 [00:20]\n- None noted [n1].", "parking", CHUNKS
        )
        self.assertEqual(summary, "## Decisions\n- None noted.\n\n## Action items\n- You send v4")
        self.assertEqual(len(links), 1)

    def test_ordinary_brackets_and_untagged_text_survive(self):
        raw = "Plain paragraph\n- Ship [draft] at 10:30 to the team"
        self.assertEqual(notes.link_summary(raw, "", CHUNKS)[0], raw)

    def test_typed_notes_are_numbered_whole_and_bounded(self):
        self.assertEqual(notes.summary_input("T", " \n"), "T")
        self.assertEqual(notes.summary_input("T", "a\n\nb"), "Typed notes:\n[n1] a\n[n2] b\n\nMeeting:\nT")
        long = "\n".join(f"line {index} " + "x" * 90 for index in range(100))
        built = notes.summary_input("T", long)
        self.assertLess(len(built), notes.MAX_PROMPT_NOTES_CHARS + 50)
        self.assertTrue(all(line.endswith("x" * 90) for line in built.splitlines() if line.startswith("[n")))


class ExportTests(unittest.TestCase):
    session = {"title": "Roadmap review", "started_at": 0.0, "chunks": CHUNKS}

    def test_clean_text_drops_only_the_sounds(self):
        self.assertEqual(notes.clean_text("Um, we ship uh on Friday."), "We ship on Friday.")
        self.assertEqual(notes.clean_text("Um."), "")
        self.assertEqual(notes.clean_text("I like it, you know"), "I like it, you know")

    def test_text_joins_one_speaker_and_skips_silence(self):
        text = notes.export_transcript(self.session, fmt="txt", exact=False)
        self.assertTrue(text.startswith("Roadmap review\n"))
        self.assertIn("[00:20] Me: I will send the renewal report on Friday.", text)
        self.assertIn("Me: Okay.", text)
        self.assertNotIn("Um", text)
        self.assertNotIn("00:30", text)

    def test_exact_keeps_every_word_heard(self):
        for fmt in notes.EXPORT_FORMATS:
            text = notes.export_transcript(self.session, fmt=fmt, exact=True)
            self.assertIn("Um, okay.", text)
            for piece in CHUNKS:
                self.assertIn(" ".join(piece["text"].split()), " ".join(text.split()))

    def test_neighbouring_chunks_join_but_long_ones_still_break(self):
        chunks = [chunk(i, i * 10.0, "me", f"part{i}") for i in range(8)]
        joined = notes.turns(chunks)
        self.assertEqual([turn["start"] for turn in joined], [0.0, 60.0])
        self.assertEqual(joined[0]["text"], "part0 part1 part2 part3 part4 part5")

    def test_markdown_escapes_the_title(self):
        text = notes.export_transcript({**self.session, "title": "A *big* #1"}, fmt="md", exact=False)
        self.assertTrue(text.startswith("# A \\*big\\* \\#1\n"))
        self.assertIn("**Others** 00:10", text)

    def test_subtitles_are_numbered_ordered_and_cover_the_chunk(self):
        long = " ".join(f"word{index}" for index in range(60))
        text = notes.export_transcript(
            {**self.session, "chunks": [chunk(0, 3600.0, "others", long)]}, fmt="srt", exact=False
        )
        cues = re.findall(r"(\d+)\n(\S+) --> (\S+)\n(.+)\n", text)
        self.assertEqual([int(cue[0]) for cue in cues], list(range(1, len(cues) + 1)))
        self.assertGreater(len(cues), 1)
        self.assertEqual(cues[0][1], "01:00:00,000")
        self.assertEqual(cues[-1][2], "01:00:10,000")
        self.assertEqual(" ".join(cue[3].removeprefix("Others: ") for cue in cues), long)

    def test_filename_keeps_letters_and_drops_path_characters(self):
        self.assertEqual(notes.export_filename("Q1/Q2: café ☕", "txt"), "Q1 Q2 café ☕.txt")
        self.assertEqual(notes.export_filename("../..", "srt"), "Meeting.srt")
        self.assertEqual(notes.export_filename("...", "md"), "Meeting.md")


class ServiceLinkTests(MeetingFixture):
    def linked_service(self):
        self.seen = []

        def summarize(section, *, mode="final"):
            self.seen.append((mode, section))
            if mode == "title":
                return "Synthetic title"
            return "## Key points\n- Launch moves to March [00:00] [n1]"

        return MeetingService(
            self.database, self.audio_root,
            transcribe=lambda path: "Um, the launch moves to March", summarize=summarize,
        )

    def test_end_stores_links_and_the_model_sees_the_typed_notes(self):
        service = self.linked_service()
        session_id = service.start("Links")["session_id"]
        self.add_chunk(service, session_id)
        service.update(session_id, notes="launch date?")
        ended = service.end(session_id)
        self.assertEqual(ended["summary"], "## Key points\n- Launch moves to March")
        self.assertEqual(ended["links"], [{
            "section": "Key points", "text": "Launch moves to March", "note": "launch date?", "sources": [0],
        }])
        self.assertIn("[n1] launch date?", self.seen[0][1])
        self.assertEqual(ended["notes"], "launch date?")
        self.assertEqual(ended["chunks"][0]["text"], "Um, the launch moves to March")
        self.assertEqual(ended["chunks"][0]["clean_text"], "The launch moves to March")

    def test_todos_can_be_ticked_and_gathered(self):
        service = self.service()
        first = service.start("First")["session_id"]
        second = service.start("Second")["session_id"]
        service.update(first, summary="## Key points\n- You talk\n## Action items\n- You send v4.\n- Priya replies.")
        service.update(second, summary="## Action items\n- None noted.")
        self.assertEqual([item["text"] for item in service.open_todos()], ["You send v4."])
        ticked = service.set_todo(first, "You send v4.", True)
        self.assertEqual(ticked["todos"], [
            {"text": "You send v4.", "done": True, "mine": True},
            {"text": "Priya replies.", "done": False, "mine": False},
        ])
        self.assertIn("- You send v4.", ticked["summary"])
        self.assertEqual(service.open_todos(), [])
        service.set_todo(first, "You send v4.", False)
        self.assertEqual(service.open_todos()[0]["title"], "First")
        for bad in (("Not there", True), ("You send v4.", 1)):
            with self.assertRaises(ValueError):
                service.set_todo(first, *bad)

    def test_older_or_damaged_links_read_as_none(self):
        service = self.linked_service()
        session_id = service.start("Old")["session_id"]
        self.assertEqual(service.get(session_id)["session"]["links"], [])
        with service._connect() as db:
            db.execute("UPDATE meeting_sessions SET summary_links='{broken' WHERE id=?", (session_id,))
        self.assertEqual(service.get(session_id)["session"]["links"], [])

    def test_export_reads_the_transcript_and_rejects_bad_requests(self):
        service = self.linked_service()
        session_id = service.start("Export me")["session_id"]
        with self.assertRaises(ValueError):
            service.export(session_id)
        self.add_chunk(service, session_id)
        result = service.export(session_id, fmt="txt", exact=True)
        self.assertEqual(result["filename"], "Export me.txt")
        self.assertIn("Me: Um, the launch moves to March", result["content"])
        for bad in ({"fmt": "pdf"}, {"exact": 1}):
            with self.assertRaises(ValueError):
                service.export(session_id, **bad)
        with self.assertRaises(ValueError):
            service.export("missing-session")

    def test_export_dispatch(self):
        from undertone.server import Engine

        engine = Engine()
        engine._meetings = self.linked_service()
        session_id = engine.dispatch({"op": "meeting.start", "title": "Sent"})["session"]["session_id"]
        self.add_chunk(engine._meetings, session_id)
        result = engine.dispatch({"op": "meeting.export", "session_id": session_id, "format": "srt"})
        self.assertEqual(result["filename"], "Sent.srt")
        self.assertNotIn("Um", result["content"])
        json.dumps(result)
        with self.assertRaises(ValueError):
            engine.dispatch({"op": "meeting.export", "session_id": session_id})


if __name__ == "__main__":
    unittest.main()
