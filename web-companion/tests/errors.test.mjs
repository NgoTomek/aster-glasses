import test from 'node:test';
import assert from 'node:assert/strict';
import { mapError, MSG, COOLDOWN_MS } from '../lib/errors.js';

test('unlock errors use the spec copy', () => {
  assert.deepEqual(mapError('unlock', { status: 401, code: 'invalid_access_code' }), { message: MSG.wrongAccessCode, action: 'field' });
  assert.equal(mapError('unlock', { status: 429, code: 'auth_rate_limited' }).message, 'Too many tries. Wait a minute, then try again.');
  assert.equal(mapError('unlock', { offline: true }).message, 'You’re offline. Connect to the internet to unlock.');
  assert.equal(mapError('unlock', { status: 400, code: 'invalid_workspace' }).action, 'refresh');
  assert.equal(mapError('unlock', { status: 404, code: 'not_found' }).message, MSG.unreachable);
  assert.equal(mapError('unlock', { status: 403, code: 'invalid_origin' }).message, MSG.unreachable);
  assert.equal(mapError('unlock', { network: true }).action, 'retry');
});

test('claim errors map to §5.4', () => {
  assert.equal(mapError('claim', { status: 400, code: 'invalid_code' }).message, 'Type the 6 digits from your lens.');
  assert.equal(mapError('claim', { status: 404, code: 'code_unavailable' }).message, 'That code isn’t active. Check the lens and type it again.');
  const tooMany = mapError('claim', { status: 429, code: 'too_many_attempts' });
  assert.equal(tooMany.action, 'cooldown');
  assert.equal(tooMany.cooldownMs, COOLDOWN_MS);
  assert.equal(mapError('claim', { status: 429, code: 'pair_rate_limited' }).action, 'cooldown');
  assert.equal(mapError('claim', { status: 429, code: 'device_limit' }).action, 'deviceLimit');
  assert.equal(mapError('claim', { status: 429, code: 'pairing_busy' }).message, 'Aster is full right now. Try again later.');
  assert.equal(mapError('claim', { offline: true }).message, 'You’re offline. The code wasn’t sent.');
  assert.deepEqual(mapError('claim', { status: 503, code: 'connection_unavailable' }), { message: 'Couldn’t reach Aster. Try again.', action: 'retry' });
  assert.equal(mapError('claim', { status: 401, code: 'workspace_unavailable' }).action, 'reattach');
});

test('session loss locks, hosted and local spellings', () => {
  for (const code of ['auth_required', 'invalid_token', 'owner_required']) {
    assert.equal(mapError('owner', { status: code === 'auth_required' ? 401 : 403, code }).action, 'lock');
    assert.equal(mapError('claim', { status: 401, code }).action, 'lock');
  }
});

test('owner read and disconnect', () => {
  assert.equal(mapError('owner', { status: 429, code: 'pairing_busy' }).message, MSG.full);
  assert.equal(mapError('owner', { status: 503, code: 'connection_unavailable' }).action, 'retry');
  assert.equal(mapError('revoke', { offline: true }).message, MSG.offlineAction);
  assert.equal(mapError('revoke', { status: 500, code: 'internal_error' }).message, MSG.unreachable);
});

test('undo errors', () => {
  assert.equal(mapError('undo', { status: 409, code: 'undo_unavailable' }).message, 'This note can’t be brought back now.');
  assert.equal(mapError('undo', { status: 409, code: 'saved_notes_full' }).message, MSG.undoFull);
});

test('the server message is never used', () => {
  const m = mapError('claim', { status: 400, code: 'something_new', message: 'SERVER TEXT' });
  assert.ok(!m.message.includes('SERVER TEXT'));
});
