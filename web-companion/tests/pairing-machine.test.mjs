import test from 'node:test';
import assert from 'node:assert/strict';
import { initialPairing, pairingReducer as r, canSubmit, shouldPoll, shouldWatchCancelled } from '../lib/pairing-machine.js';

const devA = { id: 'deviceAAAAAAa41f', pairedAt: 1 };
const devB = { id: 'deviceBBBBBB7c03', pairedAt: 2 };

function waiting(now = 0, expiresIn = 48, devices = [devA]) {
  let s = r(initialPairing(), { type: 'INPUT', value: '481 207' });
  s = r(s, { type: 'SUBMIT', now, online: true, devices });
  return r(s, { type: 'CLAIMED', expiresIn, now });
}

test('input normalises and clears an error', () => {
  let s = r(initialPairing(), { type: 'INPUT', value: '481-2' });
  assert.equal(s.code, '4812');
  s = r(s, { type: 'SUBMIT', now: 0, online: true, devices: [] });
  assert.equal(s.phase, 'error');
  assert.equal(s.message, 'Type the 6 digits from your lens.');
  s = r(s, { type: 'INPUT', value: '48120' });
  assert.equal(s.phase, 'idle');
  assert.equal(s.message, '');
});

test('submit → checking → waiting with countdown from expiresIn', () => {
  const s = waiting(1000, 48);
  assert.equal(s.phase, 'waiting');
  assert.equal(s.left, 48);
  assert.equal(s.deadline, 1000 + 48_000);
  assert.deepEqual(s.snapshot, [devA.id]);
  assert.equal(shouldPoll(s), true);
});

test('offline submit does not send', () => {
  let s = r(initialPairing(), { type: 'INPUT', value: '481207' });
  s = r(s, { type: 'SUBMIT', now: 0, online: false, devices: [] });
  assert.equal(s.phase, 'error');
  assert.equal(s.message, 'You’re offline. The code wasn’t sent.');
  assert.equal(canSubmit(s, { now: 0, online: false }), false);
});

test('only a new device id means paired', () => {
  let s = waiting(0);
  s = r(s, { type: 'DEVICES', devices: [devA], now: 2000 });
  assert.equal(s.phase, 'waiting');
  s = r(s, { type: 'DEVICES', devices: [devA, devB], now: 4000 });
  assert.equal(s.phase, 'paired');
  assert.equal(s.pairedId, devB.id);
});

test('a different list of the same length still finds the new id', () => {
  let s = waiting(0, 48, [devA]);
  s = r(s, { type: 'DEVICES', devices: [devB], now: 2000 });
  assert.equal(s.phase, 'paired');
  assert.equal(s.pairedId, devB.id);
});

test('ticks count down and expire after the grace period (declined looks the same)', () => {
  let s = waiting(0, 10);
  s = r(s, { type: 'TICK', now: 4_100 }, { graceMs: 2000 });
  assert.equal(s.left, 6);
  s = r(s, { type: 'TICK', now: 10_500 }, { graceMs: 2000 });
  assert.equal(s.phase, 'waiting');
  assert.equal(s.left, 0);
  s = r(s, { type: 'TICK', now: 12_000 }, { graceMs: 2000 });
  assert.equal(s.phase, 'expired');
  assert.equal(s.code, '');
  assert.equal(shouldPoll(s), false);
});

test('a poll after the deadline with no new device expires too', () => {
  let s = waiting(0, 10);
  s = r(s, { type: 'DEVICES', devices: [devA], now: 13_000 }, { graceMs: 2000 });
  assert.equal(s.phase, 'expired');
});

test('cancel stops watching and says so', () => {
  let s = waiting(0);
  s = r(s, { type: 'CANCEL' });
  assert.equal(s.phase, 'idle');
  assert.equal(s.cancelled, true);
  assert.equal(s.code, '');
  assert.equal(shouldPoll(s), false);
  s = r(s, { type: 'INPUT', value: '1' });
  assert.equal(s.cancelled, false);
});

