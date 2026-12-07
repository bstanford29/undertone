"""One scoreboard for the synthetic evals, with a baseline that may only go up.

Runs bench/eval_word_fixes.py and bench/eval_disfluency.py on the real local
model, prints each count beside the saved baseline for the same level and
model, and exits 1 when a count dropped. Counts only; the cases are synthetic.

One borderline case can flip between runs of the same model and code, so a
line a model scored may sit one case under its baseline. A line the engine's
code scores alone may not. --save never lowers a line. Each line is saved
with the number of its cases and a hash of them. When either differs, the run
stops until --save --new-cases accepts the new set.

    PYTHONPATH=engine .venv/bin/python bench/scorecard.py           # compare with the baseline
    PYTHONPATH=engine .venv/bin/python bench/scorecard.py --save    # accept this run as the new baseline
"""
from __future__ import annotations

import argparse
import datetime as dt
import json
import subprocess
import sys
import tempfile
from pathlib import Path
from typing import Any

BENCH_DIR = Path(__file__).resolve().parent
BASELINE = BENCH_DIR / "scorecard_baseline.json"

# Scoreboard label -> check name in eval_word_fixes.py's summary.
WORD_FIX_CHECKS = {
    "Word fix is noticed": "noticed",
    "Fix sticks, long dictation": "sticks_long",
    "Fix sticks, short dictation": "sticks_short",
    "Whole loop, long dictation": "whole_loop_long",
    "Whole loop, short dictation": "whole_loop_short",
    "Unrelated text left alone": "no_harm",
}


BRAIN_DUMP = "Brain-dump tidy cases"
# Measured on one model and one commit: 17 of 19 in one session, 16 of 19 in the next.
WOBBLE = 1


# One scoreboard line: passed, total, and the hash of the cases it counted.
Line = list[Any]


def collect(word_fixes: dict[str, Any], disfluency: dict[str, Any]) -> dict[str, Line]:
    """Passed, total and case hash for every scoreboard line."""
    overall = word_fixes["summary"]["all"]
    metrics = {
        label: [*overall[check], word_fixes["cases"]] for label, check in WORD_FIX_CHECKS.items() if check in overall
    }
    rows = disfluency["rows"]
    metrics[BRAIN_DUMP] = [sum(bool(row["pass"]) for row in rows), len(rows), disfluency["cases"]]
    return metrics


def same_cases(line: Line, other: Line) -> bool:
    """Both lines counted the same cases: the same number of them, with the same hash."""
    return line[1:] == other[1:]


def model_lines(word_fixes: dict[str, Any]) -> set[str]:
    """Lines where a model wrote at least one answer. Only these may wobble."""
    scored = set(word_fixes["model_checks"])
    return {label for label, check in WORD_FIX_CHECKS.items() if check in scored} | {BRAIN_DUMP}


def drops(now: dict[str, Line], baseline: dict[str, Line], wobbly: set[str]) -> list[str]:
    """Lines that fell under the baseline: by any amount, or by more than one case on a `wobbly` line."""
    return [
        label
        for label, line in now.items()
        if label in baseline
        and same_cases(line, baseline[label])
        and line[0] < baseline[label][0] - (WOBBLE if label in wobbly else 0)
    ]


def changed_cases(now: dict[str, Line], baseline: dict[str, Line]) -> list[str]:
    """Baseline lines that are gone or now count other cases, so cannot be compared."""
    return [label for label, line in baseline.items() if label not in now or not same_cases(now[label], line)]


def raised(now: dict[str, Line], baseline: dict[str, Line]) -> dict[str, Line]:
    """The baseline to save: this run, but no line lower than it was on the same cases."""
    return {
        label: [max(line[0], baseline[label][0]), *line[1:]]
        if label in baseline and same_cases(line, baseline[label])
        else list(line)
        for label, line in now.items()
    }


