"""Learn two fixes, list them as the Dictionary screen does, remove one, dictate again.

Run from an Undertone checkout. It uses a temporary dictionary, history and
config, so it never reads or changes real Undertone data.
"""
import sys
from unittest.mock import patch

sys.path.insert(0, "bench")
import eval_word_fixes as ev  # noqa: E402
from undertone.server import Engine  # noqa: E402

config = dict(ev.settings.DEFAULTS)
config["cleanup_model"] = "qwen3.5:27b-nvfp4"


def fix(produced: str, replacement: str) -> str:
    row = ev.history.record(produced, produced, 0, 0, 0, 0, "type", 1.0, app_bundle_id=ev.APP)
    return ev.learning.auto_learn(produced, replacement, row, ev.APP, enabled=True)["status"]


def dictate(raw: str) -> str:
    text, _ = ev.replay(raw, "medium", config, ev.dictionary.load_dictionary())
    return text


def pairs(answer: dict) -> str:
    found = {**answer.get("corrections", {}), **answer.get("context_corrections", {})}
    return ", ".join(f"{heard} -> {term}" for heard, term in sorted(found.items())) or "none"


def show(label: str, text: str) -> None:
    print(f"  {label:<30}{text}")


with ev.isolated_store() as root:
    with patch.object(ev.settings, "CONFIG_DIR", root), patch.object(ev.settings, "CONFIG_PATH", root / "config.yaml"):
        engine = Engine()
        print("1. You make two fixes, and Undertone learns them.")
        show('"Prea" to "Priya":', fix("Prea", "Priya"))
        show('"tail scale" to "Tailscale":', fix("tail scale", "Tailscale"))
        print("2. What the engine has learned. This PR shows this list on the Dictionary screen.")
        show("learned fixes:", pairs(engine.dispatch({"op": "dictionary.list"})))
        show("you dictate:", "Send it to Prea.")
        show("Undertone types:", dictate("Send it to Prea."))
        print('3. You press remove on "Prea -> Priya".')
        try:
            answer = engine.dispatch({"op": "dictionary.remove_correction", "heard": "Prea", "term": "Priya"})
            show("learned fixes left:", pairs(answer))
            show('"Priya" still in the words:', "yes" if "Priya" in answer["terms"] else "no")
        except ValueError as exc:
            show("the engine answers:", f"no such operation ({exc})")
        print("4. You dictate the same sentence again.")
        show("you dictate:", "Send it to Prea.")
        show("Undertone types:", dictate("Send it to Prea."))
