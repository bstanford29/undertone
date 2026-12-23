"""Pure helpers for meeting pages: source links for notes, and transcript files.

Nothing here touches the database, the network, or a model, so every rule can
be tested with plain values.
"""
from __future__ import annotations

import re
import unicodedata
from datetime import datetime
from typing import Any

from .cleanup import strip_filler_sounds

EXPORT_FORMATS = ("txt", "md", "srt")
SPEAKER_NAMES = {"me": "Me", "others": "Others"}
MAX_PROMPT_NOTES_CHARS = 2_000
MAX_SOURCES = 3
# Neighbouring chunks from one speaker read as one paragraph when the gap
# between them is small. A paragraph still breaks after about a minute.
MAX_TURN_GAP_SECONDS = 2.0
MAX_TURN_SECONDS = 60.0
MAX_CUE_CHARS = 84

_TIME = r"(?:\d{1,2}:)?\d{1,3}:[0-5]\d"
_TIME_TAG = re.compile(rf"\[\s*{_TIME}(?:\s*(?:,|;|-|–|and)\s*{_TIME})*\s*\]")
_TIME_VALUE = re.compile(_TIME)
_NOTE_TAG = re.compile(r"\[\s*n(\d{1,3})\s*\]", re.IGNORECASE)
_BULLET = re.compile(r"^(\s*(?:[-*•]|\d+\.)\s+)(.*)$")
_HEADING = re.compile(r"^\s*#{1,6}\s+(.*?)\s*$")
_WORD = re.compile(r"[^\W_]+(?:'[^\W_]+)?")
_MINE = re.compile(r"^(?:you|me|i)\b", re.IGNORECASE)
_NOTHING = {"none noted", "none"}
_STOPWORDS = frozenset(
    "a about after all also an and any are as at be because been but by can could did do does for from "
    "get go going got had has have he her him his how i if in into is it its just like me my need needs "
    "no not of on one or other others our out over she should so some than that the their them then there "
    "they this to up us was we were what when which who will with would yes you your".split()
)


def clock_time(seconds: float) -> str:
    """A transcript offset to the whole second: 04:05, or 1:02:03 past an hour."""
    total = max(0, int(round(float(seconds))))
    hours, rest = divmod(total, 3600)
    minutes, secs = divmod(rest, 60)
    if hours:
        return f"{hours}:{minutes:02d}:{secs:02d}"
    return f"{minutes:02d}:{secs:02d}"


def _is_nothing(text: str) -> bool:
    return text.casefold().strip(" .") in _NOTHING


def typed_lines(notes: str) -> list[str]:
    """The person's own lines, in order, without blank ones."""
    return [line.strip() for line in (notes or "").splitlines() if line.strip()]


def summary_input(transcript: str, notes: str) -> str:
    """Put numbered typed notes in front of the transcript for the last round.

    Long notes are cut at a whole line, so the model never sees half a line.
    With no notes the transcript goes through unchanged.
    """
    numbered: list[str] = []
    used = 0
    for index, line in enumerate(typed_lines(notes), 1):
        entry = f"[n{index}] {line}"
        if used + len(entry) + 1 > MAX_PROMPT_NOTES_CHARS:
            break
        numbered.append(entry)
        used += len(entry) + 1
    if not numbered:
        return transcript
    return "Typed notes:\n" + "\n".join(numbered) + "\n\nMeeting:\n" + transcript


def _content_words(text: str) -> set[str]:
    return {
        word for word in (match.group(0).casefold() for match in _WORD.finditer(text))
        if len(word) > 1 and word not in _STOPWORDS
    }


def _seconds(value: str) -> int:
    total = 0
    for part in value.split(":"):
        total = total * 60 + int(part)
    return total


def _source_at(seconds: int, words: set[str], chunks: list[dict[str, Any]]) -> int | None:
    """The spoken chunk at a cited time. Overlapping speech goes to the closer wording."""
    exact = [c for c in chunks if int(round(c["offset_s"])) == seconds]
    candidates = exact or [
        c for c in chunks if c["offset_s"] <= seconds < c["offset_s"] + c["duration_s"]
    ]
    if not candidates:
        return None
    return max(candidates, key=lambda c: (len(words & _content_words(c["text"])), -c["seq"]))["seq"]


def _source_by_words(words: set[str], chunks: list[dict[str, Any]]) -> int | None:
    """A source for a line without a usable time, only when the wording clearly matches."""
    best, best_score = None, 0
    for chunk in chunks:
        score = len(words & _content_words(chunk["text"]))
        if score > best_score:
            best, best_score = chunk["seq"], score
    return best if best_score >= 3 and best_score * 2 >= len(words) else None


