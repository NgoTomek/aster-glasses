// The pair card as a pure state machine (UI_SPEC §5.3–5.4, API_CONTRACT §5).
//
// What the page can actually observe after a claim: only a new device id
// appearing in POST /api/pair/owner. A declined code and an expired code look
// the same, so both end in `expired` ("Not approved in time…").

import { normaliseCode, isCompleteCode } from './code.js';
import { secondsLeft } from './countdown.js';
import { mapError } from './errors.js';

/** @typedef {'idle'|'checking'|'waiting'|'paired'|'expired'|'error'} Phase */

export function initialPairing() {
  return {
    phase: /** @type {Phase} */ ('idle'),
    code: '',
    snapshot: [],      // device ids before the claim
    deadline: 0,       // ms epoch when the code itself changes
    left: 0,           // whole seconds left, for display
    message: '',
    errorAction: '',   // from mapError: field | retry | cooldown | deviceLimit | …
    cooldownUntil: 0,  // Connect disabled until this time (429)
    pairedId: '',
    cancelled: false,  // owner stopped watching; the claim may still be approved
    cancelledUntil: 0, // after Cancel, keep checking slowly until this time (the code's own end)
  };
}

const ids = (devices) => (Array.isArray(devices) ? devices.map((d) => d && d.id).filter((x) => typeof x === 'string') : []);

export function canSubmit(state, { now, online }) {
  if (!online) return false;
  if (state.phase === 'checking' || state.phase === 'waiting') return false;
  if (state.cooldownUntil && now < state.cooldownUntil) return false;
  return true;
}

/**
 * @param {ReturnType<typeof initialPairing>} state
 * @param {{type:string, [k:string]:any}} event
 * @param {{graceMs?:number}} [options]
 */
export function pairingReducer(state, event, options = {}) {
  const graceMs = options.graceMs ?? 2000;
  switch (event.type) {
    case 'INPUT': {
      if (state.phase === 'checking' || state.phase === 'waiting') return state;
      const code = normaliseCode(event.value);
      const next = { ...state, code, cancelled: false, cancelledUntil: 0 };
      if (state.phase === 'error' && state.errorAction !== 'cooldown') {
        Object.assign(next, { phase: 'idle', message: '', errorAction: '' });
      }
      if (state.phase === 'expired' || state.phase === 'paired') Object.assign(next, { phase: 'idle', message: '' });
      return next;
    }

    case 'SUBMIT': {
      const now = event.now;
      if (state.phase === 'checking' || state.phase === 'waiting') return state;
      if (!event.online) {
        const m = mapError('claim', { offline: true });
        return { ...state, phase: 'error', message: m.message, errorAction: 'offline' };
      }
      if (state.cooldownUntil && now < state.cooldownUntil) return state;
      if (!isCompleteCode(state.code)) {
        const m = mapError('claim', { status: 400, code: 'invalid_code' });
        return { ...state, phase: 'error', message: m.message, errorAction: 'field' };
      }
      return { ...state, phase: 'checking', message: '', errorAction: '', cancelled: false, snapshot: ids(event.devices) };
    }

    case 'CLAIMED': {
      if (state.phase !== 'checking') return state;
      // Missing → the code's normal 60 s life; 0 → already changing (expires after the grace).
      const expiresIn = Number.isFinite(event.expiresIn) && event.expiresIn >= 0 ? Math.min(event.expiresIn, 600) : 60;
      const deadline = event.now + expiresIn * 1000;
      return { ...state, phase: 'waiting', deadline, left: secondsLeft(deadline, event.now), message: '' };
    }

    case 'CLAIM_FAILED': {
      if (state.phase !== 'checking') return state;
      const m = mapError('claim', event.failure || {});
      const next = { ...state, phase: 'error', message: m.message, errorAction: m.action };
      if (m.action === 'cooldown') next.cooldownUntil = event.now + (m.cooldownMs || 60_000);
      if (m.action === 'field') next.code = state.code; // keep it visible to correct
      return next;
    }

    case 'DEVICES': {
      // A fresh owner read. Only a device id that wasn't there before the
      // claim means "paired"; a count alone could be a different change.
      if (state.phase !== 'waiting') return state;
      const before = new Set(state.snapshot);
      const added = ids(event.devices).find((id) => !before.has(id));
      if (added) return { ...state, phase: 'paired', pairedId: added, code: '', left: 0, message: '' };
      if (event.now >= state.deadline + graceMs) return expire(state);
      return state;
    }

    case 'TICK': {
      if (state.phase === 'waiting') {
        const left = secondsLeft(state.deadline, event.now);
        if (event.now >= state.deadline + graceMs) return expire(state);
        return left === state.left ? state : { ...state, left };
      }
      if (state.phase === 'error' && state.errorAction === 'cooldown' && event.now >= state.cooldownUntil) {
        return { ...state, phase: 'idle', message: '', errorAction: '', cooldownUntil: 0 };
      }
      return state;
    }

    case 'CANCEL': {
      if (state.phase !== 'waiting' && state.phase !== 'checking') return state;
      // There is no cancel route: the claim stays pending until the code changes,
      // so an approval can still arrive. Keep a slow check until then.
      const until = state.phase === 'waiting'
        ? state.deadline + graceMs
        : (Number.isFinite(event.now) ? event.now + 60_000 + graceMs : 0); // checking: the code's normal life
      return { ...initialPairing(), cooldownUntil: state.cooldownUntil, cancelled: true, cancelledUntil: until };
    }

    case 'RETRY': // "Try again" after expiry: clear and focus the field.
      return { ...initialPairing(), cooldownUntil: state.cooldownUntil };

    case 'RESET':
      return initialPairing();

    default:
      return state;
  }
}

function expire(state) {
  return { ...state, phase: 'expired', left: 0, code: '', message: '' };
}

/** True while the page should re-read the workspace every couple of seconds. */
export function shouldPoll(state) {
  return state.phase === 'waiting';
}

/** True while a cancelled code could still be approved: the page checks slowly. */
export function shouldWatchCancelled(state, now) {
  return Boolean(state.cancelled && state.cancelledUntil && now < state.cancelledUntil);
}
