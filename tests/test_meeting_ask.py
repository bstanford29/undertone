from __future__ import annotations

import json
import threading
import unittest
from datetime import datetime

from test_meeting import MeetingFixture
from undertone import meeting_ask as ask
from undertone.meeting import MeetingService

NOW = datetime(2026, 12, 23, 12, 0).timestamp()  # A Wednesday.


def meeting(name, day, *, chunks=(), summary="", notes="", links=()):
    return {
        "session_id": f"session-{name}", "title": name, "notes": notes, "summary": summary, "links": list(links),
        "started_at": datetime(2026, 12, day, 10, 0).timestamp(),
        "chunks": [
            {"seq": seq, "offset_s": seq * 10.0, "duration_s": 10.0, "speaker": speaker, "text": text}
            for seq, (speaker, text) in enumerate(chunks)
        ],
    }


ROADMAP = meeting(
    "Roadmap review", 23, notes="is v4 final?",
    chunks=[("others", "Can the roadmap move up a week?"), ("me", "Um, sure, the eighth of January."),
            ("others", "Then design has to sign off by Friday."), ("me", "I will send version four today.")],
    summary="The roadmap moves up.\n\n## Decisions\n- The roadmap moves to January 8.\n"
            "## Action items\n- You will send v4 today.\n- None noted.",
    links=[{"text": "The roadmap moves to January 8.", "sources": [1]},
           {"text": "You will send v4 today.", "sources": [3]}],
)
PRICING = meeting(
    "Pricing sync", 15, chunks=[("others", "Pricing stays flat until spring."), ("me", "Good.")],
    summary="## Decisions\n- Pricing stays flat.\n## Action items\n- You will write the pricing memo.",
)


class EvidenceTests(unittest.TestCase):
    def test_a_short_meeting_goes_in_whole(self):
        found = ask.select_evidence("anything", [ROADMAP], NOW)
        self.assertEqual([unit["text"] for unit in found if unit["kind"] == "said"][1], "Sure, the eighth of January.")
        self.assertEqual([unit["text"] for unit in found if unit["kind"] == "typed"], ["is v4 final?"])
        self.assertNotIn("None noted.", [unit["text"] for unit in found])

    def test_a_noted_line_quotes_what_was_said(self):
        decision = next(unit for unit in ask.select_evidence("x", [ROADMAP], NOW) if unit["section"] == "Decisions")
        self.assertEqual((decision["seq"], decision["quote"]), (1, "Sure, the eighth of January."))

    def test_across_meetings_the_wording_decides(self):
        found = ask.select_evidence("Is pricing changing?", [ROADMAP, PRICING], NOW)
        self.assertEqual({unit["title"] for unit in found}, {"Pricing sync"})
        self.assertIn("Good.", [unit["text"] for unit in found], "a neighbour comes along")

    def test_promises_find_action_items_without_shared_words(self):
        found = ask.select_evidence("What did I promise?", [ROADMAP, PRICING], NOW)
        self.assertEqual({unit["section"] for unit in found}, {"Action items"})
        self.assertEqual(len(found), 2)

    def test_a_running_meeting_without_notes_still_has_promises_and_decisions(self):
        running = meeting("Bake sale", 23, chunks=[
            ("others", "I will bring the tables."), ("others", "Who bakes?"), ("others", "Nobody yet."),
            ("me", "I\u2019ll bake two trays."), ("others", "Good."), ("others", "Right."), ("others", "Let's say May 9."),
        ])
        found = ask.select_evidence("What did I promise?", [running, PRICING], NOW)
        texts = [unit["text"] for unit in found]
        self.assertIn("I\u2019ll bake two trays.", texts)
        self.assertIn("You will write the pricing memo.", texts)
        self.assertNotIn("I will bring the tables.", texts, "someone else's promise is not theirs")
        decided = [unit["text"] for unit in ask.select_evidence("What did we decide?", [running, PRICING], NOW)]
        self.assertIn("Let's say May 9.", decided)

    def test_a_question_with_no_match_reads_the_notes(self):
        found = ask.select_evidence("What have we been working on?", [ROADMAP, PRICING], NOW)
        self.assertTrue(found)
        self.assertEqual({unit["kind"] for unit in found}, {"noted"})

    def test_the_budget_holds_and_the_best_match_survives(self):
        long = meeting("Long", 20, chunks=[("others", f"Filler sentence number {n} about nothing much.") for n in range(400)]
                       + [("others", "The zebra contract ends in May.")])
        found = ask.select_evidence("When does the zebra contract end?", [long], NOW, budget=1000)
        self.assertIn("The zebra contract ends in May.", [unit["text"] for unit in found])
        self.assertLessEqual(sum(ask._cost(unit) for unit in found), 1000)

    def test_named_days(self):
        def days(question):
            found = ask.question_range(question, NOW)
            return found and tuple(datetime.fromtimestamp(value).day for value in found)

        self.assertEqual(days("what happened yesterday"), (22, 23))
        self.assertEqual(days("this week"), (21, 28))
        self.assertEqual(days("last week"), (14, 21))
        self.assertEqual(days("on Friday"), (18, 19))
        self.assertIsNone(days("what is Northwind waiting on"))

    def test_the_model_sees_numbers_days_and_the_question_last(self):
        found = ask.select_evidence("Is v4 final?", [ROADMAP], NOW)
        text = ask.question_input("Is v4 final?", found, NOW)
        self.assertTrue(text.startswith("Today is Wednesday, December 23, 2026."))
        self.assertIn("Meeting: Roadmap review, Wednesday, December 23, 2026", text)
        self.assertIn("00:10 Me: Sure, the eighth of January.", text)
        self.assertTrue(text.endswith("Question: Is v4 final?"))


