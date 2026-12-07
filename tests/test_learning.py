from __future__ import annotations

import multiprocessing as mp
import sqlite3
import tempfile
import unittest
from pathlib import Path
from unittest.mock import patch

from undertone import dictionary, history, learning


def _configure_learning_process(root):
    """Point a spawned worker at the test's synthetic stores."""
    root = Path(root)
    history.HISTORY_DIR = root
    history.HISTORY_PATH = root / "history.sqlite"
    dictionary.DICTIONARY_DIR = root
    dictionary.DICTIONARY_PATH = root / "dictionary.yaml"


def _auto_learn_race_worker(root, row_id, ready, release, results):
    try:
        _configure_learning_process(root)

        def gated_load():
            data = dictionary._load_dictionary()
            ready.set()
            if not release.wait(10):
                raise TimeoutError("race release timed out")
            return data

        dictionary.load_dictionary = gated_load
        results.put(
            ("auto", learning.auto_learn(
                "Valora", "Velora", row_id, "com.example.editor",
                enabled=True, client_token="race-auto-token",
            ))
        )
    except BaseException as exc:  # pragma: no cover - surfaced by parent assertion
        results.put(("auto_error", repr(exc)))


def _explicit_add_race_worker(root, started, results):
    try:
        _configure_learning_process(root)
        started.set()
        results.put(("manual", learning.add_explicit_term("VELORA")))
    except BaseException as exc:  # pragma: no cover - surfaced by parent assertion
        results.put(("manual_error", repr(exc)))


