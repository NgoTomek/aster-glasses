// Countdown and expiry-meter helpers. Pure.

export const METER_SEGMENTS = 6;
export const METER_STEP_SECONDS = 10;
export const EXPIRING_SECONDS = 15;

/** Whole seconds left until `deadline` (ms epoch), never negative. */
export function secondsLeft(deadline, now) {
  if (!Number.isFinite(deadline) || !Number.isFinite(now)) return 0;
  return Math.max(0, Math.ceil((deadline - now) / 1000));
}

/** "0:48", "1:00", "0:05". */
export function formatCountdown(seconds) {
  const s = Math.max(0, Math.floor(Number.isFinite(seconds) ? seconds : 0));
  return `${Math.floor(s / 60)}:${String(s % 60).padStart(2, '0')}`;
}

/**
 * Stepped meter: one segment per started 10 s, at most 6 (a code lives 60 s).
 * It moves in steps, never a smooth sweep (spec §2.4).
 */
export function meterSegmentsOn(seconds) {
  if (!Number.isFinite(seconds) || seconds <= 0) return 0;
  return Math.min(METER_SEGMENTS, Math.ceil(seconds / METER_STEP_SECONDS));
}

export function isExpiring(seconds) {
  return Number.isFinite(seconds) && seconds <= EXPIRING_SECONDS;
}

/** Spoken form for screen readers: "48 seconds", "1 minute". */
export function spokenCountdown(seconds) {
  const s = Math.max(0, Math.floor(Number.isFinite(seconds) ? seconds : 0));
  const m = Math.floor(s / 60), r = s % 60;
  const parts = [];
  if (m) parts.push(`${m} minute${m === 1 ? '' : 's'}`);
  if (r || !m) parts.push(`${r} second${r === 1 ? '' : 's'}`);
  return parts.join(' ');
}
