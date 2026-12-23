from __future__ import annotations

import sqlite3
import threading
import time
from typing import Any

from . import dictionary, history

MAX_PHRASE_CHARS = 200
MAX_PHRASE_WORDS = 12
MAX_APP_CHARS = 300
MAX_SUGGESTIONS = 100
MAX_CLIENT_TOKEN_CHARS = 128

_LOCK = threading.RLock()

_SCHEMA = """
CREATE TABLE IF NOT EXISTS learned_suggestions (
    id INTEGER PRIMARY KEY AUTOINCREMENT,
    produced TEXT NOT NULL,
    replacement TEXT NOT NULL,
    row_id INTEGER NOT NULL,
    app_bundle_id TEXT NOT NULL,
    created_at REAL NOT NULL,
    reason TEXT NOT NULL,
    status TEXT NOT NULL DEFAULT 'pending',
    produced_key TEXT NOT NULL,
    replacement_key TEXT NOT NULL
)
"""

_SUPPRESSION_SCHEMA = """
CREATE TABLE IF NOT EXISTS learned_suppressions (
    produced_key TEXT PRIMARY KEY,
    created_at REAL NOT NULL
)
"""

_ACTION_SCHEMA = """
CREATE TABLE IF NOT EXISTS learning_actions (
    id INTEGER PRIMARY KEY AUTOINCREMENT,
    produced TEXT NOT NULL,
    term TEXT NOT NULL,
    term_key TEXT NOT NULL,
    row_id INTEGER NOT NULL,
    app_bundle_id TEXT NOT NULL,
    created_at REAL NOT NULL,
    client_token TEXT,
    status TEXT NOT NULL DEFAULT 'active'
)
"""

_DICTIONARY_WRITE_SCHEMA = """
CREATE TABLE IF NOT EXISTS dictionary_writes (
    id INTEGER PRIMARY KEY AUTOINCREMENT,
    term TEXT NOT NULL,
    created_at REAL NOT NULL,
    produced TEXT
)
"""


def _ensure_schema(db: Any) -> None:
    db.execute(_SCHEMA)
    db.execute(_SUPPRESSION_SCHEMA)
    db.execute(_ACTION_SCHEMA)
    db.execute(_DICTIONARY_WRITE_SCHEMA)
    _add_column_once(db, "learning_actions", "client_token", "TEXT")
    _add_column_once(db, "dictionary_writes", "produced", "TEXT")
    db.execute(
        "CREATE INDEX IF NOT EXISTS learning_actions_term_idx "
        "ON learning_actions(term_key, status)"
    )
    db.execute(
        "CREATE UNIQUE INDEX IF NOT EXISTS learning_actions_client_token_idx "
        "ON learning_actions(client_token) WHERE client_token IS NOT NULL"
    )
    db.execute(
        "CREATE INDEX IF NOT EXISTS learned_suggestions_pending_idx "
        "ON learned_suggestions(status, created_at DESC)"
    )


def _has_column(db: Any, table: str, column: str) -> bool:
    return column in {row[1] for row in db.execute(f"PRAGMA table_info({table})")}


def _add_column_once(db: Any, table: str, column: str, declaration: str) -> None:
    """Add a column an older store lacks. Two processes may try at the same moment."""
    if _has_column(db, table, column):
        return
    try:
        db.execute(f"ALTER TABLE {table} ADD COLUMN {column} {declaration}")
    except sqlite3.OperationalError:
        # Another process added it between the check and the change.
        if not _has_column(db, table, column):
            raise


def _phrase(value: Any, name: str) -> str:
    if not isinstance(value, str):
        raise ValueError(f"Invalid {name}")
    value = value.strip()
    if not value or len(value) > MAX_PHRASE_CHARS or len(value.split()) > MAX_PHRASE_WORDS:
        raise ValueError(f"Invalid {name}")
    if any(ord(char) < 32 or ord(char) == 127 for char in value):
        raise ValueError(f"Invalid {name}")
    return value


