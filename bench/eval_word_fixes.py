"""Score the word-fix loop: fix a word once, and the next dictation comes out right.

Each case in bench/word_fix_cases.json is one fix a user makes after a
dictation. The eval drives the engine's real learning call, then replays later
dictations through the real cleanup path and checks three things:

  noticed   the engine accepts the fix as something it can learn
  sticks    a later dictation with the same mishearing now has the fixed word
  no harm   an unrelated later dictation is left alone

`sticks` is measured with the fixed word in the dictionary whether or not the
fix was noticed (a missed fix is added by hand, as in Settings), so it shows
the most the dictionary can do. `before` is the same dictations with nothing
learned. Runs the real local Ollama model; the cases are synthetic, so text
may print.

    PYTHONPATH=engine .venv/bin/python bench/eval_word_fixes.py
    PYTHONPATH=engine .venv/bin/python bench/eval_word_fixes.py --level high --json /tmp/word-fixes.json

With --history the cases are your own past fixes, read from the history
database without changing it: each dictation you corrected is cleaned again
with your current dictionary. That text is private, so this mode prints ids and
counts only.

    PYTHONPATH=engine .venv/bin/python bench/eval_word_fixes.py --history ~/.undertone/history.sqlite
"""
from __future__ import annotations

import argparse
import json
import re
import sqlite3
import sys
import tempfile
from collections import defaultdict
from collections.abc import Iterator
from contextlib import closing, contextmanager
from pathlib import Path
from typing import Any
from unittest.mock import patch
from urllib.parse import quote

import yaml

ENGINE_DIR = Path(__file__).resolve().parents[1] / "engine"
if str(ENGINE_DIR) not in sys.path:
    sys.path.insert(0, str(ENGINE_DIR))

from undertone import config as settings
from undertone import dictionary, history, learning
from undertone.cleanup import DEFAULT_OLLAMA_URL, _call_ollama, clean_result
from undertone.stt import restore_sound_alikes

CASES = Path(__file__).with_name("word_fix_cases.json")
APP = "com.example.editor"
LENGTHS = ("long", "short")
# Replays where cleanup gave up and typed the raw text. Any of these means the
# run measured the fallback, not the model.
GUARD_FIRES: list[int] = []


def has_phrase(text: str, phrase: str, *, exact_case: bool) -> bool:
    """True when `phrase` appears in `text` as whole words."""
    flags = 0 if exact_case else re.IGNORECASE
    return re.search(rf"(?<![\w']){re.escape(phrase)}(?![\w'])", text, flags) is not None


def fix_applied(output: str, produced: str, fix: str) -> bool:
    """The fixed word is there, spelled as the user spelled it, and the old one is gone."""
    case_only = produced.casefold() == fix.casefold()
    return has_phrase(output, fix, exact_case=True) and not has_phrase(output, produced, exact_case=case_only)


def left_alone(output: str, keep: list[str], fix: str) -> bool:
    """An unrelated dictation keeps its own words and does not gain the learned word."""
    return all(has_phrase(output, phrase, exact_case=False) for phrase in keep) and not has_phrase(
        output, fix, exact_case=False
    )


@contextmanager
def isolated_store() -> Iterator[Path]:
    """Point the engine's history and dictionary at an empty temporary folder."""
    with tempfile.TemporaryDirectory() as folder:
        root = Path(folder)
        with (
            patch.object(history, "HISTORY_DIR", root),
            patch.object(history, "HISTORY_PATH", root / "history.sqlite"),
            patch.object(dictionary, "DICTIONARY_DIR", root),
            patch.object(dictionary, "DICTIONARY_PATH", root / "dictionary.yaml"),
        ):
            yield root


def learn(produced: str, fix: str) -> tuple[bool, str]:
    """Send one fix through the engine's learning call.

    Returns whether the engine accepted it, and why not. A refused fix is
    added to the dictionary by hand so `sticks` can still be measured.
    """
    row_id = history.record(produced, produced, 0, 0, 0, 0, "type", 1.0, app_bundle_id=APP)
    try:
        learning.auto_learn(produced, fix, row_id, APP, enabled=True)
        return True, ""
    except ValueError as exc:
        learning.add_explicit_term(fix)
        return False, str(exc)


