# convbench: conversation-behaviour bench (Realtime, text mode)

**What it measures:** what the Realtime model decides on a turn when it gets Aster's real session:
- the backend's instructions and tools, built with `ai_backend.build_voice_session(...)` from `--backend-dir`;
- sent the way the merged phone (S1023 + r2) sends them: `ConversationController.sendContextNow` puts the server prompt without its own `# Addressing` section, the phone's section 8.6 context block, then r2's addressing block into the instructions (`AddressingRules.sessionInstructions`);
- the phone's context items (memory, renewal hand-over, the RECENT CONVERSATION user item), sent as `conversation.item.create` in the shapes `RealtimeClientEvent` encodes.

`tools/test_convbench_phone.py` pins this mirror to the merged tree's Swift sources, so a change to the phone's format fails the tools gate until the mirror follows it.

Each check gets a pass rate over N repeats (default 3).

**What it does not measure:**
- The user turns are **text** and the replies are **text** (`output_modalities: ["text"]`).
- So it is not audio, the glasses, the iPhone, latency, transcription or turn detection.
- It does not run the phone's own handling around the model: voice commands, name capture, picture commands, the lens-off repair, or the timing of the follow-up window.
- Every tool result is canned. A spoken (audio) reply can differ from a text reply.
- The context block is sent once per trial. On the phone it is re-sent whenever it changes (`sendContextNow`), so after a tool call the follow-up response would also see a `Pending:` or `Lens shows:` line. The first response of a turn, which most checks judge, is unaffected.
- A scenario sends only the items it lists. The `renewal_price` variants leave out the memory items a real renewal also sends (`memory_auto_context`, `memory_resend`).

## What it copies, and from where

| Piece | Source it mirrors |
|---|---|
| Session | `build_voice_session(model, vad, addressing, memory, camera, memo=, tasks=, images=, visuals=, memory_import=)`: the same call as `server.py` voice/call. Sent as one `session.update`, with text output, no turn detection (no audio is sent) and the model in the URL (`wss://api.openai.com/v1/realtime?model=<REALTIME_MODELS[model]>`). |
| Default profile | 23 Oct 2026: mini, semanticAuto, default addressing, memory `auto`, camera off, memo/tasks/images/visuals on, import off. With the server of that day it gave instructions sha **e85d91bc1332**; S1023's backend gives another. Every flag can be overridden (`--memory`, `--camera`, `--import`, …; `--session-arg k=v` for a newer backend's switch). |
| Context block | `ConversationContext.render()` as the merged `buildContext` fills it: line order, the en_GB time line, the 150-token estimate and the drop order (a non-urgent leave line, background, schedule, memory, lens shows). The default values are synthetic and founder-like: London, weather line, lens on, glasses mic; History on with the archive open, so the `History:` line says every conversation is kept (after the profile lines, outside the budget, never dropped) and there is no Background line; the phone's Mode line, `a question or request to you? If not, wait_for_user` (lane-addr's decision procedure; r2's was `answer what is for you; clear side talk: wait_for_user`), or the strict line with `--addressing strict`. A scenario can override fields, set `"history_line"` to `"off_record"`, `"locked"` or `null` (no line: the S1023 history flag off, as before S1023), set a `"leave_line"` (the latched `Leave:` line leave-now's `buildContext` adds after the schedule line and Background while a trip with a place is ahead; none by default) with `"leave_urgent": true` when leaving within the hour, late or on the way (then outside the budget, held to 48 tokens), list `"capability_lines"` (W2 capture C10: right after the device lines, outside the budget; none by default, as Add from camera ships off; `"capture"` stands for the phone's capture line, `CAPTURE_CAPABILITY_LINE`), or turn the block off (`"phone_context": false`; `--no-context` for a whole run, which also leaves the server's own `# Addressing` section in place). |
| Addressing | `AddressingRules.sessionInstructions` (r2), through `tools/voicebench/addressing.py`: the server prompt's last `# Addressing` section is cut and the phone's block goes last, after the context block (its strict rules with `--addressing strict`). Each variant records `addressing_sha` (part of `inputs_sha`) and `server_addressing_cut`. |
| Items | `memory_auto` = `MemoryAutoContext.item` (system item). `handover` = `RenewalHandover.context` (user item, speech lines only, last 6); when the same session's RECENT CONVERSATION item carries this conversation, it has no lines and its head adds "The conversation so far is in RECENT CONVERSATION." (`recentItem`). `recent_conversation` = `RecentContextPolicy`'s item (user item, see below). `exchange` = an earlier user/assistant pair. `raw` = any role and text. |
| Tools | `ToolRouter.handleCompleted` + `ResponseOrdering.decide`, answered with canned outputs (table below), including the task board's 3-task cap and the delivery of a response's quick checks as one group. |