def _app_bundle(value: Any) -> str:
    if not isinstance(value, str):
        raise ValueError("Invalid app_bundle_id")
    value = value.strip()
    if not value or len(value) > MAX_APP_CHARS:
        raise ValueError("Invalid app_bundle_id")
    if any(ord(char) < 32 or ord(char) == 127 for char in value):
        raise ValueError("Invalid app_bundle_id")
    return value


def _row_id(value: Any) -> int:
    if not isinstance(value, int) or isinstance(value, bool) or value < 1:
        raise ValueError("row_id must be an integer")
    return value


def _action_id(value: Any) -> int:
    if not isinstance(value, int) or isinstance(value, bool) or value < 1:
        raise ValueError("action_id must be an integer")
    return value


def _client_token(value: Any) -> str:
    if (
        not isinstance(value, str)
        or not 1 <= len(value) <= MAX_CLIENT_TOKEN_CHARS
        or any(char not in "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789_-" for char in value)
    ):
        raise ValueError("Invalid client_token")
    return value


def _single_word(value: str, name: str) -> str:
    words = value.split()
    if len(words) != 1 or any(char.isspace() for char in value):
        raise ValueError(f"Invalid {name}")
    return words[0]


def _edit_distance(first: str, second: str) -> int:
    if len(first) < len(second):
        first, second = second, first
    previous = list(range(len(second) + 1))
    for index, char in enumerate(first, start=1):
        current = [index]
        for other_index, other_char in enumerate(second, start=1):
            cost = 0 if char == other_char else 1
            current.append(
                min(
                    previous[other_index] + 1,
                    current[other_index - 1] + 1,
                    previous[other_index - 1] + cost,
                )
            )
        previous = current
    return previous[-1]


