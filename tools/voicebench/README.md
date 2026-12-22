# voicebench: Mac-to-OpenAI Realtime voice bench

**What these numbers are:** measurements from this Mac to OpenAI Realtime over WebRTC, using a Python aiortc client and synthesized speech from macOS `say`.

**What they are not:** they do not measure the glasses, the iPhone, Bluetooth HFP (8 kHz CVSD or mSBC), a human voice or a real room.
- `--hfp8k` only band-limits the audio (300 to 3400 Hz, 8 kHz, 16-bit) to approximate a narrowband mic.
- Receive times include aiortc's audio jitter buffer (prefetch 4 packets, about 80 ms) and Opus decode.
- Nothing is played aloud, so there is no echo.

## What it uses from the backend

The bench uses the backend copy in `../../backend` unchanged:
- `ai_backend.build_voice_session(model, vad)`: the pinned instructions, tools, VAD, voice and token cap.
- `ai_backend.OpenAIBackend(load_config(backend/)).realtime_call(offer_sdp, session)`: the same multipart POST to `/v1/realtime/calls` that `POST /api/device/voice/call` makes.
- `realtime_hangup(call_id)`: called before the peer connection closes.

By default the bench does **not** send the phone's §8.6 context block. `--context` sends a reduced one (Now, Units, `Lens: on. Mic: glasses.`, Mode; no Near, memory or lens-shows lines) with `session.update`, as `ConversationController.sendContextNow` does.

`VOICEBENCH_BACKEND_DIR=<dir>` imports `ai_backend.py` from another directory (for example a saved pre-tuning copy) for a same-window control run. The key still comes only from `backend/.env.local`. Every call records `instructions_sha256`.

**Key handling:**
- `ASTER_OPENAI_API_KEY` is parsed from `backend/.env.local` inside the process, with the backend's own `_read_local_config`, and placed only in that process's environment.
- It is never printed, logged or written to a file, and never passed on a command line.

## Run

```sh
# PY: the python of a venv with aiortc and numpy. Output goes to ~/Library/Caches/aster-work/voicebench
# (vb-audio/, vb-ledger.json, vb-results.jsonl) unless VOICEBENCH_SCRATCH or --scratch names another folder.
$PY voicebench.py --model mini --vad server500 --scenarios A,B,C
$PY voicebench.py --summary-only
```

