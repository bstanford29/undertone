from __future__ import annotations

import inspect
import json
import logging
import math
import os
import re
import shutil
import sqlite3
import tempfile
import threading
import time
import unicodedata
import uuid
from contextlib import contextmanager
from datetime import datetime
from pathlib import Path
from typing import Any, Callable, Iterator

from . import meeting_ask, meeting_notes, voices
from .meeting_notes import clock_time

logger = logging.getLogger(__name__)

MAX_TITLE_CHARS = 200
MAX_NOTES_CHARS = 50_000
MAX_SUMMARY_CHARS = 20_000
MAX_TITLE_WORDS = 8
TITLE_TRANSCRIPT_CHARS = 1_500
DEFAULT_TITLE = "Meeting"
MAX_AUDIO_PATH_CHARS = 4096
MAX_CHUNKS = 10_000
MAX_CHUNK_SECONDS = 120.0
MAX_MEETING_SECONDS = 24 * 60 * 60.0
MAX_AUDIO_BYTES = 100 * 1024 * 1024
MAX_PAGE_SIZE = 100
MAX_SUMMARY_SECTION_CHARS = 12_000
MAX_SUMMARY_INPUT_CHARS = 12_000
MAX_SUMMARY_ROUNDS = 8
# How many of the newest meetings one question looks through.
MAX_ASK_MEETINGS = 100
MAX_VOICE_NAME_CHARS = 80

_ID_RE = re.compile(r"^[A-Za-z0-9_-]{8,64}$")


_SPEAKERS = {"me", "others"}
# A meeting that has finished. "needs_vault" is ended too; it only lacks an
# Obsidian export because no vault is configured.
_ENDED_STATUSES = {"ended", "needs_vault"}

_SCHEMA = """
CREATE TABLE IF NOT EXISTS meeting_sessions (
    id TEXT PRIMARY KEY,
    title TEXT NOT NULL,
    started_at REAL NOT NULL,
    ended_at REAL,
    status TEXT NOT NULL,
    summary TEXT,
    note_path TEXT,
    transcript_path TEXT NOT NULL,
    notes TEXT NOT NULL DEFAULT '',
    title_source TEXT NOT NULL DEFAULT 'user',
    summary_edited INTEGER NOT NULL DEFAULT 0,
    updated_at REAL,
    summary_links TEXT,
    done_items TEXT,
    voice_names TEXT
);
CREATE TABLE IF NOT EXISTS meeting_chunks (
    session_id TEXT NOT NULL REFERENCES meeting_sessions(id),
    seq INTEGER NOT NULL,
    source_path TEXT NOT NULL,
    retained_path TEXT NOT NULL,
    speaker TEXT NOT NULL,
    voice_activity INTEGER NOT NULL DEFAULT 1,
    offset_s REAL NOT NULL,
    duration_s REAL NOT NULL,
    status TEXT NOT NULL,
    text TEXT,
    stt_ms REAL,
    error_code TEXT,
    voices TEXT,
    created_at REAL NOT NULL,
    PRIMARY KEY (session_id, seq)
);
CREATE INDEX IF NOT EXISTS meeting_chunks_session_idx
    ON meeting_chunks(session_id, seq);
"""

# Columns added to meeting_sessions after the first release. A database made by
# an older build keeps the original CREATE TABLE shape, so each column is added
# once, guarded by PRAGMA table_info.
_SESSION_COLUMNS = (
    ("notes", "notes TEXT NOT NULL DEFAULT ''"),
    ("title_source", "title_source TEXT NOT NULL DEFAULT 'user'"),
    ("summary_edited", "summary_edited INTEGER NOT NULL DEFAULT 0"),
    ("updated_at", "updated_at REAL"),
    ("summary_links", "summary_links TEXT"),
    ("done_items", "done_items TEXT"),
    ("voice_names", "voice_names TEXT"),
)

_SESSION_FIELDS = (
    "id,title,started_at,ended_at,status,summary,note_path,transcript_path,"
    "notes,title_source,summary_edited,updated_at,summary_links,done_items,voice_names"
)


def _accepts_mode(summarize: Callable[..., str] | None) -> bool:
    """Report whether the injected summarizer takes the ``mode`` keyword.

    Test doubles and older callers pass a one-argument callable. Asking the
    signature once keeps those working without catching TypeError at call time,
    which would hide a real TypeError raised inside the callable.
    """
    if summarize is None:
        return False
    try:
        signature = inspect.signature(summarize)
    except (TypeError, ValueError):
        return False
    for parameter in signature.parameters.values():
        if parameter.kind is inspect.Parameter.VAR_KEYWORD:
            return True
        if parameter.name == "mode" and parameter.kind in {
            inspect.Parameter.KEYWORD_ONLY,
            inspect.Parameter.POSITIONAL_OR_KEYWORD,
        }:
            return True
    return False


