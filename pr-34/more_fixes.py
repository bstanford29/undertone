"""Make three kinds of word fix, then dictate again, through the real engine.

Run from an Undertone checkout. It uses a temporary dictionary and history,
so it never reads or changes real Undertone data.
"""
import sys

sys.path.insert(0, "bench")
import eval_word_fixes as ev  # noqa: E402

config = dict(ev.settings.DEFAULTS)
config["cleanup_model"] = "qwen3.5:27b-nvfp4"


def fix(produced: str, replacement: str) -> str:
    row = ev.history.record(produced, produced, 0, 0, 0, 0, "type", 1.0, app_bundle_id=ev.APP)
    try:
        return ev.learning.auto_learn(produced, replacement, row, ev.APP, enabled=True)["status"]
    except ValueError as exc:
        return f"refused ({exc})"


def dictate(raw: str) -> str:
    text, _ = ev.replay(raw, "medium", config, ev.dictionary.load_dictionary())
    return text


def show(label: str, text: str) -> None:
    print(f"  {label:<20}{text}")


CASES = [
    ("1. A split word.", "tail scale", "Tailscale", "Connect over tail scale."),
    ("2. Capitals only.", "Github", "GitHub", "Push it to Github."),
    ("3. Not a fix: two ordinary words. Must stay refused.", "it now", "Now", "Do it now."),
    ("4. Not a fix: an ordinary capital. Must stay refused.", "the", "The", "Send the file."),
    ("5. An ordinary word in capitals. Never saved unseen: it needs your Add.", "it", "IT", "Put it in the box."),
]
for title, produced, replacement, again in CASES:
    print(f'{title} You change "{produced}" to "{replacement}".')
    with ev.isolated_store():
        show("Undertone answers:", fix(produced, replacement))
        show("you dictate:", again)
        show("Undertone types:", dictate(again))
