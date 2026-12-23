from __future__ import annotations

import fcntl
from functools import lru_cache
import os
import re
import tempfile
import threading
from contextlib import contextmanager
from pathlib import Path
from typing import Any

import yaml

DICTIONARY_DIR = Path.home() / ".undertone"
DICTIONARY_PATH = DICTIONARY_DIR / "dictionary.yaml"

DEFAULT_TERMS = [
    "Undertone",
    "Obsidian",
    "Ollama",
    "Qwen",
    "Whisper",
]

DEFAULT_REPLACEMENTS = {
    "btw": "by the way",
}

# Rough cap on vocab prompt size. ~180 tokens at ~4 chars/token.
VOCAB_CHAR_CAP = 180 * 4
CONTEXT_CORRECTIONS_CHAR_CAP = VOCAB_CHAR_CAP
WORDS_PATH = Path("/usr/share/dict/words")
_COMMON_WORD_SUFFIXES = ("'s", "s", "es", "ed", "ing", "n't", "'ll", "'re", "'ve", "'d", "'m")
# Contractions whose first part is not a word on its own.
_IRREGULAR_CONTRACTIONS = frozenset({"can't", "won't", "shan't", "ain't", "y'all", "o'clock", "ma'am"})
_APOSTROPHES = str.maketrans({"\u2019": "'", "\u2018": "'", "\u02bc": "'"})
# Characters that could end the quoted pair format inside the cleanup prompt.
_PROMPT_UNSAFE = frozenset('"\\\u201c\u201d\u201e\u201f\u00ab\u00bb')

_LOCK = threading.RLock()


@lru_cache(maxsize=4)
def _load_common_words(path: Path) -> frozenset[str] | None:
    try:
        with path.open(encoding="utf-8", errors="ignore") as f:
            return frozenset(line.strip().lower() for line in f if line.strip())
    except OSError:
        return None


def is_common_word(phrase: str, *, inflected: bool = True) -> bool:
    """True when ``phrase`` is a single common English word.

    Falls back to True for any single word if the system word list cannot be
    read, so ambiguous words stay in ``context_corrections`` rather than being
    replaced blindly. ``inflected=False`` counts the exact word only, not a
    word plus an ending: the list is large, and "macos" is "maco" plus "s".
    """
    parts = phrase.strip().split()
    if len(parts) != 1:
        return False
    words = _load_common_words(WORDS_PATH)
    if words is None:
        return True
    word = parts[0].lower().translate(_APOSTROPHES)
    if word in words or word in _IRREGULAR_CONTRACTIONS:
        return True
    if not inflected:
        return False
    for suffix in _COMMON_WORD_SUFFIXES:
        if word.endswith(suffix) and len(word) > len(suffix):
            if word[: -len(suffix)] in words:
                return True
    return False


@contextmanager
def _dictionary_lock():
    """Serialize complete dictionary transactions across threads and processes."""
    with _LOCK:
        DICTIONARY_PATH.parent.mkdir(parents=True, exist_ok=True)
        lock_path = DICTIONARY_PATH.with_name(DICTIONARY_PATH.name + ".lock")
        with lock_path.open("a") as lock_file:
            lock_path.chmod(0o600)
            fcntl.flock(lock_file.fileno(), fcntl.LOCK_EX)
            try:
                yield
            finally:
                fcntl.flock(lock_file.fileno(), fcntl.LOCK_UN)


def _write_defaults() -> None:
    data = {
        "terms": DEFAULT_TERMS,
        "replacements": DEFAULT_REPLACEMENTS,
        "corrections": {},
        "context_corrections": {},
    }
    _save_dictionary(data)


def _save_dictionary(data: dict[str, Any]) -> None:
    DICTIONARY_PATH.parent.mkdir(parents=True, exist_ok=True)
    temporary: Path | None = None
    try:
        with tempfile.NamedTemporaryFile(
            mode="w",
            dir=DICTIONARY_PATH.parent,
            prefix=f".{DICTIONARY_PATH.name}.",
            suffix=".tmp",
            delete=False,
        ) as file:
            temporary = Path(file.name)
            yaml.safe_dump(data, file, sort_keys=False)
            file.flush()
            os.fsync(file.fileno())
        temporary.chmod(0o600)
        temporary.replace(DICTIONARY_PATH)
    finally:
        if temporary is not None:
            temporary.unlink(missing_ok=True)


def _load_dictionary() -> dict[str, Any]:
    if not DICTIONARY_PATH.exists():
        _write_defaults()
        return {
            "terms": list(DEFAULT_TERMS),
            "replacements": dict(DEFAULT_REPLACEMENTS),
            "corrections": {},
            "context_corrections": {},
        }

    with DICTIONARY_PATH.open() as f:
        loaded = yaml.safe_load(f) or {}

    terms = loaded.get("terms") or []
    replacements = loaded.get("replacements") or {}
    corrections = loaded.get("corrections") or {}
    context_corrections = loaded.get("context_corrections") or {}
    return {
        "terms": list(terms),
        "replacements": dict(replacements),
        "corrections": dict(corrections),
        "context_corrections": dict(context_corrections),
    }