def _tidy(text: str) -> str:
    text = re.sub(r"[ \t]{2,}", " ", text)
    return re.sub(r"[ \t]+([,.;:?!])", r"\1", text).strip()


def link_summary(
    raw: str, notes: str, chunks: list[dict[str, Any]]
) -> tuple[str, list[dict[str, Any]]]:
    """Split a tagged model summary into clean Markdown and one link per bullet.

    The model may end a bullet with the time it came from (``[04:05]``) and name
    the typed line it belongs to (``[n2]``). Both tags leave the text. A time
    that matches nothing spoken is dropped, so a link never points at nothing.
    """
    spoken = [c for c in chunks if isinstance(c.get("text"), str) and c["text"].strip()]
    typed = typed_lines(notes)
    lines: list[str] = []
    links: list[dict[str, Any]] = []
    section = ""
    for line in raw.splitlines():
        heading = _HEADING.match(line)
        if heading:
            section = heading.group(1)
            lines.append(line)
            continue
        bullet = _BULLET.match(line)
        if not bullet:
            lines.append(_NOTE_TAG.sub("", _TIME_TAG.sub("", line)).rstrip())
            continue
        body = bullet.group(2)
        times = [t for tag in _TIME_TAG.findall(body) for t in _TIME_VALUE.findall(tag)]
        note_numbers = [int(value) for value in _NOTE_TAG.findall(body)]
        text = _tidy(_NOTE_TAG.sub("", _TIME_TAG.sub("", body)))
        if not text:
            continue
        lines.append(bullet.group(1) + text)
        if _is_nothing(text):
            continue
        words = _content_words(text)
        sources: list[int] = []
        for value in times:
            seq = _source_at(_seconds(value), words, spoken)
            if seq is not None and seq not in sources:
                sources.append(seq)
        if not sources:
            seq = _source_by_words(words, spoken)
            if seq is not None:
                sources.append(seq)
        note = next((typed[n - 1] for n in note_numbers if 1 <= n <= len(typed)), None)
        links.append({
            "section": section, "text": text, "note": note, "sources": sources[:MAX_SOURCES],
        })
    return "\n".join(_without_stray_nothing(lines)).strip(), links


def _without_stray_nothing(lines: list[str]) -> list[str]:
    """Drop a "None noted" bullet from a section that does have something in it."""
    result: list[str] = []
    section: list[str] = []

    def close() -> None:
        bullets = [match.group(2) for match in map(_BULLET.match, section) if match]
        if any(not _is_nothing(text) for text in bullets):
            section[:] = [
                line for line in section
                if not ((match := _BULLET.match(line)) and _is_nothing(match.group(2)))
            ]
        result.extend(section)
        section.clear()

    for line in lines:
        if _HEADING.match(line):
            close()
        section.append(line)
    close()
    return result


def action_items(summary: str) -> list[str]:
    """The bullets under "Action items", as the summary reads now."""
    items: list[str] = []
    inside = False
    for line in (summary or "").splitlines():
        heading = _HEADING.match(line)
        if heading:
            inside = heading.group(1).casefold() == "action items"
            continue
        bullet = _BULLET.match(line)
        if inside and bullet:
            text = bullet.group(2).strip()
            if text and not _is_nothing(text):
                items.append(text)
    return items


def todos(summary: str, done: list[str]) -> list[dict[str, Any]]:
    """To-dos with their state. ``mine`` marks the ones the summary gives to "You"."""
    finished = {item.casefold() for item in done}
    return [
        {"text": text, "done": text.casefold() in finished, "mine": bool(_MINE.match(text))}
        for text in action_items(summary)
    ]


def clean_text(text: str | None) -> str:
    """The transcript without um and uh. A line of only those sounds becomes empty."""
    if not text:
        return ""
    cleaned = strip_filler_sounds(text)
    if cleaned and text.lstrip()[:1].isupper():
        cleaned = cleaned[0].upper() + cleaned[1:]
    return cleaned


def speaker_name(speaker: str, voice: int | None = None, names: dict[str, str] | None = None) -> str:
    """The name the person gave a voice, else "Voice 2", else Me or Others."""
    if voice is None:
        return SPEAKER_NAMES.get(speaker, str(speaker))
    return (names or {}).get(str(voice)) or f"Voice {voice}"


def by_voice(chunks: list[dict[str, Any]], names: dict[str, str]) -> list[dict[str, Any]]:
    """Chunks as pieces with one voice each. Without voices, nothing changes."""
    pieces = []
    for chunk in chunks:
        parts = chunk.get("voices") or []
        if not parts:
            pieces.append(chunk)
        for part in parts:
            pieces.append({
                **chunk, "speaker": speaker_name(chunk["speaker"], part["voice"], names),
                "offset_s": chunk["offset_s"] + part["start"], "duration_s": part["end"] - part["start"],
                "text": part["text"],
            })
    return pieces


