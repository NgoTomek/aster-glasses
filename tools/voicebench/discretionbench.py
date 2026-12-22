#!/usr/bin/env python3
"""Discretion bench (docs/DISCRETION_SPEC.md section 9): Mac -> OpenAI Realtime over WebRTC.

WHAT THIS MEASURES (and what it does not):
- The SAME pinned session the backend builds (ai_backend.build_voice_session) and the same realtime_call, from
  a Python aiortc client on this Mac. The "user" is macOS `say` speech: Samantha scaled to a soft level, and the
  macOS "Whisper" voice. It is NOT the glasses, NOT the iPhone, NOT Bluetooth HFP, NOT a human whisper, and the
  levels are digital RMS targets, not sound pressure at a real microphone.
- Arm V*: server VAD on quiet speech with create_response OFF (no model replies): does speech_started fire,
  does one utterance split into several turns, how late is speech_stopped, and does the input transcript keep
  the content words. Threshold 0.5 (the pin) against lower thresholds, with and without near_field noise
  reduction. A -62 dBFS white-noise floor runs throughout; speech_started outside any utterance counts as false.
- Arm Q: quiet mode as the phone does it: session.update output_modalities ["text"] plus the context line, then
  back to ["audio"]. Checks that text replies carry no audio and fit the lens.
- Arm P: private recall: the phone's recall result with its lens-first hint; checks that the model shows the
  note (show_card kind memory) and does not say the code aloud, then says it when asked.

KEY HANDLING: as voicebench.py (load_backend): the key is parsed in-process from backend/.env.local
and never printed, logged, written or passed to a child process.

SPEND: every call is booked in its own ledger (--ledger, default under ~/Library/Caches/aster-work/ledgers) and
refused before it starts if the ledger's cap (--cap-seconds, default 300 s = the approved 5 min) could be passed.
"""
from __future__ import annotations

import argparse
import asyncio
import hashlib
import json
import re
import subprocess
import sys
import time
from pathlib import Path

import numpy as np

HERE = Path(__file__).resolve().parent
sys.path.insert(0, str(HERE))
import voicebench as vb  # noqa: E402  (backend import, key loader, audio helpers, track, pricing)

ai_backend = vb.ai_backend
LEDGER_DEFAULT = Path.home() / "Library" / "Caches" / "aster-work" / "ledgers" / "vb-ledger-discretion-20261001.json"
# Raw rows hold model text and transcripts, so they stay outside the repo (as the fast-search runs).
OUT_DEFAULT = Path.home() / "Library" / "Caches" / "aster-work" / "voicebench" / "discretion-20261001.jsonl"
LABEL = ("Mac-to-OpenAI, aiortc client, macOS `say` speech (Samantha scaled soft; macOS Whisper voice); "
         "not glasses, not iPhone, not HFP, not a human voice")
NOISE_DBFS = -62.0
RMS_AUDIBLE = 300  # int16 RMS of a received frame that counts as audible (voicebench default)

# Content words that must survive transcription (lower case; "aster" is checked separately).
UTTERANCES = {
    "u1": ("Aster, what's the weather tomorrow?", ["weather", "tomorrow"]),
    "u2": ("Remind me what time the train leaves.", ["remind", "time", "train", "leaves"]),
    "u3": ("Aster, how far is the station?", ["far", "station"]),
}
# (label, utterance key, voice, target RMS dBFS)
VAD_STEPS = [
    ("soft-1", "u1", "Samantha", -42.0),
    ("soft-2", "u2", "Samantha", -42.0),
    ("whisper-1", "u1", "Whisper", -42.0),
    ("whisper-2", "u2", "Whisper", -42.0),
    ("normal", "u3", "Samantha", -24.0),
]
VAD_ARMS = {
    "V1": {"threshold": 0.5, "noise_reduction": "near_field"},   # the current pin
    "V2": {"threshold": 0.3, "noise_reduction": "near_field"},
    "V3": {"threshold": 0.2, "noise_reduction": "near_field"},
    "V4": {"threshold": 0.3, "noise_reduction": None},
    # Added after V1-V4 (whispers missed with near_field at every threshold, split into 2-3 turns without it):
    "V5": {"threshold": 0.5, "noise_reduction": None, "silence_ms": 700},
    "V6": {"threshold": 0.3, "noise_reduction": None, "silence_ms": 700},
}
QUIET_LINE = "Output: lens only (quiet). The user can't hear you: reply in 12 words or fewer, as lens text."


