"""Pure helpers for questions about meetings: what to show the model, and what to keep.

The model only ever sees numbered evidence from this Mac's own meetings, and an
answer is kept only where it names a number that was really there. Nothing here
touches the database, the network, or a model.
"""
from __future__ import annotations

import math
import re
from datetime import datetime, timedelta
from typing import Any

from .meeting_notes import (
    SPEAKER_NAMES,
    _content_words,
    _is_nothing,
    _tidy,
    clean_text,
    clock_time,
    link_summary,
    model_line,
    typed_lines,
)

MAX_QUESTION_CHARS = 500
MAX_EVIDENCE_CHARS = 12_000
MAX_EVIDENCE_TEXT_CHARS = 1_200
MAX_POINTS = 6
# One more than a note gets, so an answer about a change can show before and after.
MAX_ANSWER_SOURCES = 4
# "Catch me up" looks back this far, or to the start of a shorter meeting.
CATCH_UP_SECONDS = 10 * 60.0

_CITATION = re.compile(r"\[\s*\d{1,4}(?:\s*(?:,|;|-|–|and)\s*\d{1,4})*\s*\]")
_CITED_RUN = re.compile(rf"(?:{_CITATION.pattern}\s*)+[.!?]?")
_SENTENCE_END = re.compile(
    r"(?<=[.!?])(?<!\bMr\.)(?<!\bMs\.)(?<!\bDr\.)(?<!\bSt\.)(?<!\bMrs\.)(?<!\bvs\.)(?<!\ba\.m\.)(?<!\bp\.m\.)\s+")
_ANSWER_BULLET = re.compile(r"^\s*(?:[-*•]|\d+[.)])\s+(.*)$")
_NOT_FOUND = re.compile(r"^\W*not found\b", re.IGNORECASE)

# Question words that point at one section of the notes more than at any wording.
_SECTION_HINTS = {
    "Action items": {"promis", "owe", "todo", "task", "action", "commit", "follow", "deliver"},
    "Decisions": {"decid", "decision", "agre", "chos", "choos", "conclud", "settl"},
}
# A meeting without notes yet has no sections, so its own wording has to do.
_SPOKEN_HINTS = {
    "Action items": re.compile(
        r"\b(?:i'll|i will|i can|i could|let me|i'm going to|i am going to|i promise|leave (?:it|that) (?:to|with) me)\b",
        re.IGNORECASE),
    "Decisions": re.compile(
        r"\b(?:let's|let us|we'll|we will|we are going (?:to|with)|we're going (?:to|with)|agreed|decided|"
        r"that settles)\b", re.IGNORECASE),
}
_WEEKDAYS = ("monday", "tuesday", "wednesday", "thursday", "friday", "saturday", "sunday")


def _stem(word: str) -> str:
    """Enough to match "moved" with "move" and "fields" with "field"."""
    word = word.removesuffix("'s")
    for ending in ("ing", "ed", "es", "s", "e"):
        if word.endswith(ending) and len(word) - len(ending) >= 3:
            return word[: -len(ending)]
    return word


def _stems(text: str) -> set[str]:
    return {_stem(word) for word in _content_words(text)}


def question_range(question: str, now: float) -> tuple[float, float] | None:
    """The days a question names, such as "yesterday" or "last week".

    A named day only moves its meetings up the list. It never hides the others,
    because "is it due this week" is about the plan and not about the meeting.
    """
    text = question.casefold()
    today = datetime.fromtimestamp(now).replace(hour=0, minute=0, second=0, microsecond=0)
    monday = today - timedelta(days=today.weekday())
    span = None
    if re.search(r"\b(?:today|this morning|this afternoon)\b", text):
        span = (today, today + timedelta(days=1))
    elif re.search(r"\byesterday\b", text):
        span = (today - timedelta(days=1), today)
    elif re.search(r"\blast week\b", text):
        span = (monday - timedelta(days=7), monday)
    elif re.search(r"\bthis week\b", text):
        span = (monday, monday + timedelta(days=7))
    else:
        for index, name in enumerate(_WEEKDAYS):
            if re.search(rf"\b{name}\b", text):
                day = today - timedelta(days=(today.weekday() - index) % 7)
                span = (day, day + timedelta(days=1))
                break
    return (span[0].timestamp(), span[1].timestamp()) if span else None


