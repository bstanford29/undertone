"""Telling the other people in a meeting apart, on this Mac.

The far side of a call is one recording. Two small open models find where the
voice changes and which stretches sound like the same person. They run in a
process of their own: a long meeting needs a lot of memory, and a crash in
native code must never take dictation down with it.
"""

from __future__ import annotations

import hashlib
import importlib.util
import io
import json
import os
import subprocess
import sys
import tarfile
import tempfile
import urllib.request
from difflib import SequenceMatcher
from pathlib import Path
from typing import Any, Callable

_RELEASES = "https://github.com/k2-fsa/sherpa-onnx/releases/download"
# file name, address, archive member, size limit of the download, SHA-256 of the file kept
MODELS = (
    ("segmentation.onnx",
     f"{_RELEASES}/speaker-segmentation-models/sherpa-onnx-pyannote-segmentation-3-0.tar.bz2",
     "sherpa-onnx-pyannote-segmentation-3-0/model.onnx", 20_000_000,
     "220ad67ca923bef2fa91f2390c786097bf305bceb5e261d4af67b38e938e1079"),
    ("embedding.onnx",
     f"{_RELEASES}/speaker-recongition-models/3dspeaker_speech_campplus_sv_en_voxceleb_16k.onnx",
     None, 60_000_000,
     "98daf9bcf1c8abf3db374fec4c27a5eda7c58705bb3f180d057b085a72a88bb5"),
)
SAMPLE_RATE = 16_000
# On sample recordings with 2 and 4 people, 0.7 to 0.8 finds everyone once. Over
# an hour of them, 0.75 heard two extra people and 0.8 did not.
SAME_VOICE_THRESHOLD = 0.8
# Less than this in a whole meeting is a cough or crosstalk, not a person.
MIN_VOICE_SECONDS = 2.0
MAX_VOICES = 12
# A last word is timed through the pause after it, which can reach into the next
# person. Only its first half second says who spoke it.
MAX_WORD_SECONDS = 0.5
MAX_AUDIO_SECONDS = 4 * 3600.0
# Quiet put between pieces that were not recorded back to back.
_GAP_SECONDS = 0.6
_TIMEOUT_SECONDS = 1800.0


def available() -> bool:
    return importlib.util.find_spec("sherpa_onnx") is not None


def installed(folder: Path) -> bool:
    return all((folder / name).is_file() for name, *_ in MODELS)


def install(folder: Path, *, fetch: Callable[[str, int], bytes] | None = None) -> None:
    """Download both models once. Only the person's own press calls this."""
    fetch = fetch or _fetch
    folder.mkdir(parents=True, exist_ok=True, mode=0o700)
    for name, address, member, limit, digest in MODELS:
        destination = folder / name
        if destination.is_file():
            continue
        data = fetch(address, limit)
        if member is not None:
            with tarfile.open(fileobj=io.BytesIO(data), mode="r:bz2") as archive:
                inner = archive.extractfile(member)
                data = inner.read(limit) if inner else b""
        if hashlib.sha256(data).hexdigest() != digest:
            raise RuntimeError("voice model download does not match")
        descriptor, temporary = tempfile.mkstemp(prefix=".voice-", dir=folder)
        try:
            with os.fdopen(descriptor, "wb") as output:
                output.write(data)
            os.replace(temporary, destination)
        finally:
            Path(temporary).unlink(missing_ok=True)


def _fetch(address: str, limit: int) -> bytes:
    with urllib.request.urlopen(address, timeout=60) as response:
        data = response.read(limit + 1)
    if len(data) > limit:
        raise RuntimeError("voice model download is too large")
    return data


# ----- which voice spoke when ---------------------------------------------


def separate(pieces: list[dict[str, Any]], folder: Path) -> list[list[tuple[float, float, int]]]:
    """For each piece of audio, its stretches as (start, end, voice) in seconds.

    A piece is ``{"path", "offset_s"}``. Voices count from 1 in the order they
    are first heard.
    """
    done = subprocess.run(
        [sys.executable, "-m", "undertone.voices"],
        input=json.dumps({"pieces": pieces, "models": str(folder)}),
        capture_output=True, text=True, timeout=_TIMEOUT_SECONDS,
        env={**os.environ, "PYTHONPATH": str(Path(__file__).resolve().parent.parent)},
    )
    if done.returncode != 0:
        raise RuntimeError("telling voices apart failed")
    return [[(float(a), float(b), int(v)) for a, b, v in piece] for piece in json.loads(done.stdout)]


def place(spans: list[tuple[float, float, int]], starts: list[tuple[float, float]]) -> list[list[tuple[float, float, int]]]:
    """Put stretches of the joined audio back on the pieces they came from.

    ``starts`` holds each piece's (start, end) in the joined audio.
    """
    totals: dict[int, float] = {}
    for start, end, voice in spans:
        totals[voice] = totals.get(voice, 0.0) + end - start
    heard = {voice for voice, total in totals.items() if total >= MIN_VOICE_SECONDS}
    kept = set(sorted(heard, key=lambda voice: -totals[voice])[:MAX_VOICES])
    order: dict[int, int] = {}
    result: list[list[tuple[float, float, int]]] = [[] for _ in starts]
    for start, end, voice in sorted(spans):
        if voice not in kept:
            continue
        number = order.setdefault(voice, len(order) + 1)
        for index, (piece_start, piece_end) in enumerate(starts):
            left, right = max(start, piece_start), min(end, piece_end)
            if right > left:
                result[index].append((round(left - piece_start, 3), round(right - piece_start, 3), number))
    return result