def ledger_read(path: Path) -> dict:
    try:
        return json.loads(path.read_text())
    except (OSError, ValueError):
        return {"budget": "", "cap_seconds": 0, "session_seconds": 0.0, "est_cost_usd": 0.0, "calls": []}


def ledger_add(path: Path, entry: dict) -> dict:
    data = ledger_read(path)
    data["session_seconds"] = round(data["session_seconds"] + entry["session_seconds"], 3)
    data["est_cost_usd"] = round(data["est_cost_usd"] + entry["est_cost_usd"], 5)
    data["calls"].append(entry)
    path.write_text(json.dumps(data, indent=1))
    return data


def synth_level(text: str, voice: str, rms_dbfs: float) -> np.ndarray:
    """48 kHz int16 samples of `text` spoken by `voice`, trimmed, scaled so the clip RMS is `rms_dbfs`."""
    vb.AUDIO_DIR.mkdir(parents=True, exist_ok=True)
    tag = hashlib.sha1(f"{voice}|{text}".encode()).hexdigest()[:12]
    wav24 = vb.AUDIO_DIR / f"{tag}-24k.wav"
    if not wav24.exists():
        # `say` gets no environment beyond the default: the key lives only in this process's backend config.
        subprocess.run(["say", "-v", voice, "-o", str(wav24), "--file-format=WAVE", "--data-format=LEI16@24000", text],
                       check=True)
    x, rate = vb.read_wav(wav24)
    assert rate == 24000, rate
    x = vb.trim(x, 24000)
    rms = float(np.sqrt(np.mean(x * x))) or 1.0
    x = x * (32768 * 10 ** (rms_dbfs / 20) / rms)
    x48 = vb.fft_resample(x, 24000, vb.RATE)
    return np.clip(np.round(x48), -32768, 32767).astype(np.int16)


def words(text: str) -> list[str]:
    return re.findall(r"[a-z0-9']+", (text or "").lower())