_MONTH = (
    r"(?:january|february|march|april|may|june|july|august|september|october|november|december|"
    r"jan|feb|mar|apr|jun|jul|aug|sept?|oct|nov|dec)\b"
)
_PART = r"(?:\s+(?P<part>morning|afternoon|evening|night))?"
_NAMED_DAY = re.compile(
    rf"\b(?P<word>today|tonight|tomorrow|yesterday)\b(?!['\u2019]){_PART}", re.IGNORECASE)
_BARE_WEEKDAY = re.compile(
    # Not "last Monday", "every Friday" or "next Friday", which people mean differently.
    r"(?<!last )(?<!past )(?<!every )(?<!each )(?<!next )(?<!previous )"
    r"(?<!week from )(?<!weeks from )"
    rf"\b(?P<word>{'|'.join(_WEEKDAYS)})\b(?!['\u2019]){_PART}"
    # Not a day that already has its date, before or after it.
    rf"(?!,?\s+(?:the\s+)?(?:\d|{_MONTH}))(?!\s+(?:week|before last|after next|after that)\b)", re.IGNORECASE)
_DATED_BEFORE = re.compile(r"\d(?:st|nd|rd|th)?,?\s+$", re.IGNORECASE)
# "The bug we found Tuesday" is over, whatever else its sentence says. A plan told
# as a past act, such as "offered to send it Friday", is still to come, and so is
# "will be ordered on Thursday".
_JUST_HAPPENED = re.compile(
    r"\b(?<!be )(?!(?:need|offered|agreed|promised|planned|scheduled|supposed|expected|asked|wanted|needed)\b)"
    r"(?:[a-z]+ed|sent|found|made|got|told|said|met|saw|wrote|gave|took|came|left|lost|broke|built|bought|"
    r"brought|ran|spoke|talked|heard|held|began|chose|paid|done|gone|seen)\b(?:\s+[\w']+){0,4}\s+$",
    re.IGNORECASE)
_AFTER_PREPOSITION = re.compile(r"\b(?:on|by|until|till|before|after|since|from|through|of|for|to|than)\s+$", re.IGNORECASE)
_AHEAD = re.compile(
    r"\b(?:will|going to|can|could|should|must|need|needs|have to|has to|due|by|until|before|let's|let us|"
    r"plan|plans|want|wants)\b|'ll\b", re.IGNORECASE)
_BEHIND = re.compile(r"\b(?:was|were|did|had|went|since|ago)\b", re.IGNORECASE)


def date_days(text: str, started_at: float, *, ahead: bool = False) -> str:
    """Write "tomorrow" and "on Friday" with their dates, counted from the meeting.

    Local models count days wrong about half the time, so they are never asked
    to. A weekday gets a date only when it is clearly still to come (``ahead``
    says so for an action item). An unclear one keeps the words that were used.
    """
    start = datetime.fromtimestamp(started_at)

    def written(day: datetime, part: str | None) -> str:
        return f"{day:%A}{' ' + part.lower() if part else ''}, {day:%B} {day.day}"

    def named(match: re.Match[str]) -> str:
        word = match["word"].casefold()
        days = {"tomorrow": 1, "yesterday": -1}.get(word, 0)
        day = written(start + timedelta(days=days), "night" if word == "tonight" else match["part"])
        if _AFTER_PREPOSITION.search(match.string[: match.start()]):
            return day
        return ("On " if match["word"][0].isupper() else "on ") + day

    def weekday(match: re.Match[str]) -> str:
        days = (_WEEKDAYS.index(match["word"].casefold()) - start.weekday()) % 7
        # The meeting's own weekday could mean today or a week from now.
        before = match.string[: match.start()].replace("\u2019", "'")
        over = _JUST_HAPPENED.search(before) and not re.search(r"\b(?:by|until|till)\s+$", before, re.IGNORECASE)
        if days == 0 or _DATED_BEFORE.search(before) or over:
            return match[0]
        return written(start + timedelta(days=days), match["part"])

    sentences = re.split(r"(?<=[.!?])(\s+)", text)
    for index, sentence in enumerate(sentences):
        plain = sentence.replace("\u2019", "'")
        if (ahead or _AHEAD.search(plain)) and not _BEHIND.search(plain):
            sentence = _BARE_WEEKDAY.sub(weekday, sentence)
        sentences[index] = _NAMED_DAY.sub(named, sentence)
    return "".join(sentences)


