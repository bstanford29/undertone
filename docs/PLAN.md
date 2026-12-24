# Undertone build plan

Local dictation for macOS with no cloud. This file is the build brief. The visual versions are `docs/plan.html` (the plan) and `docs/mockups.html` (the UI, with the pill animation). When they disagree, this file wins.

Status as of 2026-09-15: Phase 0 and Phase 1 done. Phase 2 is next.

## What is proven

Measured on an Apple Silicon Mac with models warm.

| Stage | Runs on | Time | Note |
|---|---|---|---|
| Speech-to-text, 15 s clip | whisper-large-v3-turbo via mlx_whisper | 0.17 to 0.20 s | Vocabulary in `initial_prompt` fixes proper nouns |
| Cleanup, fast | qwen3.5:latest via Ollama | 0.6 to 1.1 s | Default. Keeps every sentence |
| Cleanup, quality | gemma4:31b via Ollama | 1.5 to 3.4 s | "High" level, Command Mode, meeting summaries |
| Whole loop | engine prototype | 957 ms | `undertone once --file bench/dictation.wav` |

Rejected: qwen2.5:7b (dropped a sentence on real audio), gemma3:4b (answered a question in the transcript), gpt-oss:20b (burns the budget on reasoning). Details in `bench/FINDINGS.md`.

Cleanup quality is scored against a private set of the author's own dictations, not included in this repo (see `bench/eval_cleanup.py`). Speech-to-text word error rate against the same set was 4.5%.

## Architecture

Two processes.

- **Engine** (`engine/undertone/`, Python 3.12, exists). Owns the models. mlx_whisper in-process and kept warm. Ollama over HTTP. SQLite history at `~/.undertone/history.sqlite`. YAML config and dictionary in `~/.undertone/`. Runs as a launchd agent in Phase 3.
- **App** (`app/`, Swift and SwiftUI, Phase 3). Owns everything that needs the OS: the hold key, microphone, the pill overlay, sounds, text insertion, system audio for meetings, menu bar, windows. Talks to the engine over a Unix socket at `~/.undertone/engine.sock` with newline-delimited JSON.

Until the app exists, `engine/undertone/hotkey.py` is a temporary hold-to-talk listener using pynput and F13.

### Engine socket protocol (Phase 3)

Requests are one JSON object per line. Responses mirror the `id`.

```
{"id":1,"op":"transcribe","audio_path":"/tmp/u.wav","vocab_extra":["Priya"]}
{"id":1,"raw":"...","stt_ms":174}
{"id":2,"op":"clean","raw":"...","level":"medium","app":"com.openai.codex","context":{"before":"...","after":"","selected":""}}
{"id":2,"clean":"...","llm_ms":783,"model":"qwen3.5:latest","guard_fired":false}
{"id":3,"op":"command","selected":"...","instruction":"make this shorter"}
{"id":4,"op":"history.list","limit":50,"query":"report","app":null}
{"id":5,"op":"history.last"}
{"id":6,"op":"dictionary.add","term":"Qwen"}
{"id":7,"op":"meeting.start"} / {"op":"meeting.chunk","path":"..."} / {"op":"meeting.end"}
{"id":8,"op":"status"}  -> {"whisper":"warm","cleanup":"warm","model":"qwen3.5:latest"}
```

Live dictation (default on, `live_dictation` in config) streams the recording while the key is held so release only types. The app sends 16 kHz mono PCM16 in half-second frames with a running `seq`; the engine cuts the audio at pauses, decodes each chunk inside a context window using word timestamps, groups the text into sentence units, and cleans each unit as it closes. A unit ends at the first sentence end after `live_min_unit_words`, even inside a pause-cut chunk, and never just before a correction phrase. `live_max_unit_words` is soft: a unit runs on to finish its sentence and is cut only at 2.5 times the cap. `dictation.finish` streams the committed clean text first (the app types it at once), then decodes and cleans only the tail and returns a `clean` that extends the committed text. Any gap, mismatch, or window failure makes `finish` fall back to the one-shot path on the retained file, reported in `live_fallback`. A unit cut mid-sentence at the hard cap, or followed by a spoken correction ("no wait", "sorry,", "scratch that"), is cleaned again together with what follows it, and only those units; this is reported as `live_regrouped`. Corrections count only when the active prompt applies them (High, or Medium with `tidy_speech` on).

