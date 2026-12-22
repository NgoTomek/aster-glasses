import test from 'node:test';
import assert from 'node:assert/strict';
import fs from 'node:fs';
import path from 'node:path';
import { fileURLToPath } from 'node:url';
import { COPY, PRIVACY_FACTS, BANNED_WORDS, approveStep, codeAcceptedLine } from '../lib/copy.js';
import { MSG } from '../lib/errors.js';
import { CONFIG } from '../lib/config.js';

const ROOT = path.resolve(path.dirname(fileURLToPath(import.meta.url)), '..');

function strings(value, out = []) {
  if (typeof value === 'string') out.push(value);
  else if (typeof value === 'function') { try { out.push(String(value(2, 5))); } catch { /* ignore */ } }
  else if (value && typeof value === 'object') for (const v of Object.values(value)) strings(v, out);
  return out;
}

test('no banned words in any user-facing string (spec §4.1)', () => {
  const all = [...strings(COPY), ...PRIVACY_FACTS, ...Object.values(MSG),
    approveStep({ approveOnGlasses: false }).text, approveStep({ approveOnGlasses: true }).text,
    codeAcceptedLine({ approveOnGlasses: false }), codeAcceptedLine({ approveOnGlasses: true })];
  for (const s of all) {
    for (const word of BANNED_WORDS) {
      const re = new RegExp(`\\b${word.replace(/[.*+?^${}()|[\]\\]/g, '\\$&')}\\b`, word === word.toUpperCase() ? '' : 'i');
      assert.ok(!re.test(s), `"${s}" contains banned word "${word}"`);
    }
    assert.ok(!s.includes('!'), `no exclamation marks: "${s}"`);
  }
});

test('approval copy follows the glasses-only pairing (G5 on)', () => {
  assert.equal(CONFIG.approveOnGlasses, true);
  assert.equal(approveStep().text, 'Pinch Approve on your glasses.');
  assert.equal(codeAcceptedLine(), 'Now pinch Approve on your glasses.');
  assert.equal(approveStep({ approveOnGlasses: false }).text, 'Approve on your iPhone.');
});

test('the six privacy facts, in order', () => {
  assert.equal(PRIVACY_FACTS.length, 6);
  assert.match(PRIVACY_FACTS[0], /OpenAI/);
  assert.match(PRIVACY_FACTS[5], /lives in this browser/);
});

test('the page never links to Meta AI, never uses a phone mic, loads nothing external', () => {
  const files = ['index.html', 'app.js', 'app.css', ...fs.readdirSync(path.join(ROOT, 'lib')).map((f) => `lib/${f}`)];
  for (const f of files) {
    const text = fs.readFileSync(path.join(ROOT, f), 'utf8').replace(/export const BANNED_WORDS[\s\S]*?\]\);/, '');
    assert.ok(!/meta\.ai|fb-viewapp|facebook\.com/i.test(text), `${f} mentions Meta AI links`);
    assert.ok(!/getUserMedia|MediaRecorder|webkitSpeech|SpeechRecognition/.test(text), `${f} touches the microphone`);
    assert.ok(!/https?:\/\/(?!www\.w3\.org)/.test(text.replace(/\/\/.*$/gm, '')), `${f} references an external URL`);
  }
});

test('CSP: no inline scripts, handlers or eval in the shipped HTML/JS', () => {
  const html = fs.readFileSync(path.join(ROOT, 'index.html'), 'utf8');
  const scripts = [...html.matchAll(/<script\b([^>]*)>([\s\S]*?)<\/script>/g)];
  assert.ok(scripts.length >= 1);
  for (const [, attrs, body] of scripts) {
    assert.match(attrs, /\bsrc="[^"]+"/);
    assert.equal(body.trim(), '');
  }
  assert.ok(!/\son[a-z]+\s*=/i.test(html), 'no inline event handlers');
  const js = ['app.js', ...fs.readdirSync(path.join(ROOT, 'lib')).map((f) => `lib/${f}`)].map((f) => fs.readFileSync(path.join(ROOT, f), 'utf8')).join('\n');
  assert.ok(!/\beval\(|new Function\(/.test(js));
  assert.ok(!/\son(click|input|submit|load|error)=/.test(js), 'no inline handlers in templates');
});

test('row delete names notes made from it that are listed elsewhere', () => {
  assert.equal(COPY.dialogs.deleteOne.also(1), 'This also removes 1 note made from it that is listed elsewhere. Download includes it.');
  assert.equal(COPY.dialogs.deleteOne.also(3), 'This also removes 3 notes made from it that are listed elsewhere. Download includes them.');
});


test('flags after the big round: notes, per-device revoke and approve on glasses on', () => {
  assert.equal(CONFIG.ownerSavedNotes, true);
  assert.equal(CONFIG.perDeviceRevoke, true);
  assert.equal(CONFIG.approveOnGlasses, true);
});

test('pairing lifetime copy never promises permanence', () => {
  assert.equal(COPY.paired.lifetime, 'They stay paired until you disconnect them, or after 30 days unused.');
  assert.ok(!/forever|always|permanent/i.test(COPY.paired.lifetime));
  assert.equal(COPY.dialogs.disconnectOne.title('Glasses …a41f'), 'Disconnect Glasses …a41f?');
  assert.match(COPY.dialogs.disconnectOne.body, /Your other glasses and your saved notes stay\./);
});
