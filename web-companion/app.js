// Aster web page (UI_SPEC §5). One column, a state machine rather than routes.
// Hash only for deep sections (#notes, #archive, #privacy) so Back works.
// No inline scripts or handlers: everything is wired here (CSP script-src 'self').

import { CONFIG } from './lib/config.js';
import { COPY, approveStep, codeAcceptedLine, memorySummaryLine, privacyFacts } from './lib/copy.js';
import { normaliseCode, isCompleteCode } from './lib/code.js';
import { formatCountdown, meterSegmentsOn, isExpiring, spokenCountdown, METER_SEGMENTS } from './lib/countdown.js';
import { initialPairing, pairingReducer, canSubmit, shouldPoll, shouldWatchCancelled } from './lib/pairing-machine.js';
import { mapError } from './lib/errors.js';
import { Workspace, supportsPerDeviceRevoke } from './lib/api.js';
import { formatTime, formatPairedAt, formatLastSeen, formatDay, deviceLabel, sortDevices, datedName, slug } from './lib/format.js';
import { readArchive, hasData, exportZip, deleteItem, deleteEverything, ArchiveBlockedError } from './lib/archive.js';
import { archiveItems, deletionPlan } from './lib/archive-model.js';
import { ZipTooLargeError } from './lib/zip.js';
import { morphHTML } from './lib/morph.js';

