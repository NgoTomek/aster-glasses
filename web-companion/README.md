# Aster web page (redesign)

The web page that goes with the iPhone app. It does four things: unlock the workspace, pair glasses with the code on the lens, show a calm status of what is paired, and let the owner export or delete the earlier version's browser data.

This is a static site: plain HTML, CSS and ES modules. There is no build step, no dependencies, no external requests and no fonts to download (system fonts only).

## Files

| File | What it is |
|---|---|
| `index.html` | Page shell: header (wordmark, Lock), `main`, footer, native `<dialog>` for confirms. No inline script. |
| `app.css` | The spec's tokens (§2.1, exact values, light and dark, `prefers-contrast`) and components (§3). |
| `app.js` | The page: state, rendering, events, polling. Views: locked · home (unknown / not paired / paired) · `#notes` · `#archive` · `#privacy`. |
| `aster-mark.svg` | ✦ favicon. |
| `lib/config.js` | Copy gates and engineering-gap switches. **All `false` today.** |
| `lib/copy.js` | Every sentence on the page, the six privacy facts and the banned-word list. |
| `lib/code.js` | Code normalisation ("481 207", "481-207", pasted text, full-width digits → `481207`). |
| `lib/countdown.js` | `m:ss`, stepped 6-segment meter, "expiring" under 15 s. |
| `lib/pairing-machine.js` | The pair card as a pure reducer: idle → checking → waiting → paired / expired / error. |
| `lib/errors.js` | API error code → the spec's sentence and what the page does next. The server's `message` is never shown. |
| `lib/api.js` | Workspace key, tab session, and the routes: status, unlock, owner read, claim, revoke (plus the proposed notes routes). |
| `lib/archive.js`, `lib/archive-model.js` | Read, export (zip) and delete the earlier version's IndexedDB data. Never creates the database. |
| `lib/zip.js` | Uncompressed ZIP writer with CRC-32 (no library). |
| `lib/morph.js` | Updates the page in place so focus, typed text, the waiting dot and live regions survive re-renders. |
| `lib/format.js` | Dates ("1 Oct, 09:12"), durations, "Glasses …a41f", file names. |
| `tests/*.test.mjs` | Unit tests (`node --test`). |
| `tools/` | Local-only helpers (dev server, mock API, mock phone page, backend launcher, fake phone, browser walk-through). **Never deploy `tools/`.** |

## How the page behaves