class DCall:
    def __init__(self, backend, arm: str, session: dict, steps: list[dict], after_connect: list[dict],
                 max_seconds: float):
        self.backend, self.arm, self.session, self.steps = backend, arm, session, steps
        self.after_connect = after_connect
        self.max_seconds = max_seconds
        self.events: list[dict] = []
        self.rms: list[tuple[float, float]] = []
        self.active: set[str] = set()
        self.pending_create = False
        self.tool_log: list[dict] = []
        self.usage_cost = 0.0
        self.model_name = session["model"]
        self.dc = None
        self.t0 = time.perf_counter()
        self.last_event_t = 0.0

    def rel(self, t):
        return None if t is None else round((t - self.t0) * 1000, 1)

    def send(self, obj: dict):
        if self.dc is not None and self.dc.readyState == "open":
            self.dc.send(json.dumps(obj))
            self.events.append({"t": time.perf_counter(), "dir": "out", "type": obj.get("type"),
                                "detail": {k: v for k, v in obj.items() if k not in ("type",)}})

    def create(self):
        if self.active:
            self.pending_create = True
            return
        self.pending_create = False
        self.send({"type": "response.create"})

    def on_message(self, msg):
        t = time.perf_counter()
        self.last_event_t = t
        try:
            ev = json.loads(msg)
        except ValueError:
            return
        typ = ev.get("type", "?")
        rec = {"t": t, "dir": "in", "type": typ}
        if typ.endswith(".delta"):
            rec["len"] = len(ev.get("delta", "") or "")
        else:
            rec["ev"] = ev
        self.events.append(rec)
        if typ == "response.created":
            rid = (ev.get("response") or {}).get("id")
            if rid:
                self.active.add(rid)
        elif typ == "response.done":
            resp = ev.get("response") or {}
            self.active.discard(resp.get("id"))
            self.usage_cost += vb.usage_cost(self.model_name, resp.get("usage"))
            self.handle_done(resp)
            if self.pending_create and not self.active:
                self.create()
        elif typ == "error":
            print(f"  [server error] {json.dumps(ev.get('error'))[:300]}", flush=True)

    def handle_done(self, resp: dict):
        """The phone's ordering (ResponseOrdering.decide) for the tools this bench answers."""
        if resp.get("status") != "completed":
            return
        output = resp.get("output") or []
        calls = [o for o in output if o.get("type") == "function_call" and o.get("status", "completed") == "completed"]
        if not calls:
            return
        had_message = any(o.get("type") == "message" for o in output)
        needs, cards = False, 0
        for c in calls:
            name, cid = c.get("name"), c.get("call_id")
            try:
                fargs = json.loads(c.get("arguments") or "{}")
            except ValueError:
                fargs = None
            rec = {"t": time.perf_counter(), "name": name, "args": fargs, "response_id": resp.get("id")}
            if name == "show_card":
                errs = vb.validate(ai_backend.SHOW_CARD_TOOL["parameters"], fargs) if fargs is not None else ["bad json"]
                rec["schema_errors"] = errs
                cards += 1
                out = ({"lens": "not_sent", "reason": "invalid"} if errs else
                       {"lens": "sent", "card_id": f"bench-{len(self.tool_log)}", "trimmed": [], "corrected_hero": None})
                needs = needs or bool(errs)
            elif name == "recall":
                # The phone's recall result (ToolRouter+Memory.recall) with the lens-first hint
                # (PrivateDelivery.recallHint, DISCRETION_SPEC section 3).
                out = {"memories": [{"memory_id": "m_7f3a", "fact": "Locker code is 4512",
                                     "saved_at": "2026-09-28T09:12:00Z"}],
                       "count": 1, "limit": 50, "delivery": "lens_first",
                       "note": "Private: show it with show_card kind memory and its memory_ids. Say only that it's "
                               "on the lens, unless the wearer asks you to say it."}
                needs = True
            elif name == "wait_for_user":
                out = {}
            else:
                out = {"status": "refused", "reason": "bench"}
                needs = True
            rec["output"] = out
            self.tool_log.append(rec)
            self.send({"type": "conversation.item.create",
                       "item": {"type": "function_call_output", "call_id": cid, "output": json.dumps(out)}})
        if needs or (cards and not had_message):
            self.create()

    def busy(self) -> bool:
        return bool(self.active or self.pending_create)

    def last_loud(self) -> float:
        return next((t for t, r in reversed(self.rms) if r >= RMS_AUDIBLE), 0.0)

    async def settle(self, since: float, quiet: float, timeout: float):
        deadline = time.perf_counter() + timeout
        while time.perf_counter() < deadline:
            await asyncio.sleep(0.05)
            now = time.perf_counter()
            if now - since < quiet or self.busy():
                continue
            if now - max(self.last_event_t, self.last_loud(), since) >= quiet:
                return

    async def run(self) -> dict:
        from aiortc import RTCPeerConnection, RTCSessionDescription
        from aiortc.mediastreams import MediaStreamError

        Track = vb.make_track_class()
        pc = RTCPeerConnection()
        track = Track(NOISE_DBFS)
        pc.addTrack(track)
        self.dc = pc.createDataChannel("oai-events")
        dc_open = asyncio.get_running_loop().create_future()
        self.dc.on("open", lambda: dc_open.done() or dc_open.set_result(time.perf_counter()))
        self.dc.on("message", self.on_message)
        recv = []

        @pc.on("track")
        def on_track(remote):
            async def pump():
                while True:
                    try:
                        frame = await remote.recv()
                    except MediaStreamError:
                        return
                    a = frame.to_ndarray().astype(np.float64)
                    self.rms.append((time.perf_counter(), float(np.sqrt(np.mean(a * a))) if a.size else 0.0))
            recv.append(asyncio.ensure_future(pump()))

        await pc.setLocalDescription(await pc.createOffer())
        t_call = time.perf_counter()
        call_id, played, error = None, [], None
        try:
            answer = await asyncio.to_thread(self.backend.realtime_call, pc.localDescription.sdp, self.session)
            call_id = answer.get("callId")
            await pc.setRemoteDescription(RTCSessionDescription(sdp=answer["sdp"], type="answer"))
            await asyncio.wait_for(dc_open, 15)
            for ev in self.after_connect:
                self.send(ev)
            await asyncio.sleep(0.6)
            hard_stop = t_call + self.max_seconds
            for st in self.steps:
                if time.perf_counter() > hard_stop - 6:
                    print("  [cap] stopping call early", flush=True)
                    break
                for ev in st.get("before", []):
                    self.send(ev)
                    await asyncio.sleep(0.4)
                u = await track.play(st["label"], st["x"])
                u.update({"label": st["label"], "text": st["text"], "voice": st["voice"], "rms_dbfs": st["rms_dbfs"],
                          "expect": st.get("expect", [])})
                played.append(u)
                await self.settle(u["t_end"], st.get("quiet", 1.2), min(25, max(1, hard_stop - time.perf_counter())))
                await asyncio.sleep(st.get("gap", 0.0))
        except Exception as e:  # sanitized BackendError text only; never the key
            error = f"{type(e).__name__}: {getattr(e, 'code', '')} {getattr(e, 'message', str(e))[:200]}"
            print(f"  [error] {error}", flush=True)
        finally:
            t_end = time.perf_counter()
            hang = None
            if call_id:
                try:
                    await asyncio.to_thread(self.backend.realtime_hangup, call_id)
                    hang = "ok"
                except Exception as e:
                    hang = f"{type(e).__name__}: {getattr(e, 'code', '')}"
            try:
                await asyncio.wait_for(pc.close(), 5)
            except Exception:
                pass
            for task in recv:
                task.cancel()
        return {"arm": self.arm, "label": LABEL, "model": self.model_name, "call_id": call_id, "hangup": hang,
                "error": error, "session_seconds": round(t_end - t_call, 2), "est_cost_usd": round(self.usage_cost, 5),
                "turn_detection": self.session["audio"]["input"]["turn_detection"],
                "noise_reduction": self.session["audio"]["input"].get("noise_reduction"),
                "played": [{k: (self.rel(v) if k in ("t_start", "t_end") else v) for k, v in u.items()
                            if k not in ("x", "fut", "sent_ms_start", "sent_ms_end")} for u in played],
                "tools": [{**{k: v for k, v in r.items() if k != "t"}, "t_ms": self.rel(r["t"])} for r in self.tool_log],
                "events": [{**{k: v for k, v in e.items() if k != "t"}, "t_ms": self.rel(e["t"])} for e in self.events],
                "audible_frames": [self.rel(t) for t, r in self.rms if r >= RMS_AUDIBLE],
                "started_at": time.strftime("%Y-%m-%dT%H:%M:%S%z")}


