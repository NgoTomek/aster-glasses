/** The wearer receives a small display projection, never companion storage. */
const text = (value, limit) => typeof value === 'string' && value.length <= limit ? value : '';
const integer = (value, fallback = 0) => Number.isSafeInteger(value) ? value : fallback;
const clamp = (value, min, max) => Math.min(max, Math.max(min, value));

export function escapeHTML(value) {
  return String(value ?? '').replace(/[&<>"']/g, char => ({'&':'&amp;','<':'&lt;','>':'&gt;','"':'&quot;',"'":'&#39;'}[char]));
}

export function projectDisplay(input) {
  if (!input || typeof input !== 'object' || Array.isArray(input)) return null;
  const raw = Array.isArray(input.choices) ? input.choices.slice(0, 128) : [];
  const originalIndex = clamp(integer(input.selectedIndex), 0, Math.max(0, raw.length - 1));
  const mapped = raw.map((item, index) => {
    if (!item || typeof item !== 'object' || Array.isArray(item) || !text(item.label, 500)) return null;
    return {originalIndex:index, id:text(item.id, 160) || `choice-${index}`, label:item.label,
      description:text(item.description, 800), disabled:item.disabled === true};
  }).filter(Boolean);
  let selectedIndex = mapped.findIndex(item => item.originalIndex >= originalIndex);
  if (selectedIndex < 0) selectedIndex = Math.max(0, mapped.length - 1);
  const total = clamp(integer(input.total, 1), 1, 100000);
  return Object.freeze({
    kind:text(input.kind, 40), label:text(input.label, 200), title:text(input.title, 500),
    copy:text(input.copy, 8000), detail:text(input.detail, 2000), source:text(input.source, 500),
    status:text(input.status, 160), page:clamp(integer(input.page), 0, total - 1), total,
    choices:Object.freeze(mapped.map(({originalIndex, ...item}) => Object.freeze(item))), selectedIndex,
    selectLabel:text(input.selectLabel, 200) || 'Select',
    selectDisabled:input.selectDisabled === true || mapped[selectedIndex]?.disabled === true,
    previousDisabled:input.previousDisabled === true, nextDisabled:input.nextDisabled === true,
    panelOpen:input.panelOpen === true, panelId:text(input.panelId, 64),
    detailsAvailable:input.detailsAvailable === true, detailsLabel:text(input.detailsLabel, 40) || 'Details',
    undoAvailable:input.undoAvailable === true, undoLabel:text(input.undoLabel, 40) || 'Undo',
    attention:input.attention === 'ready' ? 'ready' : '',
    notice:input.notice === true,
  });
}

export function nearbyChoices(display) {
  const choices = display?.choices || [];
  const index = clamp(integer(display?.selectedIndex), 0, Math.max(0, choices.length - 1));
  const start = clamp(index - 1, 0, Math.max(0, choices.length - 3));
  return choices.slice(start, start + 3).map((choice, offset) => ({...choice, index:start + offset, selected:start + offset === index}));
}

export function glassesCardHTML(display) {
  if (!display) return '<p class="waiting-copy">Open Aster on your companion.</p>';
  const e = escapeHTML;
  const choices = nearbyChoices(display);
  return `${display.label ? `<p class="card-label">${e(display.label)}</p>` : ''}${display.title ? `<h1 class="card-title">${e(display.title)}</h1>` : ''}${display.copy ? `<p class="card-copy">${e(display.copy)}</p>` : ''}${choices.length ? `<ol class="card-choices" aria-label="Choices">${choices.map(choice => `<li${choice.selected ? ' aria-current="true"' : ''}${choice.disabled ? ' class="choice-unavailable"' : ''}><span class="choice-cursor" aria-hidden="true">${choice.selected ? '›' : ''}</span><div><strong>${e(choice.label)}</strong>${choice.description ? `<span>${e(choice.description)}</span>` : ''}</div></li>`).join('')}</ol>` : ''}${display.detail ? `<p class="card-detail">${e(display.detail)}</p>` : ''}${display.source ? `<p class="card-source">${e(display.source)}</p>` : ''}`;
}

/** Preserve every character while keeping overflow reading on small local cards. */
export function splitReadingText(value, limit = 170) {
  if (typeof value !== 'string' || !value) return [''];
  limit = clamp(integer(limit, 170), 32, 400);
  const parts = [];
  let start = 0;
  while (start < value.length) {
    let end = Math.min(start + limit, value.length);
    if (end < value.length && (/[\uD800-\uDBFF]/.test(value[end - 1]) || value[end - 1] === '\r' && value[end] === '\n')) end--;
    const segment = value.slice(start, end);
    const breaks = [...segment.matchAll(/\r\n|[\r\n\u0085\u2028\u2029]/g)];
    if (breaks.length > 4) end = start + breaks[4].index;
    else if (end < value.length) {
        const whitespace = [...segment.matchAll(/\s+/g)].at(-1);
        if (whitespace && whitespace.index >= limit / 2) end = start + whitespace.index + whitespace[0].length;
    }
    if (end <= start) end = Math.min(start + limit, value.length);
    parts.push(value.slice(start, end));
    start = end;
  }
  return parts;
}

export function wearerReadingPages(display) {
  if (!display || display.choices?.length) return display ? [display] : [];
  const copy = splitReadingText(display.copy), detail = splitReadingText(display.detail, 160);
  const title = splitReadingText(display.title, 100), source = splitReadingText(display.source, 80);
  if (copy.length === 1 && detail.length === 1 && title.length === 1 && source.length === 1) return [display];
  const shortSource = source.length === 1 ? display.source : '';
  const base = {...display, copy:'', detail:'', title:'', source:shortSource};
  const pages = [];
  if (title.length > 1) for (const part of title) pages.push({...base, copy:part});
  for (const [index, part] of copy.entries()) if (part || !pages.length) pages.push({...base, title:title.length === 1 && index === 0 ? display.title : '', copy:part,
    detail:copy.length === 1 && detail.length === 1 ? display.detail : ''});
  if (copy.length > 1 || detail.length > 1) for (const part of detail) if (part) pages.push({...base, label:'Details', copy:part});
  if (source.length > 1) for (const part of source) pages.push({...base, label:'Source', copy:part});
  return pages.length ? pages : [display];
}

/** A heartbeat can change presence, but cannot replace a card without a new version. */
export function deviceStateUpdate(incoming, previous = null) {
  if (!incoming || !['connected', 'offline'].includes(incoming.status) || !Number.isSafeInteger(incoming.version) || incoming.version < 0) return null;
  if (previous && incoming.version < previous.version) return {state:previous, stale:true, changed:false};
  const advance = !previous || incoming.version > previous.version;
  const display = advance ? projectDisplay(incoming.display) : previous.display;
  const state = {status:incoming.status, version:incoming.version, display:display || previous?.display || null,
    commandStatus:incoming.commandStatus && typeof incoming.commandStatus === 'object' ? incoming.commandStatus : null};
  return {state, stale:false, changed:advance || previous?.status !== incoming.status};
}

export function commandPayload(command, version, commandId) {
  if (!['up', 'down', 'select', 'back', 'details', 'undo'].includes(command) || !Number.isSafeInteger(version) || version < 0 ||
      typeof commandId !== 'string' || !/^[a-f\d]{8}-[a-f\d]{4}-[1-8][a-f\d]{3}-[89ab][a-f\d]{3}-[a-f\d]{12}$/i.test(commandId)) return null;
  return {command, version, commandId};
}

export function commandOutcome(status, commandId) {
  if (!status || (status.commandId || status.id) !== commandId) return null;
  if (['pending', 'accepted', 'queued', 'delivered'].includes(status.status)) return 'pending';
  if (['complete', 'completed', 'done'].includes(status.status)) return 'complete';
  if (['rejected', 'failed', 'stale'].includes(status.status)) return 'rejected';
  return null;
}

export function pairingCode(value) {
  const code = typeof value === 'string' ? value : '';
  return /^\d{6}$/.test(code) ? code : null;
}

export function capability(value) {
  return typeof value === 'string' && /^[A-Za-z0-9_-]{24,256}$/.test(value) ? value : null;
}

export function completionAttention(previous, next) {
  return Boolean(previous && next && previous.status === 'connected' && next.status === 'connected' &&
    next.version > previous.version && previous.display?.kind === 'working' &&
    next.display?.kind === 'reading' && next.display.attention === 'ready');
}

const PANEL_GUARD = 'aster-wearer-panel-v1';
/** One same-URL entry protects a panel. Programmatic removal never sends Back. */
export class WearerHistoryGuard {
  constructor(history, onBack = () => {}) {
    this.history = history;
    this.onBack = onBack;
    this.active = history?.state?.[PANEL_GUARD] === true;
    this.open = false;
    this.removing = false;
  }
  reconcile(open, ready = true) {
    this.open = Boolean(open);
    if (!ready || this.removing || !this.history) return;
    const marked = this.history.state?.[PANEL_GUARD] === true;
    this.active = marked;
    if (this.open && !marked) {
      const state = this.history.state && typeof this.history.state === 'object' ? {...this.history.state} : {};
      this.history.pushState({...state, [PANEL_GUARD]:true}, '');
      this.active = true;
    } else if (!this.open && marked) {
      this.removing = true;
      this.history.back();
    }
  }
  pop(state) {
    const marked = state?.[PANEL_GUARD] === true;
    const consumed = this.active && !marked;
    this.active = marked;
    if (this.removing) {
      this.removing = false;
      this.reconcile(this.open);
      return;
    }
    if (consumed) this.onBack();
    this.reconcile(this.open);
  }
}
