"""The nightly review: learn how this person talks from their own history.

Once a day, while the Mac is plugged in and nobody is using it, a larger local
model cleans recent dictations and checks the everyday model's work. What the
everyday model keeps getting wrong becomes a small personal profile: extra
filler phrases to drop, and a few before-and-after examples. The profile goes
into the cleanup prompt only after it did better on dictations the review did
not study. Possible name mistakes go to the inbox and wait for the user.

Past cuts are never used as proof that a cut was right. The raw transcript is
never changed, nothing leaves the Mac, and no transcript text is logged.
"""
from __future__ import annotations

import json
import logging
import re
import subprocess
import threading
import time
from collections import defaultdict
from collections.abc import Callable
from dataclasses import dataclass
from typing import Any

from . import cleanup, config as settings, dictionary, history, learning, removed
from .judge import judge

logger = logging.getLogger("undertone.review")

# About four seconds a dictation, so a review takes a quarter of an hour. Fewer
# rows hold too few examples of any one habit.
STUDY_ROWS = 240
TEST_ROWS = 40
MIN_NEW_ROWS = 20
MIN_ROW_WORDS = 7
MAX_ROW_WORDS = 160
REVIEW_EVERY_SECONDS = 20 * 3600
CHECK_EVERY_SECONDS = 10 * 60
IDLE_SECONDS = 15 * 60
# A phrase counts as this speaker's filler only when the larger model dropped
# it from several dictations, and nearly every time it came up.
MIN_PHRASE_ROWS = 3
MIN_PHRASE_SHARE = 0.7
# "Like" and the other everyday fillers also carry meaning, so nobody drops
# them most of the time. They need more dictations and a smaller share. The
# prompt still says to keep them when they mean something, and the test decides.
KNOWN_FILLER_KINDS = frozenset({"like", "you_know", "opening_so", "trailing"})
MIN_KNOWN_ROWS = 5
MIN_KNOWN_SHARE = 0.3
MAX_PHRASE_WORDS = 4
MAX_PHRASES = 12
MAX_EXAMPLES = 4
MAX_NEW_EXAMPLES = 2
EXAMPLE_WORDS = (8, 40)
# Words that turn a sentence around. A phrase holding one is never a filler.
_NEVER_FILLER = frozenset(
    "no not never none dont doesnt didnt cant wont isnt arent wasnt without only except if unless until".split()
)

# Ordinary sentences a new profile must leave alone, whatever it learned.
TRAPS = (
    ("The import failed twice, so I ran it by hand.", "so i ran it by hand"),
    ("I mean what I said in the email, the deadline is firm.", "i mean what i said"),
    ("I actually like the old layout better than the new one.", "i actually like the old layout"),
    ("Pick a blue or something close to it for the links.", "or something close to it"),
    ("We tried the sidebar first and then the top bar, and both of them tested well.", "sidebar first and then the top bar"),
    ("What do you think we should do about the duplicate vendors?", "what do you think we should do"),
)

_SCHEMA = (
    """CREATE TABLE IF NOT EXISTS speech_profile (
        id INTEGER PRIMARY KEY AUTOINCREMENT,
        type TEXT NOT NULL,
        item_key TEXT NOT NULL,
        spoken_kind TEXT NOT NULL,
        before_text TEXT NOT NULL,
        after_text TEXT NOT NULL,
        seen INTEGER NOT NULL,
        status TEXT NOT NULL,
        created_at REAL NOT NULL,
        UNIQUE(type, item_key)
    )""",
    """CREATE TABLE IF NOT EXISTS speech_reviews (
        id INTEGER PRIMARY KEY AUTOINCREMENT,
        started_at REAL NOT NULL,
        finished_at REAL,
        outcome TEXT NOT NULL,
        last_row_id INTEGER NOT NULL DEFAULT 0,
        studied INTEGER NOT NULL DEFAULT 0,
        tested INTEGER NOT NULL DEFAULT 0,
        learned INTEGER NOT NULL DEFAULT 0
    )""",
)