Text insertion buffers until the final result by default (`stream_insert: false`). Remote-desktop viewers always buffer the complete result. If a cleanup unit was closed in the middle of a sentence, finish runs one cleanup over the complete decoded text before emitting anything, reported as `cleanup_boundary`; it does not repeat speech recognition. Decoded live text is privately retained beside its audio before final cleanup or queued cleanup drains. Late returned results are saved before cancellation discards UI work. Keystrokes yield between events and stop at stroke boundaries if the frontmost app changes or the operation is cancelled. A known different local field is rejected before typing. Remote Return, Tab, other controls, and characters without a supported layout key reject the whole message before its prefix is typed. The complete text stays available for recovery. Any failed streamed session that already typed a prefix is partial and cannot offer a full-message Retry.

```
{"id":9,"op":"dictation.start","level":"medium","app":"com.apple.mail","vocab_extra":["Priya"],"context":{"before":"...","after":"","selected":""}}
{"id":9,"session_id":"3f2a...","backend":"parakeet","model":"mlx-community/parakeet-tdt-0.6b-v3","level":"medium"}
{"id":10,"op":"dictation.audio","session_id":"3f2a...","seq":0,"pcm16":"<base64 of 8000 little-endian int16 samples>"}
{"id":10,"seq":0,"received_seconds":0.5,"committed_seconds":0,"units":0,"units_cleaned":0}
{"id":11,"op":"dictation.finish","session_id":"3f2a...","audio_path":"/Users/me/.undertone/audio/u.wav"}
{"id":11,"seq":0,"chunk":"Hi Priya. The report is ready. "}
{"id":11,"done":true,"raw":"...","clean":"Hi Priya. The report is ready. I will send it tonight.","stt_ms":147,"llm_ms":612,"model":"qwen3.5:latest","guard_fired":false,"chunks_sent":1,"live_units":2,"live_fallback":null,"live_release_ms":780}
{"id":12,"op":"dictation.cancel","session_id":"3f2a..."}
```

## Hard rules

1. **Dictation never writes the clipboard.** Dictation types synthesized Unicode keystrokes into the focused app. Remote-desktop viewers (Jump Desktop, Windows App, Screen Sharing) forward key codes, not text, so they get one real key press per character from the current keyboard layout. The Accessibility API is used only for command-mode replacement and undo, where the exact selection matters. Paste-with-restore exists behind `insert_mode: paste` in config, off by default, logged loudly. "Copy last transcript" is the only clipboard write, and only on request.
2. **Never drop content.** If the cleaner's output is under 60% of the input word count, retry once on the fallback model, then insert the raw text with basic capitalization and mark the history row `guard_fired`. Words removed together with a spoken correction do not count against the 60%, as long as the corrected version is still there and 40% of everything heard remains (`cleanup._model_kept_enough`).
3. **Never answer the transcript.** The cleanup prompt keeps questions as the speaker's words. The eval flags this.
4. **Nothing leaves the machine.** No network calls except localhost Ollama.
5. **Keep every dictation.** History rows are never pruned automatically.
6. **No em dashes in output.** The cleanup prompt says so. Add a post-filter that replaces them with commas or periods.

## Feature map