def load_dictionary() -> dict[str, Any]:
    with _dictionary_lock():
        return _load_dictionary()


def save_dictionary(data: dict[str, Any]) -> None:
    with _dictionary_lock():
        _save_dictionary(data)


def add_term(term: str, heard: str | None = None, *, replace_pair: bool = True) -> dict[str, Any]:
    """Add a term. With ``heard``, save the ``heard -> term`` pair in the same write.

    One write means an interruption leaves both or neither. ``replace_pair=False``
    keeps a pair that already sends ``heard`` to a different term.
    """
    with _dictionary_lock():
        data = _load_dictionary()
        terms = data["terms"]
        # Most-recently-used first: drop any existing occurrence, then prepend.
        terms = [t for t in terms if t.casefold() != term.casefold()]
        terms.insert(0, term)
        data["terms"] = terms
        if heard is not None:
            _put_correction(data, heard, term, replace=replace_pair)
        _save_dictionary(data)
        return data


def _drop_correction_if_matches(data: dict[str, Any], heard: str, term: str) -> bool:
    heard_key = heard.strip().casefold()
    term_key = term.strip().casefold()
    changed = False
    for bucket in ("corrections", "context_corrections"):
        kept: dict[str, str] = {}
        for key, value in data[bucket].items():
            if str(key).casefold() == heard_key and str(value).casefold() == term_key:
                changed = True
            else:
                kept[key] = value
        data[bucket] = kept
    return changed


def _drop_corrections_for_term(data: dict[str, Any], term: str) -> bool:
    term_key = term.strip().casefold()
    changed = False
    for bucket in ("corrections", "context_corrections"):
        kept: dict[str, str] = {}
        for key, value in data[bucket].items():
            if str(value).casefold() == term_key:
                changed = True
            else:
                kept[key] = value
        data[bucket] = kept
    return changed


def remove_term(term: str) -> dict[str, Any]:
    """Remove every case-insensitive occurrence of one vocabulary term and its pairs."""
    with _dictionary_lock():
        data = _load_dictionary()
        data["terms"] = [existing for existing in data["terms"] if existing.casefold() != term.casefold()]
        _drop_corrections_for_term(data, term)
        _save_dictionary(data)
        return data


def remove_unique_term(term: str, *, heard: str | None = None) -> str:
    """Remove one uniquely matching term and report what happened atomically."""
    term_key = term.casefold()
    with _dictionary_lock():
        data = _load_dictionary()
        matches = [existing for existing in data["terms"] if existing.casefold() == term_key]
        changed = _drop_correction_if_matches(data, heard, term) if heard is not None else False
        if not matches:
            if changed:
                _save_dictionary(data)
            return "absent"
        if len(matches) != 1:
            if changed:
                _save_dictionary(data)
            return "preserved"
        data["terms"] = [existing for existing in data["terms"] if existing.casefold() != term_key]
        _save_dictionary(data)
        return "removed"


def _put_correction(data: dict[str, Any], heard: str, term: str, *, replace: bool = True) -> None:
    """Put one ``heard -> term`` pair into loaded dictionary data."""
    heard = heard.strip()
    term = term.strip()
    if not heard or not term:
        return
    heard_key = heard.casefold()
    if heard_key == term.casefold():
        # A capitals-only fix needs no pair: term casing already rewrites
        # every casing of a known term.
        return
    if not replace:
        for bucket in ("corrections", "context_corrections"):
            for key, value in data[bucket].items():
                if str(key).casefold() == heard_key and str(value).casefold() != term.casefold():
                    return
    bucket = "context_corrections" if is_common_word(heard) else "corrections"
    other = "corrections" if bucket == "context_corrections" else "context_corrections"
    data[other] = {
        key: value for key, value in data[other].items() if str(key).casefold() != heard_key
    }
    # Most-recently-learned first, matching add_term's prompt cap behavior.
    updated = {heard: term}
    for key, value in data[bucket].items():
        if str(key).casefold() != heard_key:
            updated[key] = value
    data[bucket] = updated


def set_correction(heard: str, term: str) -> dict[str, Any]:
    """Save a learned ``heard -> term`` pair in ``corrections`` or ``context_corrections``."""
    with _dictionary_lock():
        data = _load_dictionary()
        _put_correction(data, heard, term)
        _save_dictionary(data)
        return data


def remove_correction(heard: str, term: str) -> dict[str, Any]:
    """Remove one learned pair if it still points to ``term``."""
    with _dictionary_lock():
        data = _load_dictionary()
        if _drop_correction_if_matches(data, heard, term):
            _save_dictionary(data)
        return data


def set_replacement(phrase: str, replacement: str) -> dict[str, Any]:
    with _dictionary_lock():
        data = _load_dictionary()
        data["replacements"][phrase] = replacement
        _save_dictionary(data)
        return data


