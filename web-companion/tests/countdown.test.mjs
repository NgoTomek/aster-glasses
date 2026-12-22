import test from 'node:test';
import assert from 'node:assert/strict';
import { secondsLeft, formatCountdown, meterSegmentsOn, isExpiring, spokenCountdown } from '../lib/countdown.js';

test('seconds left rounds up and never goes negative', () => {
  assert.equal(secondsLeft(10_000, 0), 10);
  assert.equal(secondsLeft(10_000, 9_001), 1);
  assert.equal(secondsLeft(10_000, 10_000), 0);
  assert.equal(secondsLeft(10_000, 20_000), 0);
  assert.equal(secondsLeft(NaN, 0), 0);
});

test('countdown is m:ss', () => {
  assert.equal(formatCountdown(48), '0:48');
  assert.equal(formatCountdown(60), '1:00');
  assert.equal(formatCountdown(5), '0:05');
  assert.equal(formatCountdown(0), '0:00');
  assert.equal(formatCountdown(-3), '0:00');
  assert.equal(formatCountdown(125), '2:05');
});

test('meter steps every 10 s across 6 segments', () => {
  assert.equal(meterSegmentsOn(60), 6);
  assert.equal(meterSegmentsOn(51), 6);
  assert.equal(meterSegmentsOn(50), 5);
  assert.equal(meterSegmentsOn(48), 5);
  assert.equal(meterSegmentsOn(11), 2);
  assert.equal(meterSegmentsOn(10), 1);
  assert.equal(meterSegmentsOn(1), 1);
  assert.equal(meterSegmentsOn(0), 0);
  assert.equal(meterSegmentsOn(600), 6);
});

test('expiring under 15 s', () => {
  assert.equal(isExpiring(16), false);
  assert.equal(isExpiring(15), true);
  assert.equal(isExpiring(0), true);
});

test('spoken countdown', () => {
  assert.equal(spokenCountdown(48), '48 seconds');
  assert.equal(spokenCountdown(1), '1 second');
  assert.equal(spokenCountdown(60), '1 minute');
  assert.equal(spokenCountdown(61), '1 minute 1 second');
  assert.equal(spokenCountdown(0), '0 seconds');
});