| Feature | Undertone | Phase |
|---|---|---|
| Hold to dictate | fn key hold (F13 in prototype). Double-tap locks on for long dictation | 1, 3 |
| Cleanup levels None, Light, Medium, High | none = raw; light = regex fillers + punctuation, no LLM; medium = qwen3.5; high = gemma4:31b | 1 done |
| Never touches clipboard | Rule 1 | 1 done |
| History with audio | SQLite row per dictation: raw, cleaned, edited, app, timings, audio path, insert mode, guard flag | 1 done |
| Last transcript back, copy raw or cleaned, undo AI edit | Menu items and hotkeys: ⌥⇧V insert again, ⌥⇧Z undo AI edit, ⌥⇧C copy last | 3 |
| History window | Search, filter by app and date, Raw / Cleaned / Diff tabs, audio playback, insert again, copy, add words to dictionary, delete | 3 |
| Personal dictionary | `terms` fed to whisper initial_prompt (cap ~180 tokens, recent first) and the cleanup prompt; `replacements` applied after cleanup as plain substitution | 1 done |
| Auto-learned dictionary | Watch the focused field for up to 90 s after insert. The dictated words are found again among other text; a changed word that is a name, or that the spell checker does not know, is learned, an ordinary lookalike becomes a suggestion, and rewording is ignored. Electron apps are asked for their text field only while the watch runs. Inbox card: Add / Ignore / Never ask | 4 |
| Screen harvest | Before transcribing, read proper nouns from the focused window via AX and add to that dictation's vocabulary only | 4 |
| Snippets | Dictionary replacements. Rich text later | 1 done |
| Tone per app | System prompt variant keyed by bundle id. Neutral for Codex, Claude, Ghostty. Casual for Messages. Formal for Mail | 3 |
| Context awareness | Send focused field text before and after the caret plus selection to the cleaner | 4 |
| Command Mode | Selection + held key + spoken instruction -> gemma4:31b rewrite -> replace selection via the same insert path | 5 |
| Pill overlay and sounds | Floating non-activating panel, bottom center. States: listening (level bars), working (spinner), done (check + ms), guard (warning + "Kept raw"). Ticks on start and insert, off by setting | 3 |
| Notetaker | Audio-only Core Audio taps on macOS 14.4+ (ScreenCaptureKit on older systems) + mic as two channels ("Me" / "Others"), VAD-gated ~10 s chunks to whisper, NDJSON lines `{id,timestamp,text,speaker}`, gemma4:31b summary + to-dos saved locally, with optional export to an Obsidian note | 6 |
| Whisper mode | Input gain boost and lower VAD threshold | 3 |
| Team dictionary, sync, sharing | Not built | never |

## Phases

Each phase ends with a proof, not a claim. One GitHub issue per phase in the repo.

### Phase 0. Bench and repo. Done
`bench/FINDINGS.md`, private repo, plan and mockups published.

### Phase 1. Engine prototype. Done
`engine/undertone/` with config, dictionary, audio, stt, cleanup, insert, history, hotkey, cli. Proof: `.venv/bin/undertone once --file bench/dictation.wav --no-insert` returns correct text in 957 ms. Insert test blocked only by Accessibility permission for the calling process; `insert()` now reports that plainly.

### Phase 2. Cleanup quality on real dictations
- Tune `cleanup.py`'s prompt against a private eval set (see `bench/eval_cleanup.py`).
- Add a per-app prompt variant and see whether it lifts similarity on Codex rows.
- Add the em-dash post-filter and the 60% guard to the eval so both are scored.
- Try streaming: run whisper on 5 s windows while the key is held so only cleanup runs on release.
- Targets: qwen3.5 similarity >= 0.90 on n=100 against the reference formatted text, zero rows with word ratio < 0.6, median loop under 900 ms.
- Proof: `bench/RESULTS.md` with the numbers and the chosen default model.