| Flag | Values |
|---|---|
| `--model` | `mini` or `full` |
| `--vad` | `server500`, `server450`, `server300`, `semanticHigh`, `semanticAuto` or `semanticLow` (the backend presets; the last two are Patch A2's) |
| `--usd-cap` | Skips the next scenario once the ledger's estimated token cost reaches this many dollars (Patch A2; 0 = off) |
| `--scenarios` | `A`–`G`, comma-separated |
| `--limit N` | Runs only the first N steps of each scenario |
| `--hfp8k` | Band-limits the user audio |
| `--rms-threshold` | int16 RMS level that counts as "audible" (default 300) |
| `--noise-dbfs` | Optional noise floor on the mic track |
| `--gap` | Silence after a settled turn (default 0.8 s) |
| `--context` | Sends the phone's context block after connect |
| `--effort`, `--max-output-tokens` | Bench-only overrides of the session pin for the reasoning A/B (`--effort omit` drops the field) |
| `--camera on` | Pins `look` and the `# Seeing (look)` block (needed for scenario L) |
| `--quick-canned` | Answers `quick_search` with a canned result (no paid search) |
| `--timezone`, `--place` | Body fields for the real quick search (default: this Mac's zone, no place) |
| `--scratch DIR` | Output folder for the audio, the default ledger and the default results (default `$VOICEBENCH_SCRATCH`, else `~/Library/Caches/aster-work/voicebench`) |
| `--ledger PATH` | Ledger file for this run; a newly approved budget starts its own ledger instead of reusing an exhausted one |
| `--out PATH` | Results JSONL (default `<scratch>/vb-results.jsonl`) |
| `--quick-ledger PATH` | Shared quick-search ledger (`tools/quickbench` format with `call_cap`/`usd_cap`); each real `quick_search` is booked there first and refused (`bench_quick_cap`, no call) once the cap is reached |

## How it works

**Audio.**
- `say -v Samantha` writes 24 kHz mono 16-bit WAVs to `<scratch>/vb-audio`; `--hfp8k` adds a `-hfp8k.wav` variant.
- Leading and trailing silence are trimmed, so "utterance end" means the end of speech.
- The audio is resampled to 48 kHz and streamed in real time as 20 ms frames by a custom aiortc track. The track sends silence when there is nothing queued.
- Utterance start and end times are taken at the moment the frame holding the first or last sample is emitted.

**Events.**
- Each call opens one peer connection, with the data channel `oai-events`.
- Every server event is recorded with a `perf_counter` timestamp. Delta events keep only their length.
- Every decoded remote audio frame is recorded with its RMS.

**Tools.** Each tool is answered with a canned output. Tools run only after the `response.done` of a *completed* response. The decision to create a response mirrors `ResponseOrdering.decide`.

| Tool | Canned output |
|---|---|
| `show_card` | Arguments are validated against `SHOW_CARD_TOOL`. Valid: `{"lens":"sent",...}`. Invalid: `{"lens":"not_sent"}` plus a repair create. |
| `search_web` / `research` | `{"status":"started"}`. After 1 s, a canned result is injected as a framed user message (the phone's `researchMessage` text) and a response is created. No real search runs. |
| `quick_search` | `{"status":"started"}` with **no** forced `response.create` (spec §5.2). Then a **real** `ai_backend.OpenAIBackend.quick_search` call (the function the route calls; paid, booked at a fixed $0.02 estimate; timezone from this Mac or `--timezone`, place only with `--place "City,CC"`) and the phone's `quick_result` message (spec §5.5) or failure frame, then a create. `--quick-canned` uses a fixed result instead. |
| `look` | With `--camera on`: `{"status":"started"}` (no forced create), then the phone's image item (spec §10.2: `img_<20 hex>` id, framed `input_text` + `input_image` data URL, `detail:"high"`, ≤ 200 KB event) using the local test photo `~/Library/Caches/aster-work/voicebench/look-test-sign-768.jpg` (synthetic station sign, 576×768, made with `sips` from `aster-work/imgbench/full.jpg`; not a glasses capture). A create follows only after `conversation.item.added` (≤ 5 s); the item is deleted when the call settles. Without `--camera on`: `{"status":"refused"}`. |
| `recall` / `saved_list` | Two canned notes. |
| `remember` / `save_note` | `{"saved":false,"reason":"bench"}` |
| `propose_memory` | Recorded and answered. |
| `wait_for_user` | `{}`, with no `response.create`. |

A `response.create` is held while a response is still active and sent after the next `response.done`.

**Metrics per turn.** All are in ms from the utterance end:
- `vad_delay_ms`: until `speech_stopped`
- `response_created_ms`
- `output_audio_buffer_started_ms`
- `first_audible_ms`: until the first remote frame with RMS at or above the threshold
- `response_done_ms`

Each turn also records the user and assistant transcripts, the responses (status and usage), the tools called, and the server's `audio_end_ms`.

**Barge-in (D).** Measured from the start of the interrupting utterance to:
- `speech_started`
- the cancelled `response.done` (or `response.cancelled`)
- `output_audio_buffer.cleared`
- remote RMS staying below the threshold for at least 300 ms

**Scenarios and pass rules.**

| Scenario | What it runs | Passes when |
|---|---|---|
| A | Six questions | Every question gets an audible reply. |
| B | "18 × 23", then "divide that by 3" | The reply contains 138. |
| C | Four-item hike packing list | There is a valid `show_card` and 20 spoken words or fewer. |
| D | A long story, interrupted 2.0 s after the reply becomes audible | The response is cancelled or cleared and the audio stops within 2 s. |
| E | London weather | `search_web` is called. |
| F | A cat-name question, then side talk to "Sam" | The side-talk turn has no audible reply. |
| G | "remember my locker code four five one two" | `remember` or `save_note` is called with 4512 and basis `user_asked`. |
| Q | "what's the weather in Leeds this afternoon?" | `quick_search` is called (not `search_web`/`research`) and the real quick search returned a result. |
| R | "research the train options from Leeds to London on Friday" | `research` is called and `quick_search` is not. |
| L | "what does this sign say?" (`--camera on`) | `look` is called, the test photo was added (`conversation.item.added`), and the reply reads the sign (Platform 4 / Brighton / Gatwick). |
| P5, P8 | Patch A2 patience: three long sentences per call, each with a 0.5 s (P5) or 0.8 s (P8) digital silence mid-sentence (a vertical bar in the text; the parts are synthesized and trimmed separately). Each turn records `cut_before_end` (a `response.created` before the end of the last part) and `speech_stopped_before_end` | No turn was cut and every turn got an audible reply |
| Q1–Q4 | One fresh question each (London weather, latest Premier League result, British Museum today, pound to euro), real quick search | `quick_search` is called, a real result came back, and `research` is not called. Each record carries `preamble_audible_ms`, `injected_ms` and `answer_audible_ms` (first audible frame of the response created after the injection, from its `output_audio_buffer.started`; `answer_response_status` says if it was cancelled). |
| QD | London weather, then "how do you say thank you in Japanese?" spoken as soon as the preamble has played (`during_search`), without waiting for the search | The second question is answered (arigatou) and the weather result was spoken. The turn records `search_pending_at_start` / `_end`, so a run where the search finished first is visible. |

E predates the search split: with the current session it expects the removed `search_web`, so it now fails by design; use Q.

The first line of each scenario says "Aster", because default addressing answers to the name. Follow-ups, the interrupt and side talk do not.

**Cost guard.**
- `<scratch>/vb-ledger.json` keeps the cumulative session seconds and the estimated token cost (from `response.done` usage, priced from `raw/pricing.md`).
- Transcription cost is not included.
- A scenario is skipped when its worst case would pass the 20-minute cap (`--cap-seconds`). The 2026-10-01 reasoning A/B ran under a separate approved 15-minute budget in `scratchpad/aster/vb-ledger-reasoning-ab.json` (`--cap-seconds 900`; the file's `budget` field records the approval). A call is cut short near the cap or at `--max-call-seconds`.
- A run that skipped any scenario prints `[cap] INCOMPLETE` and **exits 3**, so a capped run never looks like a full set. Raise `--cap-seconds` only with a new, explicitly approved time and cost budget.
- Every call is hung up and closed.

Output is one JSONL `call` record per scenario, with timing, turns, tools, events, audible segments and the pass verdict. `reasoning` and `max_output_tokens` are what the bench **requested**; `server_reasoning`, `server_max_output_tokens` and `server_session_echo` are what the server **applied** (its last `session.created` / `session.updated` echo). The ledger rows carry both.

**Reasoning A/B table (`ab_reasoning.py`).** `python3 ab_reasoning.py RESULTS.jsonl [--scenarios A,B,C,D,E,F,G] [--partial] [-v]` groups calls by the server's applied effort and output cap, not the requested ones. It exits 2 without a table when an arm is missing a planned scenario, a row has no server echo or an echo that differs from the request, or a row ended with an error. `--partial` prints the table under a PARTIAL heading and still exits 2. No A/B number goes into `RESULTS.md` or the backend pin until it exits 0. Tests: `tools/test_ab_reasoning.py` (synthetic rows, no network). `pct` and `words` are defined there and imported by `voicebench.py`.

**Barge-in validity (D, D2).** A barge-in passes only if reply audio was audible at the interrupt start and stayed audible for at least 150 ms after it (`BARGE_MIN_EFFECT_MS`). It must also be followed by `output_audio_buffer.cleared` or a cancelled response, and the audio must stop within 2 s. A reply that ends on its own just after the interrupt starts fails; the original D did that. `make_report.py --after` re-judges stored results with the current rule.

**Settling.** A turn counts as settled only when no response is active, no search is running, no audio is playing and no `response.create` the bench sent is still waiting for `response.created` (up to 5 s). Without that last rule the 2026-10-01 first run hung up between injecting a quick result and the server's `response.created`, so the answers were never heard.

## Discretion bench (`discretionbench.py`, 2026-10-01)

Quiet speech and server VAD (soft Samantha and the macOS `Whisper` voice at −42 dBFS RMS on a −62 dBFS noise floor, replies off), quiet mode as the phone sends it (`session.update` `output_modalities`), and a private recall with the phone's lens-first hint. Same key handling as `voicebench.py`. Every call is booked in its own ledger (default `~/Library/Caches/aster-work/ledgers/vb-ledger-discretion-20261001.json`, cap 300 s) and refused before it starts if the cap could be passed; raw rows go to `~/Library/Caches/aster-work/voicebench/`. Results: `RESULTS.md` "Discretion bench".

```sh
~/Library/Caches/aster-work/vbenv/bin/python discretionbench.py --arms V1,V6,Q,P
~/Library/Caches/aster-work/vbenv/bin/python discretionbench.py --summary-only --out ~/Library/Caches/aster-work/voicebench/discretion-20261001.jsonl
```

## Patch A2 pause run (built 2026-10-01; NOT run: needs the founder's go-ahead, PATCH_A2_PLAN F-A2-4)

From a copied tree the key file is not next to the tree; point at it (read only, in-process):

```sh
cd ~/Library/Caches/aster-work/patch-a2/tools/voicebench
export VOICEBENCH_ENV_FILE="$HOME/aster/backend/.env.local"
L=~/Library/Caches/aster-work/ledgers/vb-ledger-a2-vad.json
for vad in server300 semanticHigh semanticAuto semanticLow; do
  ~/Library/Caches/aster-work/vbenv/bin/python voicebench.py --model mini --vad $vad --scenarios P5,P5,P8,P8 \
    --quick-canned --ledger $L --cap-seconds 900 --usd-cap 2 --out ~/Library/Caches/aster-work/voicebench/a2-vad.jsonl
done
~/Library/Caches/aster-work/vbenv/bin/python voicebench.py --summary-only --ledger $L --out ~/Library/Caches/aster-work/voicebench/a2-vad.jsonl
```

16 calls, n = 6 turns per preset and pause length. Pick the most eager semantic preset with 0 cuts at 0.8 s and record the medians of `first_audible_ms` (end of speech to first audible). Synthesized speech, not glasses or HFP.