class MeetingService:
    """Retain local meeting audio/transcripts and optionally export a note.

    ``transcribe`` receives the retained audio path. ``summarize`` receives a
    bounded transcript section and returns summary text. Both callbacks are
    injected so the store can be tested without loading a model.
    """

    def __init__(
        self,
        database_path: str | Path,
        audio_root: str | Path,
        *,
        transcribe: Callable[[str], str] | None = None,
        summarize: Callable[[str], str] | None = None,
        separate: Callable[[list[dict[str, Any]]], list[list[tuple[float, float, int]]]] | None = None,
        timed_words: Callable[[str], list[Any]] | None = None,
    ) -> None:
        self.database_path = Path(database_path).expanduser()
        self.audio_root = Path(audio_root).expanduser()
        self.transcribe = transcribe
        self.separate = separate
        self.timed_words = timed_words
        self.summarize = summarize
        self._lock = threading.RLock()
        self._initialize()

    @property
    def summarize(self) -> Callable[..., str] | None:
        return self._summarize_callable

    @summarize.setter
    def summarize(self, value: Callable[..., str] | None) -> None:
        # Callers may swap the summarizer after construction, so the record of
        # whether it understands prompt modes is refreshed with it.
        self._summarize_callable = value
        self._summarize_takes_mode = _accepts_mode(value)

    @contextmanager
    def _connect(self) -> Iterator[sqlite3.Connection]:
        self.database_path.parent.mkdir(parents=True, exist_ok=True, mode=0o700)
        conn = sqlite3.connect(self.database_path)
        try:
            conn.execute("PRAGMA foreign_keys = ON")
            conn.executescript(_SCHEMA)
            columns = {row[1] for row in conn.execute("PRAGMA table_info(meeting_chunks)")}
            if "voice_activity" not in columns:
                conn.execute("ALTER TABLE meeting_chunks ADD COLUMN voice_activity INTEGER NOT NULL DEFAULT 1")
            if "voices" not in columns:
                conn.execute("ALTER TABLE meeting_chunks ADD COLUMN voices TEXT")
            columns = {row[1] for row in conn.execute("PRAGMA table_info(meeting_sessions)")}
            for name, definition in _SESSION_COLUMNS:
                if name not in columns:
                    conn.execute(f"ALTER TABLE meeting_sessions ADD COLUMN {definition}")
            yield conn
            conn.commit()
        except Exception:
            conn.rollback()
            raise
        finally:
            conn.close()

    def _initialize(self) -> None:
        self.audio_root.mkdir(parents=True, exist_ok=True, mode=0o700)
        self.audio_root.chmod(0o700)
        with self._connect():
            pass
        self.database_path.chmod(0o600)

    @staticmethod
    def _title(value: Any) -> str:
        if value is None:
            return DEFAULT_TITLE
        if not isinstance(value, str):
            raise ValueError("Invalid meeting title")
        value = value.strip()
        if not value or len(value) > MAX_TITLE_CHARS:
            raise ValueError("Invalid meeting title")
        if any(ord(char) < 32 or ord(char) == 127 for char in value):
            raise ValueError("Invalid meeting title")
        return value

    @staticmethod
    def _start_title(value: Any) -> tuple[str, str]:
        """Return the stored title and where it came from.

        No title, or a title of only whitespace, starts the meeting as
        "Meeting" so ``end`` may replace it with a generated one.
        """
        if value is None or (isinstance(value, str) and not value.strip()):
            return DEFAULT_TITLE, "default"
        return MeetingService._title(value), "user"

    @staticmethod
    def _body(value: Any, name: str, limit: int) -> str:
        if not isinstance(value, str) or len(value) > limit:
            raise ValueError(f"Invalid meeting {name}")
        if any(ord(char) < 32 and char not in "\n\r\t" for char in value):
            raise ValueError(f"Invalid meeting {name}")
        return value

    @staticmethod
    def _session_id(value: Any) -> str:
        if not isinstance(value, str) or not _ID_RE.fullmatch(value):
            raise ValueError("Invalid meeting session")
        return value

    @staticmethod
    def _seq(value: Any) -> int:
        if not isinstance(value, int) or isinstance(value, bool) or not 0 <= value < MAX_CHUNKS:
            raise ValueError("Invalid meeting chunk sequence")
        return value

    @staticmethod
    def _number(value: Any, name: str, *, positive: bool = False) -> float:
        if isinstance(value, bool) or not isinstance(value, (int, float)):
            raise ValueError(f"Invalid {name}")
        value = float(value)
        if not math.isfinite(value) or value < 0 or (positive and value <= 0):
            raise ValueError(f"Invalid {name}")
        return value

    @staticmethod
    def _speaker(value: Any) -> str:
        if value not in _SPEAKERS:
            raise ValueError("Invalid meeting speaker")
        return value

    @staticmethod
    def _voice_activity(value: Any) -> bool:
        if not isinstance(value, bool):
            raise ValueError("voice_activity must be a boolean")
        return value

    @staticmethod
    def _source(value: Any, *, require_exists: bool) -> Path:
        if not isinstance(value, str) or len(value) > MAX_AUDIO_PATH_CHARS:
            raise ValueError("Invalid meeting audio path")
        path = Path(value).expanduser()
        if not path.is_absolute():
            raise ValueError("Meeting audio path must be absolute")
        if require_exists and (path.is_symlink() or not path.is_file()):
            raise ValueError("Meeting audio file is unavailable")
        if require_exists and path.stat().st_size > MAX_AUDIO_BYTES:
            raise ValueError("Meeting audio file is too large")
        return path

    def start(self, title: str | None = None, *, started_at: float | None = None) -> dict[str, Any]:
        title, title_source = self._start_title(title)
        timestamp = time.time() if started_at is None else self._number(started_at, "started_at")
        session_id = uuid.uuid4().hex
        session_dir = self.audio_root / session_id
        session_dir.mkdir(mode=0o700)
        transcript_path = session_dir / "transcript.ndjson"
        transcript_path.touch(mode=0o600)
        with self._lock, self._connect() as db:
            db.execute(
                """INSERT INTO meeting_sessions
                   (id,title,started_at,status,transcript_path,notes,title_source,summary_edited,updated_at)
                   VALUES (?,?,?,?,?,'',?,0,?)""",
                (session_id, title, timestamp, "recording", str(transcript_path), title_source, timestamp),
            )
        return self.get(session_id)["session"]

    def chunk(
        self,
        session_id: str,
        seq: int,
        audio_path: str,
        speaker: str,
        offset_s: float,
        duration_s: float,
        voice_activity: bool = True,
    ) -> dict[str, Any]:
        session_id = self._session_id(session_id)
        seq = self._seq(seq)
        speaker = self._speaker(speaker)
        voice_activity = self._voice_activity(voice_activity)
        offset_s = self._number(offset_s, "offset_s")
        duration_s = self._number(duration_s, "duration_s", positive=True)
        if duration_s > MAX_CHUNK_SECONDS or offset_s + duration_s > MAX_MEETING_SECONDS:
            raise ValueError("Meeting chunk is too long")

        with self._lock:
            with self._connect() as db:
                session = db.execute(
                    "SELECT status, started_at FROM meeting_sessions WHERE id = ?", (session_id,)
                ).fetchone()
                if session is None:
                    raise ValueError("Unknown meeting session")
                if session[0] != "recording":
                    raise ValueError("Meeting is not recording")
                existing = db.execute(
                    """SELECT source_path, speaker, offset_s, duration_s, retained_path, status, text,
                              stt_ms, error_code, voice_activity
                       FROM meeting_chunks WHERE session_id = ? AND seq = ?""",
                    (session_id, seq),
                ).fetchone()
                source = self._source(audio_path, require_exists=existing is None)
                if existing is not None:
                    if (
                        existing[0] != str(source)
                        or existing[1] != speaker
                        or existing[2] != offset_s
                        or existing[3] != duration_s
                        or bool(existing[9]) != voice_activity
                    ):
                        raise ValueError("Meeting chunk retry does not match")
                    if existing[5] == "complete":
                        self._rewrite_transcript(session_id)
                        return self._chunk_response(session_id, seq, existing)
                    retained_path = Path(existing[4])
                else:
                    max_seq = db.execute(
                        "SELECT MAX(seq) FROM meeting_chunks WHERE session_id = ?", (session_id,)
                    ).fetchone()[0]
                    if (max_seq is None and seq != 0) or (max_seq is not None and seq != max_seq + 1):
                        raise ValueError("Meeting chunks must be contiguous")
                    session_dir = self.audio_root / session_id
                    retained_path = session_dir / f"{seq:06d}-{speaker}.wav"
                    flags = os.O_WRONLY | os.O_CREAT | os.O_EXCL | os.O_NOFOLLOW
                    try:
                        descriptor = os.open(retained_path, flags, 0o600)
                    except FileExistsError as exc:
                        raise ValueError("Meeting retained audio collision") from exc
                    copied = False
                    try:
                        with os.fdopen(descriptor, "wb") as retained:
                            descriptor = -1
                            with source.open("rb") as original:
                                shutil.copyfileobj(original, retained)
                            retained.flush()
                            os.fsync(retained.fileno())
                        copied = True
                    finally:
                        if descriptor >= 0:
                            os.close(descriptor)
                        if not copied:
                            retained_path.unlink(missing_ok=True)
                    db.execute(
                        """INSERT INTO meeting_chunks
                           (session_id,seq,source_path,retained_path,speaker,voice_activity,offset_s,duration_s,status,created_at)
                           VALUES (?,?,?,?,?,?,?,?,?,?)""",
                        (session_id, seq, str(source), str(retained_path), speaker, int(voice_activity), offset_s, duration_s, "pending", time.time()),
                    )
                    db.commit()

            if not voice_activity:
                with self._connect() as db:
                    db.execute(
                        "UPDATE meeting_chunks SET status='complete', text='', stt_ms=0, error_code=NULL WHERE session_id=? AND seq=?",
                        (session_id, seq),
                    )
                self._rewrite_transcript(session_id)
                return {"session_id": session_id, "seq": seq, "status": "complete", "text": "", "stt_ms": 0.0, "voice_activity": False}

            if self.transcribe is None:
                self._mark_chunk_error(session_id, seq, "stt_unavailable")
                return self._chunk_error_response(session_id, seq, "stt_unavailable")
            started = time.perf_counter()
            try:
                text = self.transcribe(str(retained_path))
                if not isinstance(text, str):
                    raise ValueError("invalid transcription")
                text = text.strip()
            except Exception:
                self._mark_chunk_error(session_id, seq, "stt_failed")
                return self._chunk_error_response(session_id, seq, "stt_failed")
            elapsed = (time.perf_counter() - started) * 1000
            with self._connect() as db:
                db.execute(
                    "UPDATE meeting_chunks SET status='complete', text=?, stt_ms=?, error_code=NULL WHERE session_id=? AND seq=?",
                    (text, elapsed, session_id, seq),
                )
            self._rewrite_transcript(session_id)
            return {"session_id": session_id, "seq": seq, "status": "complete", "text": text, "clean_text": meeting_notes.clean_text(text), "stt_ms": elapsed, "voice_activity": True}

    def _mark_chunk_error(self, session_id: str, seq: int, code: str) -> None:
        with self._connect() as db:
            db.execute(
                "UPDATE meeting_chunks SET status='error', error_code=?, stt_ms=NULL WHERE session_id=? AND seq=?",
                (code, session_id, seq),
            )

    @staticmethod
    def _chunk_response(session_id: str, seq: int, row: tuple[Any, ...]) -> dict[str, Any]:
        return {
            "session_id": session_id,
            "seq": seq,
            "source_path": row[0],
            "status": row[5],
            "text": row[6] or "",
            "clean_text": meeting_notes.clean_text(row[6]),
            "stt_ms": row[7],
            "voice_activity": bool(row[9]),
        }

    @staticmethod
    def _chunk_error_response(session_id: str, seq: int, code: str) -> dict[str, Any]:
        return {"session_id": session_id, "seq": seq, "status": "error", "error_code": code}

    def _rewrite_transcript(self, session_id: str) -> None:
        with self._connect() as db:
            row = db.execute(
                "SELECT transcript_path FROM meeting_sessions WHERE id = ?", (session_id,)
            ).fetchone()
            chunks = db.execute(
                """SELECT seq, offset_s, speaker, text FROM meeting_chunks
                   WHERE session_id = ? AND status = 'complete' ORDER BY offset_s, seq""",
                (session_id,),
            ).fetchall()
        if row is None:
            raise ValueError("Unknown meeting session")
        destination = Path(row[0])
        destination.parent.mkdir(mode=0o700, exist_ok=True)
        fd, temporary_name = tempfile.mkstemp(prefix=".transcript-", suffix=".tmp", dir=destination.parent)
        try:
            os.fchmod(fd, 0o600)
            with os.fdopen(fd, "w", encoding="utf-8") as output:
                for seq, offset_s, speaker, text in chunks:
                    # Whole seconds: the transcript file never carries milliseconds.
                    stamp = max(0, int(round(float(offset_s))))
                    output.write(json.dumps({"seq": seq, "timestamp": stamp, "speaker": speaker, "text": text}, ensure_ascii=False) + "\n")
                output.flush()
                os.fsync(output.fileno())
            os.replace(temporary_name, destination)
        finally:
            Path(temporary_name).unlink(missing_ok=True)

    @staticmethod
    def _safe_title(title: str) -> str:
        title = unicodedata.normalize("NFKC", title)
        title = re.sub(r"[^A-Za-z0-9 _.-]+", "_", title).strip(" ._")
        return (title or "Meeting")[:80]

    @staticmethod
    def _vault(vault_path: str | Path | None) -> tuple[Path | None, Path | None]:
        if vault_path is None:
            return None, None
        if not isinstance(vault_path, (str, Path)):
            raise ValueError("Invalid Obsidian vault path")
        vault = Path(vault_path).expanduser()
        if not vault.is_absolute() or vault.is_symlink() or not vault.is_dir():
            raise ValueError("Obsidian vault must be an existing absolute directory")
        meetings = vault / "Meetings"
        if meetings.exists() and meetings.is_symlink():
            raise ValueError("Obsidian Meetings path must not be a symlink")
        if meetings.exists() and not meetings.is_dir():
            raise ValueError("Obsidian Meetings path must be a directory")
        meetings.mkdir(mode=0o700, exist_ok=True)
        meetings = meetings.resolve()
        if meetings.parent != vault.resolve():
            raise ValueError("Obsidian Meetings path escaped vault")
        return vault.resolve(), meetings

    def end(self, session_id: str, *, vault_path: str | Path | None = None) -> dict[str, Any]:
        session_id = self._session_id(session_id)
        with self._lock:
            with self._connect() as db:
                session = db.execute(
                    f"SELECT {_SESSION_FIELDS} FROM meeting_sessions WHERE id=?",
                    (session_id,),
                ).fetchone()
                if session is None:
                    raise ValueError("Unknown meeting session")
                if session[4] == "ended":
                    return self.get(session_id)["session"]
                complete = db.execute(
                    "SELECT COUNT(*) FROM meeting_chunks WHERE session_id=? AND status != 'complete'",
                    (session_id,),
                ).fetchone()[0]
                if complete:
                    raise ValueError("Meeting has untranscribed chunks")
            _, meetings = self._vault(vault_path)
            try:
                self._rewrite_transcript(session_id)
                links = session[12]
                summary = session[5]
                if not summary:
                    summary, links = self._linked_summary(session_id)
            except Exception:
                with self._connect() as db:
                    db.execute("UPDATE meeting_sessions SET status='summary_failed' WHERE id=?", (session_id,))
                result = self.get(session_id)["session"]
                result["error_code"] = "summary_failed"
                return result
            self._apply_auto_title(session_id, summary)
            if meetings is None:
                with self._connect() as db:
                    db.execute(
                        "UPDATE meeting_sessions SET summary=?,summary_links=?,ended_at=COALESCE(ended_at,?),status='needs_vault' WHERE id=?",
                        (summary, links, time.time(), session_id),
                    )
                result = self.get(session_id)["session"]
                result["needs_vault"] = True
                return result
            session = self.get(session_id, limit=MAX_PAGE_SIZE)["session"]
            session["chunks"] = self._all_chunks(session_id)
            with self._connect() as db:
                db.execute(
                    "UPDATE meeting_sessions SET summary=?,summary_links=?,status='exporting' WHERE id=?",
                    (summary, links, session_id),
                )
            date = datetime.fromtimestamp(session["started_at"]).strftime("%Y-%m-%d")
            filename = f"{date} {self._safe_title(session['title'])} [{session_id[:8]}].md"
            note_path = meetings / filename
            note = self._note_text(session, summary)
            if note_path.exists() or note_path.is_symlink():
                if note_path.is_file() and note_path.read_text(encoding="utf-8") == note:
                    with self._connect() as db:
                        db.execute(
                            "UPDATE meeting_sessions SET ended_at=COALESCE(ended_at,?),status='ended',note_path=? WHERE id=?",
                            (time.time(), str(note_path), session_id),
                        )
                    return self.get(session_id)["session"]
                raise ValueError("Obsidian note already exists")
            self._atomic_write(note_path, note, replace=False)
            with self._connect() as db:
                db.execute(
                    "UPDATE meeting_sessions SET ended_at=COALESCE(ended_at,?),status='ended',summary=?,note_path=? WHERE id=?",
                    (time.time(), summary, str(note_path), session_id),
                )
            return self.get(session_id)["session"]

    def _linked_summary(self, session_id: str) -> tuple[str, str]:
        """Write the summary, then split off where each line came from.

        The second value is the JSON kept in ``summary_links``.
        """
        raw = self._make_summary(session_id)
        summary, links = meeting_notes.link_summary(
            raw, self._notes(session_id), self._all_chunks(session_id)
        )
        if not summary:
            raise ValueError("summary returned no text")
        return summary, json.dumps(links, ensure_ascii=False)

    def _notes(self, session_id: str) -> str:
        with self._connect() as db:
            row = db.execute("SELECT notes FROM meeting_sessions WHERE id=?", (session_id,)).fetchone()
        return (row[0] or "") if row else ""

    def _make_summary(self, session_id: str) -> str:
        if self.summarize is None:
            raise RuntimeError("summary unavailable")
        with self._connect() as db:
            rows = db.execute(
                "SELECT offset_s,speaker,text,voices FROM meeting_chunks WHERE session_id=? ORDER BY offset_s,seq",
                (session_id,),
            ).fetchall()
        names = self._voice_names(session_id)
        lines = [
            f"[{clock_time(row[0])}] "
            + meeting_notes.model_line({"speaker": row[1], "text": row[2], "voices": self._json_list(row[3])}, names)
            for row in rows
            if isinstance(row[2], str) and row[2].strip()
        ]
        if not lines:
            return "No transcript captured."
        sections: list[str] = []
        current = ""
        for line in lines:
            if current and len(current) + len(line) + 1 > MAX_SUMMARY_SECTION_CHARS:
                sections.append(current)
                current = ""
            if len(line) > MAX_SUMMARY_SECTION_CHARS:
                for start in range(0, len(line), MAX_SUMMARY_SECTION_CHARS):
                    part = line[start : start + MAX_SUMMARY_SECTION_CHARS]
                    if current:
                        sections.append(current)
                    current = part
            else:
                current = f"{current}\n{line}".strip() if current else line
        if current:
            sections.append(current)
        notes = self._notes(session_id)
        summaries = self._summarize_all(sections, notes)
        if not all(isinstance(value, str) and value.strip() for value in summaries):
            raise ValueError("summary returned no text")
        for _ in range(MAX_SUMMARY_ROUNDS):
            if any(len(value) > MAX_SUMMARY_INPUT_CHARS for value in summaries):
                raise ValueError("summary output is too large")
            if len(summaries) <= 1:
                return summaries[0].strip()
            groups: list[str] = []
            current = ""
            for value in summaries:
                for start in range(0, len(value), MAX_SUMMARY_INPUT_CHARS):
                    part = value[start : start + MAX_SUMMARY_INPUT_CHARS]
                    if current and len(current) + len(part) + 2 > MAX_SUMMARY_INPUT_CHARS:
                        groups.append(current)
                        current = ""
                    current = f"{current}\n\n{part}".strip() if current else part
            if current:
                groups.append(current)
            if len(groups) >= len(summaries):
                raise ValueError("summary did not converge")
            summaries = self._summarize_all(groups, notes)
            if not all(isinstance(value, str) and value.strip() for value in summaries):
                raise ValueError("summary returned no text")
        raise ValueError("summary exceeded bounded synthesis rounds")

    def _summarize_all(self, texts: list[str], notes: str = "") -> list[str]:
        """Summarize one synthesis round.

        Only the round that produces the single remaining summary asks for the
        structured form. Intermediate rounds stay plain so the headings are
        written once, over the whole meeting. That round also sees the typed
        notes, so the summary can say which typed line a point belongs to.
        """
        mode = "final" if len(texts) == 1 else "section"
        if mode == "final" and self._summarize_takes_mode:
            texts = [meeting_notes.summary_input(texts[0], notes)]
        return [self._summarize(text, mode) for text in texts]

    def _summarize(self, text: str, mode: str) -> str:
        if self.summarize is None:
            raise RuntimeError("summary unavailable")
        if self._summarize_takes_mode:
            return self.summarize(text, mode=mode)
        return self.summarize(text)

    def _apply_auto_title(self, session_id: str, summary: str) -> None:
        """Name a meeting that was started without a title.

        A title the person typed is never replaced, and a failure here never
        fails ``end``; the meeting keeps its default name.
        """
        try:
            with self._connect() as db:
                row = db.execute(
                    "SELECT title_source FROM meeting_sessions WHERE id=?", (session_id,)
                ).fetchone()
            if row is None or row[0] != "default":
                return
            title = self._auto_title(session_id, summary)
            if not title:
                return
            with self._connect() as db:
                db.execute(
                    """UPDATE meeting_sessions SET title=?,title_source='auto',updated_at=?
                       WHERE id=? AND title_source='default'""",
                    (title, time.time(), session_id),
                )
        except Exception as exc:
            logger.warning("meeting auto title failed (%s)", type(exc).__name__)

    def _auto_title(self, session_id: str, summary: str) -> str:
        # A title needs the dedicated prompt, which needs a mode-aware
        # summarizer. Without one the meeting keeps its default name.
        if not self._summarize_takes_mode:
            return ""
        with self._connect() as db:
            rows = db.execute(
                "SELECT text FROM meeting_chunks WHERE session_id=? ORDER BY offset_s,seq",
                (session_id,),
            ).fetchall()
        spoken = " ".join(
            row[0].strip() for row in rows if isinstance(row[0], str) and row[0].strip()
        )[:TITLE_TRANSCRIPT_CHARS]
        payload = f"{spoken}\n\n{summary}".strip()
        if not payload:
            return ""
        return self._clean_title(self._summarize(payload, "title"))

    @staticmethod
    def _clean_title(value: Any) -> str:
        """Reduce a model answer to one short plain title, or to nothing."""
        if not isinstance(value, str):
            return ""
        text = unicodedata.normalize("NFKC", value).replace("—", " ").replace("–", " ")
        line = next((part for part in text.splitlines() if part.strip()), "")
        line = re.sub(r"^\s*(title|meeting title)\s*[:\-]\s*", "", line, flags=re.IGNORECASE)
        line = re.sub(r"[\"'“”‘’`*#]", "", line)
        title = " ".join(line.split()[:MAX_TITLE_WORDS]).strip(" .:;,-")
        title = title[:MAX_TITLE_CHARS].strip()
        if not title or any(ord(char) < 32 or ord(char) == 127 for char in title):
            return ""
        return "" if title.casefold() == DEFAULT_TITLE.casefold() else title

    def update(self, session_id: str, *, title: Any = None, notes: Any = None,
               summary: Any = None) -> dict[str, Any]:
        """Save what the person typed. Only the named fields change."""
        session_id = self._session_id(session_id)
        updates: list[str] = []
        values: list[Any] = []
        if title is not None:
            updates.extend(("title = ?", "title_source = 'user'"))
            values.append(self._title(title))
        if notes is not None:
            updates.append("notes = ?")
            values.append(self._body(notes, "notes", MAX_NOTES_CHARS))
        if summary is not None:
            updates.extend(("summary = ?", "summary_edited = 1"))
            values.append(self._body(summary, "summary", MAX_SUMMARY_CHARS))
        if not updates:
            raise ValueError("No meeting fields to update")
        updates.append("updated_at = ?")
        values.append(time.time())
        values.append(session_id)
        with self._lock:
            with self._connect() as db:
                cursor = db.execute(
                    "UPDATE meeting_sessions SET " + ", ".join(updates) + " WHERE id = ?", values
                )
                if cursor.rowcount != 1:
                    raise ValueError("Unknown meeting session")
            self._rewrite_note(session_id)
            return self.get(session_id)["session"]

    def summarize_again(self, session_id: str) -> dict[str, Any]:
        """Re-run the summary for a finished meeting and drop the edited flag."""
        session_id = self._session_id(session_id)
        with self._lock:
            with self._connect() as db:
                row = db.execute(
                    "SELECT status FROM meeting_sessions WHERE id=?", (session_id,)
                ).fetchone()
            if row is None:
                raise ValueError("Unknown meeting session")
            if row[0] not in _ENDED_STATUSES:
                raise ValueError("Meeting has not ended")
            summary, links = self._linked_summary(session_id)
            with self._connect() as db:
                db.execute(
                    "UPDATE meeting_sessions SET summary=?,summary_links=?,summary_edited=0,updated_at=? WHERE id=?",
                    (summary, links, time.time(), session_id),
                )
            self._apply_auto_title(session_id, summary)
            self._rewrite_note(session_id)
            return self.get(session_id)["session"]

    def _rewrite_note(self, session_id: str) -> None:
        """Keep an exported Obsidian note in step with an edit.

        The note keeps its original filename. Only the content is rewritten,
        and only when the recorded path still holds a regular file.
        """
        session = self.get(session_id, limit=MAX_PAGE_SIZE)["session"]
        note_path = session.get("note_path")
        if not note_path:
            return
        destination = Path(note_path)
        if destination.is_symlink() or not destination.is_file():
            return
        session["chunks"] = self._all_chunks(session_id)
        self._atomic_write(destination, self._note_text(session, session.get("summary") or ""))

    @staticmethod
    def _note_text(session: dict[str, Any], summary: str) -> str:
        title = MeetingService._safe_title(session["title"])
        notes = (session.get("notes") or "").strip()
        lines = [
            f"<!-- undertone-session: {session['session_id']} -->",
            "",
            f"# {title}",
            "",
            f"Date: {datetime.fromtimestamp(session['started_at']).strftime('%Y-%m-%d %H:%M')}",
            "",
        ]
        if notes:
            # The person's own words. The exporter copies them, never rewrites them.
            lines += ["## Notes", "", notes, ""]
        lines += [
            summary,
            "",
            "## Transcript",
            "",
        ]
        chunks = meeting_notes.by_voice(session["chunks"], session.get("voice_names") or {})
        for chunk in sorted(chunks, key=lambda item: (item["offset_s"], item["seq"])):
            lines.append(f"[{clock_time(chunk['offset_s'])}] **{chunk['speaker']}**: {chunk['text'] or ''}")
        return "\n".join(lines) + "\n"

    def _all_chunks(self, session_id: str) -> list[dict[str, Any]]:
        with self._connect() as db:
            rows = db.execute(
                """SELECT seq,source_path,offset_s,duration_s,speaker,voice_activity,status,text,stt_ms,error_code,retained_path,voices
                   FROM meeting_chunks WHERE session_id=? ORDER BY offset_s,seq""",
                (session_id,),
            ).fetchall()
        return [
            {
                "seq": value[0], "source_path": value[1], "offset_s": value[2], "duration_s": value[3], "speaker": value[4],
                "voice_activity": bool(value[5]), "status": value[6], "text": value[7], "stt_ms": value[8],
                "error_code": value[9], "retained_path": value[10], "voices": self._json_list(value[11]),
            }
            for value in rows
        ]

    @staticmethod
    def _atomic_write(destination: Path, content: str, *, replace: bool = True) -> None:
        fd, temporary_name = tempfile.mkstemp(prefix=".meeting-", suffix=".tmp", dir=destination.parent)
        try:
            os.fchmod(fd, 0o600)
            with os.fdopen(fd, "w", encoding="utf-8") as output:
                output.write(content)
                output.flush()
                os.fsync(output.fileno())
            if replace:
                os.replace(temporary_name, destination)
            else:
                # A hard-link create is atomic and fails if another writer
                # won the destination race. The caller may safely retry after
                # inspecting the exact session marker in the existing note.
                os.link(temporary_name, destination)
                os.unlink(temporary_name)
        finally:
            Path(temporary_name).unlink(missing_ok=True)

    def get(self, session_id: str, *, offset: int = 0, limit: int = MAX_PAGE_SIZE) -> dict[str, Any]:
        session_id = self._session_id(session_id)
        if not isinstance(offset, int) or isinstance(offset, bool) or not 0 <= offset:
            raise ValueError("Invalid meeting page offset")
        if not isinstance(limit, int) or isinstance(limit, bool) or not 1 <= limit <= MAX_PAGE_SIZE:
            raise ValueError("Invalid meeting page size")
        with self._lock, self._connect() as db:
            row = db.execute(
                f"SELECT {_SESSION_FIELDS} FROM meeting_sessions WHERE id=?",
                (session_id,),
            ).fetchone()
            if row is None:
                raise ValueError("Unknown meeting session")
            count = db.execute("SELECT COUNT(*) FROM meeting_chunks WHERE session_id=?", (session_id,)).fetchone()[0]
            rows = db.execute(
                """SELECT seq,source_path,offset_s,duration_s,speaker,voice_activity,status,text,stt_ms,error_code,retained_path,voices
                   FROM meeting_chunks WHERE session_id=? ORDER BY seq LIMIT ? OFFSET ?""",
                (session_id, limit, offset),
            ).fetchall()
            chunks = [
                {
                    "seq": value[0], "source_path": value[1], "offset_s": value[2], "duration_s": value[3], "speaker": value[4],
                    "voice_activity": bool(value[5]), "status": value[6], "text": value[7], "stt_ms": value[8],
                    "error_code": value[9], "retained_path": value[10],
                    "clean_text": meeting_notes.clean_text(value[7]),
                    "voices": [{**part, "clean_text": meeting_notes.clean_text(part["text"])}
                               for part in self._json_list(value[11])],
                }
                for value in rows
            ]
            session = {
                "session_id": row[0], "title": row[1], "started_at": row[2], "ended_at": row[3],
                "status": row[4], "summary": row[5], "note_path": row[6], "transcript_path": row[7],
                "notes": row[8] or "", "title_source": row[9] or "user",
                "summary_edited": bool(row[10]), "updated_at": row[11],
                "links": self._json_list(row[12]),
                "todos": meeting_notes.todos(row[5] or "", self._json_list(row[13])),
                "voice_names": self._names(row[14]),
                "chunk_count": count, "chunks": chunks,
            }
            next_offset = offset + len(chunks) if offset + len(chunks) < count else None
            return {"session": session, "next_offset": next_offset}

    @staticmethod
    def _json_list(value: str | None) -> list[Any]:
        """A stored JSON list. A meeting from an older build has none."""
        if not value:
            return []
        try:
            stored = json.loads(value)
        except ValueError:
            return []
        return stored if isinstance(stored, list) else []

    def set_todo(self, session_id: str, text: Any, done: Any) -> dict[str, Any]:
        """Tick or untick one to-do. The summary text itself never changes."""
        session_id = self._session_id(session_id)
        text = self._body(text, "to-do", MAX_SUMMARY_CHARS).strip()
        if not isinstance(done, bool):
            raise ValueError("done must be a boolean")
        with self._lock:
            with self._connect() as db:
                row = db.execute(
                    "SELECT summary,done_items FROM meeting_sessions WHERE id=?", (session_id,)
                ).fetchone()
                if row is None:
                    raise ValueError("Unknown meeting session")
                current = {item.casefold() for item in meeting_notes.action_items(row[0] or "")}
                key = text.casefold()
                if key not in current:
                    raise ValueError("Unknown meeting to-do")
                # Only items still in the summary are kept, so the list stays small.
                finished = {item for item in self._json_list(row[1]) if item in current} - {key}
                if done:
                    finished.add(key)
                db.execute(
                    "UPDATE meeting_sessions SET done_items=? WHERE id=?",
                    (json.dumps(sorted(finished), ensure_ascii=False), session_id),
                )
            return self.get(session_id)["session"]

    def open_todos(self, limit: int = MAX_PAGE_SIZE) -> list[dict[str, Any]]:
        """What the person still has to do from recent meetings, newest first."""
        if not isinstance(limit, int) or isinstance(limit, bool) or not 1 <= limit <= MAX_PAGE_SIZE:
            raise ValueError("Invalid meeting list limit")
        with self._lock, self._connect() as db:
            rows = db.execute(
                """SELECT id,title,started_at,summary,done_items FROM meeting_sessions
                   WHERE summary IS NOT NULL ORDER BY started_at DESC, id DESC LIMIT ?""",
                (MAX_PAGE_SIZE,),
            ).fetchall()
        found = [
            {"session_id": row[0], "title": row[1], "started_at": row[2], **item}
            for row in rows
            for item in meeting_notes.todos(row[3], self._json_list(row[4]))
            if item["mine"] and not item["done"]
        ]
        return found[:limit]

    def export(self, session_id: str, *, fmt: str = "txt", exact: bool = False) -> dict[str, Any]:
        """The transcript as one file's name and text. The app writes the file.

        This only reads, so it does not wait for the service lock: a transcript
        can be saved while another meeting is still being summarized.
        """
        session_id = self._session_id(session_id)
        if fmt not in meeting_notes.EXPORT_FORMATS:
            raise ValueError("Invalid transcript format")
        if not isinstance(exact, bool):
            raise ValueError("exact must be a boolean")
        with self._connect() as db:
            row = db.execute(
                "SELECT title,started_at FROM meeting_sessions WHERE id=?", (session_id,)
            ).fetchone()
        if row is None:
            raise ValueError("Unknown meeting session")
        session = {"title": row[0], "started_at": row[1], "chunks": meeting_notes.by_voice(
            self._all_chunks(session_id), self._voice_names(session_id))}
        if not any((chunk["text"] or "").strip() for chunk in session["chunks"]):
            raise ValueError("Meeting has no transcript yet")
        return {
            "filename": meeting_notes.export_filename(row[0], fmt),
            "content": meeting_notes.export_transcript(session, fmt=fmt, exact=exact),
        }

    # ----- voices ---------------------------------------------------------

    @staticmethod
    def _names(value: str | None) -> dict[str, str]:
        try:
            stored = json.loads(value) if value else {}
        except ValueError:
            return {}
        return stored if isinstance(stored, dict) else {}

    def _voice_names(self, session_id: str) -> dict[str, str]:
        with self._connect() as db:
            row = db.execute("SELECT voice_names FROM meeting_sessions WHERE id=?", (session_id,)).fetchone()
        return self._names(row[0]) if row else {}

    def _finished(self, db: sqlite3.Connection, session_id: str) -> None:
        row = db.execute("SELECT status FROM meeting_sessions WHERE id=?", (session_id,)).fetchone()
        if row is None:
            raise ValueError("Unknown meeting session")
        if row[0] not in _ENDED_STATUSES:
            raise ValueError("Meeting has not ended")

    def find_voices(self, session_id: str) -> dict[str, Any]:
        """Work out who of the others said what in a finished meeting.

        The slow part runs without the service lock, so another meeting can be
        recorded meanwhile. The text of a chunk never changes; its voices only
        say which words belong to whom. Names from an earlier run are dropped,
        because voice 2 may be somebody else this time.
        """
        session_id = self._session_id(session_id)
        if self.separate is None:
            raise RuntimeError("telling voices apart is unavailable")
        with self._connect() as db:
            self._finished(db, session_id)
        spoken = [chunk for chunk in self._all_chunks(session_id)
                  if chunk["speaker"] == "others" and (chunk["text"] or "").strip()]
        if not spoken:
            raise ValueError("Nobody else spoke in this meeting")
        if sum(chunk["duration_s"] for chunk in spoken) > voices.MAX_AUDIO_SECONDS:
            raise ValueError("Meeting is too long to tell voices apart")
        found = self.separate([{"path": chunk["retained_path"], "offset_s": chunk["offset_s"]} for chunk in spoken])
        if len(found) != len(spoken):
            raise RuntimeError("telling voices apart returned a wrong count")
        rows = []
        for chunk, spans in zip(spoken, found):
            words = []
            if len({voice for _, _, voice in spans}) > 1 and self.timed_words is not None:
                words = self.timed_words(chunk["retained_path"])
            parts = voices.split_text(chunk["text"], spans, words, chunk["duration_s"])
            rows.append((json.dumps(parts, ensure_ascii=False) if parts else None, session_id, chunk["seq"]))
        with self._lock:
            with self._connect() as db:
                db.executemany("UPDATE meeting_chunks SET voices=? WHERE session_id=? AND seq=?", rows)
                db.execute("UPDATE meeting_sessions SET voice_names=NULL WHERE id=?", (session_id,))
            self._rewrite_note(session_id)
            return self.get(session_id)["session"]

    def name_voice(self, session_id: str, voice: Any, name: Any) -> dict[str, Any]:
        """Give one voice a name. An empty name takes it away again."""
        session_id = self._session_id(session_id)
        name = " ".join(self._body(name, "voice name", MAX_VOICE_NAME_CHARS).split())
        with self._lock:
            known = {part["voice"] for chunk in self._all_chunks(session_id) for part in chunk["voices"]}
            if isinstance(voice, bool) or voice not in known:
                raise ValueError("Unknown voice")
            names = self._voice_names(session_id)
            names.pop(str(voice), None)
            if name:
                names[str(voice)] = name
            with self._connect() as db:
                db.execute("UPDATE meeting_sessions SET voice_names=? WHERE id=?",
                           (json.dumps(names, ensure_ascii=False), session_id))
            self._rewrite_note(session_id)
            return self.get(session_id)["session"]

    # ----- questions ------------------------------------------------------
    #
    # These read and never write, and they do not take the service lock: the
    # model can need a minute, and a meeting in progress must keep saving audio.

    def _ask_model(self, text: str, mode: str) -> str:
        if not self._summarize_takes_mode:
            raise RuntimeError("questions need a mode-aware model")
        answer = self._summarize(text, mode)
        if not isinstance(answer, str) or not answer.strip():
            raise RuntimeError("the model returned no text")
        return answer.strip()

    def _meeting_text(self, session_id: str | None) -> list[dict[str, Any]]:
        """Notes and transcript of one meeting, or of the newest ones."""
        where, values = ("WHERE id=?", (session_id,)) if session_id else ("", ())
        with self._connect() as db:
            rows = db.execute(
                f"""SELECT id,title,started_at,summary,notes,summary_links,voice_names FROM meeting_sessions
                    {where} ORDER BY started_at DESC, id DESC LIMIT ?""",
                (*values, MAX_ASK_MEETINGS),
            ).fetchall()
        return [
            {"session_id": row[0], "title": row[1], "started_at": row[2], "summary": row[3] or "",
             "notes": row[4] or "", "links": self._json_list(row[5]), "voice_names": self._names(row[6]),
             "chunks": self._all_chunks(row[0])}
            for row in rows
        ]

    def ask(self, question: Any, session_id: str | None = None, *, now: float | None = None) -> dict[str, Any]:
        """Answer from one meeting, or from all of them, with the lines it came from."""
        question = self._body(question, "question", meeting_ask.MAX_QUESTION_CHARS).strip()
        if not question:
            raise ValueError("Question is empty")
        if session_id is not None:
            session_id = self._session_id(session_id)
        meetings = self._meeting_text(session_id)
        if session_id is not None and not meetings:
            raise ValueError("Unknown meeting session")
        moment = time.time() if now is None else now
        evidence = meeting_ask.select_evidence(question, meetings, moment)
        if evidence:
            raw = self._ask_model(meeting_ask.question_input(question, evidence, moment), "ask")
        else:
            raw = "Not found."
        return {**meeting_ask.read_answer(raw, evidence), "searched": len(meetings)}

    def catch_up(self, session_id: str) -> dict[str, Any]:
        """What was said lately in a meeting. It works while the meeting runs."""
        session_id = self._session_id(session_id)
        if not self._meeting_exists(session_id):
            raise ValueError("Unknown meeting session")
        chunks = meeting_ask.catch_up_chunks(self._all_chunks(session_id))
        if not chunks:
            return {"lines": [], "from_s": None}
        names = self._voice_names(session_id)
        transcript = "\n".join(
            f"[{clock_time(chunk['offset_s'])}] {meeting_notes.model_line(chunk, names)}" for chunk in chunks
        )
        raw = self._ask_model(transcript, "catchup")
        lines = meeting_ask.read_catch_up(raw, chunks)
        if not lines:
            # Something was said, so an empty answer would wrongly read as silence.
            raise RuntimeError("no line of the answer had a source")
        return {"lines": lines, "from_s": chunks[0]["offset_s"]}

    def follow_up(self, session_id: str) -> dict[str, Any]:
        """A draft email from the notes. It is returned, never stored or sent."""
        session_id = self._session_id(session_id)
        with self._connect() as db:
            row = db.execute(
                "SELECT title,summary,started_at FROM meeting_sessions WHERE id=?", (session_id,)
            ).fetchone()
        if row is None:
            raise ValueError("Unknown meeting session")
        if not (row[1] or "").strip():
            raise ValueError("Meeting has no notes yet")
        # Only the finished notes go in. What the person typed for themselves
        # may be private, so it never reaches a draft meant for others.
        text = self._ask_model(f"Meeting: {row[0]}, {meeting_ask.day_name(row[2])}\n\n{meeting_ask.dated_notes(row[1], row[2])}", "email")
        return {"title": f"Follow-up: {row[0]}", "text": text}

    def _meeting_exists(self, session_id: str) -> bool:
        with self._connect() as db:
            return db.execute(
                "SELECT 1 FROM meeting_sessions WHERE id=?", (session_id,)
            ).fetchone() is not None

    def list_sessions(self, limit: int = MAX_PAGE_SIZE) -> list[dict[str, Any]]:
        if not isinstance(limit, int) or isinstance(limit, bool) or not 1 <= limit <= MAX_PAGE_SIZE:
            raise ValueError("Invalid meeting list limit")
        with self._lock, self._connect() as db:
            rows = db.execute(
                f"""SELECT {_SESSION_FIELDS}
                   FROM meeting_sessions ORDER BY started_at DESC, id DESC LIMIT ?""",
                (limit,),
            ).fetchall()
            sessions: list[dict[str, Any]] = []
            for row in rows:
                count = db.execute(
                    "SELECT COUNT(*) FROM meeting_chunks WHERE session_id=?", (row[0],)
                ).fetchone()[0]
                title, summary, notes = row[1], row[5] or "", row[8] or ""
                sessions.append({
                    "session_id": row[0], "title": title, "started_at": row[2],
                    "ended_at": row[3], "status": row[4], "summary": summary[:300],
                    "note_path": row[6], "transcript_path": row[7],
                    "notes": notes[:200], "title_source": row[9] or "user",
                    "summary_edited": bool(row[10]), "updated_at": row[11],
                    "chunk_count": count,
                    "search_text": self._search_text(title, summary, notes),
                })
            return sessions

    @staticmethod
    def _search_text(title: str, summary: str, notes: str) -> str:
        """One lowercased haystack so the app can filter without another call."""
        return " ".join(part for part in (title, summary, notes) if part).lower()