def require_model(model: str, config: dict[str, Any]) -> None:
    """Stop before scoring when the cleanup model cannot answer.

    Cleanup falls back to the raw text when its model call fails, so a model
    that is down would otherwise score as a dictionary that does nothing.
    """
    try:
        _call_ollama("Reply with the word ready.", "ready", model, config.get("ollama_url", DEFAULT_OLLAMA_URL))
    except Exception as exc:
        detail = exc.read().decode("utf-8", "replace")[:300] if hasattr(exc, "read") else str(exc)
        sys.exit(f"Cleanup model {model} did not answer, so nothing was scored.\n{type(exc).__name__}: {detail}")


def replay(raw: str, level: str, config: dict[str, Any], data: dict[str, Any]) -> str:
    """Clean one raw transcript the way the engine does after Parakeet."""
    heard = restore_sound_alikes(raw, dictionary.vocab_prompt(data))
    result = clean_result(heard, level, data, config)
    if result["guard_fired"]:
        GUARD_FIRES.append(1)
    return result["clean_text"]


def run_case(case: dict[str, Any], level: str, config: dict[str, Any]) -> dict[str, Any]:
    produced, fix = case["produced"], case["fix"]
    with isolated_store():
        nothing_learned = dictionary.load_dictionary()
        before = [replay(raw, level, config, nothing_learned) for raw in case["again"]]
        noticed, refusal = learn(produced, fix)
        learned = dictionary.load_dictionary()
        after = [replay(raw, level, config, learned) for raw in case["again"]]
        unrelated = case.get("unrelated")
        unrelated_output = replay(unrelated["raw"], level, config, learned) if unrelated else None
    row: dict[str, Any] = {"id": case["id"], "kind": case["kind"], "noticed": noticed, "refusal": refusal}
    for index, length in enumerate(LENGTHS):
        row[f"before_{length}"] = fix_applied(before[index], produced, fix)
        row[f"sticks_{length}"] = fix_applied(after[index], produced, fix)
        row[f"output_{length}"] = after[index]
    if unrelated:
        row["no_harm"] = left_alone(unrelated_output, unrelated["keep"], fix)
        row["output_unrelated"] = unrelated_output
    return row


def history_cases(path: Path) -> list[dict[str, Any]]:
    """Past fixes from a real history database, opened read-only."""
    uri = "file:" + quote(str(path.resolve()), safe="/") + "?mode=ro"
    cases: list[dict[str, Any]] = []
    with closing(sqlite3.connect(uri, uri=True)) as db:
        tables = {row[0] for row in db.execute("SELECT name FROM sqlite_master WHERE type = 'table'")}
        queries = {
            "learned": """SELECT a.id, a.produced, a.term, d.raw_text FROM learning_actions a
                          JOIN dictations d ON d.id = a.row_id
                          WHERE a.status IN ('active', 'superseded')""",
            "suggested": """SELECT s.id, s.produced, s.replacement, d.raw_text FROM learned_suggestions s
                            JOIN dictations d ON d.id = s.row_id
                            WHERE s.status IN ('pending', 'added')""",
        }
        for kind, query in queries.items():
            table = "learning_actions" if kind == "learned" else "learned_suggestions"
            if table not in tables:
                continue
            for fix_id, produced, fix, raw in db.execute(query):
                if raw and raw.strip():
                    cases.append({"id": f"{kind}-{fix_id}", "kind": kind, "produced": produced, "fix": fix, "raw": raw})
    return cases


def run_history(cases: list[dict[str, Any]], level: str, config: dict[str, Any], data: dict[str, Any]) -> list[dict[str, Any]]:
    """Clean each corrected dictation again. Rows carry no transcript text."""
    return [
        {
            "id": case["id"],
            "kind": case["kind"],
            "sticks": fix_applied(replay(case["raw"], level, config, data), case["produced"], case["fix"]),
        }
        for case in cases
    ]