def remove_replacement(phrase: str) -> dict[str, Any]:
    """Remove one shortcut by its phrase, in any case. An unknown phrase changes nothing."""
    with _dictionary_lock():
        data = _load_dictionary()
        key = phrase.strip().casefold()
        kept = {name: text for name, text in data["replacements"].items() if str(name).strip().casefold() != key}
        if len(kept) != len(data["replacements"]):
            data["replacements"] = kept
            _save_dictionary(data)
        return data


def vocab_prompt(dictionary: dict[str, Any] | None = None) -> str:
    dictionary = load_dictionary() if dictionary is None else dictionary
    terms = dictionary.get("terms", [])
    joined = ""
    for term in terms:
        candidate = f"{joined}, {term}" if joined else term
        if len(candidate) > VOCAB_CHAR_CAP:
            break
        joined = candidate
    return joined


def _prompt_safe(value: str) -> bool:
    return all(char.isprintable() and char not in _PROMPT_UNSAFE for char in value)


def prompt_context_pairs(dictionary: dict[str, Any] | None = None) -> list[tuple[str, str]]:
    """The learned common-word pairs the cleanup prompt carries, bounded in length.

    Routing a short dictation to the model uses this same list, so a model call
    is never spent on a pair the prompt left out. A pair with a quote, a
    backslash or a non-printing character could end the quoted format inside
    the prompt, so it is left out.
    """
    dictionary = load_dictionary() if dictionary is None else dictionary
    entries = dictionary.get("context_corrections") or {}
    pairs: list[tuple[str, str]] = []
    length = 0
    for heard, term in entries.items():
        heard_str = str(heard).strip()
        term_str = str(term).strip()
        if not heard_str or not term_str:
            continue
        if not _prompt_safe(heard_str) or not _prompt_safe(term_str):
            continue
        item = _pair_item(heard_str, term_str)
        length += len(item) + (2 if pairs else 0)
        if length > CONTEXT_CORRECTIONS_CHAR_CAP:
            break
        pairs.append((heard_str, term_str))
    return pairs


def _pair_item(heard: str, term: str) -> str:
    return f'"{heard}" -> "{term}"'


def context_corrections_prompt(dictionary: dict[str, Any] | None = None) -> str:
    """Format learned common-word pairs for the cleanup prompt, bounded in length."""
    return ", ".join(_pair_item(heard, term) for heard, term in prompt_context_pairs(dictionary))


def apply_replacements(text: str, dictionary: dict[str, Any] | None = None) -> str:
    dictionary = load_dictionary() if dictionary is None else dictionary
    replacements = dictionary.get("replacements", {})
    for phrase, replacement in replacements.items():
        pattern = re.compile(rf"(?<!\w){re.escape(phrase)}(?!\w)", re.IGNORECASE)
        text = pattern.sub(lambda match: replacement, text)
    return text


@lru_cache(maxsize=8)
def _corrections_matcher(pairs: tuple[tuple[str, str], ...]) -> tuple[re.Pattern[str], tuple[str, ...]] | None:
    ordered = sorted((pair for pair in pairs if pair[0]), key=lambda pair: len(pair[0]), reverse=True)
    if not ordered:
        return None
    # One group per phrase, longest first, so the match says which pair it is.
    alternatives = "|".join(f"({re.escape(phrase)})" for phrase, _term in ordered)
    pattern = re.compile(rf"(?<!\w)(?:{alternatives})(?!\w)", re.IGNORECASE)
    return pattern, tuple(term for _phrase, term in ordered)


def _replacement_spans(text: str, replacements: dict[str, Any]) -> list[tuple[int, int]]:
    """Where a replacement phrase the user wrote matches ``text``."""
    spans: list[tuple[int, int]] = []
    for phrase in replacements:
        phrase_str = str(phrase)
        if not phrase_str:
            continue
        pattern = re.compile(rf"(?<!\w){re.escape(phrase_str)}(?!\w)", re.IGNORECASE)
        spans.extend(match.span() for match in pattern.finditer(text) if match.end() > match.start())
    return spans


def apply_corrections(text: str, dictionary: dict[str, Any] | None = None) -> str:
    """Apply exact, case-insensitive, whole-phrase learned corrections.

    All pairs are matched in one pass over ``text``, so one pair never
    rewrites what another pair wrote. Text that a replacement phrase matches
    is left alone: the rule the user wrote wins over a learned pair.
    """
    dictionary = load_dictionary() if dictionary is None else dictionary
    corrections = dictionary.get("corrections") or {}
    matcher = _corrections_matcher(tuple((str(phrase), str(term)) for phrase, term in corrections.items()))
    if matcher is None:
        return text
    pattern, terms = matcher
    claimed = _replacement_spans(text, dictionary.get("replacements") or {})

    def swap(match: re.Match[str]) -> str:
        if any(start < match.end() and match.start() < end for start, end in claimed):
            return match.group(0)
        return terms[match.lastindex - 1]

    return pattern.sub(swap, text)
