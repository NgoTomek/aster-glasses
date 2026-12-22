# providerbench

Mac -> provider APIs direct (stdlib urllib). Not aster-api, not the iPhone, not cellular, not the glasses.
Benchmarks Aster's two research tiers: **quick** (speed-first, race providers) and **deep** (quality-first, background).

```
python3 tools/providerbench/bench.py models                 # free: model ids each key can see
python3 tools/providerbench/bench.py smoke                  # paid: one call per adapter + one race
python3 tools/providerbench/bench.py run --tier quick --adapters openai_quick,race --race openai_quick,gemini_lite35,claude_sonnet_fast
python3 tools/providerbench/bench.py run --tier deep --adapters openai_deep,claude_deep,gemini_deep --questions d01,d02
python3 tools/providerbench/bench.py grade tools/providerbench/out/rows-<tag>.jsonl
python3 tools/providerbench/bench.py ledger
# full run as measured 2026-10-01:
python3 tools/providerbench/bench.py run --tier quick --adapters openai_quick,openai_quick_6luna,openai_quick_std,claude_web,claude_web2,claude_sonnet_fast --concurrency 4 --deadline 20 --tag quick-main
python3 tools/providerbench/bench.py run --tier quick --adapters race --race "openai_quick,claude_web2;openai_quick,openai_quick_6luna,claude_web2" --concurrency 3 --deadline 20 --tag quick-race
python3 tools/providerbench/analyze.py results/rows-quick-*.jsonl --grades results/grades.json
# S1023: the backend's own race (quick or longer look) on the long price / travel / hours set, every arm recorded to
# completion, with the 0.5 / 1 / 2 / 3 s grace outcomes replayed offline from the same rows (paid; needs keys):
python3 tools/providerbench/race_local.py --questions questions_s1023.json --n 12 --to-completion --tag s1023-quick
python3 tools/providerbench/race_local.py --questions questions_s1023.json --n 12 --to-completion --longer --tag s1023-longer
```

- `run --concurrency N` runs (question, adapter) jobs N at a time. `--deadline S` overrides every adapter's deadline, so one 20 s run gives the timeout rates at 8, 12 and 20 s. `--race` takes several races separated by `;`.
- Rows carry `ttfb_ms` (when the response headers arrived) and, for the streaming adapters `openai_quick_stream` and `claude_sonnet_stream`, `first_text_ms` (the first answer text).
- The ledger is protected by an `fcntl` file lock, and each process writes its own temp file, so several bench processes can run at once. Before this fix, two processes once collided on the shared temp file and a row was lost.
- `analyze.py` is offline. It produces latency percentiles, timeout rates, gate pass rates, automatic and manual grades, cost, and simulated races for every 2- and 3-adapter combination. The result files of the original runs are not included in this repository.

- Live questions: `needs_live(question)` is true when a question has a `live` check. Only then does an answer without a search fail with `search_not_run`; stable facts (q08, q10, q11, q30, q31, q33-q37) may come from the model's knowledge and then simply carry no sources.
- Keys: `ASTER_OPENAI_API_KEY` (backend/.env.local), `ANTHROPIC_API_KEY` and `GEMINI_API_KEY` (backend/.env.providers). They're parsed in-process and never printed, logged, put in a URL, put on a command line or put in a child environment. Error bodies are redacted before they're stored.
- Spend: `out/ledger.json` has a `usd_cap` of 35 across all providers. Each call reserves its worst case first and then books an estimate from the returned usage. A call with no usage (for example a timeout) is booked at its worst case, and a 4xx rejection is booked at 0. A call that would pass the cap is skipped, and `run` exits 3.
- Output: `out/` (git-ignored) holds the rows with model text, the ledger and the logs.
- Quick shape: `{answer<=280, facts[], fact, sources[{title,url}], unsure}`. Every provider's text goes through the backend's own sanitisers (`ai_backend._quick_clean/_quick_cap_answer/_quick_facts/_quick_fact`). OpenAI goes through the route's own `build_quick_search_request` + `_extract_quick`.
- Race gate: an answer passes when it's concrete (it has a digit or at least 4 words), has at least 1 source, `unsure` is false and it doesn't hedge ("I don't know", "couldn't find" and similar). The first answer to pass wins. Losers still run to completion and are booked. If nothing passes, the first parsed answer becomes the fallback.

## Adapters (exact ids and parameters; docs fetched 2026-10-01)