# ----- words --------------------------------------------------------------


def split_text(text: str, spans: list[tuple[float, float, int]], words: list[Any], duration: float) -> list[dict[str, Any]]:
    """Share one chunk's text between its voices, in order.

    Every word of ``text`` lands in exactly one part. ``words`` are the same
    audio heard again with times (``text``, ``start``, ``end``); they only say
    where to cut, and their wording is never used.
    """
    tokens = text.split()
    voices = {voice for _, _, voice in spans}
    if not tokens or not voices:
        return []
    if len(voices) == 1 or not words:
        # One voice, or no times to cut by: the one heard longest has it all.
        longest = max(voices, key=lambda v: sum(b - a for a, b, voice in spans if voice == v))
        return [{"voice": longest, "start": 0.0, "end": duration, "text": text}]
    times = _token_times(tokens, words, duration)
    chosen = [_voice_at((a + min(b, a + MAX_WORD_SECONDS)) / 2, spans) for a, b in times]
    parts: list[dict[str, Any]] = []
    for token, voice, (start, end) in zip(tokens, _without_blips(chosen), times):
        if parts and parts[-1]["voice"] == voice:
            parts[-1]["text"] += " " + token
            parts[-1]["end"] = end
        else:
            parts.append({"voice": voice, "start": start, "end": end, "text": token})
    parts[0]["start"], parts[-1]["end"] = 0.0, duration
    for left, right in zip(parts, parts[1:]):
        left["end"] = right["start"]
    return parts


def _plain(word: str) -> str:
    return "".join(char for char in word.casefold() if char.isalnum())


def _token_times(tokens: list[str], words: list[Any], duration: float) -> list[tuple[float, float]]:
    """A time for each token, from the matching timed word or its neighbours."""
    times: list[tuple[float, float] | None] = [None] * len(tokens)
    matcher = SequenceMatcher(None, [_plain(t) for t in tokens], [_plain(w.text) for w in words], autojunk=False)
    for block in matcher.get_matching_blocks():
        for step in range(block.size):
            word = words[block.b + step]
            times[block.a + step] = (float(word.start), float(word.end))
    index = 0
    while index < len(times):
        if times[index] is not None:
            index += 1
            continue
        stop = index
        while stop < len(times) and times[stop] is None:
            stop += 1
        left = times[index - 1][1] if index else 0.0
        right = times[stop][0] if stop < len(times) else duration
        step = max(0.0, right - left) / (stop - index)
        for place_, spot in enumerate(range(index, stop)):
            times[spot] = (left + step * place_, left + step * (place_ + 1))
        index = stop
    return times  # type: ignore[return-value]


def _voice_at(moment: float, spans: list[tuple[float, float, int]]) -> int:
    return min(spans, key=lambda s: (max(s[0] - moment, moment - s[1], 0.0), s[1] - s[0]))[2]


def _without_blips(voices: list[int]) -> list[int]:
    """One word between two stretches of another voice is a timing slip."""
    result = list(voices)
    for index in range(1, len(result) - 1):
        if result[index - 1] == result[index + 1] != result[index]:
            result[index] = result[index - 1]
    return result


# ----- the separate process -----------------------------------------------


def _run(request: dict[str, Any]) -> list[list[tuple[float, float, int]]]:
    import numpy as np
    import sherpa_onnx as so

    from .audio import load_wav

    folder = Path(request["models"])
    joined: list[Any] = []
    starts: list[tuple[float, float]] = []
    length = 0
    expected: float | None = None
    for piece in request["pieces"]:
        offset = float(piece["offset_s"])
        if expected is not None and abs(offset - expected) > 0.1:
            gap = int(_GAP_SECONDS * SAMPLE_RATE)
            joined.append(np.zeros(gap, dtype=np.float32))
            length += gap
        audio = load_wav(piece["path"])
        starts.append((length / SAMPLE_RATE, (length + len(audio)) / SAMPLE_RATE))
        joined.append(audio)
        length += len(audio)
        expected = offset + len(audio) / SAMPLE_RATE
    if not length:
        return [[] for _ in starts]
    threads = max(1, min(4, (os.cpu_count() or 2) // 2))
    config = so.OfflineSpeakerDiarizationConfig(
        segmentation=so.OfflineSpeakerSegmentationModelConfig(
            pyannote=so.OfflineSpeakerSegmentationPyannoteModelConfig(model=str(folder / "segmentation.onnx")),
            num_threads=threads),
        embedding=so.SpeakerEmbeddingExtractorConfig(model=str(folder / "embedding.onnx"), num_threads=threads),
        clustering=so.FastClusteringConfig(num_clusters=-1, threshold=SAME_VOICE_THRESHOLD),
        min_duration_on=0.3, min_duration_off=0.5)
    if not config.validate():
        raise RuntimeError("voice models are not usable")
    found = so.OfflineSpeakerDiarization(config).process(np.concatenate(joined)).sort_by_start_time()
    return place([(span.start, span.end, span.speaker) for span in found], starts)


if __name__ == "__main__":
    # Native code may print to standard output, so the answer gets its own copy.
    answer = os.fdopen(os.dup(1), "w")
    os.dup2(2, 1)
    json.dump(_run(json.load(sys.stdin)), answer)
    answer.close()