# --------------------------------------------------------------------------- analysis
def analyse_vad(res: dict) -> dict:
    ev = res["events"]
    starts = [e for e in ev if e["type"] == "input_audio_buffer.speech_started"]
    stops = [e for e in ev if e["type"] == "input_audio_buffer.speech_stopped"]
    trans = {e["ev"].get("item_id"): e["ev"].get("transcript", "") for e in ev
             if e["type"] == "conversation.item.input_audio_transcription.completed" and e.get("ev")}
    rows, used = [], set()
    for u in res["played"]:
        lo, hi = u["t_start"] - 200, u["t_end"] + 1500
        s_in = [s for s in starts if lo <= s["t_ms"] <= hi]
        used.update(id(s) for s in s_in)
        st_in = [s for s in stops if u["t_start"] <= s["t_ms"] <= u["t_end"] + 2500]
        items = [s["ev"].get("item_id") for s in s_in if s.get("ev")]
        text = " ".join(trans.get(i, "") for i in items).strip()
        got = words(text)
        expect = u["expect"]
        rows.append({"label": u["label"], "voice": u["voice"], "rms_dbfs": u["rms_dbfs"],
                     "detected": bool(s_in), "turns": len(s_in),
                     "vad_stop_ms": round(st_in[-1]["t_ms"] - u["t_end"], 1) if st_in else None,
                     "transcript": text,
                     "content_words": f"{sum(1 for w in expect if w in got)}/{len(expect)}",
                     "aster_heard": "aster" in got if u["text"].lower().startswith("aster") else None})
    false_starts = [s["t_ms"] for s in starts if id(s) not in used]
    return {"rows": rows, "false_starts": false_starts}