| adapter | model | parameters |
|---|---|---|
| openai_quick | gpt-5.6-luna | backend request unchanged: Responses, web_search (low context, London user_location), tool_choice required, json_schema strict, service_tier fast, reasoning effort none, max_output_tokens 400 |
| openai_quick_6luna | gpt-6-luna | same, model swapped |
| openai_quick_std | gpt-5.6-luna | same, service_tier omitted (standard) |
| gemini_lite35 | gemini-3.5-flash-lite | generateContent, tools [{google_search:{}}], thinkingConfig.thinkingLevel minimal, maxOutputTokens 1024 |
| gemini_lite31 | gemini-3.1-flash-lite | same |
| gemini_flash38 | gemini-3.8-flash | thinkingLevel low (3.8 Flash has no minimal) |
| gemini_ix_lite35 | gemini-3.5-flash-lite | **Interactions API** `POST /v1beta/interactions`, `tools:[{type:"google_search"}]`, `generation_config:{thinking_level:"minimal", max_output_tokens:1024}`, `store:false`; two-line plain-text prompt (`GEMINI_LINES_INSTRUCTIONS`), sources from `url_citation` annotations |
| gemini_ix_flash38 | gemini-3.8-flash | same, thinking_level low |
| gemini_ix_lite31 / gemini_ix_flash35 | gemini-3.1-flash-lite / gemini-3.5-flash | same (smoke only) |
| gemini_ix_lite35_json / gemini_ix_flash38_json | as above | Interactions with Aster's JSON prompt (smoke only: searches, but no citations) |
| claude_web | claude-haiku-4-5 | Messages, web_search_20250305 max_uses 1, user_location London, max_tokens 700, thinking off (Haiku default) |
| claude_web2 | claude-haiku-4-5 | max_uses 2 |
| claude_sonnet_fast | claude-sonnet-5-5 | web_search_20260209 allowed_callers ["direct"] max_uses 1, thinking {type: between_tools}, output_config.effort low |
| openai_deep | gpt-6-astra | Responses background:true store:true, polled every 3 s (GET /v1/responses/{id}), cancelled at 900 s, web_search high context, reasoning effort medium, max_output_tokens 20000 |
| claude_deep | claude-fable-5-1 | web_search_20260209 (dynamic filtering) max_uses 8, output_config.effort high, max_tokens 16000, pause_turn continued up to 3x |
| claude_deep_opus | claude-opus-5-5 | same; fallback if Fable 5.1 is refused (Fable requires 30-day retention) |
| gemini_deep | gemini-3.1-pro-preview | generateContent google_search, thinkingLevel high, maxOutputTokens 16000 |

Prices used for estimates are in `bench.py` `PRICES`. Web search is booked at $10/1k for OpenAI and Anthropic and at $14/1k for Gemini grounding (always booked as paid, ignoring the 5k/month free allowance).

## Docs notes

- **Gemini grounding (measured 1 Oct, 21:00):** with Aster's JSON-only instructions, generateContent + `google_search` answered from memory without searching on every try; Interactions with the same instructions searched every time but returned no `url_citation` annotations while writing JSON. The measured adapters use Interactions with a two-line plain-text answer. Neither API can force a search (Interactions rejects `tool_choice`; Gemini 3 has no dynamic-retrieval threshold). See RESULTS.md, Gemini.
- The Gemini docs now lead with the Interactions API (`POST /v1beta/interactions`, `tools:[{type:"google_search"}]`, `generation_config.thinking_level`, `background:true`). They state that "The original generateContent API remains fully supported". The bench uses generateContent and reads its `groundingMetadata`. Grounding source URIs are vertexaisearch redirect links, and their titles are domain names.
- Anthropic web search comes in `web_search_20250305` (basic), `_20260209` (dynamic filtering, 4.6+ models) and `_20260318` (`response_inclusion`). Results arrive as `web_search_tool_result`, and citations as `web_search_result_location`. Search errors come back as HTTP 200 with an error object.
- OpenAI background mode: send `background:true`, then poll while the status is `queued` or `in_progress`. Cancel with `POST /v1/responses/{id}/cancel`.

## Question set

`questions.json` has 40 quick questions (11 of them in long, spoken phrasing of 79-110 characters) and 8 deep ones. Checks: `any` / `none` (regex), `range` (some number in the answer falls inside the range) and `live` (graded by a human or judge against the note). A `ref` is included only where it was verified, and `verified` says how.

## Smoke results

See the bottom of this file. Each one is a single call with n=1, so none of it is a measurement.

### Smoke 2026-10-01 (q01 "What's the weather in London right now?" and d01 headphones under £300; one call each)

| adapter | ms | est $ | result |
|---|---|---|---|
| openai_quick (gpt-5.6-luna fast) | 2371 | 0.0123 | "18°C, partly cloudy." gate pass; returned service_tier "priority" |
| openai_quick_6luna | 1747 | 0.0111 | gate pass |
| openai_quick_std | 3264 | 0.0111 | gate pass |
| claude_web (haiku-4-5, max_uses 1) | 10630 | 0.0230 | gate pass; 12k input tokens of search content |
| claude_web2 (max_uses 2) | 12028 | 0.10 (worst case) | timed out at the 12 s deadline |
| claude_sonnet_fast | 5033 | 0.0433 | unsure=true ("couldn't find a live reading") |
| gemini_* (all 4) | <350 | 0 | not exercised in this run |
| race openai_quick+openai_quick_6luna+claude_sonnet_fast | 2569 | 0.0602 | openai_quick won the gate; the other legs were booked |
| openai_deep (gpt-6-astra, background) | 76837 | 0.834 | 7 searches, 6 sources, Sony WH-1000XM5 £229 |
| claude_deep (fable-5-1) | 107433 | 1.507 | 8 searches, 15 sources, Sony WH-1000XM6 ~£256 |
| claude_deep_opus (opus-5-5) | 101127 | 1.221 | 8 searches, 257k input tokens, XM5 £229 |

Ledger after the smoke: $3.82 booked of $25.
