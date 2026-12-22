import test from 'node:test';
import assert from 'node:assert/strict';
import { normaliseCode, isCompleteCode, shortDeviceId } from '../lib/code.js';

test('normalises spaces, hyphens, dots and pasted text', () => {
  assert.equal(normaliseCode('481 207'), '481207');
  assert.equal(normaliseCode('481-207'), '481207');
  assert.equal(normaliseCode('481.207'), '481207');
  assert.equal(normaliseCode(' 4 8 1 2 0 7 '), '481207');
  assert.equal(normaliseCode('Code: 481207'), '481207');
  assert.equal(normaliseCode('481 207'), '481207');
});

test('caps at six digits and keeps partial input', () => {
  assert.equal(normaliseCode('4812079'), '481207');
  assert.equal(normaliseCode('48'), '48');
  assert.equal(normaliseCode(''), '');
  assert.equal(normaliseCode('abc'), '');
});

test('folds full-width and other script digits to ASCII', () => {
  assert.equal(normaliseCode('４８１２０７'), '481207');
  assert.equal(normaliseCode('٤٨١٢٠٧'), '481207');
});

test('non-strings normalise to empty', () => {
  assert.equal(normaliseCode(null), '');
  assert.equal(normaliseCode(481207), '');
  assert.equal(normaliseCode(undefined), '');
});

test('complete code is exactly six ASCII digits', () => {
  assert.equal(isCompleteCode('481207'), true);
  assert.equal(isCompleteCode('48120'), false);
  assert.equal(isCompleteCode('4812070'), false);
  assert.equal(isCompleteCode('48120a'), false);
  assert.equal(isCompleteCode(481207), false);
});

test('short device id is the last four characters', () => {
  assert.equal(shortDeviceId('GS43ULtcZ-iN3t3N'), '3t3N');
  assert.equal(shortDeviceId('abcd'), 'abcd');
  assert.equal(shortDeviceId(''), '—');
  assert.equal(shortDeviceId(undefined), '—');
});