def _run(script: str, extra: list[str]) -> dict[str, Any]:
    with tempfile.TemporaryDirectory() as folder:
        output = Path(folder) / "result.json"
        result = subprocess.run(
            [sys.executable, str(BENCH_DIR / script), "--quiet", "--json", str(output), *extra],
            capture_output=True, text=True,
        )
        if result.returncode != 0 or not output.exists():
            sys.exit(f"{script} did not finish, so there is no score.\n{(result.stderr or result.stdout).strip()[-600:]}")
        return json.loads(output.read_text())


def _commit() -> str:
    result = subprocess.run(["git", "rev-parse", "--short", "HEAD"], cwd=BENCH_DIR, capture_output=True, text=True)
    return result.stdout.strip() or "unknown"


def main() -> None:
    parser = argparse.ArgumentParser()
    parser.add_argument("--level", choices=["medium", "high"], default="medium")
    parser.add_argument("--model", default=None, help="override the cleanup model for this level")
    parser.add_argument("--baseline", type=Path, default=BASELINE)
    parser.add_argument("--save", action="store_true", help="accept this run as the new baseline")
    parser.add_argument("--new-cases", action="store_true", help="with --save: accept lines whose cases changed")
    args = parser.parse_args()

    extra = ["--level", args.level, *(["--model", args.model] if args.model else [])]
    # Word fixes run first: that eval stops when the cleanup model cannot answer.
    word_fixes = _run("eval_word_fixes.py", extra)
    disfluency = _run("eval_disfluency.py", extra)
    failed_calls = word_fixes["model_failures"] + disfluency["model_failures"]
    if failed_calls:
        sys.exit(f"The cleanup model failed {failed_calls} calls, so there is no score.")
    # The word-fix cases are clean sentences, so a guard fire there is a broken
    # run. Brain dumps can fire the guard in a healthy run.
    if word_fixes["guard_fires"]:
        sys.exit(f"Cleanup gave up on {word_fixes['guard_fires']} replays and typed raw text, so there is no score.")

    now = collect(word_fixes, disfluency)
    key = f"{args.level}/{word_fixes['model']}"
    saved = json.loads(args.baseline.read_text()) if args.baseline.exists() else {}
    baseline = (saved.get(key) or {}).get("metrics") or {}

    print(f"level={args.level} model={word_fixes['model']} commit={_commit()}\n")
    print(f"{'':30s}{'baseline':>10s}{'now':>10s}{'change':>8s}")
    for label, line in now.items():
        before = baseline.get(label)
        was = f"{before[0]}/{before[1]}" if before else "-"
        change = f"{line[0] - before[0]:+d}" if before and same_cases(line, before) else ""
        print(f"{label:30s}{was:>10s}{f'{line[0]}/{line[1]}':>10s}{change:>8s}")

    changed = changed_cases(now, baseline)
    if changed and not (args.save and args.new_cases):
        sys.exit("\nThe cases changed, so these lines cannot be compared: " + ", ".join(changed)
                 + "\nThe baseline is unchanged. If the new cases are intended, run again with --save --new-cases.")
    dropped = drops(now, baseline, model_lines(word_fixes))
    lower = [label for label, line in now.items()
             if label in baseline and same_cases(line, baseline[label]) and line[0] < baseline[label][0]]
    if dropped:
        sys.exit("\nDropped below the baseline: " + ", ".join(dropped))
    if lower:
        print("\nOne case lower, which the same model and code can do between runs: " + ", ".join(lower))
    if args.save:
        saved[key] = {"saved": dt.date.today().isoformat(), "commit": _commit(), "metrics": raised(now, baseline)}
        args.baseline.write_text(json.dumps(saved, indent=1, sort_keys=True) + "\n")
        restarted = f"Lines with new cases start from this run: {', '.join(changed)}." if changed else "No line was lowered."
        print(f"\nSaved as the baseline for {key}. {restarted}")
    elif not baseline:
        print(f"\nNo baseline for {key} yet. Run again with --save to set one.")
    elif not lower:
        print("\nNothing dropped below the baseline.")


if __name__ == "__main__":
    main()