class DateTests(unittest.TestCase):
    START = datetime(2026, 12, 16, 10, 0).timestamp()  # A Wednesday.

    def dated(self, text, **kwargs):
        return ask.date_days(text, self.START, **kwargs)

    def test_clear_days_get_their_date(self):
        for text, expected in {
            "I will call Priya tomorrow.": "I will call Priya on Thursday, December 17.",
            "Tomorrow we meet.": "On Thursday, December 17 we meet.",
            "I need it by tomorrow.": "I need it by Thursday, December 17.",
            "On Friday Marcus will bring flyers.": "On Friday, December 18 Marcus will bring flyers.",
            "Lumber will be ordered on Thursday.": "Lumber will be ordered on Thursday, December 17.",
            "I can do what I offered to do Friday.": "I can do what I offered to do Friday, December 18.",
            "Can you send it tonight?": "Can you send it on Wednesday night, December 16?",
            "It broke yesterday.": "It broke on Tuesday, December 15.",
            "I\u2019ll email them on Friday morning.": "I\u2019ll email them on Friday morning, December 18.",
            "Can we have it done by Friday?": "Can we have it done by Friday, December 18?",
            "It is due by Monday.": "It is due by Monday, December 21.",
        }.items():
            self.assertEqual(self.dated(text), expected)
        self.assertEqual(self.dated("You send v4 on Tuesday.", ahead=True), "You send v4 on Tuesday, December 22.")
        late = datetime(2026, 12, 31, 10, 0).timestamp()
        self.assertEqual(ask.date_days("Due by Friday.", late), "Due by Friday, January 1.")

    def test_unclear_or_dated_days_keep_their_words(self):
        for text in ("We will move it to Saturday, May 9.", "We will meet May 9, Saturday.", "It will be Friday the 18th.",
                     "We shipped on Monday.", "We need the report Dana sent Monday.", "I can confirm we shipped Monday.",
                     "I will fix the bug we found Tuesday.", "We need what you sent me on Monday.",
                     "Let's meet a week from Friday.", "I will do it the Friday after next.", "We will open on the 18th, Friday.",
                     "We will fix what broke last Monday.", "We will meet every Friday.",
                     "We will meet next Friday.", "I will do it on Wednesday.", "I will use Friday's numbers.",
                     "It will use tomorrow's numbers.", "I will be done, it was due Monday."):
            self.assertEqual(self.dated(text), text)

    def test_the_model_reads_dates_but_the_quote_stays_exact(self):
        unit = next(unit for unit in ask.select_evidence("x", [ROADMAP], NOW) if unit["seq"] == 3 and unit["kind"] == "said")
        self.assertIn("I will send version four on Wednesday, December 23.", ask._line(unit, 1))
        self.assertEqual(unit["quote"], "I will send version four today.")

    def test_only_action_items_are_ahead_by_themselves(self):
        self.assertEqual(ask.dated_notes("## Key points\n- Shipped Monday\n## Action items\n- You call Priya Friday", self.START),
                         "## Key points\n- Shipped Monday\n## Action items\n- You call Priya Friday, December 18")