const esc = (s) => String(s ?? '').replace(/[&<>"']/g, (c) => ({ '&': '&amp;', '<': '&lt;', '>': '&gt;', '"': '&quot;', "'": '&#39;' }[c]));
const VIEWS = new Set(['home', 'notes', 'archive', 'privacy', 'memory', 'answers']);

function safeStorage(name) {
  try { const s = globalThis[name]; const k = '__aster_probe__'; s.setItem(k, '1'); s.removeItem(k); return s; } catch { return undefined; }
}

const workspace = new Workspace({
  localStorage: safeStorage('localStorage'),
  sessionStorage: safeStorage('sessionStorage'),
  onLocked: (reason) => lockOut(reason),
});

/* ------------------------------------------------------------------ state */

const S = {
  booted: false,
  locked: true,
  lockedNote: '',
  unlock: { busy: false, error: '', show: false, storageOk: true },
  view: viewFromHash(),
  online: navigator.onLine !== false,
  devices: null,          // last-known list, or null before the first read
  checkedAt: null,        // Date of the last successful read
  readError: '',
  reading: false,
  pair: initialPairing(),
  dotUntil: 0,            // the waiting dot breathes until this time, then stays solid (spec §2.4)
  pairOpen: false,        // "Pair more glasses" on the paired home
  flash: '',              // one-off status: paired | disconnected | cancelled | archiveDeleted
  disconnect: { busy: false, error: '' },
  notes: { state: 'idle', items: [], limit: 5, error: '', busyId: '', undo: null, message: '', messageKind: '' },
  // Memory v2 (CONFIG.ownerMemory): summary only, the server can't read memory.
  memory: { state: 'idle', summary: null, error: '', busy: false, message: '', messageKind: '' },
  answers: { state: 'idle', items: [], limit: 50, error: '', busyId: '', message: '', messageKind: '' },
  archive: { data: null, items: [], checked: false, busy: '', status: '', statusKind: '', link: null },
  focus: '',
  cameFromHome: false,
};

let pollTimer = 0;
let tickTimer = 0;
let undoTimer = 0;
let cancelTimer = 0;
// 3 breathing cycles = 6 alternate halves of 1.6 s (app.css .dot.wait).
const DOT_BREATHE_MS = 9600;
const CANCEL_WATCH_MS = 4000;
let lastScreenKey = '';

/* ------------------------------------------------------------- utilities */

function viewFromHash() {
  const v = (location.hash || '').replace(/^#\/?/, '');
  return VIEWS.has(v) ? v : 'home';
}

function setPair(event) {
  const before = S.pair.phase;
  S.pair = pairingReducer(S.pair, event, { graceMs: CONFIG.expiryGraceMs });
  syncTimers();
  return before !== S.pair.phase;
}

function syncTimers() {
  const needTick = S.pair.phase === 'waiting' || (S.pair.phase === 'error' && S.pair.errorAction === 'cooldown');
  if (needTick && !tickTimer) {
    tickTimer = setInterval(() => {
      const wasExpiring = S.pair.phase === 'waiting' && isExpiring(S.pair.left);
      const changed = setPair({ type: 'TICK', now: Date.now() });
      if (changed && S.pair.phase === 'expired') focusAfter('pair-again');
      // The countdown itself is silent; say it once when it turns amber.
      if (S.pair.phase === 'waiting' && !wasExpiring && isExpiring(S.pair.left)) announce(`Code changes in ${spokenCountdown(S.pair.left)}.`);
      render();
    }, 1000);
  } else if (!needTick && tickTimer) {
    clearInterval(tickTimer); tickTimer = 0;
  }
  if (shouldPoll(S.pair) && !pollTimer) schedulePoll();
  if (!shouldPoll(S.pair) && pollTimer) { clearTimeout(pollTimer); pollTimer = 0; }
  // After Cancel the claim can still be approved until the code changes: check slowly.
  const watch = shouldWatchCancelled(S.pair, Date.now());
  if (watch && !cancelTimer) scheduleCancelWatch();
  if (!watch && cancelTimer) { clearTimeout(cancelTimer); cancelTimer = 0; }
}

function scheduleCancelWatch() {
  cancelTimer = setTimeout(async () => {
    cancelTimer = 0;
    if (S.locked || !shouldWatchCancelled(S.pair, Date.now())) return;
    await refresh();
    syncTimers();
  }, CANCEL_WATCH_MS);
}

function schedulePoll() {
  pollTimer = setTimeout(async () => {
    pollTimer = 0;
    if (!shouldPoll(S.pair)) return;
    const res = await workspace.readWorkspace();
    if (res.ok) {
      S.devices = res.data.devices; S.checkedAt = new Date(); S.readError = '';
      setPair({ type: 'DEVICES', devices: res.data.devices, now: Date.now() });
      if (S.pair.phase === 'paired') return onPaired();
      if (S.pair.phase === 'expired') focusAfter('pair-again');
    }
    // A failed read while waiting changes nothing: keep waiting until the code changes.
    if (shouldPoll(S.pair)) schedulePoll();
    render();
  }, CONFIG.pollMs);
}

function onPaired() {
  setPair({ type: 'RESET' });
  S.pairOpen = false;
  S.flash = 'paired';
  S.focus = 'view-title';
  if (CONFIG.ownerSavedNotes) loadNotes();
  if (CONFIG.ownerMemory) loadMemory();
  render();
}

function focusAfter(id) { S.focus = id; }

function announce(text) {
  const el = document.getElementById('announcer');
  if (!el) return;
  el.textContent = '';
  setTimeout(() => { el.textContent = text; }, 50);
}

/* ------------------------------------------------------------ data loads */

async function refresh() {
  if (S.locked || S.reading) return;
  S.reading = true;
  const res = await workspace.readWorkspace();
  S.reading = false;
  if (res.stale || S.locked) return;
  if (res.ok) {
    const before = new Set((S.devices || []).map((d) => d.id));
    const added = S.devices !== null && res.data.devices.some((d) => !before.has(d.id));
    S.devices = res.data.devices; S.checkedAt = new Date(); S.readError = '';
    // A code approved after Cancel still pairs: show it like any other pairing.
    if (added && S.pair.cancelled) return onPaired();
    if (S.pair.phase === 'waiting') {
      setPair({ type: 'DEVICES', devices: res.data.devices, now: Date.now() });
      if (S.pair.phase === 'paired') return onPaired();
    }
  } else if (!S.locked) {
    S.readError = mapError('owner', { ...res, offline: !S.online }).message;
  }
  render();
}

async function loadNotes() {
  if (!CONFIG.ownerSavedNotes || S.locked) return;
  if (S.notes.state !== 'ready') S.notes.state = 'loading';
  render();
  const res = await workspace.savedNotes();
  if (res.stale || S.locked) return;
  // An older server has no owner notes routes: show the "open it on your iPhone" page, as before G1.
  if (res.unsupported) { Object.assign(S.notes, { state: 'unsupported', items: [], error: '' }); render(); return; }
  if (res.ok) Object.assign(S.notes, { state: 'ready', items: res.data.saved, limit: res.data.limit, error: '' });
  else Object.assign(S.notes, { state: S.notes.items.length ? 'ready' : 'error', error: mapError('notes', { ...res, offline: !S.online }).message });
  render();
}

async function loadMemory() {
  if (!CONFIG.ownerMemory || S.locked) return;
  if (S.memory.state !== 'ready') S.memory.state = 'loading';
  if (S.answers.state !== 'ready') S.answers.state = 'loading';
  render();
  const [summary, clips] = await Promise.all([workspace.memorySummary(), workspace.clips()]);
  if (summary.stale || clips.stale || S.locked) return;
  if (summary.unsupported) Object.assign(S.memory, { state: 'unsupported', summary: null, error: '' });
  else if (summary.ok) Object.assign(S.memory, { state: 'ready', summary: summary.data, error: '' });
  else Object.assign(S.memory, { state: S.memory.summary ? 'ready' : 'error', error: mapError('memory', { ...summary, offline: !S.online }).message });
  if (clips.unsupported) Object.assign(S.answers, { state: 'unsupported', items: [], error: '' });
  else if (clips.ok) Object.assign(S.answers, { state: 'ready', items: clips.data.clips, limit: clips.data.limit, error: '' });
  else Object.assign(S.answers, { state: S.answers.items.length ? 'ready' : 'error', error: mapError('answers', { ...clips, offline: !S.online }).message });
  render();
}

/** After the switch-over the 5 saved notes are gone from the server: the Memory row replaces them. */
function memoryMoved() {
  return CONFIG.ownerMemory && S.memory.state === 'ready' && Boolean(S.memory.summary?.memoryMoved);
}

async function probeArchive() {
  try {
    const data = await readArchive();
    S.archive.data = hasData(data) ? data : null;
    S.archive.items = S.archive.data ? archiveItems(S.archive.data) : [];
  } catch (error) {
    S.archive.data = null; S.archive.items = [];
    if (error instanceof ArchiveBlockedError) Object.assign(S.archive, { status: COPY.archive.blocked, statusKind: 'bad' });
  }
  S.archive.checked = true;
  render();
}

/* ---------------------------------------------------------------- render */

function render() {
  const main = document.getElementById('main');
  if (!main || !S.booted) return;

  // A persistent live region (index.html): only its content changes, so the offline line is announced once.
  morphHTML(document.getElementById('offline-slot'), !S.online
    ? `<div class="offline"><div class="offline-inner"><span aria-hidden="true">△</span><span>${esc(COPY.global.offline)}</span></div></div>` : '');

  const headerAction = document.getElementById('header-action');
  const showLock = !S.locked && workspace.mode !== 'local';
  morphHTML(headerAction, showLock ? `<button class="text" type="button" data-action="lock" id="lock-button">${esc(COPY.global.lock)}</button>` : '');

  const view = S.locked ? 'locked' : S.view;
  const paired = Boolean(S.devices && S.devices.length);
  let html;
  if (view === 'locked') html = lockedView();
  else if (view === 'notes') html = notesView();
  else if (view === 'archive') html = archiveView();
  else if (view === 'privacy') html = privacyView();
  else if (view === 'memory') html = memoryView();
  else if (view === 'answers') html = answersView();
  else if (S.devices === null) html = unknownView();
  else html = paired ? pairedView() : unpairedView();

  const screenKey = `${view}|${view === 'home' ? (S.devices === null ? 'unknown' : paired ? 'paired' : 'unpaired') : ''}`;
  if (screenKey !== lastScreenKey) {
    main.innerHTML = html; // a new screen: fresh nodes, then the screen-change motion
    main.classList.remove('enter');
    void main.offsetWidth;
    main.classList.add('enter');
    lastScreenKey = screenKey;
  } else {
    morphHTML(main, html);
  }

  const footer = document.getElementById('footer');
  // One Privacy link per screen: home lists it as a row when paired or before the first read.
  const hideFooter = S.locked || view === 'privacy' || (view === 'home' && (paired || S.devices === null));
  morphHTML(footer, hideFooter ? '' : `<a class="text" href="#privacy">${esc(COPY.rows.privacy)}</a>`);

  applyFocus();
}

function applyFocus() {
  if (!S.focus) return;
  const id = S.focus; S.focus = '';
  const el = document.getElementById(id);
  if (el && !el.disabled) el.focus({ preventScroll: false });
}


/* --- pieces --- */

function row({ label, lives = '', value = '', href = '', action = '', id = '', cls = '', chevron = false, k = '' }) {
  const inner = `<span class="main"><span class="lbl">${label}</span>${lives ? `<span class="lives">${lives}</span>` : ''}</span>${value ? `<span class="val">${value}</span>` : ''}${chevron ? '<span class="chev" aria-hidden="true">›</span>' : ''}`;
  const attrs = `${id ? ` id="${id}"` : ''}${k ? ` data-k="${esc(k)}"` : ''}`;
  if (href) return `<li${attrs}><a class="row ${cls}" href="${href}">${inner}</a></li>`;
  if (action) return `<li${attrs}><button class="row ${cls}" type="button" data-action="${action}">${inner}</button></li>`;
  return `<li${attrs}><div class="row ${cls}">${inner}</div></li>`;
}

function lastChecked() {
  return S.checkedAt ? COPY.global.lastChecked(formatTime(S.checkedAt)) : '';
}

function notesValue() {
  if (!CONFIG.ownerSavedNotes || S.notes.state !== 'ready') return '—';
  return `${S.notes.items.length} of ${S.notes.limit}`;
}

function secondaryRows({ withPrivacy }) {
  const rows = [
    memoryMoved()
      ? row({ label: COPY.rows.memory, lives: COPY.rows.memoryLives, href: '#memory', chevron: true })
      : row({ label: COPY.rows.notes, lives: COPY.rows.notesLives, value: notesValue(), href: '#notes', chevron: true }),
  ];
  if (CONFIG.ownerMemory && S.answers.state === 'ready' && (S.answers.items.length || memoryMoved())) {
    rows.push(row({ label: COPY.rows.answers, lives: COPY.rows.answersLives, value: String(S.answers.items.length), href: '#answers', chevron: true }));
  }
  rows.push(row({ label: COPY.rows.conversations, lives: COPY.rows.conversationsLives }));
  if (S.archive.data) rows.push(row({ label: COPY.rows.archive, lives: COPY.rows.archiveLives, href: '#archive', chevron: true }));
  if (withPrivacy) rows.push(row({ label: COPY.rows.privacy, lives: COPY.rows.privacyLives, href: '#privacy', chevron: true }));
  return rows.join('');
}

function flashLine() {
  const map = {
    paired: ['ok', '✓', COPY.pair.paired],
    disconnected: ['ok', '✓', COPY.paired.disconnected],
    archiveDeleted: ['ok', '✓', COPY.archive.allDeleted],
  };
  const f = map[S.flash];
  return f ? `<p class="status ${f[0]}"><span class="g" aria-hidden="true">${f[1]}</span><span>${esc(f[2])}</span></p>` : '';
}

/* --- W1 --- */

function lockedView() {
  const u = S.unlock;
  const disabled = u.busy || !u.storageOk;
  const reason = !u.storageOk ? `<p class="err" role="alert" id="storage-why">${esc(COPY.unlock.noStorage)}</p>` : '';
  return `<div class="locked-top">
    <h1 class="title" id="view-title" tabindex="-1">${esc(COPY.unlock.title)}</h1>
    ${S.lockedNote ? `<p class="meta">${esc(S.lockedNote)}</p>` : ''}
    <form id="unlock-form" class="mt24" novalidate>
      <label class="label" for="access-code">${esc(COPY.unlock.label)}</label>
      <div class="pwwrap">
        <input class="field" id="access-code" name="access-code" type="${u.show ? 'text' : 'password'}" autocomplete="current-password" autocapitalize="off" autocorrect="off" spellcheck="false" maxlength="256" required aria-describedby="access-error${u.storageOk ? '' : ' storage-why'}"${u.error ? ' aria-invalid="true"' : ''}${disabled ? ' disabled' : ''}>
        <button type="button" class="text" data-action="toggle-show" aria-controls="access-code" aria-pressed="${u.show}">${u.show ? 'Hide' : 'Show'}<span class="sr"> access code</span></button>
      </div>
      <p class="err" id="access-error" role="alert">${esc(u.error)}</p>
      ${reason}
      <div class="actions"><button class="primary" type="submit" id="unlock-button"${disabled ? ' disabled' : ''}>${esc(u.busy ? COPY.unlock.busy : COPY.unlock.button)}</button></div>
    </form>
    <p class="meta mt16">${esc(COPY.unlock.neverSaved)}</p>
    <p class="meta">${esc(COPY.unlock.noCode)}</p>
  </div>`;
}

/* --- W2/W3 pair card --- */

function pairCard({ more }) {
  const p = S.pair;
  const now = Date.now();
  const waiting = p.phase === 'waiting';
  const checking = p.phase === 'checking';
  const coolingDown = p.cooldownUntil && now < p.cooldownUntil;
  const step3 = approveStep();

  let status = '';
  if (checking) {
    status = `<p class="status mut"><span class="g" aria-hidden="true">…</span><span>${esc(COPY.pair.checking)}</span></p>`;
  } else if (waiting) {
    // The dot breathes 3 times, then stays solid (spec §2.4); reduced motion keeps it solid (app.css).
    const breathing = now < S.dotUntil;
    status = `<p class="status ok"><span class="g"><span class="dot${breathing ? ' wait' : ''}" id="wait-dot" aria-hidden="true"></span></span><span><strong>${esc(COPY.pair.accepted)}</strong> ${esc(codeAcceptedLine())}</span></p>`;
  } else if (p.phase === 'expired') {
    status = `<p class="status deg"><span class="g" aria-hidden="true">△</span><span>${esc(COPY.pair.notApproved)}</span></p>`;
  } else if (p.phase === 'error') {
    status = `<p class="status bad" role="alert"><span class="g" aria-hidden="true">✕</span><span>${esc(p.message)}</span></p>`;
  } else if (p.cancelled) {
    status = `<p class="status mut"><span class="g" aria-hidden="true">·</span><span>${esc(COPY.pair.cancelled)}</span></p>`;
  }

  let button = '';
  const reasons = [];
  if (!S.online) reasons.push(['connect-why-offline', COPY.pair.offlineReason]);
  else if (coolingDown) reasons.push(['connect-why-cooldown', COPY.pair.cooldownReason]);
  if (p.phase === 'expired') {
    button = `<button class="primary" type="button" data-action="pair-again" id="pair-again">${esc(COPY.pair.tryAgain)}</button>`;
  } else if (waiting) {
    button = `<button class="text" type="button" data-action="pair-cancel" id="pair-cancel">${esc(COPY.pair.cancel)}</button>`;
  } else {
    const off = checking || !S.online || coolingDown;
    button = `<button class="primary" type="submit" id="connect"${off ? ' disabled' : ''}${reasons.length ? ` aria-describedby="${reasons.map((r) => r[0]).join(' ')}"` : ''}>${esc(checking ? COPY.pair.connecting : COPY.pair.connect)}</button>`;
  }
  const retry = p.phase === 'error' && p.errorAction === 'retry'
    ? `<button class="text" type="button" data-action="pair-retry" id="pair-retry">${esc(COPY.global.tryAgain)}</button>` : '';
  const limitLink = p.phase === 'error' && p.errorAction === 'deviceLimit' && S.devices?.length
    ? `<a class="text" href="#your-glasses" data-action="goto-glasses" id="goto-glasses">Go to your glasses</a>` : '';

  return `<div class="card" id="pair-card">
    ${more ? `<h2 class="label" id="pair-more-title">${esc(COPY.pair.titleMore)}</h2>` : ''}
    <ol class="steps"><li><span>${esc(COPY.pair.step1)}</span></li><li><span>${esc(COPY.pair.step2)}</span></li><li><span>${step3.html}</span></li></ol>
    <form id="pair-form" novalidate>
      <label class="label" for="code">${esc(COPY.pair.label)}</label>
      <input class="field codefield field-gap" id="code" name="code" type="text" inputmode="numeric" pattern="[0-9 .\\-]*" autocomplete="one-time-code" maxlength="11" enterkeyhint="go" value="${esc(p.code)}" aria-describedby="code-help pair-status"${p.phase === 'error' && p.errorAction === 'field' ? ' aria-invalid="true"' : ''}${waiting || checking ? ' disabled' : ''}>
      <span id="code-help" class="sr">${esc(COPY.pair.help)}</span>
      <div id="pair-status" role="status" aria-live="polite">${status}</div>
      ${waiting ? countdownBlock(p.left) : ''}
      ${retry}${limitLink}
      <div class="actions">${button}</div>
      ${reasons.map(([id, text]) => `<p class="meta" id="${id}">${esc(text)}</p>`).join('')}
    </form>
    <p class="meta mt12">${esc(COPY.pair.noCodeHint)}</p>
  </div>`;
}

// Outside the live region and aria-live="off": a ticking clock is not announced every second.
function countdownBlock(left) {
  const on = meterSegmentsOn(left), deg = isExpiring(left);
  return `<p class="meta tnum indent${deg ? ' deg-text' : ''}" id="countdown" role="timer" aria-live="off" aria-label="Code changes in ${esc(spokenCountdown(left))}">${esc(COPY.pair.changesIn)} ${formatCountdown(left)}</p>
      <div class="meter indent${deg ? ' deg' : ''}" id="meter" aria-hidden="true">${Array.from({ length: METER_SEGMENTS }, (_, i) => `<i class="${i < on ? 'on' : ''}"></i>`).join('')}</div>`;
}

/* --- W2 --- */

function unpairedView() {
  return `<h1 class="title" id="view-title" tabindex="-1">${esc(COPY.pair.title)}</h1>
    <div role="status">${flashLine()}</div>
    ${S.readError ? `<p class="status bad"><span class="g" aria-hidden="true">✕</span><span>${esc(S.readError)}</span></p><button class="text" type="button" data-action="refresh">${esc(COPY.global.tryAgain)}</button>` : ''}
    <div class="mt16">${pairCard({ more: false })}</div>
    <ul class="group mt32">${secondaryRows({ withPrivacy: false })}</ul>
    ${!S.online && S.checkedAt ? `<p class="meta tnum">${esc(lastChecked())}</p>` : ''}`;
}

/* --- before the first successful read --- */

function unknownView() {
  const reading = S.reading || !S.readError;
  return `<h1 class="title" id="view-title" tabindex="-1">${esc(COPY.global.workspaceUnknown)}</h1>
    <div role="status" aria-live="polite">${reading
      ? `<p class="status mut"><span class="g" aria-hidden="true">…</span><span>${esc(COPY.global.opening)}</span></p>`
      : `<p class="status bad"><span class="g" aria-hidden="true">✕</span><span>${esc(S.readError || COPY.global.couldNotCheck)}</span></p>`}</div>
    ${reading ? '' : `<button class="text" type="button" data-action="refresh"${S.online ? '' : ' disabled aria-describedby="refresh-why"'}>${esc(COPY.global.tryAgain)}</button>${S.online ? '' : `<p class="meta" id="refresh-why">${esc(COPY.global.offlineCheck)}</p>`}`}
    <ul class="group mt32">${secondaryRows({ withPrivacy: true })}</ul>`;
}

/* --- W4 --- */

function pairedView() {
  const devices = sortDevices(S.devices);
  const many = devices.length > 1;
  const latest = devices[0];
  const hasLastSeen = devices.some((d) => Number.isFinite(d.lastSeen));
  const offline = !S.online;
  const busy = S.disconnect.busy;
  // Per-row Disconnect (G6) only with several glasses and a server that knows revoke {id}.
  const perRow = CONFIG.perDeviceRevoke && many && supportsPerDeviceRevoke(devices);

  const deviceRows = devices.map((d) => {
    const lives = `Paired ${formatPairedAt(d.pairedAt)} · last seen ${formatLastSeen(d.lastSeen)}`;
    const label = deviceLabel(d.id, d.name);
    const one = perRow
      ? `<span class="row-acts"><button class="text danger" type="button" data-action="disconnect-one" data-id="${esc(d.id)}" id="disconnect-${esc(d.id)}" aria-label="${esc(COPY.paired.disconnectOne)} ${esc(label)}"${offline || busy ? ' disabled' : ''}>${esc(S.disconnect.busy === d.id ? 'Disconnecting…' : COPY.paired.disconnectOne)}</button></span>`
      : '';
    return `<li data-k="${esc(d.id)}"><div class="row stack"><span class="main"><span class="lbl">${esc(label)}</span><span class="lives tnum">${esc(lives)}</span></span><span class="chip"><i aria-hidden="true"></i>${esc(COPY.paired.chip)}</span>${one}</div></li>`;
  }).join('');

  return `<p class="mt8"><span class="chip"><i aria-hidden="true"></i>${esc(COPY.paired.chip)}</span></p>
    <h1 class="state mt12" id="view-title" tabindex="-1">${esc(many ? COPY.paired.many(devices.length) : COPY.paired.one)}</h1>
    <p class="fact tnum">${many ? 'Most recent: ' : ''}Paired ${esc(formatPairedAt(latest.pairedAt))} · Last seen ${esc(formatLastSeen(latest.lastSeen))}</p>
    <p class="meta">${esc(COPY.paired.talk)} ${hasLastSeen ? `${esc(COPY.paired.lastSeenExplain)} ` : ''}${esc(COPY.paired.cantTell)}${hasLastSeen ? ` ${esc(COPY.paired.lifetime)}` : ''}</p>
    <div role="status">${flashLine()}</div>
    ${S.readError ? `<p class="status bad"><span class="g" aria-hidden="true">✕</span><span>${esc(S.readError)} ${esc(lastChecked())}</span></p><button class="text" type="button" data-action="refresh">${esc(COPY.global.tryAgain)}</button>` : ''}
    <h2 class="section-label" id="your-glasses" tabindex="-1">${esc(COPY.paired.yourGlasses)}</h2>
    <ul class="group">
      ${deviceRows}
      ${S.pairOpen ? '' : row({ label: COPY.paired.pairMore, action: 'pair-open', chevron: true, id: 'pair-more-row' })}
      <li><div class="row"><button class="text danger" type="button" data-action="disconnect" id="disconnect"${offline || busy ? ' disabled' : ''}${offline ? ' aria-describedby="disconnect-why"' : ''}>${esc(busy === true ? 'Disconnecting…' : COPY.paired.disconnectAll)}</button></div></li>
    </ul>
    ${offline ? `<p class="meta tnum" id="disconnect-why">${esc(lastChecked())} ${esc(COPY.paired.offlineDisconnect)}</p>` : ''}
    ${S.disconnect.error ? `<p class="status bad" role="alert"><span class="g" aria-hidden="true">✕</span><span>${esc(S.disconnect.error)}</span></p>` : ''}
    ${S.pairOpen ? `<div class="mt12">${pairCard({ more: true })}</div><button class="text" type="button" data-action="pair-close" id="pair-close">${esc(COPY.pair.close)}</button>` : ''}
    ${!S.pairOpen && S.pair.cancelled ? `<p class="status mut"><span class="g" aria-hidden="true">·</span><span>${esc(COPY.pair.cancelled)}</span></p>` : ''}
    <ul class="group mt24">${secondaryRows({ withPrivacy: true })}</ul>`;
}

/* --- W5 --- */

function notesView() {
  const n = S.notes;
  const head = `<a class="back" href="#" data-action="back">‹ ${esc(COPY.notes.back)}</a>
    <h1 class="title mt8" id="view-title" tabindex="-1">${esc(COPY.notes.title)}</h1>`;
  if (!CONFIG.ownerSavedNotes || n.state === 'unsupported') {
    return `${head}<p class="meta">${esc(COPY.rows.notesLives)}</p>
      <p class="body mt16">${esc(COPY.notes.unavailable)}</p>
      <p class="meta mt16">${esc(COPY.notes.howTo)}</p>`;
  }
  if (n.state === 'loading' || n.state === 'idle') {
    return `${head}<div role="status" aria-live="polite"><p class="status mut"><span class="g" aria-hidden="true">…</span><span>Loading your saved notes…</span></p></div>`;
  }
  if (n.state === 'error') {
    return `${head}<p class="status bad" role="alert"><span class="g" aria-hidden="true">✕</span><span>${esc(n.error)}</span></p>
      <button class="text" type="button" data-action="notes-retry">${esc(COPY.global.tryAgain)}</button>`;
  }
  const full = n.items.length >= n.limit;
  const offline = !S.online;
  const count = full
    ? `<p class="meta tnum deg-text">${esc(COPY.notes.full(n.limit))}</p>`
    : `<p class="meta tnum">${esc(COPY.notes.count(n.items.length, n.limit))}</p>`;
  const list = n.items.length
    ? `<ul class="group mt16">${n.items.map((note) => {
      const text = note.text || note.title;
      const date = note.savedAt ? formatDay(note.savedAt * 1000) : '';
      const short = text.length > 60 ? `${text.slice(0, 57)}…` : text;
      return `<li data-k="${esc(note.id)}"><div class="row stack"><span class="main">${note.title && note.text && note.title !== note.text ? `<span class="lbl">${esc(note.title)}</span>` : ''}<span class="note-text">${esc(text)}</span>${date ? `<span class="lives tnum">${esc(date)}</span>` : ''}</span>
        <button class="text danger" type="button" data-action="note-delete" data-id="${esc(note.id)}" aria-label="${esc(COPY.notes.delete)}: ${esc(short)}"${offline || n.busyId ? ' disabled' : ''}${offline ? ' aria-describedby="notes-why"' : ''}>${esc(n.busyId === note.id ? 'Deleting…' : COPY.notes.delete)}</button></div></li>`;
    }).join('')}</ul>`
    : `<p class="body mt16">${esc(COPY.notes.emptyTitle)}</p><p class="meta">${esc(COPY.notes.emptyBody)}</p>`;
  const undo = n.undo
    ? `<div class="undo"><span>${esc(COPY.notes.deleted)}</span><button class="text" type="button" data-action="note-undo" id="note-undo"${offline ? ' disabled aria-describedby="notes-why"' : ''}>${esc(COPY.notes.undo)}</button></div>` : '';
  const message = n.message ? `<p class="status ${n.messageKind === 'bad' ? 'bad' : 'ok'}"><span class="g" aria-hidden="true">${n.messageKind === 'bad' ? '✕' : '✓'}</span><span>${esc(n.message)}</span></p>` : '';
  return `${head}${count}
    ${offline ? `<p class="meta tnum" id="notes-why">${esc(COPY.notes.offlineReason)} ${esc(lastChecked())}</p>` : ''}
    ${list}
    <div role="status" aria-live="polite">${undo}${message}</div>
    <p class="meta mt16">${esc(COPY.notes.howTo)}</p>`;
}

/* --- W6 --- */

function archiveView() {
  const a = S.archive;
  const head = `<a class="back" href="#" data-action="back">‹ ${esc(COPY.notes.back)}</a>
    <h1 class="title mt8" id="view-title" tabindex="-1">${esc(COPY.archive.title)}</h1>
    <p class="meta">${esc(COPY.archive.intro)}</p>`;
  const status = `<div role="status" aria-live="polite" id="archive-status">${a.status ? `<p class="status ${a.statusKind === 'bad' ? 'bad' : 'mut'}"><span class="g" aria-hidden="true">${a.statusKind === 'bad' ? '✕' : '·'}</span><span>${esc(a.status)}</span></p>` : ''}${a.link ? `<a class="text" href="${esc(a.link.url)}" download="${esc(a.link.name)}">${esc(COPY.archive.retryLink)}</a>` : ''}</div>`;
  if (!a.checked) return `${head}<p class="status mut"><span class="g" aria-hidden="true">…</span><span>Checking this browser…</span></p>`;
  if (!a.items.length && a.data) {
    // No rows, but the earlier version still left something here: keep the full wipe reachable.
    return `${head}<p class="body mt16">${esc(COPY.archive.residual)}</p>
    <button class="text danger" type="button" data-action="archive-wipe" id="archive-wipe"${a.busy ? ' disabled' : ''}>${esc(COPY.archive.deleteAll)}</button>
    ${status}`;
  }
  if (!a.items.length) return `${head}<p class="body mt16">${esc(COPY.archive.empty)}</p>${status}`;
  const busy = Boolean(a.busy);
  const rows = a.items.map((item) => `<li data-k="${esc(item.id)}"><div class="row stack"><span class="main"><span class="lbl">${esc(item.title)}</span>${item.meta ? `<span class="lives tnum">${esc(item.meta)}</span>` : ''}</span>
      <span class="row-acts"><button class="text" type="button" data-action="archive-download" data-id="${esc(item.id)}" aria-label="${esc(COPY.archive.download)} ${esc(item.title)}"${busy ? ' disabled' : ''}>${esc(a.busy === `dl:${item.id}` ? 'Preparing…' : COPY.archive.download)}</button>
      <button class="text danger" type="button" data-action="archive-delete" data-id="${esc(item.id)}" aria-label="${esc(COPY.archive.delete)} ${esc(item.title)}"${busy ? ' disabled' : ''}>${esc(COPY.archive.delete)}</button></span></div></li>`).join('');
  return `${head}<ul class="group mt16">${rows}</ul>
    <div class="mt24"><button class="primary" type="button" data-action="archive-download-all" id="archive-all"${busy ? ' disabled' : ''}>${esc(a.busy === 'all' ? COPY.archive.preparing : COPY.archive.downloadAll)}</button></div>
    <button class="text danger" type="button" data-action="archive-wipe" id="archive-wipe"${busy ? ' disabled' : ''}>${esc(COPY.archive.deleteAll)}</button>
    ${status}`;
}

/* --- Memory v2 (MEMORY_SPEC §7.5): summary + Forget everything, no note text --- */

function statusLine(message, kind) {
  if (!message) return '';
  const bad = kind === 'bad';
  return `<p class="status ${bad ? 'bad' : 'ok'}"><span class="g" aria-hidden="true">${bad ? '✕' : '✓'}</span><span>${esc(message)}</span></p>`;
}

function memoryView() {
  const m = S.memory;
  const head = `<a class="back" href="#" data-action="back">‹ ${esc(COPY.notes.back)}</a>
    <h1 class="title mt8" id="view-title" tabindex="-1">${esc(COPY.memory.title)}</h1>`;
  if (!CONFIG.ownerMemory || m.state === 'unsupported') return `${head}<p class="body mt16">${esc(COPY.memory.unavailable)}</p>`;
  if (m.state === 'loading' || m.state === 'idle') {
    return `${head}<div role="status" aria-live="polite"><p class="status mut"><span class="g" aria-hidden="true">…</span><span>${esc(COPY.memory.loading)}</span></p></div>`;
  }
  if (m.state === 'error') {
    return `${head}<p class="status bad" role="alert"><span class="g" aria-hidden="true">✕</span><span>${esc(m.error)}</span></p>
      <button class="text" type="button" data-action="memory-retry">${esc(COPY.global.tryAgain)}</button>`;
  }
  const s = m.summary;
  const offline = !S.online;
  const status = `<div role="status" aria-live="polite" id="memory-status">${statusLine(m.message, m.messageKind)}</div>`;
  if (!s.memoryMoved) return `${head}<p class="body mt16">${esc(COPY.memory.notMoved)}</p>${status}`;
  const action = s.backup
    ? `<div class="mt24"><button class="text danger" type="button" data-action="memory-wipe" id="memory-wipe"${offline || m.busy ? ' disabled' : ''}${offline ? ' aria-describedby="memory-why"' : ''}>${esc(m.busy ? COPY.memory.forgetting : COPY.memory.forget)}</button></div>
      ${offline ? `<p class="meta" id="memory-why">${esc(COPY.memory.offlineReason)}</p>` : ''}`
    : `<p class="meta mt16">${esc(COPY.memory.noBackup)}</p>`;
  return `${head}<p class="meta">${esc(COPY.memory.intro)}</p>
    <p class="fact tnum mt16" id="memory-summary">${esc(memorySummaryLine(s, (ms) => formatDay(ms)))}</p>
    ${action}
    ${status}`;
}

function answersView() {
  const a = S.answers;
  const head = `<a class="back" href="#" data-action="back">‹ ${esc(COPY.notes.back)}</a>
    <h1 class="title mt8" id="view-title" tabindex="-1">${esc(COPY.answers.title)}</h1>
    <p class="meta">${esc(COPY.answers.intro)}</p>`;
  if (!CONFIG.ownerMemory || a.state === 'unsupported') return `${head}<p class="body mt16">${esc(COPY.answers.unavailable)}</p>`;
  if (a.state === 'loading' || a.state === 'idle') {
    return `${head}<div role="status" aria-live="polite"><p class="status mut"><span class="g" aria-hidden="true">…</span><span>${esc(COPY.memory.loading)}</span></p></div>`;
  }
  if (a.state === 'error') {
    return `${head}<p class="status bad" role="alert"><span class="g" aria-hidden="true">✕</span><span>${esc(a.error)}</span></p>
      <button class="text" type="button" data-action="memory-retry">${esc(COPY.global.tryAgain)}</button>`;
  }
  const offline = !S.online;
  const list = a.items.length
    ? `<ul class="group mt16">${a.items.map((c) => {
      const text = c.text || c.title;
      const short = text.length > 60 ? `${text.slice(0, 57)}…` : text;
      const date = c.savedAt ? formatDay(c.savedAt) : '';
      return `<li data-k="${esc(c.id)}"><div class="row stack"><span class="main">${c.title && c.text && c.title !== c.text ? `<span class="lbl">${esc(c.title)}</span>` : ''}<span class="note-text">${esc(text)}</span>${date ? `<span class="lives tnum">${esc(date)}</span>` : ''}</span>
        <button class="text danger" type="button" data-action="answer-delete" data-id="${esc(c.id)}" aria-label="${esc(COPY.answers.delete)}: ${esc(short)}"${offline || a.busyId ? ' disabled' : ''}${offline ? ' aria-describedby="answers-why"' : ''}>${esc(a.busyId === c.id ? 'Deleting…' : COPY.answers.delete)}</button></div></li>`;
    }).join('')}</ul>`
    : `<p class="body mt16">${esc(COPY.answers.emptyTitle)}</p><p class="meta">${esc(COPY.answers.emptyBody)}</p>`;
  return `${head}<p class="meta tnum">${esc(COPY.answers.count(a.items.length, a.limit))}</p>
    ${offline ? `<p class="meta" id="answers-why">${esc(COPY.answers.offlineReason)}</p>` : ''}
    ${list}
    <div role="status" aria-live="polite">${statusLine(a.message, a.messageKind)}</div>
    <p class="meta mt16">${esc(COPY.answers.howTo)}</p>`;
}

/* --- W7 --- */

function privacyView() {
  return `<a class="back" href="#" data-action="back">‹ ${esc(COPY.notes.back)}</a>
    <h1 class="title mt8" id="view-title" tabindex="-1">${esc(COPY.privacy.title)}</h1>
    <p class="meta">${esc(COPY.privacy.intro)}</p>
    <ul class="facts">${privacyFacts({ memoryMoved: memoryMoved() }).map((f) => `<li>${esc(f)}</li>`).join('')}</ul>
    <hr class="hair"><p class="meta">Version ${esc(CONFIG.version)}</p>`;
}

/* --------------------------------------------------------------- actions */

function lockOut(reason) {
  stopActivity();
  Object.assign(S, { locked: true, lockedNote: reason ? COPY.unlock[reason] || '' : '' });
  resetUnlocked();
  S.focus = 'access-code';
  render();
}

function stopActivity() {
  clearTimeout(pollTimer); pollTimer = 0;
  clearInterval(tickTimer); tickTimer = 0;
  clearTimeout(undoTimer); undoTimer = 0;
  clearTimeout(cancelTimer); cancelTimer = 0;
  const dlg = document.getElementById('dialog');
  if (dlg?.open) dlg.close('cancel');
}

function resetUnlocked() {
  S.devices = null; S.checkedAt = null; S.readError = ''; S.reading = false;
  S.pair = initialPairing(); S.pairOpen = false; S.flash = '';
  S.disconnect = { busy: false, error: '' };
  S.notes = { state: 'idle', items: [], limit: 5, error: '', busyId: '', undo: null, message: '', messageKind: '' };
  S.memory = { state: 'idle', summary: null, error: '', busy: false, message: '', messageKind: '' };
  S.answers = { state: 'idle', items: [], limit: 50, error: '', busyId: '', message: '', messageKind: '' };
  if (S.archive.link) URL.revokeObjectURL(S.archive.link.url);
  S.archive.link = null; S.archive.status = '';
  S.unlock.busy = false; S.unlock.error = '';
}

async function enterUnlocked() {
  S.locked = false;
  S.lockedNote = '';
  await refresh();
  probeArchive();
  if (CONFIG.ownerSavedNotes) loadNotes();
  if (CONFIG.ownerMemory) loadMemory();
  if (S.view === 'home') S.focus = S.devices && S.devices.length ? 'view-title' : (S.devices ? 'code' : 'view-title');
  else S.focus = 'view-title';
  render();
}

async function submitUnlock(form) {
  const input = form.querySelector('#access-code');
  const code = input.value.trim();
  if (!S.unlock.storageOk) return;
  if (!S.online || navigator.onLine === false) { S.unlock.error = mapError('unlock', { offline: true }).message; S.focus = 'access-code'; render(); return; }
  if (!code) { S.unlock.error = COPY.unlock.empty; S.focus = 'access-code'; render(); return; }
  S.unlock.busy = true; S.unlock.error = ''; render();
  let res;
  try { res = await workspace.unlock(code); } catch { res = { ok: false, status: 0, code: 'storage', network: false }; }
  if (res.stale) return;
  if (!res.ok) {
    S.unlock.busy = false;
    const m = mapError('unlock', res);
    S.unlock.error = res.code === 'storage' ? COPY.unlock.noStorage : m.message;
    S.focus = 'access-code';
    if (m.action === 'field') { const el = document.getElementById('access-code'); if (el) el.select?.(); }
    render();
    return;
  }
  input.value = '';
  // Keep "Unlocking…" until the first read decides between W2 and W4.
  await enterUnlocked();
  S.unlock.busy = false;
  render();
}

async function submitPair() {
  const changed = setPair({ type: 'SUBMIT', now: Date.now(), online: S.online, devices: S.devices || [] });
  if (S.pair.phase !== 'checking') {
    if (S.pair.phase === 'error') S.focus = 'code';
    if (changed || S.pair.phase === 'error') render();
    return;
  }
  S.flash = '';
  render();
  // Snapshot against a fresh list when we can: compare ids, not counts.
  const fresh = await workspace.readWorkspace();
  if (fresh.stale || S.locked) return;
  if (fresh.ok) {
    S.devices = fresh.data.devices; S.checkedAt = new Date();
    S.pair = { ...S.pair, snapshot: fresh.data.devices.map((d) => d.id) };
  }
  const res = await workspace.claim(S.pair.code);
  if (res.stale || S.locked) return;
  if (res.ok && res.data?.status === 'claimed') {
    setPair({ type: 'CLAIMED', expiresIn: Number(res.data.expiresIn), now: Date.now() });
    if (S.pair.phase === 'waiting') {
      S.dotUntil = Date.now() + DOT_BREATHE_MS;
      // The field and Connect were disabled while checking: give focus to Cancel, not <body>.
      // The pair-status live region already says "Code accepted…"; no second announcement.
      S.focus = 'pair-cancel';
    }
  } else {
    setPair({ type: 'CLAIM_FAILED', failure: { ...res, offline: !S.online }, now: Date.now() });
    if (S.pair.phase === 'error') {
      const a = S.pair.errorAction;
      S.focus = a === 'retry' ? 'pair-retry' : a === 'deviceLimit' && S.devices?.length ? 'goto-glasses' : 'code';
    }
  }
  render();
}

function openDialog(kind, onConfirm, trigger, extra = '') {
  const dlg = document.getElementById('dialog');
  const c = kind.startsWith('deleteAnswer:')
    ? { title: COPY.dialogs.deleteAnswer.title(kind.slice(13)), body: COPY.dialogs.deleteAnswer.body, ok: COPY.dialogs.deleteAnswer.ok }
    : kind.startsWith('deleteOne:')
    ? { title: COPY.dialogs.deleteOne.title(kind.slice(10)), body: COPY.dialogs.deleteOne.body, ok: COPY.dialogs.deleteOne.ok }
    : kind.startsWith('disconnectOne:')
      ? { title: COPY.dialogs.disconnectOne.title(kind.slice(14)), body: COPY.dialogs.disconnectOne.body, ok: COPY.dialogs.disconnectOne.ok }
      : COPY.dialogs[kind];
  const body = extra ? `${c.body} ${extra}` : c.body;
  dlg.querySelector('#dialog-title').textContent = c.title;
  dlg.querySelector('#dialog-body').textContent = body;
  dlg.querySelector('#dialog-ok').textContent = c.ok;
  dlg.querySelector('#dialog-cancel').textContent = COPY.dialogs.cancel;
  dlg.returnValue = '';
  const triggerId = trigger?.id;
  dlg.addEventListener('close', () => {
    if (dlg.returnValue === 'ok') onConfirm();
    else if (triggerId) document.getElementById(triggerId)?.focus();
  }, { once: true });
  if (typeof dlg.showModal === 'function') {
    dlg.showModal();
    dlg.querySelector('#dialog-cancel').focus(); // Cancel is the default
  } else if (window.confirm(`${c.title}\n\n${body}`)) {
    onConfirm();
  }
}

async function doDisconnect() {
  if (!S.online) return;
  S.disconnect = { busy: true, error: '' }; render();
  const res = await workspace.revoke();
  if (res.stale || S.locked) return;
  if (!res.ok) {
    S.disconnect = { busy: false, error: mapError('revoke', { ...res, offline: !S.online }).message };
    S.focus = 'disconnect';
    render();
    return;
  }
  // Never infer the list: read it again before showing W2.
  setPair({ type: 'RESET' });
  S.pairOpen = false;
  const read = await workspace.readWorkspace();
  S.disconnect = { busy: false, error: '' };
  if (read.ok) { S.devices = read.data.devices; S.checkedAt = new Date(); S.readError = ''; }
  else if (!S.locked) { S.devices = null; S.readError = mapError('owner', read).message; }
  S.flash = 'disconnected';
  S.focus = S.devices && !S.devices.length ? 'code' : 'view-title';
  announce(COPY.paired.disconnected);
  render();
}

async function doDisconnectOne(id) {
  if (!S.online || S.disconnect.busy) return;
  S.disconnect = { busy: id, error: '' }; render();
  const res = await workspace.revokeDevice(id);
  if (res.stale || S.locked) return;
  // device_unknown: it was already gone. Either way, read the list again rather than infer it.
  if (!res.ok && res.code !== 'device_unknown') {
    S.disconnect = { busy: false, error: mapError('revoke', { ...res, offline: !S.online }).message };
    S.focus = 'disconnect';
    render();
    return;
  }
  const read = await workspace.readWorkspace();
  S.disconnect = { busy: false, error: '' };
  if (read.ok) { S.devices = read.data.devices; S.checkedAt = new Date(); S.readError = ''; }
  else if (!S.locked) { S.devices = null; S.readError = mapError('owner', read).message; }
  if (S.devices && !S.devices.length) { setPair({ type: 'RESET' }); S.pairOpen = false; }
  S.flash = 'disconnected';
  S.focus = S.devices && !S.devices.length ? 'code' : 'view-title';
  announce(COPY.paired.disconnected);
  render();
}

async function deleteNote(id, trigger) {
  if (!S.online || S.notes.busyId) return;
  S.notes.busyId = id; S.notes.message = ''; render();
  const res = await workspace.deleteNote(id);
  if (res.stale || S.locked) return;
  S.notes.busyId = '';
  if (!res.ok) {
    Object.assign(S.notes, { message: mapError('notes', { ...res, offline: !S.online }).message, messageKind: 'bad' });
    render();
    return;
  }
  S.notes.items = res.data.saved; S.notes.limit = res.data.limit;
  // Only the latest deletion can be undone (server rule D2).
  S.notes.undo = { id, until: Date.now() + CONFIG.undoMs };
  clearTimeout(undoTimer);
  undoTimer = setTimeout(() => {
    // Don't drop keyboard focus to <body> when the focused Undo disappears.
    if (document.activeElement?.id === 'note-undo') S.focus = 'view-title';
    S.notes.undo = null; render();
  }, CONFIG.undoMs);
  S.focus = 'note-undo';
  render();
  void trigger;
}

async function undoDelete() {
  const u = S.notes.undo;
  if (!u || !S.online) return;
  clearTimeout(undoTimer); undoTimer = 0;
  S.notes.undo = null;
  const res = await workspace.restoreNote(u.id);
  if (res.stale || S.locked) return;
  if (res.ok) Object.assign(S.notes, { items: res.data.saved, limit: res.data.limit, message: COPY.notes.restored, messageKind: 'ok' });
  else Object.assign(S.notes, { message: mapError('undo', { ...res, offline: !S.online }).message, messageKind: 'bad' });
  S.focus = 'view-title';
  render();
}

async function doMemoryWipe() {
  const m = S.memory;
  if (!S.online || m.busy) return;
  m.busy = true; m.message = ''; render();
  const res = await workspace.wipeMemory();
  if (res.stale || S.locked) return;
  m.busy = false;
  if (!res.ok) {
    Object.assign(m, { message: mapError('memory', { ...res, offline: !S.online }).message, messageKind: 'bad' });
    S.focus = 'memory-wipe';
    render();
    return;
  }
  // Read the summary again rather than infer it.
  const summary = await workspace.memorySummary();
  if (summary.ok) m.summary = summary.data;
  Object.assign(m, { message: COPY.memory.wiped, messageKind: 'ok' });
  announce(COPY.memory.wiped);
  S.focus = 'view-title';
  render();
}

async function deleteAnswer(id) {
  const a = S.answers;
  if (!S.online || a.busyId) return;
  a.busyId = id; a.message = ''; render();
  const res = await workspace.deleteClip(id);
  if (res.stale || S.locked) return;
  a.busyId = '';
  if (!res.ok) {
    Object.assign(a, { message: mapError('answers', { ...res, offline: !S.online }).message, messageKind: 'bad' });
  } else {
    Object.assign(a, { items: res.data.clips, limit: res.data.limit, message: COPY.answers.deleted, messageKind: 'ok' });
    announce(COPY.answers.deleted);
  }
  S.focus = 'view-title';
  render();
}

function saveFile(blob, name) {
  if (S.archive.link) URL.revokeObjectURL(S.archive.link.url);
  const url = URL.createObjectURL(blob);
  const a = document.createElement('a');
  a.href = url; a.download = name; a.rel = 'noopener'; a.hidden = true;
  document.body.appendChild(a);
  a.click();
  a.remove();
  // Keep a real link for a minute in case the browser didn't start the download.
  S.archive.link = { url, name };
  setTimeout(() => {
    if (S.archive.link?.url === url) { URL.revokeObjectURL(url); S.archive.link = null; render(); }
  }, 60_000);
}

async function archiveDownload(itemId) {
  const a = S.archive;
  if (!a.data || a.busy) return;
  const item = itemId ? a.items.find((i) => i.id === itemId) : null;
  if (itemId && !item) return;
  a.busy = itemId ? `dl:${itemId}` : 'all'; a.status = itemId ? '' : COPY.archive.preparing; a.statusKind = ''; render();
  try {
    const blob = await exportZip(a.data, { item });
    const name = item ? `${datedName(`aster-${slug(item.title, 'item')}`)}.zip` : `${datedName('aster-archive')}.zip`;
    saveFile(blob, name);
    Object.assign(a, { status: COPY.archive.ready, statusKind: '' });
  } catch (error) {
    Object.assign(a, { status: error instanceof ZipTooLargeError ? COPY.archive.tooLarge : COPY.archive.failed, statusKind: 'bad' });
  }
  a.busy = '';
  render();
}

async function archiveDelete(itemId) {
  const a = S.archive;
  const item = a.items.find((i) => i.id === itemId);
  if (!item || a.busy) return;
  a.busy = `del:${itemId}`; render();
  try {
    await deleteItem(a.data, item);
    await probeArchive();
    Object.assign(a, { status: COPY.archive.deleted, statusKind: '' });
    S.focus = 'view-title';
  } catch (error) {
    Object.assign(a, { status: error instanceof ArchiveBlockedError ? COPY.archive.blocked : COPY.archive.failed, statusKind: 'bad' });
  }
  a.busy = '';
  render();
}

async function archiveWipe() {
  const a = S.archive;
  if (a.busy) return;
  a.busy = 'wipe'; a.status = ''; render();
  try {
    // A blocked delete stays queued and finishes when other tabs close: say so and keep waiting.
    await deleteEverything(undefined, undefined, {
      onBlocked: () => { Object.assign(a, { status: COPY.archive.wipeBlocked, statusKind: '' }); render(); },
    });
    Object.assign(a, { data: null, items: [], busy: '', status: '' });
    S.flash = 'archiveDeleted';
    navigate('home');
    announce(COPY.archive.allDeleted);
  } catch (error) {
    Object.assign(a, { busy: '', status: error instanceof ArchiveBlockedError ? COPY.archive.blocked : COPY.archive.failed, statusKind: 'bad' });
    render();
  }
}

function navigate(view) {
  const hash = view === 'home' ? '' : `#${view}`;
  if ((location.hash || '') === hash || (view === 'home' && (location.hash === '#' || !location.hash))) {
    S.view = view; S.focus = 'view-title'; render();
  } else {
    location.hash = hash || '#';
  }
}

/* ---------------------------------------------------------------- events */

document.addEventListener('click', (event) => {
  const el = event.target.closest('[data-action]');
  if (!el || el.disabled) return;
  const action = el.dataset.action;
  switch (action) {
    case 'lock':
      workspace.lock();
      lockOut('');
      break;
    case 'toggle-show': {
      S.unlock.show = !S.unlock.show;
      S.focus = 'access-code';
      render();
      break;
    }
    case 'back':
      event.preventDefault();
      // Back to home without stacking a second history entry when we came from it.
      if (S.cameFromHome) history.back();
      else navigate('home');
      break;
    case 'refresh':
      refresh();
      break;
    case 'pair-open':
      S.pairOpen = true; S.flash = ''; setPair({ type: 'RESET' }); S.focus = 'code'; render();
      break;
    case 'pair-close':
      if (S.pair.phase === 'waiting' || S.pair.phase === 'checking') setPair({ type: 'CANCEL', now: Date.now() });
      else setPair({ type: 'RESET' });
      S.pairOpen = false; S.focus = 'pair-more-row'; render();
      document.querySelector('#pair-more-row .row')?.focus();
      break;
    case 'pair-cancel':
      setPair({ type: 'CANCEL', now: Date.now() }); S.focus = 'code'; render();
      break;
    case 'pair-again':
      setPair({ type: 'RETRY' }); S.focus = 'code'; render();
      break;
    case 'pair-retry':
      setPair({ type: 'RETRY' });
      S.pair.code = document.getElementById('code')?.value ? normaliseCode(document.getElementById('code').value) : '';
      submitPair();
      break;
    case 'goto-glasses':
      event.preventDefault();
      document.getElementById('your-glasses')?.focus();
      break;
    case 'disconnect':
      openDialog('disconnect', doDisconnect, el);
      break;
    case 'disconnect-one': {
      const device = (S.devices || []).find((d) => d.id === el.dataset.id);
      if (!device) break;
      openDialog(`disconnectOne:${deviceLabel(device.id, device.name)}`, () => doDisconnectOne(device.id), el);
      break;
    }
    case 'note-delete':
      deleteNote(el.dataset.id, el);
      break;
    case 'note-undo':
      undoDelete();
      break;
    case 'notes-retry':
      loadNotes();
      break;
    case 'memory-retry':
      loadMemory();
      break;
    case 'memory-wipe':
      openDialog('memoryWipe', doMemoryWipe, el);
      break;
    case 'answer-delete': {
      const clip = S.answers.items.find((c) => c.id === el.dataset.id);
      if (!clip) break;
      const name = (clip.title || clip.text).slice(0, 40);
      openDialog(`deleteAnswer:${name}`, () => deleteAnswer(clip.id), el);
      break;
    }
    case 'archive-download':
      archiveDownload(el.dataset.id);
      break;
    case 'archive-download-all':
      archiveDownload('');
      break;
    case 'archive-delete': {
      const item = S.archive.items.find((i) => i.id === el.dataset.id);
      if (!item) break;
      // Plan first: name notes made from this row that are listed under another row.
      const extra = deletionPlan(S.archive.data, item).extraMemoryIds.length;
      openDialog(`deleteOne:${item.title}`, () => archiveDelete(item.id), el, extra ? COPY.dialogs.deleteOne.also(extra) : '');
      break;
    }
    case 'archive-wipe':
      openDialog('wipe', archiveWipe, el);
      break;
    default:
      break;
  }
});

document.addEventListener('submit', (event) => {
  if (event.target.method === 'dialog') return; // the native confirm closes itself
  event.preventDefault();
  if (event.target.id === 'unlock-form') submitUnlock(event.target);
  else if (event.target.id === 'pair-form') {
    const input = document.getElementById('code');
    if (input) setPair({ type: 'INPUT', value: input.value });
    submitPair();
  }
});

function codeInput(value, input) {
  const before = S.pair.phase;
  setPair({ type: 'INPUT', value });
  if (input.value !== S.pair.code) input.value = S.pair.code; // digits only, as typed or pasted
  if (isCompleteCode(S.pair.code) && canSubmit(S.pair, { now: Date.now(), online: S.online })) {
    submitPair(); // auto-submit at 6 digits
    return;
  }
  void before;
  render();
}

document.addEventListener('input', (event) => {
  if (event.target.id === 'code') codeInput(event.target.value, event.target);
  else if (event.target.id === 'access-code' && S.unlock.error) { S.unlock.error = ''; render(); }
});

document.addEventListener('paste', (event) => {
  if (event.target.id !== 'code') return;
  const text = event.clipboardData?.getData('text');
  if (typeof text !== 'string') return;
  event.preventDefault();
  codeInput(text, event.target);
});

window.addEventListener('hashchange', () => {
  const next = viewFromHash();
  S.cameFromHome = S.view === 'home' && next !== 'home';
  S.view = next;
  if (next === 'home') S.archive.status = S.archive.status && S.archive.statusKind === 'bad' ? S.archive.status : '';
  if (next !== 'home') S.flash = '';
  if (next === 'notes' && CONFIG.ownerSavedNotes && !S.locked) loadNotes();
  if (next === 'archive' && !S.locked) probeArchive();
  if ((next === 'memory' || next === 'answers') && CONFIG.ownerMemory && !S.locked) loadMemory();
  S.focus = 'view-title';
  window.scrollTo(0, 0);
  render();
});

window.addEventListener('online', () => { S.online = true; render(); if (!S.locked) { refresh(); if (CONFIG.ownerSavedNotes) loadNotes(); if (CONFIG.ownerMemory) loadMemory(); } });
window.addEventListener('offline', () => { S.online = false; render(); });
// On a desktop, approving on the iPhone never hides this tab: check again when it regains focus.
window.addEventListener('focus', () => { if (!S.locked && S.booted && !shouldPoll(S.pair)) refresh(); });
document.addEventListener('visibilitychange', () => {
  if (document.visibilityState === 'visible' && !S.locked && !shouldPoll(S.pair)) {
    if (workspace.sessionLapsed()) { const r = workspace.lockReason(); workspace.lock(); lockOut(r); return; }
    refresh();
  }
});
document.addEventListener('keydown', (event) => {
  if (event.key === 'Escape' && S.pairOpen && S.pair.phase !== 'waiting' && !document.getElementById('dialog')?.open) {
    // Esc closes the inline "Pair more glasses" card when nothing is pending.
    if (document.activeElement?.closest('#pair-card')) document.getElementById('pair-close')?.click();
  }
});

/* ------------------------------------------------------------------ boot */

async function boot() {
  const announcer = document.createElement('div');
  announcer.id = 'announcer'; announcer.className = 'sr'; announcer.setAttribute('aria-live', 'polite');
  document.body.appendChild(announcer);

  S.unlock.storageOk = workspace.storageWorks();
  const result = S.unlock.storageOk ? await workspace.check() : 'locked';
  S.booted = true;
  if (result === 'unlocked' || (result === 'unreachable' && workspace.unlocked)) {
    await enterUnlocked();
    return;
  }
  S.locked = true;
  S.lockedNote = result === 'lapsed' ? COPY.unlock.expired7 : result === 'locked-early' ? COPY.unlock.expiredEarly : '';
  if (result === 'unreachable') S.unlock.error = S.online ? COPY.global.unreachable : mapError('unlock', { offline: true }).message;
  S.focus = 'access-code';
  render();
}

boot();
