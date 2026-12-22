// Map API failures to the spec's own sentences (UI_SPEC §5.2, §5.4;
// API_CONTRACT §10). Pure. The server's `message` is never shown.

export const MSG = Object.freeze({
  wrongAccessCode: 'That code didn’t work. Check it and try again.',
  tooManyTries: 'Too many tries. Wait a minute, then try again.',
  offlineUnlock: 'You’re offline. Connect to the internet to unlock.',
  offlineCode: 'You’re offline. The code wasn’t sent.',
  offlineAction: 'You’re offline. Nothing was changed.',
  refresh: 'Refresh the page and try again.',
  unreachable: 'Couldn’t reach Aster. Try again.',
  full: 'Aster is full right now. Try again later.',
  invalidCode: 'Type the 6 digits from your lens.',
  codeInactive: 'That code isn’t active. Check the lens and type it again.',
  deviceLimit: 'You’ve paired the most glasses this workspace allows. Disconnect all glasses, then pair again.',
  undoGone: 'This note can’t be brought back now.',
  undoFull: 'You have 5 notes again, so this one can’t come back. Delete one first.',
});

export const COOLDOWN_MS = 60_000;

/**
 * @param {'unlock'|'owner'|'claim'|'revoke'|'notes'|'undo'|'memory'|'answers'} context
 * @param {{status?:number, code?:string, network?:boolean, offline?:boolean}} failure
 * @returns {{message:string, action:'lock'|'field'|'retry'|'cooldown'|'reattach'|'deviceLimit'|'refresh'|'none', cooldownMs?:number}}
 */
export function mapError(context, failure = {}) {
  const { status = 0, code = '', network = false, offline = false } = failure;

  if (offline) {
    if (context === 'unlock') return { message: MSG.offlineUnlock, action: 'none' };
    if (context === 'claim') return { message: MSG.offlineCode, action: 'none' };
    return { message: MSG.offlineAction, action: 'none' };
  }
  if (network) return { message: MSG.unreachable, action: 'retry' };

  // Session problems. Hosted servers answer 401 auth_required; the local
  // server answers 403 invalid_token / owner_required.
  if (code === 'auth_required' || code === 'invalid_token' || code === 'owner_required') {
    return { message: '', action: 'lock' };
  }

  if (context === 'unlock') {
    if (code === 'invalid_access_code' || status === 401) return { message: MSG.wrongAccessCode, action: 'field' };
    if (code === 'auth_rate_limited' || status === 429) return { message: MSG.tooManyTries, action: 'none' };
    if (code === 'invalid_workspace') return { message: MSG.refresh, action: 'refresh' };
    return { message: MSG.unreachable, action: 'retry' };
  }

  if (code === 'workspace_unavailable') return { message: MSG.unreachable, action: 'reattach' };
  if (code === 'pairing_busy') return { message: MSG.full, action: 'none' };
  if (code === 'invalid_capability' || code === 'invalid_workspace') return { message: MSG.refresh, action: 'refresh' };

  if (context === 'claim') {
    if (code === 'invalid_code') return { message: MSG.invalidCode, action: 'field' };
    if (code === 'code_unavailable') return { message: MSG.codeInactive, action: 'field' };
    if (code === 'too_many_attempts' || code === 'pair_rate_limited') {
      return { message: MSG.tooManyTries, action: 'cooldown', cooldownMs: COOLDOWN_MS };
    }
    if (code === 'device_limit') return { message: MSG.deviceLimit, action: 'deviceLimit' };
    if (status === 429) return { message: MSG.tooManyTries, action: 'cooldown', cooldownMs: COOLDOWN_MS };
  }

  if (context === 'undo') {
    if (code === 'undo_unavailable') return { message: MSG.undoGone, action: 'none' };
    if (code === 'saved_notes_full') return { message: MSG.undoFull, action: 'none' };
  }

  if (status === 401 && context !== 'claim') return { message: '', action: 'lock' };
  if (status === 429) return { message: MSG.tooManyTries, action: 'none' };
  return { message: MSG.unreachable, action: 'retry' };
}
