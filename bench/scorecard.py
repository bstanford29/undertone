"""One scoreboard for the synthetic evals, with a baseline that may only go up.

Runs bench/eval_word_fixes.py and bench/eval_disfluency.py on the real local
model, prints each count beside the saved baseline for the same level and
model, and exits 1 when a count dropped. Counts only; the cases are synthetic.

One borderline case can flip between runs of the same model and code, so a
line scored by the model may sit one case under its baseline. --save never
lowers a line.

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


def collect(word_fixes: dict[str, Any], disfluency: dict[str, Any]) -> dict[str, list[int]]:
    """Passed and total for every scoreboard line."""
    overall = word_fixes["summary"]["all"]
    metrics = {label: list(overall[check]) for label, check in WORD_FIX_CHECKS.items() if check in overall}
    rows = disfluency["rows"]
    metrics["Brain-dump tidy cases"] = [sum(bool(row["pass"]) for row in rows), len(rows)]
    return metrics


# Measured on one model and one commit: 17 of 19 in one session, 16 of 19 in the next.
WOBBLE = 1
# Scored by the engine's code alone, so it repeats exactly.
NO_MODEL = {"Word fix is noticed"}


def _allowed(label: str) -> int:
    return 0 if label in NO_MODEL else WOBBLE


def drops(now: dict[str, list[int]], baseline: dict[str, list[int]]) -> list[str]:
    """Lines that fell under the baseline by more than run-to-run wobble explains.

    A changed case count is not a drop.
    """
    return [
        label
        for label, (passed, total) in now.items()
        if label in baseline and baseline[label][1] == total and passed < baseline[label][0] - _allowed(label)
    ]


def raised(now: dict[str, list[int]], baseline: dict[str, list[int]]) -> dict[str, list[int]]:
    """The baseline to save: this run, but no line lower than it was on the same cases."""
    return {
        label: [max(passed, baseline[label][0]), total]
        if label in baseline and baseline[label][1] == total
        else [passed, total]
        for label, (passed, total) in now.items()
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
    args = parser.parse_args()

    extra = ["--level", args.level, *(["--model", args.model] if args.model else [])]
    # Word fixes run first: that eval stops when the cleanup model cannot answer.
    word_fixes = _run("eval_word_fixes.py", extra)
    disfluency = _run("eval_disfluency.py", extra)
    if word_fixes["guard_fires"]:
        sys.exit(f"Cleanup gave up on {word_fixes['guard_fires']} replays and typed raw text, so there is no score.")

    now = collect(word_fixes, disfluency)
    key = f"{args.level}/{word_fixes['model']}"
    saved = json.loads(args.baseline.read_text()) if args.baseline.exists() else {}
    baseline = (saved.get(key) or {}).get("metrics") or {}

    print(f"level={args.level} model={word_fixes['model']} commit={_commit()}\n")
    print(f"{'':30s}{'baseline':>10s}{'now':>10s}{'change':>8s}")
    for label, (passed, total) in now.items():
        before = baseline.get(label)
        same_cases = before is not None and before[1] == total
        was = f"{before[0]}/{before[1]}" if before else "-"
        change = f"{passed - before[0]:+d}" if same_cases else ""
        print(f"{label:30s}{was:>10s}{f'{passed}/{total}':>10s}{change:>8s}")

    dropped = drops(now, baseline)
    lower = [label for label, (passed, total) in now.items()
             if label in baseline and baseline[label][1] == total and passed < baseline[label][0]]
    if dropped:
        sys.exit("\nDropped below the baseline: " + ", ".join(dropped))
    if lower:
        print("\nOne case lower, which the same model and code can do between runs: " + ", ".join(lower))
    if args.save:
        saved[key] = {"saved": dt.date.today().isoformat(), "commit": _commit(), "metrics": raised(now, baseline)}
        args.baseline.write_text(json.dumps(saved, indent=1, sort_keys=True) + "\n")
        print(f"\nSaved as the baseline for {key}. No line was lowered.")
    elif not baseline:
        print(f"\nNo baseline for {key} yet. Run again with --save to set one.")
    elif not lower:
        print("\nNothing dropped below the baseline.")


if __name__ == "__main__":
    main()