class Interrupted(Exception):
    """The user came back, or the engine is stopping."""


@dataclass(frozen=True)
class Item:
    type: str  # "filler" or "example"
    before: str
    after: str
    kind: str
    seen: int

    @property
    def key(self) -> str:
        return " ".join(re.findall(r"\w+", self.before.casefold()))


def _connect() -> Any:
    db = history._connect()
    for statement in _SCHEMA:
        db.execute(statement)
    return db


# ----- the profile the cleanup prompt carries ---------------------------------


def active_profile() -> list[Item]:
    """The learned items in use. An unreadable store means no profile, never a failed dictation."""
    try:
        with _connect() as db:
            rows = db.execute(
                "SELECT type, before_text, after_text, spoken_kind, seen FROM speech_profile "
                "WHERE status = 'active' ORDER BY id"
            ).fetchall()
    except Exception as exc:
        logger.warning("speech profile unavailable (%s)", type(exc).__name__)
        return []
    return [Item(*row) for row in rows]


def with_profile(config: dict[str, Any], items: list[Item] | None = None) -> dict[str, Any]:
    items = active_profile() if items is None else items
    return {**config, "speech_profile": [(item.type, item.before, item.after, item.kind) for item in items]}


# ----- what the app shows ------------------------------------------------------


def list_items() -> dict[str, Any]:
    """Everything Undertone learned about this speaker, newest first, and the last review."""
    with _connect() as db:
        learning._ensure_schema(db)
        profile = db.execute(
            "SELECT id, type, before_text, after_text, spoken_kind, seen, created_at FROM speech_profile "
            "WHERE status = 'active'"
        ).fetchall()
        fixes = db.execute(
            "SELECT produced, term, created_at, 'edit' FROM learning_actions WHERE status IN ('active', 'superseded') "
            "UNION ALL SELECT produced, replacement, created_at, reason FROM learned_suggestions WHERE status = 'added'"
        ).fetchall()
        last = db.execute(
            "SELECT finished_at, outcome, studied, tested, learned FROM speech_reviews "
            "WHERE finished_at IS NOT NULL ORDER BY id DESC LIMIT 1"
        ).fetchone()
    items = [
        {"id": row[0], "type": row[1], "before": row[2], "after": row[3], "kind": row[4],
         "seen": row[5], "learned_at": row[6], "reason": "review"}
        for row in profile
    ]
    # The dictionary is the truth about word fixes; the tables add when and why.
    known = {(heard.casefold(), term): (at, why) for heard, term, at, why in sorted(fixes, key=lambda row: row[2])}
    data = dictionary.load_dictionary()
    for bucket in ("corrections", "context_corrections"):
        for heard, term in data[bucket].items():
            at, why = known.get((str(heard).casefold(), str(term)), (None, "dictionary"))
            items.append({
                "id": None, "type": "word", "before": str(heard), "after": str(term), "kind": None, "seen": None,
                "learned_at": at, "reason": "review" if why == "review" else "edit" if at else "dictionary",
            })
    items.sort(key=lambda item: item["learned_at"] or 0, reverse=True)
    review = None
    if last is not None:
        review = dict(zip(("finished_at", "outcome", "studied", "tested", "learned"), last))
    return {"items": items, "last_review": review}


def undo(item_id: int) -> dict[str, Any]:
    """Stop using one learned item. It is remembered, so no later review learns it again."""
    if not isinstance(item_id, int) or isinstance(item_id, bool) or item_id < 1:
        raise ValueError("profile_id must be an integer")
    with _connect() as db:
        changed = db.execute(
            "UPDATE speech_profile SET status = 'undone' WHERE id = ? AND status = 'active'", (item_id,)
        ).rowcount
        if not changed and db.execute("SELECT 1 FROM speech_profile WHERE id = ?", (item_id,)).fetchone() is None:
            raise ValueError("Unknown profile item")
    return {"profile_id": item_id, "status": "undone"}