def summarize(rows: list[dict[str, Any]]) -> dict[str, dict[str, list[int]]]:
    """Passed and total per check, for each kind and for `all`."""
    summary: dict[str, dict[str, list[int]]] = defaultdict(lambda: defaultdict(lambda: [0, 0]))
    for row in rows:
        checks = {key: value for key, value in row.items() if isinstance(value, bool)}
        for length in LENGTHS:
            if f"sticks_{length}" in row:
                checks[f"whole_loop_{length}"] = row["noticed"] and row[f"sticks_{length}"]
        for kind in (row["kind"], "all"):
            for check, passed in checks.items():
                summary[kind][check][0] += int(passed)
                summary[kind][check][1] += 1
    return {kind: dict(checks) for kind, checks in summary.items()}


def print_summary(summary: dict[str, dict[str, list[int]]], checks: list[str]) -> None:
    print(f"\n{'':10s}" + "".join(f"{check:>18s}" for check in checks))
    for kind in [*sorted(kind for kind in summary if kind != "all"), "all"]:
        cells = []
        for check in checks:
            passed, total = summary[kind].get(check, [0, 0])
            cells.append(f"{f'{passed}/{total}' if total else '-':>18s}")
        print(f"{kind:10s}" + "".join(cells))


def main() -> None:
    parser = argparse.ArgumentParser()
    parser.add_argument("--level", choices=["none", "light", "medium", "high"], default="medium")
    parser.add_argument("--model", default=None, help="override the cleanup model for this level")
    parser.add_argument("--history", type=Path, default=None, help="score your own past fixes from this history database")
    parser.add_argument("--dictionary", type=Path, default=dictionary.DICTIONARY_PATH, help="dictionary used with --history")
    parser.add_argument("--json", default=None, help="write per-case results here")
    parser.add_argument("--quiet", action="store_true", help="print failures only")
    args = parser.parse_args()

    config = dict(settings.DEFAULTS)
    if args.model:
        config["cleanup_high_model" if args.level == "high" else "cleanup_model"] = args.model
    model = config["cleanup_high_model"] if args.level == "high" else config["cleanup_model"]
    if args.level in ("medium", "high"):
        require_model(model, config)

    if args.history:
        loaded = yaml.safe_load(args.dictionary.read_text()) or {}
        data = {"terms": list(loaded.get("terms") or []), "replacements": dict(loaded.get("replacements") or {})}
        rows = run_history(history_cases(args.history), args.level, config, data)
        for row in rows:
            if not args.quiet or not row["sticks"]:
                print(f"{'PASS' if row['sticks'] else 'FAIL'} {row['id']}")
        checks = ["sticks"]
    else:
        cases = json.loads(CASES.read_text())["cases"]
        rows = []
        for case in cases:
            row = run_case(case, args.level, config)
            rows.append(row)
            passed = row["noticed"] and row["sticks_long"] and row["sticks_short"] and row.get("no_harm", True)
            if not args.quiet or not passed:
                print(f"{'PASS' if passed else 'FAIL'} {case['id']:17s} {case['produced']} -> {case['fix']}")
                if not row["noticed"]:
                    print(f"     not noticed: {row['refusal']}")
                for length in LENGTHS:
                    if not row[f"sticks_{length}"]:
                        print(f"     did not stick ({length}): {row[f'output_{length}']}")
                if row.get("no_harm") is False:
                    print(f"     changed unrelated text: {row['output_unrelated']}")
        checks = ["noticed", "before_long", "sticks_long", "before_short", "sticks_short", "whole_loop_long", "whole_loop_short", "no_harm"]

    summary = summarize(rows)
    print(f"\nlevel={args.level} model={model} cases={len(rows)} guard fires={len(GUARD_FIRES)}")
    if rows:
        print_summary(summary, checks)
    if args.json:
        Path(args.json).write_text(json.dumps({"model": model, "level": args.level, "guard_fires": len(GUARD_FIRES), "summary": summary, "rows": rows}, indent=1))


if __name__ == "__main__":
    main()
