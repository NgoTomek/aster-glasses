// Formatting helpers. Pure (Intl only). `timeZone` is a parameter so tests are
// stable; the page passes undefined (the browser's zone).

import { shortDeviceId } from './code.js';

const MONTHS = ['Jan', 'Feb', 'Mar', 'Apr', 'May', 'Jun', 'Jul', 'Aug', 'Sep', 'Oct', 'Nov', 'Dec'];

function parts(date, timeZone) {
  const f = new Intl.DateTimeFormat('en-GB', {
    timeZone, year: 'numeric', month: 'numeric', day: 'numeric', hour: '2-digit', minute: '2-digit', hourCycle: 'h23',
  });
  const out = {};
  for (const p of f.formatToParts(date)) out[p.type] = p.value;
  return { y: +out.year, m: +out.month, d: +out.day, hh: out.hour, mm: out.minute };
}

/** "09:12" */
export function formatTime(date, timeZone) {
  if (!(date instanceof Date) || Number.isNaN(date.getTime())) return '—';
  const p = parts(date, timeZone);
  return `${p.hh}:${p.mm}`;
}

/** "1 Oct, 09:12" (spec §5.5). Adds the year only when it isn't this year. */
export function formatPairedAt(unixSeconds, { now = new Date(), timeZone } = {}) {
  if (!Number.isFinite(unixSeconds) || unixSeconds <= 0) return '—';
  const date = new Date(unixSeconds * 1000);
  const p = parts(date, timeZone), n = parts(now, timeZone);
  const year = p.y === n.y ? '' : ` ${p.y}`;
  return `${p.d} ${MONTHS[p.m - 1]}${year}, ${p.hh}:${p.mm}`;
}

/** "today, 14:02" / "30 Sep, 18:40" for a last-seen time; "—" without evidence. */
export function formatLastSeen(unixSeconds, { now = new Date(), timeZone } = {}) {
  if (!Number.isFinite(unixSeconds) || unixSeconds <= 0) return '—';
  const date = new Date(unixSeconds * 1000);
  const p = parts(date, timeZone), n = parts(now, timeZone);
  if (p.y === n.y && p.m === n.m && p.d === n.d) return `today, ${p.hh}:${p.mm}`;
  return formatPairedAt(unixSeconds, { now, timeZone });
}

/** "12 Sep" from an ISO string or ms epoch; "" when unknown. */
export function formatDay(value, { now = new Date(), timeZone } = {}) {
  const date = value instanceof Date ? value : new Date(value);
  if (value == null || value === '' || Number.isNaN(date.getTime())) return '';
  const p = parts(date, timeZone), n = parts(now, timeZone);
  return `${p.d} ${MONTHS[p.m - 1]}${p.y === n.y ? '' : ` ${p.y}`}`;
}

/** "24 min", "1 h 05 min", "40 s"; "" when unknown. */
export function formatDuration(ms) {
  if (!Number.isFinite(ms) || ms <= 0) return '';
  const s = Math.round(ms / 1000);
  if (s < 60) return `${s} s`;
  const m = Math.round(s / 60);
  if (m < 60) return `${m} min`;
  return `${Math.floor(m / 60)} h ${String(m % 60).padStart(2, '0')} min`;
}

/** The device's own name when it has one (G7), else "Glasses …a41f" (the id is random, not a serial number). */
export function deviceLabel(id, name) {
  if (typeof name === 'string' && name.trim()) return name.trim();
  return `Glasses …${shortDeviceId(id)}`;
}

/** Newest pairing first; unknown dates last. */
export function sortDevices(devices) {
  return [...(Array.isArray(devices) ? devices : [])]
    .filter((d) => d && typeof d.id === 'string')
    .sort((a, b) => (Number(b.pairedAt) || 0) - (Number(a.pairedAt) || 0));
}

/** "aster-archive-2026-10-01" in the browser's local date. */
export function datedName(prefix, date = new Date(), timeZone) {
  const p = parts(date, timeZone);
  return `${prefix}-${p.y}-${String(p.m).padStart(2, '0')}-${String(p.d).padStart(2, '0')}`;
}

/** A safe file-name stem from a title. */
export function slug(value, fallback = 'item') {
  const s = String(value ?? '')
    .normalize('NFKD').replace(/[̀-ͯ]/g, '')
    .toLowerCase().replace(/[^a-z0-9]+/g, '-').replace(/^-+|-+$/g, '').slice(0, 48);
  return s || fallback;
}

/** "2.3 MB" */
export function formatBytes(n) {
  if (!Number.isFinite(n) || n < 0) return '';
  if (n < 1024) return `${n} B`;
  if (n < 1024 * 1024) return `${(n / 1024).toFixed(0)} KB`;
  if (n < 1024 ** 3) return `${(n / 1024 / 1024).toFixed(1)} MB`;
  return `${(n / 1024 ** 3).toFixed(2)} GB`;
}