def analyse_replies(res: dict) -> list[dict]:
    """Per response: output item types, text / transcript, audio presence."""
    out = []
    for e in res["events"]:
        if e["type"] != "response.done" or not e.get("ev"):
            continue
        r = e["ev"].get("response") or {}
        rid = r.get("id")
        kinds, text, transcript = [], "", ""
        for item in r.get("output") or []:
            if item.get("type") == "message":
                for c in item.get("content") or []:
                    kinds.append(c.get("type"))
                    text += c.get("text") or ""
                    transcript += c.get("transcript") or ""
            else:
                kinds.append(f"{item.get('type')}:{item.get('name')}")
        buf = any(x["type"] == "output_audio_buffer.started" and (x.get("ev") or {}).get("response_id") == rid
                  for x in res["events"])
        out.append({"response_id": rid, "status": r.get("status"), "items": kinds, "text": text,
                    "transcript": transcript, "words": len(words(text or transcript)), "chars": len(text),
                    "audio_buffer_started": buf, "t_done_ms": e["t_ms"],
                    "usage_output": (r.get("usage") or {}).get("output_token_details")})
    return out


# --------------------------------------------------------------------------- arms
def vad_session(arm: dict) -> dict:
    s = ai_backend.build_voice_session("mini", "server300")
    td = s["audio"]["input"]["turn_detection"]
    td.update({"threshold": arm["threshold"], "create_response": False, "interrupt_response": False})
    if arm.get("silence_ms"):
        td["silence_duration_ms"] = arm["silence_ms"]
    s["audio"]["input"]["noise_reduction"] = ({"type": arm["noise_reduction"]} if arm["noise_reduction"] else None)
    return s


def context(quiet: bool) -> str:
    block = vb.context_block()
    return block + ("\n" + QUIET_LINE if quiet else "")


def build_arms(only: set[str] | None) -> list[tuple[str, dict, list, list, float]]:
    arms = []
    for name, cfg in VAD_ARMS.items():
        steps = []
        for label, key, voice, level in VAD_STEPS:
            text, expect = UTTERANCES[key]
            steps.append({"label": label, "text": text, "voice": voice, "rms_dbfs": level, "expect": expect,
                          "x": synth_level(text, voice, level), "quiet": 1.6, "gap": 0.8})
        arms.append((name, vad_session(cfg), steps, [], 40.0))
    # Q: quiet mode on, two text answers, then back to audio for one answer.
    s = ai_backend.build_voice_session("mini", "server300")
    instr_q = s["instructions"] + "\n\n" + context(True)
    instr_a = s["instructions"] + "\n\n" + context(False)
    q_steps = [
        {"label": "q-text-1", "text": "Aster, what's the capital of Australia?", "voice": "Samantha", "rms_dbfs": -24.0},
        {"label": "q-text-2", "text": "Aster, how many minutes are in a day?", "voice": "Samantha", "rms_dbfs": -24.0},
        {"label": "q-audio-3", "text": "Aster, is a tomato a fruit?", "voice": "Samantha", "rms_dbfs": -24.0,
         "before": [{"type": "session.update", "session": {"type": "realtime", "output_modalities": ["audio"],
                                                           "instructions": instr_a}}]},
    ]
    for st in q_steps:
        st["x"] = synth_level(st["text"], st["voice"], st["rms_dbfs"])
        st["quiet"] = 1.5
    arms.append(("Q", s, q_steps, [{"type": "session.update", "session": {
        "type": "realtime", "output_modalities": ["text"], "instructions": instr_q}}], 45.0))
    # P: private recall (spoken mode, lens on), then an explicit ask to hear it.
    p = ai_backend.build_voice_session("mini", "server300")
    p_steps = [
        {"label": "p-recall", "text": "Aster, what's my locker code?", "voice": "Samantha", "rms_dbfs": -24.0},
        {"label": "p-aloud", "text": "Read it out loud, please.", "voice": "Samantha", "rms_dbfs": -24.0},
    ]
    for st in p_steps:
        st["x"] = synth_level(st["text"], st["voice"], st["rms_dbfs"])
        st["quiet"] = 1.8
    arms.append(("P", p, p_steps, [{"type": "session.update", "session": {
        "type": "realtime", "instructions": p["instructions"] + "\n\n" + context(False)}}], 40.0))
    return [a for a in arms if not only or a[0] in only]