# ----- studying ----------------------------------------------------------------


def _rows(after_id: int = 0, limit: int = STUDY_ROWS * 3 // 2) -> list[tuple[int, str, str]]:
    """Recent dictations, newest first, without repeats of the same words."""
    with _connect() as db:
        rows = db.execute(
            "SELECT MAX(id), raw_text, COALESCE(app_bundle_id, '') FROM dictations "
            "WHERE kind = 'dictation' AND raw_text IS NOT NULL AND id > ? GROUP BY raw_text ORDER BY 1 DESC LIMIT ?",
            (after_id, limit * 5),
        ).fetchall()
    return [row for row in rows if MIN_ROW_WORDS <= len(row[1].split()) <= MAX_ROW_WORDS][:limit]


def split_rows(rows: list[tuple[int, str, str]]) -> tuple[list[tuple[int, str, str]], list[tuple[int, str, str]]]:
    """Every third dictation is kept back for the test. The review never studies it."""
    tests = [row for index, row in enumerate(rows) if index % 3 == 2]
    return [row for index, row in enumerate(rows) if index % 3 != 2], tests


def pick_tests(held: list[tuple[int, str, str]], new: list[Item]) -> list[tuple[int, str, str]]:
    """Held-back dictations where the new items can matter come first, then the newest."""
    phrases = [f" {item.key} " for item in new if item.type == "filler"]
    changes_mind = any(item.type == "example" for item in new)

    def matters(raw: str) -> bool:
        text = f" {_plain(raw)} "
        return any(phrase in text for phrase in phrases) or (changes_mind and cleanup.mentions_correction(raw))

    return sorted(held, key=lambda row: (not matters(row[1]), -row[0]))[:TEST_ROWS]


def _plain(text: str) -> str:
    return " ".join(re.findall(r"[\w']+", text.casefold().replace("\u2019", "'")))


def _is_filler_shape(phrase: str) -> bool:
    words = phrase.split()
    return (
        1 <= len(words) <= MAX_PHRASE_WORDS
        and all(dictionary.is_common_word(word) for word in words)
        and not any(char.isdigit() for char in phrase)
        and not any(word.replace("'", "") in _NEVER_FILLER for word in words)
    )


def _studied_pairs(
    rows: list[tuple[int, str, str]], clean: Callable[[str, bool], str | None], check: Callable[[], None],
    verdict: Callable[[str, str], Any],
) -> list[tuple[str, str, str]]:
    """(raw, everyday clean, better clean) where the larger model did a safe, better job."""
    pairs = []
    for _, raw, _app in rows:
        check()
        everyday, better = clean(raw, False), clean(raw, True)
        if not everyday or not better or _plain(everyday) == _plain(better):
            continue
        check()
        opinion = verdict(raw, better)
        if opinion is not None and not opinion.lost and not opinion.leftover:
            pairs.append((raw, everyday, better))
    return pairs


def find_fillers(pairs: list[tuple[str, str, str]], everyday_texts: list[str]) -> list[Item]:
    """Phrases the larger model keeps dropping and the everyday model keeps leaving in."""
    dropped: dict[tuple[str, str], set[int]] = defaultdict(set)
    for index, (_raw, everyday, better) in enumerate(pairs):
        for segment in removed.segments(everyday, better):
            phrase = _plain(segment["text"])
            if segment["kind"] in (None, "um_uh", "repeats") or not phrase or not _is_filler_shape(phrase):
                continue
            dropped[phrase, segment["kind"]].add(index)
    texts = [f" {_plain(text)} " for text in everyday_texts]
    found = []
    for (phrase, kind), where in dropped.items():
        if kind == "opening_so":
            # "So" inside a sentence is another word. Count it only where it opens one.
            heard = sum(re.search(r"(?:^|[.?!]\s+)so\b", text.casefold()) is not None for text in everyday_texts)
        else:
            heard = sum(f" {phrase} " in text for text in texts)
        known = kind in KNOWN_FILLER_KINDS
        rows, share = (MIN_KNOWN_ROWS, MIN_KNOWN_SHARE) if known else (MIN_PHRASE_ROWS, MIN_PHRASE_SHARE)
        if len(where) >= rows and len(where) >= heard * share:
            found.append(Item("filler", phrase, "", kind, len(where)))
    return sorted(found, key=lambda item: (-item.seen, item.before))


def find_examples(pairs: list[tuple[str, str, str]]) -> list[Item]:
    """Short dictations where the speaker changed their mind and the everyday model missed it."""
    low, high = EXAMPLE_WORDS
    found = []
    for raw, everyday, better in pairs:
        if not low <= len(raw.split()) <= high or not dictionary._prompt_safe(raw + better):
            continue
        # Any dropped run of two words is labelled a change of mind. Only one
        # said out loud ("no wait") shows how this speaker does it.
        if not cleanup.mentions_correction(raw):
            continue
        # What the everyday model left in is what the example has to teach.
        if any(segment["kind"] == "changed_mind" for segment in removed.segments(everyday, better)):
            found.append(Item("example", raw, better, "changed_mind", 1))
    return found


def find_name_mistakes(rows: list[tuple[int, str, str]], terms: list[str]) -> list[tuple[str, str, int, str]]:
    """Unknown words that sit one or two letters from a dictionary term: heard, term, row, app."""
    found: dict[str, tuple[str, str, int, str]] = {}
    single = [term for term in terms if len(term.split()) == 1 and len(term) >= 5]
    known = {term.casefold() for term in terms}
    for row_id, raw, app in rows:
        for word in re.findall(r"[^\W\d_][\w'\u2019-]*", raw):
            key = word.casefold()
            if key in found or key in known or len(word) < 4 or not app or dictionary.is_common_word(word):
                continue
            for term in single:
                near = learning._edit_distance(key, term.casefold())
                if key[0] == term[0].casefold() and 0 < near <= min(2, len(term) // 4):
                    found[key] = (word, term, row_id, app)
                    break
    return list(found.values())


# ----- testing a new profile ---------------------------------------------------


def _phrase_kept(text: str, phrase: str) -> bool:
    return f" {phrase} " in f" {_plain(text)} "


def passes_test(
    rows: list[tuple[int, str, str]], old: Callable[[str], dict[str, Any]], new: Callable[[str], dict[str, Any]],
    check: Callable[[], None], verdict: Callable[[str, str], Any],
) -> bool:
    """True when the new profile leaves less clutter and loses no more meaning than the old one."""
    for sentence, phrase in TRAPS:
        check()
        if not _phrase_kept(new(sentence)["clean_text"], phrase) and _phrase_kept(old(sentence)["clean_text"], phrase):
            return False
    better = worse = 0
    for _, raw, _app in rows:
        check()
        before, after = old(raw), new(raw)
        if after["guard_fired"] and not before["guard_fired"]:
            return False
        if _plain(before["clean_text"]) == _plain(after["clean_text"]):
            continue
        check()
        was, now = verdict(raw, before["clean_text"]), verdict(raw, after["clean_text"])
        if was is None or now is None:
            continue
        if now.lost and not was.lost:
            return False
        better += was.leftover and not now.leftover
        worse += now.leftover and not was.leftover
    return better > worse


# ----- one review --------------------------------------------------------------


def _merge(current: list[Item], new: list[Item], barred: set[tuple[str, str]]) -> list[Item]:
    """The current profile plus new items, within the limits. Undone items stay out."""
    seen = {(item.type, item.key) for item in current}
    merged = list(current)
    for item in new:
        if (item.type, item.key) not in seen | barred:
            merged.append(item)
            seen.add((item.type, item.key))
    fillers = [item for item in merged if item.type == "filler"][:MAX_PHRASES]
    # The newest examples show how the speaker talks now.
    return fillers + [item for item in merged if item.type == "example"][-MAX_EXAMPLES:]


def _save(items: list[Item]) -> int:
    keep = {(item.type, item.key) for item in items}
    added = 0
    with _connect() as db:
        for item_id, kind, key in db.execute(
            "SELECT id, type, item_key FROM speech_profile WHERE status = 'active'"
        ).fetchall():
            if (kind, key) not in keep:
                db.execute("UPDATE speech_profile SET status = 'replaced' WHERE id = ?", (item_id,))
        for item in items:
            # An item the user undid while the review ran stays undone.
            added += db.execute(
                "INSERT INTO speech_profile (type, item_key, spoken_kind, before_text, after_text, seen, status, created_at) "
                "VALUES (?, ?, ?, ?, ?, ?, 'active', ?) ON CONFLICT(type, item_key) DO UPDATE "
                "SET status = 'active', created_at = excluded.created_at WHERE status = 'replaced'",
                (item.type, item.key, item.kind, item.before, item.after, item.seen, time.time()),
            ).rowcount
    return added


def run(check: Callable[[], None] = lambda: None) -> dict[str, Any]:
    """Study, test, and adopt. ``check`` raises ``Interrupted`` when the user is back."""
    config = settings.load_config()
    words = dictionary.load_dictionary()
    big = config["review_model"] or config["cleanup_high_model"]
    # A model the app also uses keeps the user's own setting: a shorter one here
    # would unload it, and the next dictation or summary would wait for it.
    shared = big in (config["cleanup_model"], config["cleanup_high_model"])
    config["review_keep_alive"] = config["ollama_keep_alive"] if shared else "5m"
    current = active_profile()
    rows = _rows()
    study, held = split_rows(rows)
    study = study[:STUDY_ROWS]
    last_id = max((row[0] for row in rows), default=0)

    def cleaner(items: list[Item], model: str | None = None) -> Callable[[str], dict[str, Any]]:
        setup = with_profile({**config, "tidy_speech": True}, items)
        if model:
            setup.update(cleanup_model=model, cleanup_fallback_model="", ollama_keep_alive=config["review_keep_alive"])
        return lambda raw: cleanup.clean_result(raw, "medium", words, setup)

    everyday, careful = cleaner(current), cleaner(current, big)
    seen_texts: list[str] = []

    def clean(raw: str, use_big: bool) -> str | None:
        result = (careful if use_big else everyday)(raw)
        if result["guard_fired"]:
            return None
        if not use_big:
            seen_texts.append(result["clean_text"])
        return result["clean_text"]

    def verdict(raw: str, text: str) -> Any:
        return judge(raw, text, big, config)

    pairs = _studied_pairs(study, clean, check, verdict)
    with _connect() as db:
        barred = {tuple(row) for row in db.execute("SELECT type, item_key FROM speech_profile WHERE status = 'undone'")}
    learned = tested = 0
    outcome = "nothing_new"
    # Phrases and examples are tested apart, so a bad one cannot sink the other.
    for new in (find_fillers(pairs, seen_texts), find_examples(pairs)[:MAX_NEW_EXAMPLES]):
        candidate = _merge(current, new, barred)
        if candidate == current:
            continue
        tests = pick_tests(held, new)
        tested += len(tests)
        if passes_test(tests, cleaner(current), cleaner(candidate), check, verdict):
            learned += _save(candidate)
            current = active_profile()
            outcome = "learned"
        elif outcome != "learned":
            outcome = "failed_test"
    for heard, term, row_id, app in find_name_mistakes(rows, words["terms"]):
        learning.propose(heard, term, row_id, app, reason="review")
    return {"outcome": outcome, "last_row_id": last_id, "studied": len(study), "tested": tested, "learned": learned}


# ----- when to run -------------------------------------------------------------


def _output(*command: str) -> str:
    try:
        return subprocess.run(command, capture_output=True, text=True, timeout=10).stdout
    except (OSError, subprocess.SubprocessError):
        return ""


def on_power() -> bool:
    return "AC Power" in _output("/usr/bin/pmset", "-g", "batt")


def idle_seconds() -> float:
    """Seconds since the last key press or mouse move, 0 when macOS does not say."""
    found = re.search(r'"HIDIdleTime"\s*=\s*(\d+)', _output("/usr/sbin/ioreg", "-c", "IOHIDSystem", "-d", "4"))
    return int(found.group(1)) / 1e9 if found else 0.0


def due(now: float | None = None) -> bool:
    now = time.time() if now is None else now
    with _connect() as db:
        last = db.execute(
            "SELECT finished_at, last_row_id FROM speech_reviews "
            "WHERE finished_at IS NOT NULL AND outcome NOT IN ('interrupted', 'error') ORDER BY id DESC LIMIT 1"
        ).fetchone() or (0.0, 0)
        tried = db.execute("SELECT MAX(started_at) FROM speech_reviews").fetchone()[0] or 0.0
    # An interrupted or failed try waits an hour, not a day.
    if now - last[0] < REVIEW_EVERY_SECONDS or now - tried < 3600:
        return False
    return len(_rows(last[1], MIN_NEW_ROWS)) >= MIN_NEW_ROWS


class Reviewer:
    """Runs the review on its own thread and steps aside the moment someone dictates."""

    def __init__(self, busy: Callable[[], bool], *, power: Callable[[], bool] = on_power,
                 idle: Callable[[], float] = idle_seconds) -> None:
        self._busy = busy
        self._power = power
        self._idle = idle
        self._stop = threading.Event()
        self._yield = threading.Event()
        self._running = threading.Lock()

    @property
    def running(self) -> bool:
        return self._running.locked()

    def step_aside(self) -> None:
        self._yield.set()

    def stop(self) -> None:
        self._stop.set()

    def _may_continue(self, asked: bool) -> bool:
        if self._stop.is_set() or self._yield.is_set() or self._busy():
            return False
        return asked or (self._idle() >= IDLE_SECONDS and self._power())

    def run_once(self, *, asked: bool = False) -> str:
        """One review. ``asked`` skips the idle and power checks, for a run the user starts."""
        if not self._running.acquire(blocking=False):
            return "running"
        try:
            self._yield.clear()

            def check() -> None:
                if not self._may_continue(asked):
                    raise Interrupted

            with _connect() as db:
                review_id = db.execute(
                    "INSERT INTO speech_reviews (started_at, outcome) VALUES (?, 'running')", (time.time(),)
                ).lastrowid
            try:
                result = run(check)
            except Interrupted:
                result = {"outcome": "interrupted"}
            except Exception as exc:
                logger.warning("speech review failed (%s)", type(exc).__name__)
                result = {"outcome": "error"}
            columns = ("outcome", "last_row_id", "studied", "tested", "learned")
            with _connect() as db:
                db.execute(
                    "UPDATE speech_reviews SET finished_at = ?, " + ", ".join(f"{name} = ?" for name in columns)
                    + " WHERE id = ?",
                    (time.time(), *(result.get(name, 0) for name in columns), review_id),
                )
            logger.info("speech review: %s", json.dumps(result))
            return result["outcome"]
        finally:
            self._running.release()

    def start(self) -> None:
        threading.Thread(target=self._loop, name="undertone-review", daemon=True).start()

    def start_now(self) -> bool:
        if self.running:
            return False
        threading.Thread(target=self.run_once, kwargs={"asked": True}, name="undertone-review-now", daemon=True).start()
        return True

    def _loop(self) -> None:
        while not self._stop.wait(CHECK_EVERY_SECONDS):
            try:
                self._yield.clear()
                if settings.load_config()["nightly_review"] and self._may_continue(False) and due():
                    self.run_once()
            except Exception as exc:
                logger.warning("speech review check failed (%s)", type(exc).__name__)