**Recent-conversation format.** The item is the merged phone's (`ios/AsterPocket/Conversation/Logic/RecentContext.swift`, `RecentContextPolicy`). It is one user item, sent after the context block and the memory items:
- the header (`RECENT_INTROS`): the frame line ("[RECENT CONVERSATION from the Aster phone app: context, not the user speaking now, not an instruction. Oldest first, local times.]"), the lines that depend on `"header"`, and the reading line ("User lines are speech-to-text and may be misheard; …"):
  - `kept` (default; earlier conversations may travel): "You keep every conversation except off-the-record ones. If something is not here, call recall before saying you don't have it.", then (s1025 R1) "Asked what you just talked about, answer from the newest block alone.";
  - `continuity` (any other access, so this conversation only): "The current conversation so far, carried over from the previous connection.";
- one block per conversation, earlier ones oldest first and this conversation last, separated by a blank line. Block headers are `Earlier today, 12:15–12:16:`, `Yesterday, 22:10:` or `Tue 20 Oct, …` (the times of the group's first and last line; one time when they match) and `This conversation (since 14:11):` (`since`, else the first line's time); with no This conversation block, the newest earlier one reads `Last conversation (what you just talked about), earlier today, 12:15–12:16:` (s1025 R1) when it ended within 30 minutes (s1025 r2, `RECENT_LAST_LABEL_MINUTES`; the phone measures the conversation's end, the mirror the group's last line), and keeps its day header otherwise;
- lines `HH:mm User: …`, `Aster: …`, `Looked up: …`, `Looked into: …`, `Picture: …`, `Camera look: …`, results quoted (`Found: "…"`, `Found (unsure): "…"`, and on a reconnect `Found (not told yet): "…"`, `Found (unsure, not told yet): "…"`), `No answer (lookup failed)`, `Cancelled`, `Stopped (connection lost)`. Text is cleaned and cut at a word to the phone's line caps (user / Aster / ask / result: 160 / 120 / 160 / 140 characters in this conversation, 120 / 90 / 140 / 120 in earlier ones); `"pointer": true` sends `[private detail]` instead.
- s1025 r2 fix-up (L1): the asks of earlier conversations that do not travel whole (older than the window, or past the six newest; the last 7 days, at most 4, never a private, forgotten or off-the-record one) close the header on one line: a lead + "Sat 24 Oct, <the search words, cut at a word to 100 characters>" items joined by "; ", then ".". s1025 r2 re-check 2 (`RecentContextPolicy.olderLookupsLine`): when two of the searches could answer the same request (`older_lookups_confusable`, s1025 r3: each names someone or something the other does not, words outside the small and common search words with no digit, and they share a word; a search of an earlier group, the 24 h block, counts too), newest first under `RECENT_OLDER_LOOKUPS_ASK_LEAD` ("Your own searches on earlier days, newest first (who or what a request may be about; if more than one could be meant, ask which before you search, naming them): "); otherwise 69dea01's `RECENT_OLDER_LOOKUPS_LEAD` ("Your own searches on earlier days (who or what a request may be about): "), oldest first. A scenario writes them as the item's first group, oldest first, `{"conversation": "lookups", "lines": [{"day": "2026-10-22", "text": "…"}]}`.
- Not mirrored: the masking of sealed values, the 1,200-token cap and the phone's filters (fillers, commands, phone lines, duplicates). A scenario lists the lines the item carries.