class AnswerTests(unittest.TestCase):
    def setUp(self):
        self.evidence = ask.select_evidence("roadmap", [ROADMAP], NOW)
        self.number = next(n for n, unit in enumerate(self.evidence, 1) if unit["kind"] == "said" and unit["seq"] == 1)

    def test_numbers_become_sources(self):
        read = ask.read_answer(f"It moves to January 8 [{self.number}].\n- Agreed today [{self.number}, 999]", self.evidence)
        self.assertEqual(read["text"], "It moves to January 8.")
        self.assertEqual(read["points"][0]["text"], "Agreed today")
        self.assertEqual(read["sources"], read["points"][0]["sources"])
        self.assertEqual((read["sources"][0]["seq"], read["sources"][0]["title"]), (1, "Roadmap review"))

    def test_a_claim_without_a_real_source_is_not_an_answer(self):
        for raw in ("Not found.", "It moves to March.", "It moves to March [999].", "- One [0]\n- Two"):
            self.assertFalse(ask.read_answer(raw, self.evidence)["found"], raw)
        counted = ask.read_answer(f"You promised two things.\n- Real [{self.number}]", self.evidence)
        self.assertEqual((counted["found"], counted["text"]), (True, ""))
        mixed = ask.read_answer(f"- Real [{self.number}]\n- Invented", self.evidence)
        self.assertEqual([point["text"] for point in mixed["points"]], ["Real"])


    def test_a_sentence_never_borrows_a_source(self):
        n = self.number
        for raw, expected in {
            f"It moves to January [{n}].\nYou promised to pay $50,000.": "It moves to January.",
            f"You promised to pay $50,000. It moves to January [{n}].": "It moves to January.",
            f"It moves to January. [{n}] It was the fifteenth [{n}].": "It moves to January. It was the fifteenth.",
            f"Dr. Lee moved it to 9.30 a.m. on Friday [{n}] [{n}]!": "Dr. Lee moved it to 9.30 a.m. on Friday!",
        }.items():
            self.assertEqual(ask.read_answer(raw, self.evidence)["text"], expected)


class CatchUpTests(unittest.TestCase):
    def test_a_line_without_a_real_moment_is_dropped(self):
        chunks = [{"seq": 0, "offset_s": 0.0, "duration_s": 10.0, "speaker": "others", "text": "Launch is in March."}]
        self.assertEqual(ask.read_catch_up("- You promised to pay $50,000. [99:59]", chunks), [])

    def test_only_the_last_stretch_within_the_budget(self):
        chunks = [{"seq": n, "offset_s": n * 10.0, "duration_s": 10.0, "speaker": "others", "text": "word " * 10}
                  for n in range(200)]
        recent = ask.catch_up_chunks(chunks)
        self.assertEqual((recent[0]["offset_s"], recent[-1]["seq"]), (1400.0, 199))
        self.assertEqual(len(ask.catch_up_chunks(chunks, budget=200)), 2)
        self.assertEqual(ask.catch_up_chunks([{**chunks[0], "text": " "}]), [])

    def test_plain_lines_count_as_bullets(self):
        lines = ask.read_catch_up("Can you send it? [00:00]\n- Budget next [00:10]", [
            {"seq": 0, "offset_s": 0.0, "duration_s": 10.0, "speaker": "others", "text": "Can you send it?"},
            {"seq": 1, "offset_s": 10.0, "duration_s": 10.0, "speaker": "others", "text": "Budget next."},
        ])
        self.assertEqual(lines, [{"text": "Can you send it?", "sources": [0]}, {"text": "Budget next", "sources": [1]}])