def dated_notes(summary: str, started_at: float) -> str:
    """The finished notes with every clear day dated, for a draft read days later."""
    lines = []
    ahead = False
    for line in summary.splitlines():
        if line.lstrip().startswith("#"):
            ahead = line.strip().lstrip("#").strip().casefold() == "action items"
            lines.append(line)
        else:
            lines.append(date_days(line, started_at, ahead=ahead))
    return "\n".join(lines)


def _units(meeting: dict[str, Any]) -> list[dict[str, Any]]:
    """Everything in one meeting the model may quote: speech, notes, typed lines."""
    base = {key: meeting[key] for key in ("session_id", "title", "started_at")}
    spoken: dict[int, dict[str, Any]] = {}
    names = meeting.get("voice_names") or {}
    for chunk in sorted(meeting["chunks"], key=lambda c: (c["offset_s"], c["seq"])):
        text = clean_text(chunk.get("text")).strip()
        if text:
            spoken[chunk["seq"]] = {
                **base, "kind": "said", "section": "", "seq": chunk["seq"],
                "offset_s": float(chunk["offset_s"]), "speaker": chunk["speaker"],
                "text": text, "quote": text,
            }
            parts = chunk.get("voices") or []
            if any(str(part["voice"]) in names for part in parts):
                # What the model reads and the search looks through. The quote
                # and the speaker stay as they are.
                spoken[chunk["seq"]]["named"] = model_line(
                    {**chunk, "speaker": SPEAKER_NAMES.get(chunk["speaker"], chunk["speaker"]),
                     "voices": [{**part, "text": clean_text(part["text"])} for part in parts]}, names)
    sources = {link.get("text"): link.get("sources") or [] for link in meeting.get("links") or []}
    noted = []
    section = ""
    for line in (meeting.get("summary") or "").splitlines():
        if line.lstrip().startswith("#"):
            section = line.strip().lstrip("#").strip()
            continue
        bullet = _ANSWER_BULLET.match(line)
        text = (bullet.group(1) if bullet else line).strip()
        if not text or _is_nothing(text):
            continue
        source = next((spoken[seq] for seq in sources.get(text, []) if seq in spoken), None)
        noted.append({
            **base, "kind": "noted", "section": section, "text": text,
            "seq": source["seq"] if source else None,
            "offset_s": source["offset_s"] if source else None,
            "speaker": source["speaker"] if source else None,
            "quote": source["quote"] if source else text,
        })
    typed = [
        {**base, "kind": "typed", "section": "", "seq": None, "offset_s": None,
         "speaker": None, "text": text, "quote": text}
        for text in typed_lines(meeting.get("notes") or "")
    ]
    return noted + typed + list(spoken.values())


def _line(unit: dict[str, Any], number: int) -> str:
    named = unit.get("named")
    text = named or unit["text"]
    if len(text) > MAX_EVIDENCE_TEXT_CHARS:
        text = text[:MAX_EVIDENCE_TEXT_CHARS].rsplit(" ", 1)[0]
    # Only what the model reads gets dates. The quote stays word for word.
    text = date_days(text, unit["started_at"], ahead=unit["section"].casefold() == "action items")
    if named:
        return f"[{number}] {clock_time(unit['offset_s'])} {text}"
    if unit["kind"] == "said":
        return f"[{number}] {clock_time(unit['offset_s'])} {SPEAKER_NAMES.get(unit['speaker'], unit['speaker'])}: {text}"
    if unit["kind"] == "typed":
        return f"[{number}] Me, typed: {text}"
    return f"[{number}] Notes{', ' + unit['section'] if unit['section'] else ''}: {text}"


