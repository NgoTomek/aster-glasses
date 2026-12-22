# Patch M5 reader fixtures (hand-made)

Fake provider responses for `tests/test_m5_import.py` (BUILD_PLAN P4). **Hand-made, not recorded**: they are written
from the invented `docs/memory-import-m5/fixtures/timetable_v1.truth.json` (Northbridge University does not exist) in
each provider's response shape, so no personal data and no live call is involved. The R1 replay (Step 6/7, live
providers, founder's go-ahead) records real responses into this folder and replaces them.

| File | Shape | What it stands for |
|---|---|---|
| `reader_v1_gemini.json` | Gemini `generateContent` | first reader on timetable_v1: 10 entries, week 1 printed, weeks written "Weeks 1-5, 7-11" |
| `reader_v1_openai.json` | OpenAI Responses | second reader on v1: "Wks" and en dashes, one room and one title disagreement, Machine Learning not printed, Ethics missing, one extra entry |
| `reader_v1_anthropic.json` | Anthropic Messages, forced tool | fallback reader on v1 (same content as the Gemini one) |
| `reader_letter_gemini.json` | Gemini | a letter with one dated fact and no schedule |
| `reader_gemini_blocked.json`, `reader_openai_refusal.json`, `reader_anthropic_refusal.json` | each provider | refusals |