class LearningTests(unittest.TestCase):
    def setUp(self):
        self.temporary = tempfile.TemporaryDirectory()
        self.addCleanup(self.temporary.cleanup)
        root = Path(self.temporary.name)
        self.patches = [
            patch.object(history, "HISTORY_DIR", root),
            patch.object(history, "HISTORY_PATH", root / "history.sqlite"),
            patch.object(dictionary, "DICTIONARY_DIR", root),
            patch.object(dictionary, "DICTIONARY_PATH", root / "dictionary.yaml"),
        ]
        for item in self.patches:
            item.start()
            self.addCleanup(item.stop)

    def _row(self, app="com.example.editor"):
        return history.record("produced", "replacement", 0, 0, 0, 0, "ax", 1, app)

    def test_propose_requires_history_row_to_belong_to_request_app(self):
        row_id = self._row()
        with self.assertRaises(ValueError):
            learning.propose("wrong", "right", row_id, "com.example.other")
        self.assertEqual(learning.list_suggestions(), [])

    def test_propose_is_bounded_and_duplicate_suppressed(self):
        row_id = self._row()
        suggestion = learning.propose("Priya", "Priya Vale", row_id, "com.example.editor")
        self.assertEqual(suggestion["reason"], "post_insert_edit")
        self.assertIsNone(learning.propose("Priya", "Priya Vale", row_id, "com.example.editor"))
        self.assertEqual(len(learning.list_suggestions()), 1)
        with self.assertRaises(ValueError):
            learning.propose("x" * 201, "right", row_id, "com.example.editor")
        with self.assertRaises(ValueError):
            learning.propose("one two three four five six seven eight nine ten eleven twelve thirteen", "right", row_id, "com.example.editor")

    def test_ignore_and_never_ask_persist_without_writing_dictionary(self):
        row_id = self._row()
        first = learning.propose("old", "new", row_id, "com.example.editor")
        second = learning.propose("other", "newer", row_id, "com.example.editor")
        with patch.object(dictionary, "add_term") as add_term:
            self.assertEqual(learning.act(first["id"], "ignore")["status"], "ignored")
            self.assertEqual(learning.act(second["id"], "never_ask")["status"], "never_ask")
        add_term.assert_not_called()
        self.assertEqual(learning.list_suggestions(), [])
        self.assertIsNone(learning.propose("other", "different", row_id, "com.example.editor"))

    def test_add_is_the_only_action_that_writes_dictionary_and_is_idempotent(self):
        row_id = self._row()
        suggestion = learning.propose("old", "new", row_id, "com.example.editor")
        with patch.object(dictionary, "add_term") as add_term:
            self.assertEqual(learning.act(suggestion["id"], "add")["status"], "added")
            self.assertEqual(learning.act(suggestion["id"], "add")["status"], "added")
        add_term.assert_called_once_with("new", "old")
        self.assertEqual(learning.list_suggestions(), [])

    def test_auto_learn_is_disabled_without_touching_dictionary(self):
        row_id = self._row()
        result = learning.auto_learn("Valora", "Velora", row_id, "com.example.editor", enabled=False)
        self.assertEqual(result["status"], "disabled")
        self.assertNotIn("Velora", dictionary.load_dictionary()["terms"])

    def test_auto_learn_returns_one_action_and_undo_removes_only_that_term(self):
        row_id = self._row()
        learned = learning.auto_learn("Valora", "Velora", row_id, "com.example.editor", enabled=True)
        self.assertEqual(learned["status"], "learned")
        self.assertIsInstance(learned["action_id"], int)
        self.assertEqual(learning.auto_learn("Valora", "Velora", row_id, "com.example.editor", enabled=True)["status"], "already_known")
        self.assertIn("Velora", dictionary.load_dictionary()["terms"])

        undone = learning.undo(learned["action_id"])
        self.assertEqual(undone["status"], "removed")
        self.assertNotIn("Velora", dictionary.load_dictionary()["terms"])
        self.assertEqual(learning.undo(learned["action_id"])["status"], "undone")

    def test_auto_learn_dictionary_failure_leaves_recoverable_action(self):
        row_id = self._row()
        original_add_term = dictionary.add_term

        def save_then_fail(*args, **kwargs):
            original_add_term(*args, **kwargs)
            raise OSError("synthetic dictionary failure")

        with patch.object(dictionary, "add_term", side_effect=save_then_fail):
            with self.assertRaises(OSError):
                learning.auto_learn(
                    "Valora", "Velora", row_id, "com.example.editor", enabled=True,
                    client_token="recovery-token",
                )

        resolved = learning.lookup("recovery-token")
        self.assertEqual(resolved["status"], "learned")
        self.assertEqual(resolved["action_status"], "active")
        self.assertIn("Velora", dictionary.load_dictionary()["terms"])
        self.assertEqual(learning.undo(resolved["action_id"])["status"], "removed")
        self.assertNotIn("Velora", dictionary.load_dictionary()["terms"])

    def test_auto_learn_dictionary_failure_before_write_discards_preparing_action(self):
        row_id = self._row()
        with patch.object(dictionary, "add_term", side_effect=OSError("synthetic pre-write failure")):
            with self.assertRaises(OSError):
                learning.auto_learn(
                    "Valora", "Velora", row_id, "com.example.editor", enabled=True,
                    client_token="pre-write-token",
                )

        self.assertEqual(learning.lookup("pre-write-token")["status"], "not_found")
        self.assertNotIn("Velora", dictionary.load_dictionary()["terms"])
        with history._connect() as db:
            count = db.execute(
                "SELECT COUNT(*) FROM learning_actions WHERE client_token = ?",
                ("pre-write-token",),
            ).fetchone()[0]
        self.assertEqual(count, 0)

    def test_explicit_add_supersedes_an_interrupted_preparing_action(self):
        row_id = self._row()
        with patch.object(dictionary, "add_term", side_effect=OSError("synthetic pre-write failure")):
            with self.assertRaises(OSError):
                learning.auto_learn(
                    "Valora", "Velora", row_id, "com.example.editor", enabled=True,
                    client_token="explicit-owner-token",
                )

        learning.add_explicit_term("Velora")
        resolved = learning.lookup("explicit-owner-token")
        self.assertEqual(resolved["action_status"], "superseded")
        self.assertEqual(learning.undo(resolved["action_id"])["status"], "superseded")
        self.assertIn("Velora", dictionary.load_dictionary()["terms"])

    def test_auto_learn_already_saved_term_has_no_undo_action_or_duplicate(self):
        dictionary.add_term("Qwen")
        row_id = self._row()
        result = learning.auto_learn("Quinn", "Qwen", row_id, "com.example.editor", enabled=True)
        self.assertEqual(result["status"], "already_known")
        self.assertNotIn("action_id", result)
        self.assertEqual(sum(term.casefold() == "qwen" for term in dictionary.load_dictionary()["terms"]), 1)

    def test_auto_learn_rejects_multi_word_and_wrong_history_owner(self):
        row_id = self._row()
        with self.assertRaises(ValueError):
            learning.auto_learn("Valora", "Velora Prime", row_id, "com.example.editor", enabled=True)
        with self.assertRaises(ValueError):
            learning.auto_learn("Valora", "Velora", row_id, "com.example.other", enabled=True)

    def test_undo_consumes_preserved_action_without_removing_other_owner_term(self):
        row_id = self._row()
        learned = learning.auto_learn("Valora", "Velora", row_id, "com.example.editor", enabled=True)
        with history._connect() as db:
            learning._ensure_schema(db)
            db.execute(
                """INSERT INTO learning_actions
                   (produced, term, term_key, row_id, app_bundle_id, created_at, status)
                   VALUES (?, ?, ?, ?, ?, ?, 'active')""",
                ("Valora", "Velora", "velora", row_id, "com.example.editor", 2.0),
            )
            second_action = db.execute("SELECT last_insert_rowid()").fetchone()[0]

        self.assertEqual(learning.undo(learned["action_id"])["status"], "preserved")
        self.assertIn("Velora", dictionary.load_dictionary()["terms"])
        self.assertEqual(learning.undo(learned["action_id"])["status"], "undone")
        self.assertIn("Velora", dictionary.load_dictionary()["terms"])
        self.assertEqual(learning.undo(second_action)["status"], "removed")
        self.assertNotIn("Velora", dictionary.load_dictionary()["terms"])

    def test_removing_term_supersedes_stale_action_before_relearning(self):
        row_id = self._row()
        first = learning.auto_learn("Valora", "Velora", row_id, "com.example.editor", enabled=True)
        dictionary.remove_term("Velora")
        second = learning.auto_learn("Valora", "Velora", row_id, "com.example.editor", enabled=True)
        self.assertEqual(second["status"], "learned")
        self.assertEqual(learning.undo(second["action_id"])["status"], "removed")
        self.assertNotIn("Velora", dictionary.load_dictionary()["terms"])
        self.assertEqual(learning.undo(first["action_id"])["status"], "superseded")
        self.assertEqual(learning.undo(first["action_id"])["status"], "superseded")

    def test_explicit_dictionary_add_transfers_recased_term_ownership(self):
        row_id = self._row()
        learned = learning.auto_learn("Valora", "Velora", row_id, "com.example.editor", enabled=True)
        learning.add_explicit_term("VELORA")
        self.assertEqual(learning.undo(learned["action_id"])["status"], "superseded")
        self.assertIn("VELORA", dictionary.load_dictionary()["terms"])
        self.assertEqual(learning.undo(learned["action_id"])["status"], "superseded")

    def test_explicit_add_recovers_after_dictionary_write_interruption(self):
        row_id = self._row()
        learned = learning.auto_learn(
            "Valora", "Velora", row_id, "com.example.editor", enabled=True,
            client_token="manual-owner-token",
        )
        original_add_term = dictionary.add_term

        def save_then_fail(*args, **kwargs):
            original_add_term(*args, **kwargs)
            raise OSError("synthetic post-write failure")

        with patch.object(dictionary, "add_term", side_effect=save_then_fail):
            with self.assertRaises(OSError):
                learning.add_explicit_term("VELORA")

        with history._connect() as db:
            self.assertEqual(db.execute("SELECT COUNT(*) FROM dictionary_writes").fetchone()[0], 1)
        learning.recover_pending_dictionary_writes()
        self.assertEqual(learning.lookup("manual-owner-token")["action_status"], "superseded")
        self.assertEqual(learning.undo(learned["action_id"])["status"], "superseded")
        self.assertIn("VELORA", dictionary.load_dictionary()["terms"])
        with history._connect() as db:
            self.assertEqual(db.execute("SELECT COUNT(*) FROM dictionary_writes").fetchone()[0], 0)

    def test_recovered_explicit_add_supersedes_newer_automatic_action(self):
        row_id = self._row()
        with patch.object(dictionary, "add_term", side_effect=OSError("synthetic pre-write failure")):
            with self.assertRaises(OSError):
                learning.add_explicit_term("Velora")

        learned = learning.auto_learn(
            "Valora", "Velora", row_id, "com.example.editor", enabled=True,
            client_token="newer-auto-action",
        )
        learning.recover_pending_dictionary_writes()

        self.assertEqual(learning.lookup("newer-auto-action")["action_status"], "superseded")
        self.assertEqual(learning.undo(learned["action_id"])["status"], "superseded")
        self.assertIn("Velora", dictionary.load_dictionary()["terms"])

    def test_explicit_remove_cancels_matching_pending_dictionary_write(self):
        dictionary.add_term("TransientTerm")
        with history._connect() as db:
            learning._ensure_schema(db)
            db.execute(
                "INSERT INTO dictionary_writes (term, created_at) VALUES (?, ?)",
                ("TransientTerm", 1.0),
            )

        learning.remove_explicit_term("transientterm")
        learning.recover_pending_dictionary_writes()
        self.assertNotIn("TransientTerm", dictionary.load_dictionary()["terms"])
        with history._connect() as db:
            self.assertEqual(db.execute("SELECT COUNT(*) FROM dictionary_writes").fetchone()[0], 0)

    def test_undo_recovers_pending_manual_owner_before_removing_term(self):
        row_id = self._row()
        learned = learning.auto_learn("Valora", "Velora", row_id, "com.example.editor", enabled=True)
        with history._connect() as db:
            learning._ensure_schema(db)
            db.execute(
                "INSERT INTO dictionary_writes (term, created_at) VALUES (?, ?)",
                ("VELORA", 1.0),
            )

        self.assertEqual(learning.undo(learned["action_id"])["status"], "superseded")
        self.assertIn("VELORA", dictionary.load_dictionary()["terms"])
        with history._connect() as db:
            self.assertEqual(db.execute("SELECT COUNT(*) FROM dictionary_writes").fetchone()[0], 0)

    def test_accepted_suggestion_transfers_same_term_ownership(self):
        row_id = self._row()
        learned = learning.auto_learn("Valora", "Velora", row_id, "com.example.editor", enabled=True)
        suggestion = learning.propose("Valora", "Velora", row_id, "com.example.editor")
        self.assertEqual(learning.act(suggestion["id"], "add")["status"], "added")
        self.assertEqual(learning.act(suggestion["id"], "add")["status"], "added")
        self.assertEqual(learning.undo(learned["action_id"])["status"], "superseded")
        self.assertIn("Velora", dictionary.load_dictionary()["terms"])

    def test_accepted_suggestion_recovers_journaled_dictionary_write(self):
        row_id = self._row()
        learned = learning.auto_learn("Valora", "Velora", row_id, "com.example.editor", enabled=True)
        suggestion = learning.propose("Valora", "VELORA", row_id, "com.example.editor")
        original_add_term = dictionary.add_term

        def save_then_fail(*args, **kwargs):
            original_add_term(*args, **kwargs)
            raise OSError("synthetic suggestion post-write failure")

        with patch.object(dictionary, "add_term", side_effect=save_then_fail):
            with self.assertRaises(OSError):
                learning.act(suggestion["id"], "add")

        self.assertEqual(learning.act(suggestion["id"], "add")["status"], "added")
        self.assertEqual(learning.undo(learned["action_id"])["status"], "superseded")
        self.assertIn("VELORA", dictionary.load_dictionary()["terms"])

    def test_explicit_unrelated_add_preserves_other_action_and_is_idempotent(self):
        row_id = self._row()
        learned = learning.auto_learn("Valora", "Velora", row_id, "com.example.editor", enabled=True)
        learning.add_explicit_term("Qwen")
        learning.add_explicit_term("qwen")
        self.assertEqual(learning.undo(learned["action_id"])["status"], "removed")
        terms = dictionary.load_dictionary()["terms"]
        self.assertEqual(sum(term.casefold() == "qwen" for term in terms), 1)
        self.assertNotIn("Velora", terms)

    def test_auto_learn_client_token_is_idempotent_and_lookup_resolves(self):
        row_id = self._row()
        first = learning.auto_learn(
            "Valora", "Velora", row_id, "com.example.editor", enabled=True,
            client_token="velora-token",
        )
        self.assertEqual(first["action_status"], "active")
        second = learning.auto_learn(
            "Valora", "Velora", row_id, "com.example.editor", enabled=True,
            client_token="velora-token",
        )
        self.assertEqual(second["action_id"], first["action_id"])
        resolved = learning.lookup("velora-token")
        self.assertEqual(resolved["status"], "learned")
        self.assertEqual(resolved["action_id"], first["action_id"])
        self.assertEqual(resolved["term"], "Velora")

    def test_learning_lookup_rejects_unknown_or_invalid_tokens(self):
        self.assertEqual(learning.lookup("missing-token")["status"], "not_found")
        with self.assertRaises(ValueError):
            learning.lookup("bad token")
        with self.assertRaises(ValueError):
            learning.lookup("x" * (learning.MAX_CLIENT_TOKEN_CHARS + 1))

    def test_learning_schema_migrates_actions_without_client_token(self):
        with history._connect() as db:
            db.execute(
                """CREATE TABLE learning_actions (
                   id INTEGER PRIMARY KEY AUTOINCREMENT,
                   produced TEXT NOT NULL, term TEXT NOT NULL, term_key TEXT NOT NULL,
                   row_id INTEGER NOT NULL, app_bundle_id TEXT NOT NULL,
                   created_at REAL NOT NULL, status TEXT NOT NULL DEFAULT 'active'
                )"""
            )
        self.assertEqual(learning.lookup("legacy-token")["status"], "not_found")
        with history._connect() as db:
            columns = {row[1] for row in db.execute("PRAGMA table_info(learning_actions)")}
        self.assertIn("client_token", columns)

    def test_undo_reports_absent_when_manual_removal_left_no_term(self):
        row_id = self._row()
        learned = learning.auto_learn("Valora", "Velora", row_id, "com.example.editor", enabled=True)
        dictionary.remove_term("Velora")
        self.assertEqual(learning.undo(learned["action_id"])["status"], "absent")

    def _assert_manual_handoff_preserves_term(self, *, suggestion):
        row_id = self._row()
        pending = learning.propose("Valora", "VELORA", row_id, "com.example.editor") if suggestion else None
        original_begin = learning._begin_ownership_transaction
        calls = 0

        def interleave_after_journal(db):
            nonlocal calls
            calls += 1
            if calls == 2:
                # The durable manual journal releases its first writer lock.
                # A separate connection now represents auto-learn phase one.
                db.commit()
                with history._connect() as competing:
                    competing.execute(
                        """INSERT INTO learning_actions
                           (produced, term, term_key, row_id, app_bundle_id,
                            created_at, client_token, status)
                           VALUES (?, ?, ?, ?, ?, ?, ?, 'preparing')""",
                        ("Valora", "Velora", "velora", row_id, "com.example.editor",
                         1.0, "manual-handoff-token"),
                    )
            original_begin(db)

        with patch.object(learning, "_begin_ownership_transaction", side_effect=interleave_after_journal):
            if suggestion:
                learning.act(pending["id"], "add")
            else:
                learning.add_explicit_term("VELORA")
        self.assertEqual(calls, 2)
        resolved = learning.lookup("manual-handoff-token")
        self.assertEqual(resolved["action_status"], "superseded")
        self.assertEqual(learning.undo(resolved["action_id"])["status"], "superseded")
        self.assertEqual(dictionary.load_dictionary()["terms"][0], "VELORA")

    def test_explicit_add_supersedes_auto_action_created_during_journal_handoff(self):
        self._assert_manual_handoff_preserves_term(suggestion=False)

    def test_suggestion_add_supersedes_auto_action_created_during_journal_handoff(self):
        self._assert_manual_handoff_preserves_term(suggestion=True)

    def test_auto_learn_cannot_claim_concurrent_explicit_add(self):
        """A concurrent explicit addition remains user-owned across auto handoff."""
        row_id = self._row()
        context = mp.get_context("spawn")
        ready = context.Event()
        release = context.Event()
        manual_started = context.Event()
        results = context.Queue()
        root = str(self.temporary.name)
        auto = context.Process(
            target=_auto_learn_race_worker,
            args=(root, row_id, ready, release, results),
        )
        manual = context.Process(
            target=_explicit_add_race_worker,
            args=(root, manual_started, results),
        )
        def stop_workers():
            release.set()
            for worker in (auto, manual):
                if worker.pid is not None:
                    worker.join(2)
                    if worker.is_alive():
                        worker.terminate()
                        worker.join(2)
            results.close()
            results.join_thread()

        self.addCleanup(stop_workers)
        auto.start()
        self.assertTrue(ready.wait(5), "auto worker did not reach the gated absence read")
        # No competing writer can claim the term while absence is being read.
        # This assertion deterministically fails on the pre-fix implementation.
        with sqlite3.connect(Path(root) / "history.sqlite", timeout=0) as competing:
            with self.assertRaisesRegex(sqlite3.OperationalError, "locked"):
                competing.execute("BEGIN IMMEDIATE")
        manual.start()
        self.assertTrue(manual_started.wait(5), "manual worker did not start")
        release.set()
        auto.join(10)
        manual.join(10)
        self.assertFalse(auto.is_alive())
        self.assertFalse(manual.is_alive())
        messages = [results.get(timeout=2) for _ in range(2)]
        errors = [message for message in messages if message[0].endswith("_error")]
        self.assertEqual(errors, [])
        auto_result = next(message[1] for message in messages if message[0] == "auto")
        self.assertEqual(auto_result["status"], "learned")
        self.assertEqual(learning.lookup("race-auto-token")["action_status"], "superseded")
        self.assertEqual(dictionary.load_dictionary()["terms"][0], "VELORA")
        self.assertEqual(learning.undo(auto_result["action_id"])["status"], "superseded")
        self.assertIn("VELORA", dictionary.load_dictionary()["terms"])

    def test_auto_learn_saves_pair_and_undo_removes_only_matching_pair(self):
        row_id = self._row()
        learned = learning.auto_learn("Prea", "Priya", row_id, "com.example.editor", enabled=True)
        saved = dictionary.load_dictionary()
        self.assertEqual(saved["corrections"], {"Prea": "Priya"})
        self.assertEqual(saved["context_corrections"], {})

        self.assertEqual(learning.undo(learned["action_id"])["status"], "removed")
        after_undo = dictionary.load_dictionary()
        self.assertNotIn("Priya", after_undo["terms"])
        self.assertNotIn("Prea", after_undo["corrections"])

        # If the pair was later repointed to another term, undo leaves it alone.
        second = learning.auto_learn("Prea", "Priya", row_id, "com.example.editor", enabled=True)
        dictionary.set_correction("Prea", "Pria")
        self.assertEqual(learning.undo(second["action_id"])["status"], "removed")
        self.assertEqual(dictionary.load_dictionary()["corrections"], {"Prea": "Pria"})

    def test_auto_learn_to_a_known_term_saves_no_pair_because_nothing_could_undo_it(self):
        dictionary.add_term("Qwen")
        row_id = self._row()
        result = learning.auto_learn("Quinn", "Qwen", row_id, "com.example.editor", enabled=True)
        self.assertEqual(result["status"], "already_known")
        self.assertEqual(dictionary.load_dictionary()["corrections"], {})

    def test_suggestion_add_saves_pair_to_expected_map(self):
        row_id = self._row()
        multi = learning.propose("tail scale", "Tailscale", row_id, "com.example.editor")
        common = learning.propose("cash", "Kash", row_id, "com.example.editor")
        self.assertEqual(learning.act(multi["id"], "add")["status"], "added")
        self.assertEqual(learning.act(common["id"], "add")["status"], "added")
        saved = dictionary.load_dictionary()
        self.assertIn("Tailscale", saved["terms"])
        self.assertIn("Kash", saved["terms"])
        self.assertEqual(saved["corrections"].get("tail scale"), "Tailscale")
        self.assertEqual(saved["context_corrections"].get("cash"), "Kash")

    def test_remove_explicit_term_removes_all_pairs_for_that_term(self):
        row_id = self._row()
        learning.auto_learn("Prea", "Priya", row_id, "com.example.editor", enabled=True)
        # Priya is known now, so a second pair for it needs an inbox approval.
        second = learning.propose("prior", "Priya", row_id, "com.example.editor")
        learning.act(second["id"], "add")
        learning.auto_learn("Versel", "Vercel", row_id, "com.example.editor", enabled=True)
        before = dictionary.load_dictionary()
        self.assertEqual(before["corrections"].get("Prea"), "Priya")
        self.assertEqual(before["context_corrections"].get("prior"), "Priya")
        learning.remove_explicit_term("priya")
        saved = dictionary.load_dictionary()
        self.assertNotIn("Priya", saved["terms"])
        self.assertNotIn("Prea", saved["corrections"])
        self.assertNotIn("prior", saved["context_corrections"])
        self.assertEqual(saved["corrections"].get("Versel"), "Vercel")

    def test_interrupted_inbox_add_recovers_the_term_and_its_pair_together(self):
        row_id = self._row()
        suggestion = learning.propose("tail scale", "Tailscale", row_id, "com.example.editor")
        with patch.object(dictionary, "add_term", side_effect=OSError("synthetic pre-write failure")):
            with self.assertRaises(OSError):
                learning.act(suggestion["id"], "add")
        self.assertNotIn("Tailscale", dictionary.load_dictionary()["terms"])

        # The next engine start finishes the journaled write: both, in one save.
        learning.recover_pending_dictionary_writes()
        saved = dictionary.load_dictionary()
        self.assertIn("Tailscale", saved["terms"])
        self.assertEqual(saved["corrections"].get("tail scale"), "Tailscale")
        self.assertEqual(learning.act(suggestion["id"], "add")["status"], "added")

    def test_inbox_add_cancelled_by_a_removal_saves_neither_term_nor_pair(self):
        row_id = self._row()
        suggestion = learning.propose("tail scale", "Tailscale", row_id, "com.example.editor")
        original = learning._write_journaled_dictionary_term

        def remove_first(db, write_id, term):
            # A removal lands after the journal row and before the dictionary write.
            db.execute("DELETE FROM dictionary_writes WHERE id = ?", (write_id,))
            return original(db, write_id, term)

        with patch.object(learning, "_write_journaled_dictionary_term", side_effect=remove_first):
            learning.act(suggestion["id"], "add")
        saved = dictionary.load_dictionary()
        self.assertNotIn("Tailscale", saved["terms"])
        self.assertEqual(saved["corrections"], {})
        self.assertEqual(saved["context_corrections"], {})

    def test_term_and_pair_reach_the_dictionary_in_one_write(self):
        row_id = self._row()
        suggestion = learning.propose("tail scale", "Tailscale", row_id, "com.example.editor")
        dictionary.load_dictionary()  # The first load writes the default file.
        with patch.object(dictionary, "_save_dictionary", wraps=dictionary._save_dictionary) as save:
            learning.act(suggestion["id"], "add")
            self.assertEqual(save.call_count, 1)
            save.reset_mock()
            learning.auto_learn("Prea", "Priya", row_id, "com.example.editor", enabled=True)
            self.assertEqual(save.call_count, 1)

    def test_lookup_after_an_interrupted_auto_learn_restores_a_missing_pair(self):
        row_id = self._row()

        def term_only_then_fail(term, *args, **kwargs):
            # An older engine could stop between the term write and the pair write.
            data = dictionary.load_dictionary()
            data["terms"].insert(0, term)
            dictionary.save_dictionary(data)
            raise OSError("synthetic failure between term and pair")

        with patch.object(dictionary, "add_term", side_effect=term_only_then_fail):
            with self.assertRaises(OSError):
                learning.auto_learn(
                    "Prea", "Priya", row_id, "com.example.editor", enabled=True,
                    client_token="pair-recovery-token",
                )
        self.assertEqual(dictionary.load_dictionary()["corrections"], {})

        resolved = learning.lookup("pair-recovery-token")
        self.assertEqual(resolved["action_status"], "active")
        self.assertEqual(dictionary.load_dictionary()["corrections"], {"Prea": "Priya"})
        self.assertEqual(learning.undo(resolved["action_id"])["status"], "removed")
        self.assertEqual(dictionary.load_dictionary()["corrections"], {})

    def test_journal_schema_migrates_writes_without_heard_text(self):
        with history._connect() as db:
            db.execute(
                "CREATE TABLE dictionary_writes (id INTEGER PRIMARY KEY AUTOINCREMENT, "
                "term TEXT NOT NULL, created_at REAL NOT NULL)"
            )
            db.execute("INSERT INTO dictionary_writes (term, created_at) VALUES ('OldTerm', 1.0)")
        learning.recover_pending_dictionary_writes()
        saved = dictionary.load_dictionary()
        self.assertIn("OldTerm", saved["terms"])
        self.assertEqual(saved["corrections"], {})

    def test_undo_after_a_manual_add_keeps_the_term_and_takes_back_the_pair(self):
        row_id = self._row()
        learned = learning.auto_learn("Versel", "Vercel", row_id, "com.example.editor", enabled=True)
        learning.add_explicit_term("Vercel")
        self.assertEqual(dictionary.load_dictionary()["corrections"], {"Versel": "Vercel"})

        self.assertEqual(learning.undo(learned["action_id"])["status"], "superseded")
        saved = dictionary.load_dictionary()
        self.assertIn("Vercel", saved["terms"])
        self.assertEqual(saved["corrections"], {})

    def test_undo_after_an_inbox_approval_of_the_same_pair_keeps_the_pair(self):
        row_id = self._row()
        learned = learning.auto_learn("Versel", "Vercel", row_id, "com.example.editor", enabled=True)
        approved = learning.propose("Versel", "Vercel", row_id, "com.example.editor")
        learning.act(approved["id"], "add")

        self.assertEqual(learning.undo(learned["action_id"])["status"], "superseded")
        self.assertEqual(dictionary.load_dictionary()["corrections"], {"Versel": "Vercel"})

    def test_an_approval_ends_when_its_term_is_removed(self):
        row_id = self._row()
        approved = learning.propose("Versel", "Vercel", row_id, "com.example.editor")
        learning.act(approved["id"], "add")
        learning.remove_explicit_term("Vercel")
        self.assertEqual(dictionary.load_dictionary()["corrections"], {})

        # The same pair is learned again, then a manual add takes the term.
        learned = learning.auto_learn("Versel", "Vercel", row_id, "com.example.editor", enabled=True)
        learning.add_explicit_term("Vercel")
        self.assertEqual(learning.undo(learned["action_id"])["status"], "superseded")
        saved = dictionary.load_dictionary()
        self.assertIn("Vercel", saved["terms"])
        self.assertEqual(saved["corrections"], {})

        # The old approval is spent, so the same fix can be offered again.
        learning.remove_explicit_term("Vercel")
        again = learning.propose("Versel", "Vercel", row_id, "com.example.editor")
        self.assertIsNotNone(again)
        with self.assertRaises(ValueError):
            learning.act(approved["id"], "add")

    def test_schema_migration_survives_another_process_adding_the_column_first(self):
        with history._connect() as db:
            db.execute(
                "CREATE TABLE dictionary_writes (id INTEGER PRIMARY KEY AUTOINCREMENT, "
                "term TEXT NOT NULL, created_at REAL NOT NULL)"
            )

            class RacingConnection:
                """Adds the column right after this process checked for it."""

                def __init__(self, real):
                    self.real = real
                    self.raced = False

                def execute(self, sql, *args):
                    result = self.real.execute(sql, *args)
                    if not self.raced and sql == "PRAGMA table_info(dictionary_writes)":
                        rows = result.fetchall()
                        self.raced = True
                        self.real.execute("ALTER TABLE dictionary_writes ADD COLUMN produced TEXT")
                        return rows
                    return result

            racing = RacingConnection(db)
            learning._ensure_schema(racing)
            self.assertTrue(racing.raced)
            self.assertTrue(learning._has_column(db, "dictionary_writes", "produced"))
            # A failure that is not this race still surfaces.
            with self.assertRaises(sqlite3.OperationalError):
                learning._add_column_once(db, "no_such_table", "produced", "TEXT")

    def test_automatic_learning_never_replaces_a_pair_for_another_term(self):
        row_id = self._row()
        approved = learning.propose("cash", "Kash", row_id, "com.example.editor")
        learning.act(approved["id"], "add")

        learned = learning.auto_learn("cash", "Cache", row_id, "com.example.editor", enabled=True)
        self.assertEqual(learned["status"], "learned")
        saved = dictionary.load_dictionary()
        self.assertIn("Cache", saved["terms"])
        self.assertEqual(saved["context_corrections"], {"cash": "Kash"})

        self.assertEqual(learning.undo(learned["action_id"])["status"], "removed")
        saved = dictionary.load_dictionary()
        self.assertNotIn("Cache", saved["terms"])
        self.assertEqual(saved["context_corrections"], {"cash": "Kash"})

    def test_auto_learn_split_saves_pair_and_undo_removes_it(self):
        row_id = self._row()
        words_file = Path(self.temporary.name) / "words"
        words_file.write_text("into\nnow\n")
        with patch.object(dictionary, "WORDS_PATH", words_file):
            learned = learning.auto_learn("tail scale", "Tailscale", row_id, "com.example.editor", enabled=True)
            self.assertEqual(learned["status"], "learned")
            saved = dictionary.load_dictionary()
            self.assertIn("Tailscale", saved["terms"])
            self.assertEqual(saved["corrections"].get("tail scale"), "Tailscale")
            self.assertEqual(saved["context_corrections"], {})

            supabase = learning.auto_learn("super base", "Supabase", row_id, "com.example.editor", enabled=True)
            self.assertEqual(supabase["status"], "learned")
            self.assertEqual(dictionary.load_dictionary()["corrections"].get("super base"), "Supabase")

            self.assertEqual(learning.undo(learned["action_id"])["status"], "removed")
            after_undo = dictionary.load_dictionary()
            self.assertNotIn("Tailscale", after_undo["terms"])
            self.assertNotIn("tail scale", after_undo["corrections"])

    def test_auto_learn_refuses_non_split_common_word_and_four_word_produced(self):
        row_id = self._row()
        words_file = Path(self.temporary.name) / "words"
        words_file.write_text("into\nnow\n")
        with patch.object(dictionary, "WORDS_PATH", words_file):
            with self.assertRaises(ValueError):
                learning.auto_learn("it now", "Now", row_id, "com.example.editor", enabled=True)
            with self.assertRaises(ValueError):
                learning.auto_learn("in to", "into", row_id, "com.example.editor", enabled=True)
            with self.assertRaises(ValueError):
                learning.auto_learn("one two three four", "Onetwothreefour", row_id, "com.example.editor", enabled=True)

    def test_case_only_special_casing_learns_term_only_and_refuses_ordinary_caps(self):
        row_id = self._row()
        learned = learning.auto_learn("Github", "GitHub", row_id, "com.example.editor", enabled=True)
        self.assertEqual(learned["status"], "learned")
        saved = dictionary.load_dictionary()
        self.assertIn("GitHub", saved["terms"])
        self.assertEqual(saved["corrections"], {})
        self.assertEqual(saved["context_corrections"], {})

        already = learning.auto_learn("Github", "GitHub", row_id, "com.example.editor", enabled=True)
        self.assertEqual(already["status"], "already_known")
        self.assertEqual(dictionary.load_dictionary()["corrections"], {})
        self.assertEqual(dictionary.load_dictionary()["context_corrections"], {})

        suggestion = learning.propose("Github", "GitHub", row_id, "com.example.editor")
        self.assertIsNotNone(suggestion)
        self.assertEqual(learning.act(suggestion["id"], "add")["status"], "added")
        after_add = dictionary.load_dictionary()
        self.assertIn("GitHub", after_add["terms"])
        self.assertEqual(after_add["corrections"], {})
        self.assertEqual(after_add["context_corrections"], {})

        for produced, replacement in (("the", "The"), ("github", "Github"), ("GitHub", "GitHub")):
            with self.assertRaises(ValueError):
                learning.auto_learn(produced, replacement, row_id, "com.example.editor", enabled=True)
            with self.assertRaises(ValueError):
                learning.propose(produced, replacement, row_id, "com.example.editor")

    def test_capitals_only_fix_to_an_ordinary_word_is_never_learned_without_approval(self):
        row_id = self._row()
        words_file = Path(self.temporary.name) / "words"
        words_file.write_text("it\nus\ncar\nmaco\n")
        with patch.object(dictionary, "WORDS_PATH", words_file):
            before = dictionary.load_dictionary()["terms"]
            # All capitals is how emphasis looks, whatever the word: no word
            # list can tell "STORIES" from "NASA", so each one asks first.
            for produced, replacement in (
                ("it", "IT"), ("us", "US"), ("cars", "CARS"),
                ("stories", "STORIES"), ("approved", "APPROVED"), ("nasa", "NASA"),
            ):
                with self.assertRaises(ValueError):
                    learning.auto_learn(produced, replacement, row_id, "com.example.editor", enabled=True)
            self.assertEqual(dictionary.load_dictionary()["terms"], before)
            # The inbox still offers it: the user sees the pair before it is saved.
            for produced, replacement in (("it", "IT"), ("stories", "STORIES"), ("nasa", "NASA")):
                self.assertIsNotNone(learning.propose(produced, replacement, row_id, "com.example.editor"))
            self.assertEqual(dictionary.load_dictionary()["terms"], before)
            # Mixed capitals are a name's own spelling. "maco" plus "s" does not make it ordinary.
            for produced, replacement in (("Macos", "macOS"), ("Iphone", "iPhone")):
                learned = learning.auto_learn(produced, replacement, row_id, "com.example.editor", enabled=True)
                self.assertEqual(learned["status"], "learned")

    def test_a_recased_fix_is_offered_after_another_spelling_was_added(self):
        row_id = self._row()
        first = learning.propose("Github", "GITHUB", row_id, "com.example.editor")
        self.assertEqual(learning.act(first["id"], "add")["status"], "added")
        self.assertIn("GITHUB", dictionary.load_dictionary()["terms"])

        second = learning.propose("GITHUB", "GitHub", row_id, "com.example.editor")
        self.assertIsNotNone(second)
        self.assertEqual(learning.act(second["id"], "add")["status"], "added")
        terms = dictionary.load_dictionary()["terms"]
        self.assertIn("GitHub", terms)
        self.assertNotIn("GITHUB", terms)

    def test_the_same_fix_from_two_apps_is_one_suggestion_and_add_settles_both(self):
        learning.add_explicit_term("Priya")
        row_editor = self._row("com.example.editor")
        row_chat = self._row("com.example.chat")
        first = learning.propose("Prea", "Priya", row_editor, "com.example.editor")
        self.assertIsNotNone(first)
        self.assertIsNone(learning.propose("Prea", "Priya", row_chat, "com.example.chat"))
        self.assertEqual(len(learning.list_suggestions()), 1)

        # A card queued by an older build for the other app is settled too.
        with history._connect() as db:
            db.execute(
                """INSERT INTO learned_suggestions
                   (produced, replacement, row_id, app_bundle_id, created_at, reason,
                    produced_key, replacement_key)
                   VALUES ('Prea', 'Priya', ?, 'com.example.chat', 1.0, 'post_insert_edit', 'prea', 'priya')""",
                (row_chat,),
            )
        self.assertEqual(len(learning.list_suggestions()), 2)
        self.assertEqual(learning.act(first["id"], "add")["status"], "added")
        self.assertEqual(learning.list_suggestions(), [])
        self.assertEqual(dictionary.load_dictionary()["corrections"], {"Prea": "Priya"})

    def test_remove_explicit_correction_removes_from_either_map_and_keeps_term(self):
        row_id = self._row()
        direct = learning.propose("tail scale", "Tailscale", row_id, "com.example.editor")
        contextual = learning.propose("cash", "Kash", row_id, "com.example.editor")
        learning.act(direct["id"], "add")
        learning.act(contextual["id"], "add")

        after_direct = learning.remove_explicit_correction("Tail Scale", "Tailscale")
        self.assertIn("Tailscale", after_direct["terms"])
        self.assertEqual(after_direct["corrections"], {})
        self.assertEqual(after_direct["context_corrections"], {"cash": "Kash"})

        after_context = learning.remove_explicit_correction("CASH", "Kash")
        self.assertIn("Kash", after_context["terms"])
        self.assertEqual(after_context["corrections"], {})
        self.assertEqual(after_context["context_corrections"], {})

        # Removing a missing pair is a no-op and returns the dictionary unchanged.
        unchanged = learning.remove_explicit_correction("missing", "NoSuchTerm")
        self.assertEqual(unchanged, after_context)

    def test_remove_explicit_correction_leaves_pair_for_another_term_alone(self):
        dictionary.add_term("Priya", "Prea")
        saved = learning.remove_explicit_correction("Prea", "Pria")
        self.assertEqual(saved["corrections"], {"Prea": "Priya"})

    def test_remove_explicit_correction_spends_approval_so_fix_can_be_offered_again(self):
        row_id = self._row()
        approved = learning.propose("Versel", "Vercel", row_id, "com.example.editor")
        learning.act(approved["id"], "add")
        self.assertIsNone(learning.propose("Versel", "Vercel", row_id, "com.example.editor"))

        learning.remove_explicit_correction("Versel", "Vercel")
        self.assertIn("Vercel", dictionary.load_dictionary()["terms"])
        self.assertEqual(dictionary.load_dictionary()["corrections"], {})

        again = learning.propose("Versel", "Vercel", row_id, "com.example.editor")
        self.assertIsNotNone(again)
        with self.assertRaises(ValueError):
            learning.act(approved["id"], "add")

    def test_a_pending_inbox_add_cannot_bring_a_removed_pair_back(self):
        with history._connect() as db:
            learning._ensure_schema(db)
            db.execute(
                "INSERT INTO dictionary_writes (term, created_at, produced) VALUES (?, ?, ?)",
                ("Tailscale", 1.0, "tail scale"),
            )

        learning.remove_explicit_correction("TAIL SCALE", "Tailscale")
        learning.recover_pending_dictionary_writes()
        saved = dictionary.load_dictionary()
        self.assertIn("Tailscale", saved["terms"])
        self.assertEqual(saved["corrections"], {})
        self.assertEqual(saved["context_corrections"], {})
        with history._connect() as db:
            self.assertEqual(db.execute("SELECT COUNT(*) FROM dictionary_writes").fetchone()[0], 0)

    def test_a_removed_pair_stays_removed_when_an_interrupted_learn_is_resolved(self):
        row_id = self._row()
        original_add_term = dictionary.add_term

        def save_then_fail(*args, **kwargs):
            original_add_term(*args, **kwargs)
            raise OSError("synthetic dictionary failure")

        with patch.object(dictionary, "add_term", side_effect=save_then_fail):
            with self.assertRaises(OSError):
                learning.auto_learn(
                    "Prea", "Priya", row_id, "com.example.editor", enabled=True,
                    client_token="interrupted-token",
                )
        self.assertEqual(dictionary.load_dictionary()["corrections"], {"Prea": "Priya"})

        after = learning.remove_explicit_correction("Prea", "Priya")
        self.assertEqual(after["corrections"], {})
        self.assertIn("Priya", after["terms"])

        # The app resolves the interrupted learn by its token, or sends it again.
        resolved = learning.lookup("interrupted-token")
        self.assertEqual(resolved["status"], "learned")
        self.assertEqual(dictionary.load_dictionary()["corrections"], {})
        retried = learning.auto_learn(
            "Prea", "Priya", row_id, "com.example.editor", enabled=True,
            client_token="interrupted-token",
        )
        self.assertEqual(retried["status"], "learned")
        self.assertEqual(dictionary.load_dictionary()["corrections"], {})
        # Undo still takes the word back.
        self.assertEqual(learning.undo(resolved["action_id"])["status"], "removed")
        self.assertNotIn("Priya", dictionary.load_dictionary()["terms"])

    def test_an_interrupted_removal_has_already_spent_the_approval(self):
        row_id = self._row()
        approved = learning.propose("Versel", "Vercel", row_id, "com.example.editor")
        learning.act(approved["id"], "add")
        original_remove = dictionary.remove_correction

        def remove_then_fail(*args, **kwargs):
            original_remove(*args, **kwargs)
            raise OSError("synthetic interruption")

        with patch.object(dictionary, "remove_correction", side_effect=remove_then_fail):
            with self.assertRaises(OSError):
                learning.remove_explicit_correction("Versel", "Vercel")
        self.assertEqual(dictionary.load_dictionary()["corrections"], {})
        # The pair is gone, so the same fix can be offered and learned again.
        self.assertIsNotNone(learning.propose("Versel", "Vercel", row_id, "com.example.editor"))

    def test_a_pair_journaled_while_it_is_being_removed_does_not_come_back(self):
        row_id = self._row()
        approved = learning.propose("Versel", "Vercel", row_id, "com.example.editor")
        learning.act(approved["id"], "add")
        real_begin = learning._begin_ownership_transaction
        calls = []

        def begin_after_a_late_journal_entry(db):
            calls.append(1)
            if len(calls) == 2:
                # Another writer journals the same pair while no lock is held.
                db.commit()
                with history._connect() as other:
                    other.execute(
                        "INSERT INTO dictionary_writes (term, created_at, produced) VALUES (?, ?, ?)",
                        ("Vercel", 1.0, "Versel"),
                    )
            real_begin(db)

        with patch.object(learning, "_begin_ownership_transaction", side_effect=begin_after_a_late_journal_entry):
            after = learning.remove_explicit_correction("Versel", "Vercel")
        self.assertEqual(after["corrections"], {})
        learning.recover_pending_dictionary_writes()
        saved = dictionary.load_dictionary()
        self.assertEqual(saved["corrections"], {})
        self.assertIn("Vercel", saved["terms"])

    def test_remove_explicit_correction_ignores_a_row_with_an_old_spelling(self):
        row_id = self._row()
        approved = learning.propose("Gittub", "GitHub", row_id, "com.example.editor")
        learning.act(approved["id"], "add")
        self.assertEqual(dictionary.load_dictionary()["corrections"], {"Gittub": "GitHub"})

        # A stale row showed another spelling of the word. The saved pair is not that row.
        unchanged = learning.remove_explicit_correction("Gittub", "GITHUB")
        self.assertEqual(unchanged["corrections"], {"Gittub": "GitHub"})
        # Its approval still stands, so the same fix is not offered again.
        self.assertIsNone(learning.propose("Gittub", "GitHub", row_id, "com.example.editor"))


if __name__ == "__main__":
    unittest.main()