- **Locked (W1).** Access code field with Show, one **Unlock** button. Wrong code, too many tries, offline, and "Locked after 7 days" (only when the stored session really reached its 7 days; an earlier rejection says "Locked. Unlock to continue."). A browser that can't keep `localStorage` is told so and Unlock is disabled.
- **Not paired (W2/W3).** The numbered card. The code field accepts pasted codes with spaces, dashes or dots and submits by itself at 6 digits. While a code waits: "Code accepted. Now approve on your iPhone.", a countdown from `expiresIn`, a stepped meter (amber in the last 15 s), and **Cancel** only (no dead Connect button). Focus moves to Cancel when the code is accepted, and to **Try again** (or the code field) when a claim fails. The countdown sits outside the status live region (`aria-live="off"`); screen readers hear "Code accepted…" once and the countdown once, when it turns amber at 15 s. The waiting dot breathes for 9.6 s (3 cycles), then stays solid. The page polls `POST /api/pair/owner` every 2 s only while a code waits. After **Cancel** it keeps a slow check (every 4 s, until the code's own end plus grace) and also checks when the tab regains focus, so an approval made after Cancel still shows as paired on a desktop. "Paired" is said only when a new device id appears. At expiry, or after a decline (the two look the same), it says "Not approved in time…" with **Try again**.
- **Paired (W4).** A chip, "Glasses connected." (or "2 glasses connected."), "Paired 1 Oct, 09:12 · Last seen today, 14:02" ("Last seen —" on an older server), "They stay paired until you disconnect them, or after 30 days unused." (new server only), the glasses list (a device's name when it has one), **Pair more glasses**, a per-row **Disconnect** when several glasses are paired on a new server, and **Disconnect all glasses** behind a confirm whose Cancel has focus. There is no filled button.
- **Saved notes (W5).** Lists notes with the day each was saved (when known), deletes immediately, and offers **Undo** for 8 s (latest deletion only), through the owner routes added in the backend big round. On an older server (404) the count is "—" and the screen points to the iPhone app.
- **Older notes and recordings (W6).** Shown only when the earlier version left data in this browser: meetings, recordings, notes, or settings other than preferences (such as its undo copy of a note). Per-row **Download** (a zip) and **Delete** (confirmed), **Download everything (.zip)**, and **Delete everything in this browser** (confirmed). A row's Delete removes, in one transaction, the row, notes copied from its notes (the confirm says how many are listed under other rows, and the row's download includes them), the earlier page's undo copy of any removed note, and research links from surviving meeting briefs to removed notes. If something other than preferences is still there after the last row goes, the screen says so and keeps **Delete everything** reachable. If another tab holds the old database open, Delete everything says "Close other Aster tabs to finish deleting…" and finishes by itself once they close. The workspace key is never deleted.
- **Privacy (W7).** The six facts and "Version 2026.10".
- **Everywhere.** An offline line at the top, in one persistent status region, so it's announced once. The last-known list stays readable with "Last checked 09:12". Connect, Disconnect and note Delete are disabled, each linked to its reason. Lock sits in the header. Focus moves to each new screen's heading, or to the code field when there is nothing paired. Esc closes dialogs. Every state has a glyph plus a word. Focus rings inside grouped rows are drawn inward so they aren't clipped. Increase Contrast (muted → ink, lines → control, 3 px focus) works in light and dark. Reduced motion turns the screen change into a cross-fade and keeps the dot solid. The layout works from 320 px to 1440 px.
- **Not on the web, by design.** No Meta AI link, no microphone, no model name, no "connected right now" claim (the API's `connection` field describes the browser, not the glasses).

## Switches (`lib/config.js`)

| Switch | Turn on when | Effect |
|---|---|---|
| `approveOnGlasses` | **on** (iPhone big round, G5: the code shows on the lens and Approve is a pinch on the glasses). Publish with or after that iPhone build | step 3 and the waiting line say "Pinch Approve on your glasses." |
| `ownerSavedNotes` | **on** (backend big round, G1). Falls back by itself on a server that answers 404 | real counts on home, the notes list with Delete and Undo |
| `perDeviceRevoke` | **on** (backend big round, G6). Used only when every device carries `lastSeen`, because an older server reads `{id}` as "all" | per-row Disconnect with several glasses |
| `ownerMemory` | **off**. Turn on after the founder deploys the memory v2 backend (S4b) and the phone switch-over is live (G13, MEMORY_SPEC §7.5) | after the move: Memory row + summary + Forget everything (backup wipe) and the Saved answers shelf; before the move or on a 404, nothing changes |
| `ownerClaimStatus` | reserved for an owner-side claim status (G4) | not wired yet: "declined" copy stays held |

## Run it locally

You need Node 18+ (tested with 25). Python 3 is needed only for the real-backend option.

### Unit tests

```sh
cd web-companion
node --test tests/*.test.mjs        # or: npm test
```

They cover code normalisation, the countdown and meter, the pairing state machine, error mapping, the API client (with a fake `fetch`), dates, the ZIP writer (round-trip and CRC vectors), the archive model (deletion plan and its extra notes, undo-copy and brief-link clean-up, what counts as leftover data, a blocked Delete everything that keeps waiting), the slow check after Cancel, copy rules (banned words, copy gates), and the CSP rules (no inline scripts or handlers, no external URLs, no Meta AI link, no microphone APIs).

### Option A: mock API (fastest)

```sh
node tools/dev-server.mjs
# open http://127.0.0.1:8790/            the page
# open http://127.0.0.1:8790/__mock/     a mock lens and phone: show a code, approve, decline, add a note, fail the next call, expire sessions
```

The development access code is printed (default `aster-dev-access-code-0000000000000000`; set `ASTER_DEV_ACCESS_CODE` to change it). The glasses-approval copy is on by default (`approveOnGlasses`). To see the page against the deployed (pre-big-round) API shape: `node tools/dev-server.mjs --legacy-api`.

The mock follows the server (routes, fields, error codes, 10 claims a minute, 5 devices, 24-hour pairing) and also implements the *proposed* notes routes. It is not the real server.

### Option B: a copy of the real backend (hosted-mode semantics)

The real server only serves its own fixed file list and rejects cross-site calls, so the page and `/api` must come from one origin. `tools/dev-server.mjs` serves the page and proxies `/api`.

```sh
# 1. Copy the backend without dotfiles (so no .env or .env.local comes along).
rsync -a --exclude '.*' --exclude '__pycache__' ../backend/ /tmp/aster-backend-copy/

# 2. Start the copy in hosted mode (signed sessions, 401 auth_required), in-memory pairing, no AI key.
ASTER_DEV_ACCESS_CODE=$(python3 -c 'import secrets;print(secrets.token_urlsafe(32))') \
  python3 tools/dev_backend.py --backend-dir /tmp/aster-backend-copy --port 8767

# 3. Serve the page and proxy /api, rewriting Host and Origin to what the copy expects.
node tools/dev-server.mjs --port 8793 --backend http://127.0.0.1:8767 \
  --backend-host companion.test --backend-origin https://companion.test

# 4. Stand in for the iPhone app: shows a code, approves it once the page claims it.
python3 tools/fake_phone.py --port 8767            # add --decline to test "Not approved in time"
```

The plain local server (`python3 server.py` in the copy) also works with `--backend http://127.0.0.1:8767` and no host/origin flags. It has no access-code route, so the page skips W1 and hides Lock (the server hands out a per-process key).

### Optional: browser walk-through

`tools/e2e.mjs` drives Chromium through every screen against two mock servers it starts itself. It checks focus, copy, dialogs, offline, export bytes, delete (including the clean-up and a delete blocked by another tab), dark mode, Increase Contrast, reduced motion and 320/768/1440 widths. 81 checks. It needs Playwright, which this project does not depend on:

```sh
PLAYWRIGHT_DIR=/path/to/node_modules/playwright node tools/e2e.mjs [--shots /tmp/shots]
```

### Optional: walk-through against a copy of the real backend

`tools/e2e-real.mjs` plays the glasses and phone itself (pair start, poll, approve, device note save, delete and restore), drives the page at 390 and 1440 in light and dark, and saves screenshots.

## Where this differs from the spec, and why

All differences come from what the API can prove today. Each one has a switch or a single place to change it.

| Spec | Here | Reason |
|---|---|---|
| Saved notes "2 of 5", notes list | as spec on a new server; "—" and an iPhone pointer on an older one | owner notes routes arrive with the backend big round (G1) |
| Note date line | shown only when the note has `savedAt` | notes saved before the big round have none (G2) |
| "Last seen today, 14:02" | as spec on a new server; "Last seen —" on an older one | `devices[].lastSeen` arrives with the backend big round (G3) |
| "Pinch Approve on your glasses." | "Approve on your iPhone." | copy gate (G5) |
| "Conversations · On your iPhone only · 7 days" | "On your iPhone only" | the web can't know the retention the owner chose on the phone |
| W6 rows "Product sync · 12 Sep · 24 min" | same, plus an "Older notes" row for notes not tied to a meeting, and "Other recordings" if any | so nothing in the old data is hidden from export or delete |
| Cancel while waiting | stops watching and says the code still works until it changes; a late approval still shows as paired | there is no cancel route (G9) |
| Per-row confirm for archive Delete | added | spec §3: a destructive text button is always confirmed |
