"""Replay real past dictations through cleanup, and compare two versions.

The database and the output files hold private text. Keep them outside the
repository. Only counts are printed.

    PYTHONPATH=engine .venv/bin/python bench/replay_history.py clean --db copy.sqlite --out a.json
    PYTHONPATH=engine .venv/bin/python bench/replay_history.py judge a.json b.json --model gemma4:31b

`clean` runs the engine found on PYTHONPATH, so run it once per version with
the same --seed. Rows with a spoken correction are always included.
"""
from __future__ import annotations

import argparse
import json
import os
import random
import re
import sqlite3
import statistics
import sys
import time
from pathlib import Path

BENCH_DIR = Path(__file__).resolve().parent
if not os.environ.get("PYTHONPATH"):
    sys.path.insert(0, str(BENCH_DIR.parent / "engine"))

import yaml

from undertone import cleanup
from undertone.config import DEFAULTS

PATTERNS = {
    "um / uh": r"\b(?:um+|uh+|uhm|erm|hmm+)\b",
    "word twice": r"\b(\w+)[ ,]+\1\b",
    "you know": r"\byou know\b",
    "I mean": r"\bi mean\b",
    ", like,": r", like,",
    "opening so": r"(?:^|[.?!] )so\b",
    "or something / and stuff": r"\b(?:or something|or whatever|and stuff)\b",
    "correction phrase": r"\b(?:" + "|".join(map(re.escape, cleanup.CORRECTION_PHRASES)) + r")\b",
}
GROUPS = {"1-6": (1, 6), "7-25": (7, 25), "26+": (26, 10**9)}


def sample(db: Path, per_group: int, seed: int) -> list[tuple[int, str]]:
    connection = sqlite3.connect(f"file:{db}?mode=ro", uri=True)
    rows = connection.execute(
        "SELECT MIN(id), raw_text FROM dictations WHERE kind='dictation' AND TRIM(raw_text) != '' GROUP BY raw_text"
    ).fetchall()
    script = set(re.findall(r"\w+", (BENCH_DIR / "dictation.txt").read_text().lower()))

    def is_test_script(text: str) -> bool:
        words = set(re.findall(r"\w+", text.lower()))
        return len(words) > 20 and len(words & script) / len(words | script) > 0.6

    rows = sorted((row_id, text) for row_id, text in rows if not is_test_script(text))
    rng = random.Random(seed)
    picked: dict[int, str] = {}
    for low, high in GROUPS.values():
        members = [row for row in rows if low <= len(row[1].split()) <= high]
        picked.update(rng.sample(members, min(per_group, len(members))))
    picked.update(row for row in rows if cleanup.mentions_correction(row[1]))
    return sorted(picked.items())


def load_dictionary(path: Path) -> dict:
    data = (yaml.safe_load(path.read_text()) or {}) if path.exists() else {}
    return {key: data.get(key) or ([] if key == "terms" else {})
            for key in ("terms", "replacements", "corrections", "context_corrections")}


def clean(args: argparse.Namespace) -> None:
    config = {**DEFAULTS, **({"cleanup_model": args.model} if args.model else {})}
    dictionary = load_dictionary(args.dictionary)
    rows = sample(args.db, args.per_group, args.seed)
    out, times = [], []
    for row_id, raw in rows:
        started = time.perf_counter()
        result = cleanup.clean_result(raw, "medium", dictionary, config)
        elapsed = time.perf_counter() - started
        if result["model"] not in (None, "light"):
            times.append(elapsed)
        out.append({"id": row_id, "raw": raw, "clean": result["clean_text"], "guard": result["guard_fired"]})
    args.out.touch(mode=0o600)
    args.out.write_text(json.dumps(out, ensure_ascii=False))
    print(f"rows={len(out)} guard={sum(row['guard'] for row in out)}")
    if len(times) > 1:
        print(f"model time: median {statistics.median(times):.2f} s, slowest 10% over {statistics.quantiles(times, n=10)[-1]:.2f} s")
    for name, (low, high) in {**GROUPS, "all": (1, 10**9)}.items():
        members = [row for row in out if low <= len(row["raw"].split()) <= high]
        raw_words = sum(len(row["raw"].split()) for row in members) or 1
        kept = sum(len(row["clean"].split()) for row in members) / raw_words
        print(f"\n{name} words: rows={len(members)} words kept={kept:.1%}")
        for label, pattern in PATTERNS.items():
            before, after = (sum(len(re.findall(pattern, row[key].lower())) for row in members) for key in ("raw", "clean"))
            print(f"  {label:26s}{before:5d} > {after}")


def compare(args: argparse.Namespace) -> None:
    from undertone.judge import judge

    first, second = ({row["id"]: row for row in json.loads(path.read_text())} for path in (args.a, args.b))
    shared = [row_id for row_id in sorted(first) if row_id in second]
    changed = [row_id for row_id in shared if first[row_id]["clean"] != second[row_id]["clean"]]
    print(f"rows={len(shared)} changed={len(changed)}")
    config = dict(DEFAULTS)
    tally = {"a": [0, 0, 0], "b": [0, 0, 0]}
    newly_lost = []
    for row_id in changed[: args.limit]:
        verdicts = [judge(rows[row_id]["raw"], rows[row_id]["clean"], args.model, config) for rows in (first, second)]
        for name, verdict in zip(tally, verdicts):
            if verdict is None:
                tally[name][2] += 1
            else:
                tally[name][0] += verdict.lost
                tally[name][1] += verdict.leftover
        if all(verdicts) and verdicts[1].lost and not verdicts[0].lost:
            newly_lost.append(row_id)
    for name, (lost, leftover, unread) in tally.items():
        print(f"{name}: meaning lost={lost} clutter left={leftover} no answer={unread}")
    print(f"meaning lost in b only, row ids: {newly_lost}")


def main() -> None:
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    commands = parser.add_subparsers(required=True)
    one = commands.add_parser("clean")
    one.add_argument("--db", type=Path, required=True)
    one.add_argument("--out", type=Path, required=True)
    one.add_argument("--dictionary", type=Path, default=Path.home() / ".undertone" / "dictionary.yaml")
    one.add_argument("--model", default=None)
    one.add_argument("--per-group", type=int, default=100)
    one.add_argument("--seed", type=int, default=20261223)
    one.set_defaults(run=clean)
    two = commands.add_parser("judge")
    two.add_argument("a", type=Path)
    two.add_argument("b", type=Path)
    two.add_argument("--model", default="gemma4:31b")
    two.add_argument("--limit", type=int, default=150)
    two.set_defaults(run=compare)
    args = parser.parse_args()
    args.run(args)


if __name__ == "__main__":
    main()