def _cost(unit: dict[str, Any]) -> int:
    """About how many characters a line adds, with its number, time and name."""
    return min(len(unit.get("named") or unit["text"]), MAX_EVIDENCE_TEXT_CHARS) + 48


def select_evidence(
    question: str, meetings: list[dict[str, Any]], now: float, budget: int = MAX_EVIDENCE_CHARS
) -> list[dict[str, Any]]:
    """The lines worth showing the model, in the order they happened.

    A short meeting asked about on its own goes in whole. Otherwise lines are
    ranked by the rarer words they share with the question, and each spoken
    line brings its neighbours, since an answer often sits next to the question.
    """
    grouped = [_units(meeting) for meeting in meetings]
    units = [unit for group in grouped for unit in group]
    if len(meetings) == 1 and sum(map(_cost, units)) <= budget:
        return units

    asked = _stems(question)
    words = [_stems(unit.get("named") or unit["text"]) for unit in units]
    titles = {meeting["session_id"]: _stems(meeting["title"]) for meeting in meetings}
    counts = {word: sum(word in found for found in words) for word in asked}
    weight = {word: math.log(1 + len(units) / count) for word, count in counts.items() if count}
    span = question_range(question, now)
    hinted = {name for name, hints in _SECTION_HINTS.items()
              if any(word.startswith(hint) for word in asked for hint in hints)}
    has_notes = {unit["session_id"] for unit in units if unit["kind"] == "noted"}
    newest = {meeting["session_id"]: index for index, meeting in
              enumerate(sorted(meetings, key=lambda m: -m["started_at"]))}

    scores: list[float] = []
    for unit, found in zip(units, words):
        score = sum(weight.get(word, 0.0) for word in asked & found)
        score += 1.5 * len(asked & titles[unit["session_id"]])
        if unit["section"] in hinted:
            score += 4.0
        if unit["kind"] == "said" and unit["session_id"] not in has_notes:
            # Only the person's own words can be their promise.
            if any(_SPOKEN_HINTS[name].search(unit["text"].replace("\u2019", "'")) for name in hinted
                   if name != "Action items" or unit["speaker"] == "me"):
                score += 3.0
        if span and span[0] <= unit["started_at"] < span[1]:
            # The notes of a named day are worth reading even with no word in common.
            score += 3.0 if unit["kind"] == "noted" else 0.5
        scores.append(score)
    if not any(scores):
        # Nothing matches, as in "what have we been working on": read the latest notes.
        scores = [1.0 if unit["kind"] == "noted" else 0.0 for unit in units]

    position = {id(unit): index for index, unit in enumerate(units)}
    ranked = sorted(
        (index for index, score in enumerate(scores) if score > 0),
        key=lambda index: (-scores[index], newest[units[index]["session_id"]], index),
    )
    chosen: set[int] = set()
    used = 0
    for index in ranked:
        unit = units[index]
        wanted = [index]
        if unit["kind"] == "said":
            wanted += [
                near for near in (index - 1, index + 1)
                if 0 <= near < len(units) and units[near]["kind"] == "said"
                and units[near]["session_id"] == unit["session_id"]
            ]
        for item in wanted:
            if item not in chosen and used + _cost(units[item]) <= budget:
                chosen.add(item)
                used += _cost(units[item])
    picked = [units[index] for index in chosen]
    return sorted(picked, key=lambda unit: (unit["started_at"], unit["session_id"], position[id(unit)]))


def question_input(question: str, evidence: list[dict[str, Any]], now: float) -> str:
    lines = [f"Today is {day_name(now)}.", ""]
    current = None
    for number, unit in enumerate(evidence, 1):
        if unit["session_id"] != current:
            current = unit["session_id"]
            lines += ["", f"Meeting: {unit['title']}, {day_name(unit['started_at'])}"]
        lines.append(_line(unit, number))
    # The question goes last, so a long list of evidence cannot push it out of mind.
    lines += ["", f"Question: {' '.join(question.split())}"]
    return "\n".join(lines)


