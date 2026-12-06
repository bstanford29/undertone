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
counts only, refuses a model that Ollama runs on another machine, and writes
--json only to a new file.

    PYTHONPATH=engine .venv/bin/python bench/eval_word_fixes.py --history ~/.undertone/history.sqlite
"""
from __future__ import annotations

import argparse
import hashlib
import json
import re
import urllib.request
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

from undertone import cleanup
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


def fingerprint(cases: list[dict[str, Any]]) -> str:
    """A short hash of a case list. A score is only compared with a score on the same cases."""
    return hashlib.sha256(json.dumps(cases, sort_keys=True).encode("utf-8")).hexdigest()[:12]


def _words(text: str) -> list[str]:
    return re.sub(r"[^\w]+", " ", text.casefold()).split()


def left_alone(output: str, raw: str) -> bool:
    """An unrelated dictation comes out with exactly the words that went in.

    Case, punctuation and spacing may change. The cases are clean sentences,
    so any other difference is a word that learning or cleanup changed.
    """
    return _words(output) == _words(raw)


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
        status = learning.auto_learn(produced, fix, row_id, APP, enabled=True).get("status")
        refusal = "" if status == "learned" else f"learning answered {status}"
    except ValueError as exc:
        refusal = str(exc)
    if not refusal and fix not in dictionary.load_dictionary()["terms"]:
        refusal = "the fixed word did not reach the dictionary"
    if refusal:
        learning.add_explicit_term(fix)
    return not refusal, refusal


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


def require_local_model(model: str, config: dict[str, Any]) -> None:
    """Stop before any private text is sent unless Ollama runs this model on this Mac.

    A local Ollama can forward a model to another machine. It reports that as
    remote_host or remote_model on /api/show.
    """
    chat = cleanup._local_ollama_endpoint(config.get("ollama_url", DEFAULT_OLLAMA_URL))
    request = urllib.request.Request(
        chat.removesuffix("/api/chat") + "/api/show",
        json.dumps({"model": model}).encode("utf-8"),
        {"Content-Type": "application/json"},
    )
    try:
        with cleanup._ollama_opener().open(request, timeout=30) as response:
            shown = json.load(response)
    except Exception as exc:
        sys.exit(f"Could not confirm that {model} runs on this Mac ({type(exc).__name__}), so no past dictation was sent.")
    if not isinstance(shown, dict) or shown.get("remote_host") or shown.get("remote_model"):
        sys.exit(f"Ollama runs {model} on another machine, so no past dictation was sent. Pick a local model.")


def count_model_failures() -> list[int]:
    """Count cleanup's failed model calls for the rest of this process.

    Cleanup types the raw text when its model call fails, and raw text can
    still pass a case. A run with one failure has no score.
    """
    failures: list[int] = []
    real = cleanup._call_ollama

    def call(*args: Any, **kwargs: Any) -> str:
        try:
            return real(*args, **kwargs)
        except Exception:
            failures.append(1)
            raise

    cleanup._call_ollama = call
    return failures


def replay(raw: str, level: str, config: dict[str, Any], data: dict[str, Any]) -> tuple[str, bool]:
    """Clean one raw transcript the way the engine does after Parakeet.

    Returns the text and whether a model wrote it. The short path and the
    `none` and `light` levels use no model, so they repeat exactly.
    """
    heard = restore_sound_alikes(raw, dictionary.vocab_prompt(data))
    result = clean_result(heard, level, data, config)
    if result["guard_fired"]:
        GUARD_FIRES.append(1)
    return result["clean_text"], result["model"] not in (None, "light")


def run_case(case: dict[str, Any], level: str, config: dict[str, Any]) -> dict[str, Any]:
    produced, fix = case["produced"], case["fix"]
    with isolated_store():
        nothing_learned = dictionary.load_dictionary()
        before = [replay(raw, level, config, nothing_learned)[0] for raw in case["again"]]
        noticed, refusal = learn(produced, fix)
        learned = dictionary.load_dictionary()
        after = [replay(raw, level, config, learned) for raw in case["again"]]
        unrelated = case.get("unrelated")
        unrelated_output = replay(unrelated["raw"], level, config, learned) if unrelated else None
    row: dict[str, Any] = {"id": case["id"], "kind": case["kind"], "noticed": noticed, "refusal": refusal}
    # Which of this case's replays a model wrote: "long", "short", "unrelated".
    row["used_model"] = [length for index, length in enumerate(LENGTHS) if after[index][1]]
    for index, length in enumerate(LENGTHS):
        row[f"before_{length}"] = fix_applied(before[index], produced, fix)
        row[f"sticks_{length}"] = fix_applied(after[index][0], produced, fix)
        row[f"output_{length}"] = after[index][0]
    if unrelated_output:
        row["no_harm"] = left_alone(unrelated_output[0], unrelated["raw"])
        row["output_unrelated"] = unrelated_output[0]
        if unrelated_output[1]:
            row["used_model"].append("unrelated")
    return row


# Which replay each check reads. `noticed` reads none: the engine's code decides it.
CHECK_REPLAY = {
    "sticks_long": "long", "whole_loop_long": "long",
    "sticks_short": "short", "whole_loop_short": "short",
    "no_harm": "unrelated",
}


def model_checks(rows: list[dict[str, Any]]) -> list[str]:
    """Checks where a model wrote at least one replay, so one case can differ between runs."""
    used = {replay for row in rows for replay in row.get("used_model", [])}
    return sorted(check for check, replay in CHECK_REPLAY.items() if replay in used)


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
            "sticks": fix_applied(replay(case["raw"], level, config, data)[0], case["produced"], case["fix"]),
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


def read_dictionary(path: Path) -> dict[str, Any]:
    """Load a dictionary file for history mode without echoing any of it on failure."""
    try:
        loaded = yaml.safe_load(path.read_text()) or {}
        return {
            "terms": list(loaded.get("terms") or []),
            "replacements": dict(loaded.get("replacements") or {}),
            "corrections": dict(loaded.get("corrections") or {}),
            "context_corrections": dict(loaded.get("context_corrections") or {}),
        }
    except Exception as exc:
        # The message of any parsing or conversion error can quote the file, which holds private terms.
        sys.exit(f"Could not read the dictionary at {path} ({type(exc).__name__}). Nothing was scored.")


def main() -> None:
    parser = argparse.ArgumentParser()
    parser.add_argument("--level", choices=["none", "light", "medium", "high"], default="medium")
    parser.add_argument("--model", default=None, help="override the cleanup model for this level")
    parser.add_argument("--history", type=Path, default=None, help="score your own past fixes from this history database")
    parser.add_argument("--dictionary", type=Path, default=dictionary.DICTIONARY_PATH, help="dictionary used with --history")
    parser.add_argument("--json", default=None, help="write per-case results here")
    parser.add_argument("--quiet", action="store_true", help="print failures only")
    args = parser.parse_args()
    if args.history and args.json and Path(args.json).exists():
        sys.exit(f"{args.json} already exists. A history report is only written to a new file.")

    config = dict(settings.DEFAULTS)
    if args.model:
        config["cleanup_high_model" if args.level == "high" else "cleanup_model"] = args.model
    model = config["cleanup_high_model"] if args.level == "high" else config["cleanup_model"]
    if args.level in ("medium", "high"):
        require_model(model, config)
    failures = count_model_failures()

    if args.history:
        try:
            if args.level in ("medium", "high"):
                # Cleanup retries on the fallback model, so both must run on this Mac.
                for name in dict.fromkeys(cleanup._model_pair(args.level, config)):
                    if name:
                        require_local_model(name, config)
            data = read_dictionary(args.dictionary)
            rows = run_history(history_cases(args.history), args.level, config, data)
        except Exception as exc:
            # An error message or a traceback can quote a past dictation or a dictionary term.
            sys.exit(f"The history replay stopped ({type(exc).__name__}). Nothing from the history was printed.")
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
    print(f"\nlevel={args.level} model={model} cases={len(rows)} guard fires={len(GUARD_FIRES)} failed model calls={len(failures)}")
    if rows:
        print_summary(summary, checks)
    if args.json:
        report = {
            "model": model, "level": args.level, "guard_fires": len(GUARD_FIRES),
            "model_failures": len(failures), "model_checks": model_checks(rows),
            "summary": summary, "rows": rows,
        }
        if not args.history:
            report["cases"] = fingerprint(cases)
        # History reports never replace a file: "x" fails if one appeared since the check above.
        with open(args.json, "x" if args.history else "w") as file:
            file.write(json.dumps(report, indent=1))


if __name__ == "__main__":
    main()
