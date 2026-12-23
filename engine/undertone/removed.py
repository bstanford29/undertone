"""Work out what cleanup took out of a dictation, and why.

Everything here compares two texts History already stores, the raw transcript
and the cleaned text, so it covers old dictations too. Nothing is logged.
"""
from __future__ import annotations

import difflib
import re
import time
from collections import Counter
from typing import Any

from .cleanup import CORRECTION_PHRASES, CORRECTION_LEADS, SPOKEN_KINDS

MAX_DAYS = 366
_SOUNDS = re.compile(r"(?:u+m+|u+h+m*|e+r+m*|h+m+)")
_TRAILING = tuple(
    tuple(phrase.split())
    for phrase in (
        "or something like that", "and stuff like that", "and things like that", "or anything like that",
        "and all that stuff", "or something", "or whatever", "and stuff", "and everything",
    )
)
# "I mean" alone is a filler. It corrects only when words go with it.
_CORRECTIONS = tuple(
    tuple(phrase.split()) for phrase in (*CORRECTION_PHRASES, *CORRECTION_LEADS) if phrase != "i mean"
)
_MAX_REPEAT_WORDS = 12


def _norm(word: str) -> str:
    return "".join(char for char in word.casefold() if char.isalnum())


def _find(words: list[str], phrase: tuple[str, ...], start: int, end: int) -> int | None:
    size = len(phrase)
    for index in range(start, end - size + 1):
        if tuple(words[index : index + size]) == phrase:
            return index
    return None


def _dropped(raw: list[str], clean: list[str]) -> list[tuple[int, int, bool]]:
    """Runs of raw words missing from the cleaned text: start, end, and whether
    other words stand in their place (a respelling, not a removal)."""
    runs = []
    matcher = difflib.SequenceMatcher(None, raw, clean, autojunk=False)
    for tag, start, end, _, _ in matcher.get_opcodes():
        if tag == "delete":
            runs.append((start, end, False))
        elif tag == "replace":
            runs.append((start, end, True))
    return runs


def _is_repeat(words: list[str], start: int, end: int) -> bool:
    """True when words[start:end] is said again right after, or was just said."""
    size = end - start
    if not 1 <= size <= _MAX_REPEAT_WORDS:
        return False
    run = words[start:end]
    return words[end : end + size] == run or (start >= size and words[start - size : start] == run)


def _label_run(words: list[str], tokens: list[str], labels: list[str | None], run: tuple[int, int, bool]) -> None:
    start, end, replaced = run
    for index in range(start, end):
        if _SOUNDS.fullmatch(words[index]):
            labels[index] = "um_uh"
    if replaced:
        # "tail scale" became "Tailscale". Only the sounds were taken out.
        return

    def open_spans() -> list[tuple[int, int]]:
        spans, begin = [], None
        for index in range(start, end + 1):
            free = index < end and labels[index] is None
            if free and begin is None:
                begin = index
            elif not free and begin is not None:
                spans.append((begin, index))
                begin = None
        return spans

    corrected = any(_find(words, phrase, start, end) is not None for phrase in _CORRECTIONS)
    mean = _find(words, ("i", "mean"), start, end)
    if mean is not None and any(
        labels[index] is None and index not in (mean, mean + 1) and words[index] not in {"like", "so", ""}
        for index in range(start, end)
    ):
        corrected = True
    if corrected:
        for index in range(start, end):
            labels[index] = labels[index] or "changed_mind"
        return

    for begin, stop in open_spans():
        if _is_repeat(words, begin, stop):
            labels[begin:stop] = ["repeats"] * (stop - begin)
    for phrase in (("you", "know"), ("i", "mean")):
        while True:
            hit = next((at for b, e in open_spans() if (at := _find(words, phrase, b, e)) is not None), None)
            if hit is None:
                break
            labels[hit : hit + 2] = ["you_know"] * 2
    for phrase in _TRAILING:
        for begin, stop in open_spans():
            hit = _find(words, phrase, begin, stop)
            if hit is not None:
                labels[hit : hit + len(phrase)] = ["trailing"] * len(phrase)
    for begin, stop in open_spans():
        for index in range(begin, stop):
            if words[index] == "like":
                labels[index] = "like"
            elif words[index] == "so" and (
                index == 0 or tokens[index - 1][-1:] in ".?!" or labels[index - 1] is not None
            ):
                labels[index] = "opening_so"
    for begin, stop in open_spans():
        if _is_repeat(words, begin, stop):
            kind = "repeats"
        elif stop - begin >= 2:
            # A phrase given up halfway and started again.
            kind = "changed_mind"
        else:
            kind = "other"
        labels[begin:stop] = [kind] * (stop - begin)


def _labelled(raw: str, clean: str) -> tuple[list[re.Match[str]], list[str | None]]:
    matches = list(re.finditer(r"\S+", raw))
    tokens = [match.group() for match in matches]
    words = [_norm(token) for token in tokens]
    labels: list[str | None] = [None] * len(words)
    clean_words = [word for word in map(_norm, clean.split()) if word]
    for run in _dropped(words, clean_words):
        _label_run(words, tokens, labels, run)
    return matches, [label if words[index] else None for index, label in enumerate(labels)]


def segments(raw: str, clean: str) -> list[dict[str, Any]]:
    """The raw text in order, cut where the reason for removal changes. The
    texts join to exactly ``raw``; ``kind`` is None for words that stayed."""
    matches, labels = _labelled(raw, clean)
    out: list[dict[str, Any]] = []
    cursor = 0
    for index, match in enumerate(matches):
        stop = matches[index + 1].start() if index + 1 < len(matches) else len(raw)
        text = raw[cursor:stop]
        cursor = stop
        if out and out[-1]["kind"] == labels[index]:
            out[-1]["text"] += text
        else:
            out.append({"text": text, "kind": labels[index]})
    return out


def counts(raw: str, clean: str) -> Counter[str]:
    """How many times each kind was taken out. Neighbouring words of one kind
    count once, except filler sounds, which count one by one."""
    _, labels = _labelled(raw, clean)
    found: Counter[str] = Counter()
    previous = None
    for label in labels:
        if label is not None and (label != previous or label in {"um_uh", "like"}):
            found[label] += 1
        previous = label
    return found


def summary(db: Any, days: int, kept: list[str], now: float | None = None) -> dict[str, Any]:
    """Totals over recent dictations. Rows typed raw by the 60% guard are left out."""
    if not isinstance(days, int) or isinstance(days, bool) or not 1 <= days <= MAX_DAYS:
        raise ValueError("days must be 1 through 366")
    since = (time.time() if now is None else now) - days * 86400
    rows = db.execute(
        "SELECT raw_text, clean_text FROM dictations WHERE ts >= ? AND kind = 'dictation' "
        "AND guard_fired = 0 AND raw_text IS NOT NULL AND clean_text IS NOT NULL AND clean_text != ''",
        (since,),
    ).fetchall()
    total: Counter[str] = Counter()
    for raw, clean in rows:
        total.update(counts(raw, clean))
    return {
        "days": days,
        "dictations": len(rows),
        "kinds": [{"kind": kind, "count": total[kind], "kept": kind in kept} for kind in SPOKEN_KINDS],
    }
