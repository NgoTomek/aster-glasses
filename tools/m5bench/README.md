# m5bench: Memory import M5 replay and scoring (owner P6)

SPEC: `docs/memory-import-m5/SPEC.md` rev 2 §9.1 (fixtures) and §9.3 (R1 replay, bench B-M5). Fixtures are
synthetic (an invented "Northbridge University"); none holds personal data. A real timetable is a separate
check, run locally (never committed): 0 wrong times.

| File | What |
|---|---|
| `score.py` | Offline scorer. Bench table `BENCH` (fixture → truth → gate). Entry F1, wrong times (unhedged / hedged apart), phantom entries, drop rate, single-read rate, p50/p90 per reader and whole, output tokens. Exit 0 all gates pass, 1 a gate failed, 2 nothing to score. |
| `replay.py` | R1. Default is a **dry run**: builds every request the way the phone does (JPEG ≤ 2,048 px q0.85 without EXIF; raw PDF ≤ 5.9 MB / 20 pages) and validates it with the backend's `validate_memory_import`; no network. `--live` sends them through an in-process `server.py` on 127.0.0.1 (fresh test pairing) to the live readers, writes one record per fixture run, then prints the score table. |
| `test_m5bench.py` | Offline tests (no network, no keys): fixture/truth integrity, `reference_resolver.py --check`, the generator's `--check-truth`, the port-sensitive resolver rules, weeks normalisation (T2 table), scoring and gates on hand-made outputs, request building. |

```
python3 -m unittest tools/m5bench/test_m5bench.py
python3 tools/m5bench/replay.py                         # dry run
python3 tools/m5bench/replay.py --live --runs 3         # R1, paid (synthetic fixtures only)
python3 tools/m5bench/score.py ~/Library/Caches/aster-work/m5bench/<stamp>
```

**Keys.** `replay.py --live` reads one dotenv file (`--env`, default `backend/.env.providers` of this tree), keeps only
`ASTER_OPENAI_API_KEY` / `OPENAI_API_KEY`, `ANTHROPIC_API_KEY`, `GEMINI_API_KEY`, and passes them to the backend
`Config` object only. Never printed, logged, written or put in the environment. The route needs an OpenAI key
("configured"): when that file has none, pass `--env` with one that does, otherwise it stops with exit 3 before any
call.

**Gates** (SPEC §9.3): strict (v1 png/pdf, offset starts, am/pm, dark, rotated) F1 ≥ 0.98; loose (v1 photo,
Scientia grid, programme parallel, weekly pages, split union) F1 ≥ 0.90; gridlines-only: every entry hedged;
large rota: route ≤ 50 s, drop and single-read rates reported; app screenshots: dated entries only; v2 after v1:
`replaces_ref` = `s1`; split B: no replace. Every fixture also needs **0 wrong unhedged times**. "Hedged" is what
the phone would hedge or drop from the server output alone (`check`, `time_printed: false`, single-reader
agreement); the phone's OCR grounding is not run here.

**Not proven here:** phone OCR, acceptance guards, merge, lens, voice, anything on the glasses.