test('try again after expiry clears the field', () => {
  let s = waiting(0, 1);
  s = r(s, { type: 'TICK', now: 5000 });
  assert.equal(s.phase, 'expired');
  s = r(s, { type: 'RETRY' });
  assert.equal(s.phase, 'idle');
  assert.equal(s.code, '');
});

test('claim failures map to inline errors', () => {
  const checking = () => r(r(initialPairing(), { type: 'INPUT', value: '000000' }), { type: 'SUBMIT', now: 0, online: true, devices: [] });
  let s = r(checking(), { type: 'CLAIM_FAILED', failure: { status: 404, code: 'code_unavailable' }, now: 0 });
  assert.equal(s.phase, 'error');
  assert.equal(s.message, 'That code isn’t active. Check the lens and type it again.');
  assert.equal(s.code, '000000');

  s = r(checking(), { type: 'CLAIM_FAILED', failure: { status: 429, code: 'too_many_attempts' }, now: 1000 });
  assert.equal(s.errorAction, 'cooldown');
  assert.equal(s.cooldownUntil, 61_000);
  assert.equal(canSubmit(s, { now: 30_000, online: true }), false);
  // Typing doesn't clear a cooldown early.
  s = r(s, { type: 'INPUT', value: '12' });
  assert.equal(s.phase, 'error');
  s = r(s, { type: 'TICK', now: 61_000 });
  assert.equal(s.phase, 'idle');
  assert.equal(canSubmit(s, { now: 61_000, online: true }), true);

  s = r(checking(), { type: 'CLAIM_FAILED', failure: { network: true }, now: 0 });
  assert.equal(s.errorAction, 'retry');
});

test('cannot submit twice while checking or waiting', () => {
  const w = waiting(0);
  assert.equal(r(w, { type: 'SUBMIT', now: 1, online: true, devices: [] }), w);
  assert.equal(r(w, { type: 'INPUT', value: '999999' }), w);
  assert.equal(canSubmit(w, { now: 1, online: true }), false);
});

test('stray events in the wrong phase are ignored', () => {
  const s = initialPairing();
  assert.equal(r(s, { type: 'CLAIMED', expiresIn: 40, now: 0 }), s);
  assert.equal(r(s, { type: 'DEVICES', devices: [devB], now: 0 }), s);
  assert.equal(r(s, { type: 'CANCEL' }), s);
});

test('missing or silly expiresIn falls back to the 60 s code life', () => {
  let s = r(initialPairing(), { type: 'INPUT', value: '481207' });
  s = r(s, { type: 'SUBMIT', now: 0, online: true, devices: [] });
  assert.equal(r(s, { type: 'CLAIMED', expiresIn: NaN, now: 0 }).left, 60);
  assert.equal(r(s, { type: 'CLAIMED', expiresIn: 0, now: 0 }).left, 0);
  assert.equal(r(s, { type: 'CLAIMED', expiresIn: -5, now: 0 }).left, 60);
  assert.equal(r(s, { type: 'CLAIMED', expiresIn: 99999, now: 0 }).left, 600);
});

test('after Cancel the page keeps a slow check until the code changes', () => {
  let s = waiting(0, 48);
  s = r(s, { type: 'CANCEL', now: 5000 }, { graceMs: 2000 });
  assert.equal(s.cancelledUntil, 48_000 + 2000);
  assert.equal(shouldWatchCancelled(s, 10_000), true);
  assert.equal(shouldWatchCancelled(s, 50_000), false);
  // Cancelled while still checking: the code's normal life from now.
  let c = r(r(initialPairing(), { type: 'INPUT', value: '481207' }), { type: 'SUBMIT', now: 0, online: true, devices: [] });
  c = r(c, { type: 'CANCEL', now: 1000 }, { graceMs: 2000 });
  assert.equal(c.cancelledUntil, 1000 + 60_000 + 2000);
  // Typing a new code stops watching the old one.
  s = r(s, { type: 'INPUT', value: '1' });
  assert.equal(shouldWatchCancelled(s, 10_000), false);
});