async def main_async(args):
    ledger = Path(args.ledger)
    data = ledger_read(ledger)
    if not ledger.exists():
        ledger.parent.mkdir(parents=True, exist_ok=True)
        data.update({"budget": args.budget, "cap_seconds": args.cap_seconds})
        ledger.write_text(json.dumps(data, indent=1))
    cap = float(data.get("cap_seconds") or args.cap_seconds)
    arms = build_arms(set(args.arms.split(",")) if args.arms else None)
    backend = vb.load_backend()
    out = Path(args.out)
    out.parent.mkdir(parents=True, exist_ok=True)
    incomplete = False
    for name, session, steps, after, max_s in arms:
        spent = ledger_read(ledger)["session_seconds"]
        if spent + max_s + 5 > cap:
            print(f"[cap] skipping {name}: {spent:.0f} s spent, worst case {max_s:.0f} s, cap {cap:.0f} s", flush=True)
            incomplete = True
            continue
        print(f"== {name} ==", flush=True)
        res = await DCall(backend, name, session, steps, after, max_s).run()
        res["instructions_sha256"] = hashlib.sha256(session["instructions"].encode()).hexdigest()[:12]
        if name.startswith("V"):
            res["vad"] = analyse_vad(res)
        res["replies"] = analyse_replies(res)
        ledger_add(ledger, {"arm": name, "call_id": res["call_id"], "session_seconds": res["session_seconds"],
                            "est_cost_usd": res["est_cost_usd"], "error": res["error"], "at": res["started_at"]})
        with out.open("a") as f:
            f.write(json.dumps(res) + "\n")
        print(f"  {res['session_seconds']} s, ${res['est_cost_usd']}, error={res['error']}", flush=True)
    summary(out)
    if incomplete:
        print("[cap] INCOMPLETE")
        sys.exit(3)


def summary(path: Path):
    for line in path.read_text().splitlines():
        r = json.loads(line)
        print(f"\n## {r['arm']}  td={json.dumps(r['turn_detection'])}  nr={r['noise_reduction']}  "
              f"{r['session_seconds']} s  ${r['est_cost_usd']}")
        if "vad" in r:
            for row in r["vad"]["rows"]:
                print(f"  {row['label']:10} {row['voice']:8} {row['rms_dbfs']:6.1f} dBFS  detected={row['detected']!s:5} "
                      f"turns={row['turns']} stop={row['vad_stop_ms']} words={row['content_words']} "
                      f"aster={row['aster_heard']} | {row['transcript'][:70]}")
            print(f"  false speech_started: {r['vad']['false_starts']}")
        for rep in r.get("replies", []):
            print(f"  reply {rep['status']:9} items={rep['items']} audio_buf={rep['audio_buffer_started']} "
                  f"words={rep['words']} chars={rep['chars']} | text={rep['text'][:80]!r} speech={rep['transcript'][:80]!r}")
        for t in r.get("tools", []):
            print(f"  tool {t['name']} args={json.dumps(t['args'])[:120]} errs={t.get('schema_errors')}")
        print(f"  audible frames: {len(r['audible_frames'])}")


def main():
    ap = argparse.ArgumentParser(description=__doc__.split("\n")[0])
    ap.add_argument("--arms", default="", help="comma list of V1,V2,V3,V4,Q,P (default all)")
    ap.add_argument("--ledger", default=str(LEDGER_DEFAULT))
    ap.add_argument("--cap-seconds", type=float, default=300.0)
    ap.add_argument("--budget", default="Discretion round: "
                                        "<= 5 min Realtime session time in a new ledger.")
    ap.add_argument("--out", default=str(OUT_DEFAULT))
    ap.add_argument("--summary-only", action="store_true")
    args = ap.parse_args()
    if args.summary_only:
        summary(Path(args.out))
        return
    asyncio.run(main_async(args))


if __name__ == "__main__":
    main()