### Phase 3. Menu bar app
- `app/` Swift package, SwiftUI, macOS 14+. Menu bar icon, fn key hold via CGEventTap (Input Monitoring), pill panel per `docs/mockups.html` section 1, sounds, history window (section 4), settings (section 7), the three last-transcript hotkeys.
- Engine becomes a launchd agent (`com.undertone.engine`) serving the socket. App shows "warm / loading" from `status`.
- Insertion moves to Swift (AXUIElement, CGEvent). Same ladder, same rule.
- Proof: dictate into Codex, Claude Desktop, Messages, Ghostty, Mail. Screen recording of each. `pbpaste` unchanged before and after. History shows `insert_mode` = ax or type, never paste.

### Phase 4. Dictionary that learns
Edit watching, screen harvest, inbox card (mockups section 5), context to the cleaner. Proof: misspell a name once, fix it once, dictate it again and it comes out right.

### Phase 5. Command Mode
Selection detection, instruction prompt, replace in place (mockups section 2). Proof: "make this shorter" on a paragraph in Mail.

### Phase 6. Meetings
Core Audio audio-only capture on macOS 14.4+ (ScreenCaptureKit fallback on older systems), VAD, chunked whisper, live recording status and source meters, local summary with optional export to Obsidian at `Meetings/<date> <title>.md`. Proof: one real call, transcript and summary checked against the author's own notes from the same call.

### Phase 7. Daily use
Two weeks of daily use. Compare history tables. Proof: daily use, no paste fallbacks, no guard fires.

### Phase 13. Clean up more, and learn from history
- Task 1, done: stronger cleanup, a switch per kind of clutter, and a list of what was taken out (#41).
- Task 2: a nightly review (`engine/undertone/review.py`) reads new dictations with a larger local model and suggests misheard names and terms. The user approves each one. A dictation the model cannot finish is skipped, so one of them never ends the review.
- Tried and dropped: learning filler habits and putting them in the cleanup prompt. On 240 studied and 40 held-back real dictations, naming "like" and "so" as this speaker's fillers removed no more of them, and the synthetic cases fell from 42 to 40 of 50. Examples of the speaker's own corrections fell to 38.
- Tried and dropped: showing cleanup the last dictations into the same app. On 357 real dictations it fixed no names, left slightly more clutter, and once typed 14 words in a row from the earlier dictation. The synthetic cases fell from 42 to 37 of 50.
- Task 3: the text around the cursor and the earlier units of a live dictation reach the model the same way. Output that copies six words in a row from there, where half were not said, is now cleaned again without the context.
- Tried and kept as is: a larger everyday model. `qwen3.5:27b-nvfp4` left less clutter, but with the other models loaded it put the 128 GB Mac under memory pressure.

## Repo layout

```
undertone/
  AGENTS.md            builder contract (short)
  README.md
  pyproject.toml       engine package, `undertone` CLI
  engine/undertone/    Python engine (exists)
  app/                 Swift menu bar app (Phase 3)
  bench/               benchmarks and eval scripts; bench/private_eval/ is gitignored
  docs/PLAN.md         this file
  docs/plan.html       visual plan
  docs/mockups.html    UI mockups with the pill animation
```

## Conventions for builders

- Python: 3.12 in `.venv` via uv, `from __future__ import annotations`, 4-space, type hints, functions over classes, no docs beyond docstrings.
- Swift: Swift 6, SwiftUI, no third-party dependencies unless a phase says so.
- Tests: proportional. The eval scripts are the test suite for cleanup. Add a unit test only where a repeatable defect would otherwise have no guard.
- Never print transcript text from `bench/private_eval/` in logs, commits, or reports. It is private dictation data and stays off the network and out of version control.
- Every phase PR links its issue and states the proof it ran.
- macOS permissions the app needs: Microphone, Accessibility, Input Monitoring; System Audio Recording Only for meeting audio on macOS 14.4+ (Screen Recording on older systems). Builders cannot grant these; report the gap and stop.

## Runtime facts

- Ollama at `http://localhost:11434`, models `qwen3.5:latest`, `gemma4:31b`. Set `keep_alive` so they stay warm.
- mlx_whisper is a uv tool at `~/.local/share/uv/tools/mlx-whisper/`; the engine venv has its own install.