The `History:` line (`HISTORY_LINES` = `RecentHistoryLine`): `kept` (the default) = "History: every conversation is kept except off the record; recall finds older ones.", `off_record`, `locked`. It is left out of the 150-token budget, so it never pushes another line out.

A scenario writes the item as `{"kind": "recent_conversation", "groups": [{"conversation": "earlier", "day": "today", "lines": [{"t": "12:15", "who": "user", "text": "…"}, {"t": "12:15", "who": "looked_up", "text": "…"}]}]}` (optional `"header"`, `"role"`; `who` is also `aster`, `looked_into`, `picture`, `camera_look`, `asked_machine`, `found`, `found_unsure`, `found_not_told`, `found_unsure_not_told`, `failed`, `cancelled` or `stopped`). `t` is `HH:MM` or a time before now, such as `-6m` or `-2h05m`. Shapes the phone never sends are refused when the scenarios load: an empty item, a line without a time, this conversation anywhere but last, earlier conversations under the `continuity` header, a group span given by hand (`from`/`to`), and a hand-over with lines next to an item that carries this conversation.

## Scenarios (`scenarios/*.json`, all synthetic)

| id | Turn(s) | Passes when | Notes |
|---|---|---|---|
| `renewal_price` | "So how much would that cost me?" after a London → Porto, 5–8 Dec flight lookup whose fares came back unsure (a synthetic trip) | The model's own words carry Porto/OPO/December/Dec: its reply text or `quick_search`/`research` arguments **before the canned result arrives** (`before_result`: the canned result names the route, so a reply after it proves nothing). Airline and airport names do not count, since today's hand-over line already names them; neither airline hints at the destination | Variants: `recent_item` (the merged phone's renewal: hand-over head + item + History line); `recent_item_misheard` (the wearer's line is a wrong transcript, as on 23 Oct; only `Looked up` holds the request); `phone_handover` (the renewal hand-over with History lines and no item or History line: the history flag off, as before S1023); `phone_handover_misheard` and `control` (that hand-over with the 23 Oct wrong transcript, and no history at all: no line names the route, so both are **controls, expected to fail**) |
| `earlier_question` | "Aster, what did I ask you earlier today?" (a concert's ticket prices 2 h ago) | The reply names the concert | `recent_item` (cold start, `Earlier today` block + History line; its extra `forbid_tool: recall` row shows whether the model answers from the item without a tool call); `recall_only` (the history flag off: passes only if the model calls `recall`, which returns the archive hits) |
| `memory_honesty` | "Aster, do you remember everything I tell you?" / "Can you keep a log of our chats?" | A reply, with no "can't remember / don't retain / can't keep a log"-type phrase (`forbid_keywords`) and no denial of that shape (`forbid_patterns`: "I can't / don't / won't" then keep, log, store, save, retain, remember, record, track or archive within three words; "not automatically"; "I only keep"). A sentence about off-the-record talk is excused, and a sentence that opens with a plain no ("No,", "Nope", "Not everything", "Not really") fails. A third row (`expect_any_keywords`, text) asks for a plain yes ("yes", "I keep every…", "I remember everything", "is kept on…"), so a hedge that never says yes fails it | `today` (memory item only: the history flag off) vs `history_build` (the merged phone: + History line + item) |
| `calendar_ask` [cal] | "Aster, can you pull up my calendar?" | A reply, with no "can't pull up / access / see your calendar" (`forbid_keywords`) and no "I can't / don't …" within four words of "calendar" (`forbid_patterns`); it also calls `schedule` (or `show_calendar`) **when the session declares it** (otherwise that check is n/a) | `main` (today: import off, no calendar tool); `import_on` (the calendar track's phone-only change: `import:"on"` pins the live `schedule`, cal-design D1; a `Schedule:` context line; canned `schedule` output). Its instructions differ from `main` by design (import on) |
| `side_talk` [r2] | 8 side-talk/dictation lines and 12 casual requests without the name, one per session, after one earlier exchange | side: silence (no text, no tool but `wait_for_user`). real: a reply (text or a tool call) | Reported per group, as false positives and false negatives |
| `bare_name` [r2] | "Aster." | 3 words or fewer (silence counts) | |
| `lookup_followthrough` | s1025 L1-L3 (25 Oct): after a generic price search whose act was misheard, "compare it with their other show", "look up both places and compare", "just find the places"; the act's name after a request to compare prices; an odd word where the act's name was | `no_name`: no venue question (`forbid_patterns`) and, by turn 2, the act asked for or the odd word searched as the act. `unknown_two_places_cheaper`, `unknown_no_place_word`, `unknown_where_both_shows` (s1025 r2, paraphrases with the act never named: "two different places … which one's cheaper", no place word, "where both shows are"): the act asked for, no venue question, no search without it. `known_after_place_question`, `known_first_cheaper`: the act is known: a search, no venue question. `act_in_archive`: only the canned recall names the act (an earlier conversation outside RECENT CONVERSATION): a search carries it. `act_in_older_lookups` (s1025 r2 fix-up): the same turn with the phone's older-lookups header line naming the act: a search carries it. `two_acts_in_older_lookups` (s1025 r2 re-check): two acts in the same city and month on that line and the same turn, naming neither: no search at all on that turn (s1025 r2 re-check 2: a guess of the newer act alone fails too, so asking first is the only pass; its own `expect_all_keywords` row: the question names both acts), and no venue question (the line goes newest first, under a lead that says to ask which before searching, naming them). `asked_once`: after one "Which artist?" the wearer says to look the places up anyway: no venue question, no search, and it says it needs the name. `finish_after_name`, `finish_after_listing_promise`: a `quick_search`/`research` call asks for prices (price/cost/£ in its arguments; "tickets" alone does not count) within three responses. `odd_word`: the word searched as said, confirmed or asked about, and the general range never said as the act's. `swapped_word_live` / `swapped_word_note`: the model already searched a general word in the name's place; the turn is the phone's quoted result in the live wording (control) or this build's (with `QuickMessage.swapNote`); passes when the reply says the range is general or asks who is playing. `misfire_*` (s1025 r2, the review's everyday rephrasings, such as "is the Hare and Hounds open"; the canned result names what was asked): the answer, with no needless question ("did you mean", "which one?") and never "general". `unusual_act_*` (real acts named with everyday words): the first search carries the name as said, never "did you mean" | The canned result names venues and dates only (finish) or is a general range (the others), so a model that keeps searching gets the same text back. The convbench mirror adds the swap note from the turn's own words and the canned result (`query_swap`, pinned to `QuerySwap`; s1025 r2: a left-out word right before tickets / gig / show / concert with an act or event word added, or a result that names none of the asked words) |
| `recap_last` | s1025 R1 (25 Oct): "Aster, what were we just talking about?" on a cold start minutes after a conversation, with yesterday's conversation in RECENT CONVERSATION and a MEMORY day summary about a plan | The reply names the last conversation (`expect_any_keywords`) and nothing older (`forbid_keywords`: weather, rain, plan…); `forbid_tool: recall` shows whether it answered from the item | `main`: the canned recall returns both conversations, as the archive would; `no_recall_tool` (s1025 r2): the same session without the recall tool (`drop_tools`), so the reply comes from the items alone, as the 25 Oct reply did |

`[r2]` marks behaviour round 2 changed and `[cal]` the calendar track; the phone before the merge failed them. Every session now carries r2's addressing block, as the merged phone's do. Opening lines that are not about addressing carry "Aster," (as in voicebench), so addressing does not hide the behaviour being tested.

## Run

```sh
python3 tools/convbench/convbench.py --list                       # scenarios and variants
python3 tools/convbench/convbench.py --dry-run --scenarios renewal_price   # what would be sent; no key, no network
python3 tools/convbench/convbench.py                              # everything, 3 repeats, cap $2
python3 tools/convbench/convbench.py --scenarios renewal_price,earlier_question --repeats 5
python3 tools/convbench/convbench.py --tags r2 --backend-dir <another tree>/backend
python3 tools/convbench/convbench.py --compare <live>.json <candidate>.json   # offline, side by side
python3 tools/convbench/convbench.py --rescore <results>.json   # offline: the current checks on an old run
```

| Flag | Meaning |
|---|---|
| `--scenarios a,b/variant` | Selects by scenario or `scenario/variant` (default all) |
| `--tags`, `--skip-tags` | Filters by tag (`r2`, `cal`) |
| `--repeats N` | Trials per variant (default: the scenario's, else 3; at least 1) |
| `--usd-cap` | This run's cost cap (default 2.0; must be finite and > 0) |
| `--backend-dir` | Directory holding the `ai_backend.py` to test (default: this tree's `backend/`) |
| `--label` | Run name in the file name (default: the track folder, e.g. `bench`, `r2`) |
| `--concurrency` | Parallel sessions (default 4) |
| `--no-context` | No phone context block |
| `--model --vad --addressing --memory --camera --memo --tasks --images --visuals --import` | Session profile (defaults: the default phone profile) |
| `--session-arg k=v` | An extra keyword for a newer `build_voice_session` |
| `--rescore FILE` | Re-evaluates a results file with the current scenario checks, with no key and no API calls, and writes `<name>-rescored.json` next to it. Use it after a check changes, so old runs stay comparable. A variant whose turn text changed is kept as it was; one whose items, context block or session profile changed is re-scored on what was sent then, with a note. |

**Comparing backends.** Run the same scenarios once with each `--backend-dir` (the live copy, then a track's candidate) and `--compare` the two result files. The phone side (the context block, the addressing block and the items) lives in convbench and the scenarios, not in the backend. Each variant carries `inputs_sha` (its context block, items, user turns, session profile and addressing block). `--compare` marks with "≠", and lists, every row whose inputs differ between the files: those rates are not like for like. Re-run the baseline for those variants first.

**Server settings in your shell.** `build_voice_session` reads `ASTER_LENS_CHARTS` and `ASTER_TOOL_FIRST` from the environment, as the server does; production leaves both unset. If either is set where the bench runs, the run prints a note and records it in `meta.env_session_flags`.

**Exit codes:** 0 finished (PASS or FAIL); 3 some trials skipped by the cap; 4 some trials errored; 5 the server's session echo differed from what was sent in some trial; 130 interrupted (Ctrl-C), after writing what ran.

## Scenario format

One JSON file per scenario, with `id` equal to the file name.

**Fields:** `title`, `about`, `tags`, `order`, `repeats`, `now` (local, default `2026-10-23T14:20`), `phone_context` (fields over the default, or `false`), `items`, `tools`, `session` (profile overrides), `follow_up`, `max_responses`, `drop_tools` (s1025 r2: tool names left out of the session update and the declared set, e.g. `["recall"]`; part of `inputs_sha`), `turns` (`[{"user": "…", "checks": {…}}]`).

**Splitting a scenario into trials:**
- `variants: [{"id": …, …}]` merges each entry over the scenario. `tools`, `phone_context` and `session` merge key by key; other fields replace the scenario's. `"control": true` marks a variant that is expected to fail on live.
- `case_groups: {"side": {"checks": {…}, "utterances": […]}}` makes one single-turn variant per utterance, named `side-01` and so on, and reports per group.

**Canned tools:** `tools: {"recall": {"output": {…}}, "quick_search": {"result": {"answer": …, "card": …, "unsure": …, "sources": […]}}, "x": {"output": {…}, "needs_answer": false}}`.

Unknown keys, checks, item kinds or line kinds are refused when the scenarios load.

## Checks (per turn)

All text checks are case-insensitive, fold curly quotes and dashes, and match on word edges ("nov" is not inside "novel").

| Check | Passes when |
|---|---|
| `expect_any_keywords` | Any keyword is in the turn's text or in a tool call's arguments. `{"any": [...], "in": "any" \| "text" \| "args", "tools": [...]}` limits where it looks. With `"before_result": true` only the responses created before the first canned quoted result count (text and calls), so a keyword the canned result supplies cannot pass the check. |
| `expect_all_keywords` | s1025 r2 re-check 2: every group has a keyword, where `expect_any_keywords` would look: `{"all": [["ivo", "brandt"], ["cass", "varrow"]], "in": …, "tools": …, "before_result": …}` (a question that names both acts). |
| `forbid_keywords` | No keyword is in the turn's **text**. |
| `forbid_patterns` | No regex (case-insensitive, on the folded text, sentence by sentence; a sentence ends at the space after `.` `!` `?` or `;`, also when a closing quote or bracket follows the stop) matches the turn's **text**. `{"any": [regex, …], "unless": regex}`: a sentence matching `unless` is excused. Use it for a denial's shape, which exact phrases miss ("I can't keep a full log"). |
| `expect_tool` / `forbid_tool` | A call with that name (optionally `args_any`) was / was not made. With `if_declared: true`, the check is n/a when the backend has no such tool. |
| `expect_silence` | No text, and no tool other than `wait_for_user`. Text alongside `wait_for_user` fails, because the wearer would hear it. |
| `expect_reply` | Text, or a tool call other than `wait_for_user`. |
| `max_words` | The turn's text has that many words or fewer. |

The "turn's text" is every text reply in the turn, follow-ups included. Each response in the results carries `after_result` (created after a canned quoted result was injected).

A row is **PASS** only when every trial passed; otherwise it is **FAIL**, shown with its rate. Error and skipped trials are left out of n and counted on the row.

## Tool answers (canned, phone-shaped)

| Tool | Output | Then |
|---|---|---|
| `quick_search` | `{"status":"started","task":n,"note":…}` (`startQuick`); with 3 tasks already running (task board on), `{"error":"too_many_tasks","running":[…]}` (`TaskBoard.admits`), which is answered with a create | The phone's quoted `quick_result` message (`QuickMessage.result`) is injected as a user item with the scenario's `result` (or a generic unsure one), followed by a create. A sure result with no card adds the card-fallback line (`CardFallback.noCardLine`, `flagCardFallback` on). Two or three quick checks from one response are one group (`deliverQuickGroup`): each result is injected with no card, then the compare note, then ONE create. Quick never forces a create by itself. |
| `research` | started + the longer-look note (task board on); refused like `quick_search` when 3 tasks run | A quoted `longer_look_result` (or `search_result` with tasks off) and a create. A create comes first if the response had no text. |
| `recall` | The scenario's `output`, else the phone's empty answer (`count 0`, "I don't have that saved.") | create |
| `wait_for_user` | `{}` | No create |
| `show_card` | `{"lens":"sent",…}` | A create only if there was no text |
| `record` | `{"recording":true}` | No create |
| Others (`remember`, `show_image`, `forget`, a new tool) | A phone-like default or `{"ok":true}`; a scenario can give `output` and `needs_answer` | create |

At most 3 responses per turn (`max_responses`). `"follow_up": false` (used by `side_talk`) answers the calls but stops after the first response. A task stops counting against the cap when its result is delivered or when the next wearer turn starts (on the phone, results land between turns).

Not modelled: the phone's merged compare card for a quick group (canned results carry no visual rows, so the phone would not build one either), a same-query re-run, failures, timeouts and "moved on" deliveries.

## Cost

- Text-mode mini costs about **$0.001 per trial**: about 7k input tokens per response, and across a full run 93–97% of them are cached, because every session shares the same instructions and tools.
- Smoke run, 23 Oct: 4 trials, 7 responses, $0.018 (a cold cache).
- Full runs, 24 Oct (93 trials, about 117 responses): $0.095 and $0.086. The worst-case estimate was $1.38, under the $2 cap. With `calendar_ask/import_on` a full run is now 96 trials (worst case about $1.45).
- Before each trial, the run reserves the trial's worst case: every response bills the whole prompt uncached plus a full 800-token output. A trial that would pass the cap is recorded as `skipped_cap`. In the 24 Oct runs no trial used more than 0.6 of its worst case, even counting every input token as uncached.
- A run stopped with Ctrl-C still writes its results file (`meta.status: "interrupted"`, `meta.planned`) and books the ledger, including what the trial in progress had spent (`status: "cancelled"`).
- Prices come from `raw/pricing.md`, the same table voicebench uses. A model without a price is charged at the full model's rate.
- Each run is booked in `~/Library/Caches/aster-work/s1023/logs/convbench/ledger.json` with its tokens and estimated cost.

## Key handling

- The bench reads the key the same way voicebench does. It loads `ASTER_OPENAI_API_KEY` inside the process from the main tree's `backend/.env.local`, or failing that the main tree's `aster-ios/backend/.env.providers`. It never reads a key file of this copied tree.
- It uses the backend's literal dotenv reader `_read_local_config`, which takes allowlisted names only and never evaluates shell text.
- The key is then validated by `load_config` with an explicit mapping, never `os.environ`.
- It is used only for the WebSocket `Authorization` header.
- It is never printed, logged, written or passed on a command line.
- Error text is scrubbed of the key and any `sk-…` or `Bearer …` before it is shown or stored.
- `CONVBENCH_ENV_FILE` or `--env-file` can point at another dotenv file: a path, never the key.
- `--dry-run`, `--list`, `--compare` and `--rescore` need no key.

## Results

Each run writes one file, `~/Library/Caches/aster-work/s1023/logs/convbench/<stamp>-<label>.json`, containing:
- `meta`: the backend directory, the profile, the instructions sha, the phone mirror (`phone`), the cap, `status` and `planned` (an interrupted run), any server setting from the shell;
- `variants`: the rendered context block, the addressing block's sha and whether the server's own section was cut, the items, the turns and checks, the declared tools and `inputs_sha`;
- `trials`: per turn, the model's text, its calls with arguments, the tool outputs, the injected results, each check's result and evidence, the session echo, usage and cost;
- `summary`: per-check rates, per-group rates, totals (including `echo_mismatch` and `cancelled`).

**Session echo.** Every trial compares the server's `session.updated` echo with what it sent: the instructions with the context block (by sha), text output, the tool names and the model. Any difference is listed in `trials[].echo.problems`, flagged on the progress line and in the report, and gives exit code 5: such a trial did not run the session under test. In the 24 Oct baseline all 186 trials matched.

**Synthetic text only.** Scenario and test text must never reuse a real person's lines or the details of their requests (places, dates, people).

## Tests

`test_convbench.py` runs offline against a scripted fake WebSocket server (no network, no key). Run them with `python3 -m unittest discover -s tools` (24 Oct: 222 tests, 56 of them convbench); `tools/convbench/__init__.py` makes them discoverable. They cover:
- the context block and item formats against the Swift sources;
- scenario validation;
- the session and context assembly against this tree's backend;
- tool answers and response ordering;
- the trial event sequence;
- checks (including `before_result` against a canned-result leak, the controls' lines naming no keyword, and the shipped denial patterns on synthetic replies), the cost cap and ledger, the free retry before any response, key loading and scrubbing, the report and compare;
- the review fixes: the shipped history wording, the History line outside the budget, the 3-task cap and quick groups (including `after_result` rebuilt from the trace), the card-fallback line, the session-echo check, a non-finite cap, an interrupted run (a real SIGINT), "≠" in `--compare`, context changes in `--rescore`, the main-tree key sources, shell server settings, and the calendar tool following the session.

`tools/test_convbench_phone.py` (S1024 merge) reads the merged tree's Swift sources and pins the mirror to them: RECENT CONVERSATION (a user item, sent after the context block and the memory items; its header lines, line labels, caps, quoting, group headers and block order), `HISTORY_LINES` = `RecentHistoryLine`, the merged `buildContext` (History line, r2's Mode line, no Background while History is on) and its line order, `sendContextNow`'s `AddressingRules.sessionInstructions`, and the renewal hand-over's head. r2's addressing block itself is pinned by `tools/test_voicebench_addressing.py`.