def model_line(chunk: dict[str, Any], names: dict[str, str]) -> str:
    """One chunk for a model prompt: "speaker: words".

    Named people are named. A chunk stays one line with one time even when two
    people share it, because the time is how an answer points at its source.
    """
    parts = chunk.get("voices") or []
    if not any(str(part["voice"]) in names for part in parts):
        return f"{chunk['speaker']}: {chunk['text']}"
    return " ".join(f"{names.get(str(part['voice']), chunk['speaker'])}: {part['text']}" for part in parts)


def _spoken(chunks: list[dict[str, Any]], exact: bool) -> list[dict[str, Any]]:
    result = []
    for chunk in sorted(chunks, key=lambda c: (c["offset_s"], c["seq"])):
        text = (chunk.get("text") or "").strip()
        if not exact:
            text = clean_text(text)
        if text:
            result.append({
                "speaker": SPEAKER_NAMES.get(chunk["speaker"], str(chunk["speaker"])),
                "start": float(chunk["offset_s"]),
                "end": float(chunk["offset_s"]) + float(chunk["duration_s"]),
                "text": text,
            })
    return result


def turns(chunks: list[dict[str, Any]], *, exact: bool = False) -> list[dict[str, Any]]:
    """Join neighbouring chunks from one speaker into paragraphs."""
    result: list[dict[str, Any]] = []
    for piece in _spoken(chunks, exact):
        last = result[-1] if result else None
        if (
            last is not None
            and last["speaker"] == piece["speaker"]
            and piece["start"] - last["end"] <= MAX_TURN_GAP_SECONDS
            and piece["end"] - last["start"] <= MAX_TURN_SECONDS
        ):
            last["text"] += " " + piece["text"]
            last["end"] = piece["end"]
        else:
            result.append(dict(piece))
    return result


def _srt_time(seconds: float) -> str:
    total = max(0, int(round(seconds * 1000)))
    hours, rest = divmod(total, 3_600_000)
    minutes, rest = divmod(rest, 60_000)
    secs, millis = divmod(rest, 1000)
    return f"{hours:02d}:{minutes:02d}:{secs:02d},{millis:03d}"


def _cue_texts(text: str) -> list[str]:
    parts: list[str] = []
    current = ""
    for word in text.split():
        if current and len(current) + len(word) + 1 > MAX_CUE_CHARS:
            parts.append(current)
            current = word
        else:
            current = f"{current} {word}".strip()
    if current:
        parts.append(current)
    return parts


def _subtitles(chunks: list[dict[str, Any]], exact: bool) -> str:
    cues: list[tuple[float, float, str]] = []
    for piece in _spoken(chunks, exact):
        parts = _cue_texts(piece["text"])
        total = sum(len(part) for part in parts)
        start = piece["start"]
        for part in parts:
            # Only the chunk has a real time, so its cues share it by length.
            end = start + (piece["end"] - piece["start"]) * len(part) / total
            cues.append((start, end, f"{piece['speaker']}: {part}"))
            start = end
    cues.sort(key=lambda cue: cue[0])
    return "\n".join(
        f"{number}\n{_srt_time(start)} --> {_srt_time(end)}\n{text}\n"
        for number, (start, end, text) in enumerate(cues, 1)
    )


def export_filename(title: str, extension: str) -> str:
    """A file name that keeps the person's own letters but no path characters."""
    name = unicodedata.normalize("NFC", title)
    name = "".join(
        " " if char in '/\\:*?"<>|' or unicodedata.category(char).startswith("C") else char
        for char in name
    )
    name = " ".join(name.split()).strip(". ")[:80].strip(". ")
    return f"{name or 'Meeting'}.{extension}"


def export_transcript(session: dict[str, Any], *, fmt: str, exact: bool) -> str:
    """The whole transcript as plain text, Markdown, or SRT subtitles."""
    if fmt not in EXPORT_FORMATS:
        raise ValueError("Invalid transcript format")
    if fmt == "srt":
        return _subtitles(session["chunks"], exact)
    started = datetime.fromtimestamp(session["started_at"]).strftime("%Y-%m-%d %H:%M")
    paragraphs = turns(session["chunks"], exact=exact)
    if fmt == "md":
        title = re.sub(r"([\\`*_\[\]<>#])", r"\\\1", session["title"])
        lines = [f"# {title}", "", started, ""]
        for turn in paragraphs:
            lines += [f"**{turn['speaker']}** {clock_time(turn['start'])}", "", turn["text"], ""]
    else:
        lines = [session["title"], started, ""]
        for turn in paragraphs:
            lines += [f"[{clock_time(turn['start'])}] {turn['speaker']}: {turn['text']}", ""]
    return "\n".join(lines).rstrip() + "\n"
