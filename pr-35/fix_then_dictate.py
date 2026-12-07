"""Fix a word once, then dictate it again, through the real engine.

Run from an Undertone checkout. It uses a temporary dictionary and history,
so it never reads or changes real Undertone data.
"""
import sys

sys.path.insert(0, "bench")
import eval_word_fixes as ev  # noqa: E402

config = dict(ev.settings.DEFAULTS)
config["cleanup_model"] = "qwen3.5:27b-nvfp4"


def dictate(raw: str) -> str:
    text, _ = ev.replay(raw, "medium", config, ev.dictionary.load_dictionary())
    return text


def show(label: str, text: str) -> None:
    print(f"  {label:<22}{text}")


print('1. A plain mishearing. You fix "Prea" to "Priya".')
with ev.isolated_store():
    row = ev.history.record("Prea", "Prea", 0, 0, 0, 0, "type", 1.0, app_bundle_id=ev.APP)
    action = ev.learning.auto_learn("Prea", "Priya", row, ev.APP, enabled=True)
    show("you dictate:", "Send it to Prea.")
    show("Undertone types:", dictate("Send it to Prea."))
    ev.learning.undo(action["action_id"])
    show("after Undo it types:", dictate("Send it to Prea."))

print('\n2. A real word heard for a name. You fix "Cash" to "Kash".')
with ev.isolated_store():
    ev.learn("Cash", "Kash")
    show("you dictate:", "Ask Cash about the invoice.")
    show("Undertone types:", dictate("Ask Cash about the invoice."))
    show("you dictate:", "We need more cash today.")
    show("Undertone types:", dictate("We need more cash today."))