def _is_real_split(words: list[str], replacement: str) -> bool:
    if not 2 <= len(words) <= 3:
        return False
    joined = "".join(words).casefold()
    target = replacement.casefold()
    if not joined or not target or joined[0] != target[0]:
        return False
    if _edit_distance(joined, target) > min(2, len(replacement) // 3):
        return False
    return not dictionary.is_common_word(replacement)


def _is_case_only_fix(produced: str, replacement: str) -> bool:
    return (
        len(produced.split()) == 1
        and len(replacement.split()) == 1
        and produced.casefold() == replacement.casefold()
        and produced != replacement
        and any(char.isupper() for char in replacement[1:])
    )


def _suggestion(row: Any) -> dict[str, Any]:
    return {
        "id": row[0],
        "produced": row[1],
        "replacement": row[2],
        "row_id": row[3],
        "app_bundle_id": row[4],
        "created_at": row[5],
        "reason": row[6],
    }


def _supersede_open_actions(db: Any, term: str, *, excluding_action_id: int | None = None) -> None:
    query = (
        "UPDATE learning_actions SET status = 'superseded' "
        "WHERE term_key = ? AND status IN ('active', 'preparing')"
    )
    parameters: tuple[Any, ...] = (term.casefold(),)
    if excluding_action_id is not None:
        query += " AND id != ?"
        parameters += (excluding_action_id,)
    db.execute(query, parameters)


def _begin_ownership_transaction(db: Any) -> None:
    """Take the SQLite writer lock before reading or changing dictionary ownership."""
    db.commit()
    db.execute("BEGIN IMMEDIATE")


def _dictionary_term(term_key: str) -> str | None:
    return next(
        (term for term in dictionary.load_dictionary()["terms"] if term.casefold() == term_key),
        None,
    )


def _activate_preparing_action(db: Any, action_id: int, term: str) -> None:
    _supersede_open_actions(db, term, excluding_action_id=action_id)
    db.execute(
        "UPDATE learning_actions SET status = 'active' WHERE id = ? AND status = 'preparing'",
        (action_id,),
    )


def _complete_preparing_action(db: Any, action_id: int, term: str) -> str:
    """Finish a preparing action only while its ownership is still valid."""
    row = db.execute(
        "SELECT status, produced FROM learning_actions WHERE id = ?",
        (action_id,),
    ).fetchone()
    if row is None or row[0] != "preparing":
        return row[0] if row is not None else "undone"
    _write_action_term_and_pair(term, row[1])
    _activate_preparing_action(db, action_id, term)
    return "active"


def _write_action_term_and_pair(term: str, produced: str) -> None:
    """Save an automatic action's term and pair in one dictionary write.

    An interruption leaves both or neither, and writing them again is
    harmless. An automatic action never replaces a pair that already sends
    the heard word to another term: Undo could not bring that pair back.
    """
    dictionary.add_term(term, produced, replace_pair=False)


def _pair_has_another_owner(db: Any, action_id: int, produced: str, term: str) -> bool:
    """True when an inbox approval or another active action stands behind a pair."""
    produced_key = produced.casefold()
    term_key = term.casefold()
    if db.execute(
        """SELECT 1 FROM learned_suggestions
           WHERE produced_key = ? AND replacement_key = ? AND status = 'added'""",
        (produced_key, term_key),
    ).fetchone():
        return True
    others = db.execute(
        "SELECT produced FROM learning_actions WHERE term_key = ? AND status = 'active' AND id != ?",
        (term_key, action_id),
    ).fetchall()
    return any(other.casefold() == produced_key for (other,) in others)


def _recover_dictionary_writes(db: Any) -> None:
    rows = db.execute("SELECT id, term, produced FROM dictionary_writes ORDER BY id").fetchall()
    for write_id, term, produced in rows:
        _supersede_open_actions(db, term)
        dictionary.add_term(term, produced)
        db.execute("DELETE FROM dictionary_writes WHERE id = ?", (write_id,))


def _journal_dictionary_write(db: Any, term: str, produced: str | None = None) -> int:
    """Journal one dictionary write: a term, and the heard text when a pair goes with it."""
    cursor = db.execute(
        "INSERT INTO dictionary_writes (term, created_at, produced) VALUES (?, ?, ?)",
        (term, time.time(), produced),
    )
    return cursor.lastrowid


def _write_journaled_dictionary_term(db: Any, write_id: int, term: str) -> dict[str, Any]:
    # The journal commit makes interruption recoverable. Reacquire the
    # ownership lock before touching YAML so an auto-learning handoff cannot
    # interleave with this explicit add.
    _begin_ownership_transaction(db)
    row = db.execute("SELECT term, produced FROM dictionary_writes WHERE id = ?", (write_id,)).fetchone()
    if row is None:
        # A removal cancelled this write. Neither the term nor its pair is saved.
        return dictionary.load_dictionary()
    # A new automatic action may have appeared after the journal commit.
    # Transfer ownership again while holding the writer lock through YAML.
    _supersede_open_actions(db, row[0])
    # The term and its pair go in one write, while the journal row still stands.
    dictionary_data = dictionary.add_term(row[0], row[1])
    db.execute("DELETE FROM dictionary_writes WHERE id = ?", (write_id,))
    return dictionary_data


def recover_pending_dictionary_writes() -> None:
    """Finish durable manual dictionary writes left by an interrupted engine."""
    with _LOCK, history._connect() as db:
        _ensure_schema(db)
        _begin_ownership_transaction(db)
        _recover_dictionary_writes(db)


def add_explicit_term(term: str) -> dict[str, Any]:
    """Add a user-owned term and transfer ownership from auto-learning actions."""
    with _LOCK:
        with history._connect() as db:
            _ensure_schema(db)
            _begin_ownership_transaction(db)
            _recover_dictionary_writes(db)
            _supersede_open_actions(db, term)
            write_id = _journal_dictionary_write(db, term)
            return _write_journaled_dictionary_term(db, write_id, term)


def remove_explicit_term(term: str) -> dict[str, Any]:
    """Remove a term after cancelling any interrupted manual add for it."""
    term_key = term.casefold()
    with _LOCK:
        with history._connect() as db:
            _ensure_schema(db)
            _begin_ownership_transaction(db)
            pending = db.execute("SELECT id, term FROM dictionary_writes").fetchall()
            for write_id, pending_term in pending:
                if pending_term.casefold() == term_key:
                    db.execute("DELETE FROM dictionary_writes WHERE id = ?", (write_id,))
            # Preserve the durable cancellation before the separate YAML write,
            # then serialize the removal itself with other ownership mutations.
            _begin_ownership_transaction(db)
            dictionary_data = dictionary.remove_term(term)
            # The term's pairs went with it. An inbox approval of one of them
            # no longer stands behind a pair that is learned again later, and
            # the same fix may be offered again.
            db.execute(
                "UPDATE learned_suggestions SET status = 'removed' WHERE replacement_key = ? AND status = 'added'",
                (term_key,),
            )
            return dictionary_data


def _saved_pair_target(heard_key: str) -> str | None:
    saved = dictionary.load_dictionary()
    for bucket in ("corrections", "context_corrections"):
        for key, value in saved[bucket].items():
            if str(key).casefold() == heard_key:
                return str(value)
    return None


def remove_explicit_correction(heard: str, term: str) -> dict[str, Any]:
    """Remove one learned pair, as the Dictionary screen showed it. The term stays."""
    heard_key = heard.strip().casefold()
    term = term.strip()
    term_key = term.casefold()
    with _LOCK:
        with history._connect() as db:
            _ensure_schema(db)
            while True:
                # Each pass holds the writer lock. A pass that changes the
                # database goes round again, which commits it before the
                # dictionary file is touched: an interruption can then never
                # bring the pair back. The pass that finds nothing left to
                # settle removes the pair while it still holds the lock.
                _begin_ownership_transaction(db)
                settled = db.execute("SELECT 1 FROM dictionary_writes LIMIT 1").fetchone() is not None
                # A pending inbox Add reaches the file first, so no journal
                # row is left that could write the pair again later.
                _recover_dictionary_writes(db)
                if _saved_pair_target(heard_key) != term:
                    # A stale row: the pair is gone, or the heard word now
                    # points to another spelling. Nothing here is that row.
                    return dictionary.load_dictionary()
                # An interrupted automatic learn whose pair reached the file
                # counts as learned. Resolving its token later must not write
                # the pair a second time.
                preparing = db.execute(
                    "SELECT id, term, produced FROM learning_actions WHERE term_key = ? AND status = 'preparing'",
                    (term_key,),
                ).fetchall()
                for action_id, action_term, action_produced in preparing:
                    if action_produced.casefold() == heard_key:
                        _activate_preparing_action(db, action_id, action_term)
                        settled = True
                # An inbox approval no longer stands behind the pair, and the
                # same fix may be offered again.
                spent = db.execute(
                    """UPDATE learned_suggestions SET status = 'removed'
                       WHERE produced_key = ? AND replacement_key = ? AND status = 'added'""",
                    (heard_key, term_key),
                )
                if not settled and spent.rowcount == 0:
                    return dictionary.remove_correction(heard, term)


def propose(
    produced: str,
    replacement: str,
    row_id: int,
    app_bundle_id: str,
    *,
    reason: str = "post_insert_edit",
) -> dict[str, Any] | None:
    """Queue a bounded suggestion for the matching history row.

    ``reason`` is "review" when the nightly review found it. An ignored fix may
    be offered again after a new edit, but a review never repeats itself.
    """
    if reason not in {"post_insert_edit", "review"}:
        raise ValueError("Invalid suggestion reason")
    produced = _phrase(produced, "produced")
    replacement = _phrase(replacement, "replacement")
    row_id = _row_id(row_id)
    app_bundle_id = _app_bundle(app_bundle_id)
    if produced.casefold() == replacement.casefold() and not _is_case_only_fix(produced, replacement):
        raise ValueError("A suggestion must change the phrase")
    produced_key = produced.casefold()
    replacement_key = replacement.casefold()

    with _LOCK, history._connect() as db:
        _ensure_schema(db)
        owner = db.execute(
            "SELECT app_bundle_id FROM dictations WHERE id = ?", (row_id,)
        ).fetchone()
        if owner is None or owner[0] != app_bundle_id:
            raise ValueError("History row does not belong to app")
        if db.execute(
            "SELECT 1 FROM learned_suppressions WHERE produced_key = ?",
            (produced_key,),
        ).fetchone():
            return None
        if reason == "review" and db.execute(
            "SELECT 1 FROM learned_suggestions WHERE produced_key = ? AND replacement_key = ?",
            (produced_key, replacement_key),
        ).fetchone():
            return None
        # A learned fix is global, so the same fix from another app is the same
        # suggestion. The exact spelling counts: after "GITHUB" was added, a
        # later fix to "GitHub" is a new suggestion.
        if db.execute(
            """SELECT 1 FROM learned_suggestions
               WHERE produced_key = ? AND replacement = ?
                 AND status NOT IN ('ignored', 'removed')""",
            (produced_key, replacement),
        ).fetchone():
            return None
        created_at = time.time()
        cursor = db.execute(
            """INSERT INTO learned_suggestions
               (produced, replacement, row_id, app_bundle_id, created_at, reason,
                produced_key, replacement_key)
               VALUES (?, ?, ?, ?, ?, ?, ?, ?)""",
            (
                produced,
                replacement,
                row_id,
                app_bundle_id,
                created_at,
                reason,
                produced_key,
                replacement_key,
            ),
        )
        return {
            "id": cursor.lastrowid,
            "produced": produced,
            "replacement": replacement,
            "row_id": row_id,
            "app_bundle_id": app_bundle_id,
            "created_at": created_at,
            "reason": reason,
        }


def list_suggestions(limit: int = MAX_SUGGESTIONS) -> list[dict[str, Any]]:
    if not isinstance(limit, int) or isinstance(limit, bool) or not 1 <= limit <= MAX_SUGGESTIONS:
        raise ValueError("limit must be 1 through 100")
    with _LOCK, history._connect() as db:
        _ensure_schema(db)
        rows = db.execute(
            """SELECT id, produced, replacement, row_id, app_bundle_id, created_at, reason
               FROM learned_suggestions WHERE status = 'pending'
               ORDER BY created_at DESC, id DESC LIMIT ?""",
            (limit,),
        ).fetchall()
        return [_suggestion(row) for row in rows]


def act(suggestion_id: int, action: str) -> dict[str, Any]:
    suggestion_id = _row_id(suggestion_id)
    if action not in {"add", "ignore", "never_ask"}:
        raise ValueError("Invalid learned action")
    with _LOCK, history._connect() as db:
        _ensure_schema(db)
        if action == "add":
            _begin_ownership_transaction(db)
            _recover_dictionary_writes(db)
        row = db.execute(
            """SELECT id, produced, replacement, row_id, app_bundle_id, created_at, reason,
                      status, produced_key
               FROM learned_suggestions WHERE id = ?""",
            (suggestion_id,),
        ).fetchone()
        if row is None:
            raise ValueError("Unknown suggestion")
        status = row[7]
        desired = {"add": "added", "ignore": "ignored", "never_ask": "never_ask"}[action]
        if status == desired:
            return {"suggestion_id": suggestion_id, "status": desired}
        if status != "pending":
            raise ValueError("Suggestion was already handled")
        # Suggestion acceptance writes its term to the dictionary here.
        if action == "add":
            _supersede_open_actions(db, row[2])
            write_id = _journal_dictionary_write(db, row[2], row[1])
        if action == "never_ask":
            db.execute(
                "INSERT OR IGNORE INTO learned_suppressions (produced_key, created_at) VALUES (?, ?)",
                (row[8], time.time()),
            )
            db.execute(
                "UPDATE learned_suggestions SET status = 'never_ask' WHERE produced_key = ? AND status = 'pending'",
                (row[8],),
            )
        else:
            db.execute(
                "UPDATE learned_suggestions SET status = ? WHERE id = ?",
                (desired, suggestion_id),
            )
        if action == "add":
            # The same fix queued from another app is settled by this Add.
            db.execute(
                """UPDATE learned_suggestions SET status = 'added'
                   WHERE produced_key = ? AND replacement = ? AND status = 'pending'""",
                (row[8], row[2]),
            )
            _write_journaled_dictionary_term(db, write_id, row[2])
        return {"suggestion_id": suggestion_id, "status": desired}


def auto_learn(
    produced: str,
    replacement: str,
    row_id: int,
    app_bundle_id: str,
    *,
    enabled: bool,
    client_token: str | None = None,
) -> dict[str, Any]:
    """Learn one accepted correction and return an action-scoped undo token."""
    produced = _phrase(produced, "produced")
    replacement = _single_word(_phrase(replacement, "replacement"), "replacement")
    produced_words = produced.split()
    if len(produced_words) == 1:
        produced = _single_word(produced, "produced")
    elif _is_real_split(produced_words, replacement):
        produced = " ".join(produced_words)
    else:
        raise ValueError("Invalid produced")
    row_id = _row_id(row_id)
    app_bundle_id = _app_bundle(app_bundle_id)
    if client_token is not None:
        client_token = _client_token(client_token)
    if not enabled:
        return {"status": "disabled", "term": replacement}
    if produced.casefold() == replacement.casefold():
        if not _is_case_only_fix(produced, replacement):
            raise ValueError("A learning action must change the word")
        # "it" -> "IT" would recase an ordinary word in every later
        # dictation. The app falls back to the inbox, where the user sees
        # the pair before it is saved. All capitals is how emphasis looks
        # ("STORIES"), and no word list can tell that from "NASA", so every
        # all-capitals fix asks first. Mixed capitals are a name's own
        # spelling ("macOS"); there only an exact dictionary word asks first,
        # because the word list holds "maco".
        if replacement.isupper() or dictionary.is_common_word(replacement, inflected=False):
            raise ValueError("This capitals-only fix needs approval")

    term_key = replacement.casefold()
    with _LOCK:
        with history._connect() as db:
            _ensure_schema(db)
            _begin_ownership_transaction(db)
            owner = db.execute(
                "SELECT app_bundle_id FROM dictations WHERE id = ?", (row_id,)
            ).fetchone()
            if owner is None or owner[0] != app_bundle_id:
                raise ValueError("History row does not belong to app")
            if client_token is not None:
                existing_action = db.execute(
                    "SELECT id, term, term_key, status, created_at FROM learning_actions WHERE client_token = ?",
                    (client_token,),
                ).fetchone()
                if existing_action is not None:
                    # A prior journal may have reached YAML while this token
                    # was preparing. Recover it under the same ownership lock,
                    # then re-read the action before completing it.
                    _recover_dictionary_writes(db)
                    existing_action = db.execute(
                        "SELECT id, term, term_key, status, created_at FROM learning_actions WHERE client_token = ?",
                        (client_token,),
                    ).fetchone()
                    if existing_action[3] == "preparing":
                        action_status = _complete_preparing_action(
                            db, existing_action[0], existing_action[1]
                        )
                        db.commit()
                    else:
                        action_status = existing_action[3]
                    return {
                        "status": "learned",
                        "term": existing_action[1],
                        "action_id": existing_action[0],
                        "created_at": existing_action[4],
                        "client_token": client_token,
                        "action_status": action_status,
                    }
            terms = dictionary.load_dictionary()["terms"]
            existing = next((term for term in terms if term.casefold() == term_key), None)
            if existing is not None:
                # No action is created here, so nothing could undo a pair: save none.
                return {"status": "already_known", "term": existing}
            created_at = time.time()
            cursor = db.execute(
                """INSERT INTO learning_actions
                   (produced, term, term_key, row_id, app_bundle_id, created_at, client_token, status)
                   VALUES (?, ?, ?, ?, ?, ?, ?, 'preparing')""",
                (produced, replacement, term_key, row_id, app_bundle_id, created_at, client_token),
            )
            action_id = cursor.lastrowid
            # Journal the action before the separate YAML store. Reconciliation
            # can then tell whether the term reached disk after an interruption.
            db.commit()
            _begin_ownership_transaction(db)
            _recover_dictionary_writes(db)
            action_status = _complete_preparing_action(db, action_id, replacement)
            db.commit()
            return {
                "status": "learned",
                "term": replacement,
                "action_id": action_id,
                "created_at": created_at,
                "client_token": client_token,
                "action_status": action_status,
            }


def lookup(client_token: str) -> dict[str, Any]:
    """Resolve a token and finish or discard an interrupted journaled action."""
    client_token = _client_token(client_token)
    with _LOCK, history._connect() as db:
        _ensure_schema(db)
        _begin_ownership_transaction(db)
        _recover_dictionary_writes(db)
        row = db.execute(
            "SELECT id, term, status, created_at, produced FROM learning_actions WHERE client_token = ?",
            (client_token,),
        ).fetchone()
        if row is None:
            return {"status": "not_found", "client_token": client_token}
        if row[2] == "preparing":
            if _dictionary_term(row[1].casefold()) is None:
                db.execute("DELETE FROM learning_actions WHERE id = ? AND status = 'preparing'", (row[0],))
                return {"status": "not_found", "client_token": client_token}
            # The term reached the dictionary. Make sure its pair did too
            # before the action counts as learned.
            _write_action_term_and_pair(row[1], row[4])
            _activate_preparing_action(db, row[0], row[1])
            action_status = "active"
        else:
            action_status = row[2]
        return {
            "status": "learned",
            "action_id": row[0],
            "term": row[1],
            "action_status": action_status,
            "created_at": row[3],
            "client_token": client_token,
        }


def undo(action_id: int) -> dict[str, Any]:
    """Undo only the vocabulary term owned by one active learning action."""
    action_id = _action_id(action_id)
    with _LOCK:
        with history._connect() as db:
            _ensure_schema(db)
            # Claim the cross-process SQLite write lock before deciding who
            # owns the term. Manual adds use the same database before taking
            # the dictionary flock, so their ownership transfer cannot land
            # between this check and the conditional dictionary removal.
            db.commit()
            db.execute("BEGIN IMMEDIATE")
            _recover_dictionary_writes(db)
            row = db.execute(
                "SELECT id, produced, term, term_key, status FROM learning_actions WHERE id = ?",
                (action_id,),
            ).fetchone()
            if row is None:
                raise ValueError("Unknown learning action")
            if row[4] != "active":
                if row[4] == "superseded" and not _pair_has_another_owner(db, action_id, row[1], row[2]):
                    # The term now belongs to someone else, but nobody else
                    # asked for this pair. Undo still takes it back.
                    dictionary.remove_correction(row[1], row[2])
                return {"status": row[4], "action_id": action_id, "term": row[2]}
            other_rows = db.execute(
                "SELECT produced FROM learning_actions WHERE term_key = ? AND status = 'active' AND id != ?",
                (row[3], action_id),
            ).fetchall()
            if other_rows:
                produced_key = row[1].casefold()
                if not any(other_produced.casefold() == produced_key for (other_produced,) in other_rows):
                    dictionary.remove_correction(row[1], row[2])
                db.execute(
                    "UPDATE learning_actions SET status = 'undone' WHERE id = ? AND status = 'active'",
                    (action_id,),
                )
                return {"status": "preserved", "action_id": action_id, "term": row[2]}
            result = dictionary.remove_unique_term(row[2], heard=row[1])
            db.execute(
                "UPDATE learning_actions SET status = 'undone' WHERE id = ? AND status = 'active'",
                (action_id,),
            )
            return {"status": result, "action_id": action_id, "term": row[2]}