def day_name(timestamp: float) -> str:
    moment = datetime.fromtimestamp(timestamp)
    return f"{moment:%A, %B} {moment.day}, {moment.year}"


def _cited(text: str, evidence: list[dict[str, Any]]) -> tuple[str, list[dict[str, Any]]]:
    """The text without its numbers, and the real lines those numbers name."""
    sources: list[dict[str, Any]] = []
    for tag in _CITATION.findall(text):
        for value in re.findall(r"\d+", tag):
            index = int(value) - 1
            if not 0 <= index < len(evidence):
                continue
            unit = evidence[index]
            source = {key: unit[key] for key in
                      ("session_id", "title", "started_at", "seq", "offset_s", "speaker", "quote")}
            if source not in sources:
                sources.append(source)
    return _tidy(_CITATION.sub("", text)), sources[:MAX_ANSWER_SOURCES]


def _supported(text: str) -> str:
    """Only the sentences that name a line themselves.

    Numbers cover the sentence they end, so a claim next to a sourced one does
    not borrow its source. A number may sit before or after the full stop.
    """
    kept: list[str] = []
    start = 0
    for tags in _CITED_RUN.finditer(text):
        sentences = [part for part in _SENTENCE_END.split(text[start:tags.start()]) if part.strip()]
        if sentences:
            kept.append(sentences[-1].strip() + " " + tags.group(0).strip())
        elif kept:
            kept[-1] += " " + tags.group(0).strip()
        start = tags.end()
    return " ".join(kept)


def read_answer(raw: str, evidence: list[dict[str, Any]]) -> dict[str, Any]:
    """Keep the parts of a model's answer that point at something real.

    A point without a real source is dropped. When nothing has one, the answer
    is "not found", because a confident guess about a meeting is worse.
    """
    nothing = {"found": False, "text": "", "sources": [], "points": []}
    if _NOT_FOUND.match(raw):
        return nothing
    lead: list[str] = []
    points: list[dict[str, Any]] = []
    for line in raw.splitlines():
        if not line.strip():
            continue
        bullet = _ANSWER_BULLET.match(line)
        if not bullet:
            if not points:
                lead.append(line.strip().lstrip("#").strip())
            continue
        text, sources = _cited(bullet.group(1), evidence)
        if text and sources:
            points.append({"text": text, "sources": sources})
    # This also drops an opening like "You promised two things", whose count may be wrong.
    text, sources = _cited(_supported(" ".join(lead)), evidence)
    if not sources:
        text = ""
    if not sources and not points:
        return nothing
    return {"found": True, "text": text, "sources": sources, "points": points[:MAX_POINTS]}


def catch_up_chunks(
    chunks: list[dict[str, Any]], budget: int = MAX_EVIDENCE_CHARS
) -> list[dict[str, Any]]:
    """What was said in the last stretch of a meeting, oldest first."""
    spoken = sorted(
        (chunk for chunk in chunks if (chunk.get("text") or "").strip()),
        key=lambda c: (c["offset_s"], c["seq"]),
    )
    if not spoken:
        return []
    since = spoken[-1]["offset_s"] + spoken[-1]["duration_s"] - CATCH_UP_SECONDS
    kept: list[dict[str, Any]] = []
    used = 0
    for chunk in reversed(spoken):
        size = len(chunk["text"]) + 24
        if chunk["offset_s"] < since or (kept and used + size > budget):
            break
        kept.append(chunk)
        used += size
    return kept[::-1]


def read_catch_up(raw: str, chunks: list[dict[str, Any]]) -> list[dict[str, Any]]:
    """The model's lines, each with the spoken chunks it came from."""
    bullets = [
        line if _ANSWER_BULLET.match(line) else f"- {line.strip()}"
        for line in raw.splitlines() if line.strip() and not line.lstrip().startswith("#")
    ]
    _, links = link_summary("\n".join(bullets), "", chunks)
    return [{"text": link["text"], "sources": link["sources"]} for link in links if link["sources"]][:MAX_POINTS]