class ServiceAskTests(MeetingFixture):
    def asking_service(self):
        self.seen = []
        self.replies = {"ask": "The launch moves to March [1].", "catchup": "- Launch moves [00:00]",
                        "email": "Hi all,\n\nThe launch moves to March.", "title": "Synthetic title",
                        "final": "## Decisions\n- Launch moves to March [00:00]"}

        def summarize(section, *, mode="final"):
            self.seen.append((mode, section))
            return self.replies[mode]

        return MeetingService(self.database, self.audio_root,
                              transcribe=lambda path: "The launch moves to March", summarize=summarize)

    def test_ask_answers_with_sources_and_checks_its_input(self):
        service = self.asking_service()
        session_id = service.start("Launch")["session_id"]
        self.add_chunk(service, session_id)
        answer = service.ask("When is the launch?", session_id)
        self.assertEqual((answer["found"], answer["text"], answer["searched"]), (True, "The launch moves to March.", 1))
        self.assertEqual(answer["sources"][0]["seq"], 0)
        self.assertEqual(service.ask("When is the launch?")["sources"], answer["sources"])
        for bad in ("", "   ", "x" * 501, None):
            with self.assertRaises(ValueError):
                service.ask(bad)
        with self.assertRaises(ValueError):
            service.ask("When?", "missing-session")

    def test_no_evidence_never_reaches_the_model(self):
        service = self.asking_service()
        self.assertFalse(service.ask("When is the launch?")["found"])
        self.assertEqual(self.seen, [])

    def test_questions_do_not_wait_for_a_running_meeting(self):
        service = self.asking_service()
        session_id = service.start("Launch")["session_id"]
        self.add_chunk(service, session_id)
        done = []

        def read():
            done.append(service.catch_up(session_id))
            done.append(service.ask("When is the launch?"))

        with service._lock:
            worker = threading.Thread(target=read)
            worker.start()
            worker.join(10)
        self.assertEqual(len(done), 2)
        self.assertEqual(done[0], {"lines": [{"text": "Launch moves", "sources": [0]}], "from_s": 0.0})

    def test_catch_up_without_sources_is_an_error_not_silence(self):
        service = self.asking_service()
        session_id = service.start("Launch")["session_id"]
        self.add_chunk(service, session_id)
        self.replies["catchup"] = "- You owe $50,000. [99:59]"
        with self.assertRaises(RuntimeError):
            service.catch_up(session_id)

    def test_catch_up_with_nothing_said(self):
        service = self.asking_service()
        session_id = service.start("Quiet")["session_id"]
        self.assertEqual(service.catch_up(session_id), {"lines": [], "from_s": None})
        self.assertEqual(self.seen, [])

    def test_follow_up_uses_the_notes_but_not_the_private_lines(self):
        service = self.asking_service()
        session_id = service.start("Launch")["session_id"]
        self.add_chunk(service, session_id)
        with self.assertRaises(ValueError):
            service.follow_up(session_id)
        service.update(session_id, notes="private thought")
        service.end(session_id)
        before = service.get(session_id)
        self.assertEqual(service.follow_up(session_id),
                         {"title": "Follow-up: Launch", "text": self.replies["email"]})
        self.assertNotIn("private thought", self.seen[-1][1])
        self.assertEqual(service.get(session_id), before)

    def test_dispatch(self):
        from undertone.server import MEETING_PROMPTS, Engine

        self.assertLessEqual({"ask", "catchup", "email"}, set(MEETING_PROMPTS))
        engine = Engine()
        engine._meetings = self.asking_service()
        session_id = engine.dispatch({"op": "meeting.start", "title": "Sent"})["session"]["session_id"]
        self.add_chunk(engine._meetings, session_id)
        self.assertTrue(engine.dispatch({"op": "meeting.ask", "question": "launch?"})["answer"]["found"])
        self.assertEqual(len(engine.dispatch({"op": "meeting.catchup", "session_id": session_id})["catch_up"]["lines"]), 1)
        engine.dispatch({"op": "meeting.end", "session_id": session_id})
        json.dumps(engine.dispatch({"op": "meeting.followup", "session_id": session_id}))


if __name__ == "__main__":
    unittest.main()
