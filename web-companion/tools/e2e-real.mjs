#!/usr/bin/env node
// End-to-end walk-through against a TEMP COPY of the real backend (never production).
//
//   # hosted-mode copy (signed sessions, access code) — see README "Option B"
//   ASTER_DEV_ACCESS_CODE=... python3 tools/dev_backend.py --backend-dir /tmp/copy --port 8799
//   node tools/dev-server.mjs --port 8798 --backend http://127.0.0.1:8799 \
//        --backend-host companion.test --backend-origin https://companion.test
//   # optional: plain local server.py copy on 8796 + dev-server on 8795 (no unlock screen)
//   ASTER_DEV_ACCESS_CODE=... PLAYWRIGHT_DIR=/path/to/playwright \
//     node tools/e2e-real.mjs --shots shots [--local-web 8795 --local-api 8796]
//
// This script plays the glasses/phone itself: it calls /api/pair/start, /poll and
// /approve directly on the loopback backend, then saves a note through the device
// route with the device token it received, and reads, deletes and restores it on
// the page through the owner routes (backend big round, 2026-10-01: G1, G2, G3, G6).
// It also starts a mock dev server on :8797 to drive the notes Delete/Undo UI with
// several notes.
//
// Development only. Never deploy this file.

import http from 'node:http';
import crypto from 'node:crypto';
import { spawn } from 'node:child_process';
import { createRequire } from 'node:module';
import path from 'node:path';
import fs from 'node:fs';
import { fileURLToPath } from 'node:url';

const ROOT = path.resolve(path.dirname(fileURLToPath(import.meta.url)), '..');
const require = createRequire(import.meta.url);
const { chromium } = require(process.env.PLAYWRIGHT_DIR || 'playwright');
const arg = (n, d) => { const i = process.argv.indexOf(`--${n}`); return i > 0 ? process.argv[i + 1] : d; };
const SHOTS = arg('shots', '') ? path.resolve(ROOT, arg('shots')) : '';
const WEB = `http://127.0.0.1:${arg('web', '8798')}`;
const API_PORT = Number(arg('api', '8799'));
const LOCAL_WEB = arg('local-web', '') ? `http://127.0.0.1:${arg('local-web')}` : '';
const LOCAL_API = Number(arg('local-api', '0'));
const MOCK_PORT = 8797;
const MOCK = `http://127.0.0.1:${MOCK_PORT}`;
const MOCK_ACCESS = 'aster-dev-access-code-0000000000000000';
const ACCESS = process.env.ASTER_DEV_ACCESS_CODE;
if (!ACCESS) throw new Error('set ASTER_DEV_ACCESS_CODE to the code the dev backend was started with');
if (SHOTS) fs.mkdirSync(SHOTS, { recursive: true });

const results = [];
let section = '';
const check = (name, ok, detail = '') => {
  const full = section ? `[${section}] ${name}` : name;
  results.push({ name: full, ok: !!ok, detail });
  console.log(`${ok ? 'ok  ' : 'FAIL'} ${full}${detail ? ` — ${detail}` : ''}`);
};
const sleep = (ms) => new Promise((r) => setTimeout(r, ms));
async function waitFor(page, fn, a, timeout = 8000) {
  const end = Date.now() + timeout;
  for (;;) {
    if (await page.evaluate(fn, a)) return true;
    if (Date.now() > end) return false;
    await sleep(100);
  }
}
const shot = async (page, name) => { if (SHOTS) await page.screenshot({ path: path.join(SHOTS, `${name}.png`), fullPage: true }); };

// ---- the glasses/phone, talking straight to the loopback backend
function device(port, hosted) {
  const host = hosted ? 'companion.test' : `127.0.0.1:${port}`;
  const origin = hosted ? 'https://companion.test' : `http://127.0.0.1:${port}`;
  return (method, p, body, extra = {}) => new Promise((resolve, reject) => {
    const data = body === undefined ? null : Buffer.from(JSON.stringify(body));
    const headers = { Host: host, ...extra };
    if (data) Object.assign(headers, { Origin: origin, 'Content-Type': 'application/json', 'Content-Length': String(data.length) });
    const req = http.request({ hostname: '127.0.0.1', port, path: p, method, headers }, (res) => {
      let buf = ''; res.on('data', (c) => { buf += c; });
      res.on('end', () => { let json = null; try { json = JSON.parse(buf); } catch {} resolve({ status: res.statusCode, json }); });
    });
    req.on('error', reject);
    if (data) req.write(data);
    req.end();
  });
}

async function phoneStart(call) {
  const r = await call('POST', '/api/pair/start', {});
  if (r.status !== 200) throw new Error(`pair/start ${r.status} ${JSON.stringify(r.json)}`);
  return { code: r.json.code, secret: r.json.secret, expiresIn: r.json.expiresIn };
}
async function phoneWaitClaim(call, secret, timeout = 15000) {
  const end = Date.now() + timeout;
  while (Date.now() < end) {
    const r = await call('POST', '/api/pair/poll', { secret });
    if (r.status === 200 && r.json?.status === 'awaitingApproval') return true;
    await sleep(500);
  }
  return false;
}

function watch(page) {
  const problems = []; const deviceHeaders = [];
  page.on('console', (m) => { if (m.type() === 'error' && !m.text().startsWith('Failed to load resource')) problems.push(m.text()); });
  page.on('pageerror', (e) => problems.push(String(e)));
  page.on('request', (r) => { if (r.headers()['x-aster-device']) deviceHeaders.push(r.url()); });
  return { problems, deviceHeaders };
}
const noHScroll = (page) => page.evaluate(() => document.documentElement.scrollWidth <= document.documentElement.clientWidth);
const h1 = (page) => page.evaluate(() => document.querySelector('h1')?.textContent ?? '');

// ---- one full pass against the hosted-mode copy
async function hostedPass(browser, { width, height, scheme, first }) {
  const tag = `${width}-${scheme}`;
  section = `real ${tag}`;
  const call = device(API_PORT, true);
  const ctx = await browser.newContext({ viewport: { width, height }, colorScheme: scheme });
  const page = await ctx.newPage();
  const w = watch(page);

  await page.goto(WEB);
  await page.waitForSelector('#access-code');
  check('W1 Unlock your workspace', (await h1(page)) === 'Unlock your workspace');
  const bg = await page.evaluate(() => getComputedStyle(document.body).backgroundColor);
  check(`${scheme} tokens applied`, scheme === 'dark' ? bg === 'rgb(18, 21, 18)' : bg !== 'rgb(18, 21, 18)', bg);
  await shot(page, `${tag}-01-locked`);
  if (first) {
    await page.fill('#access-code', 'not-the-code');
    await page.click('#unlock-button');
    check('wrong access code → spec error', await waitFor(page, () => document.getElementById('access-error')?.textContent.includes('didn’t work')));
    await shot(page, `${tag}-01b-wrong-code`);
  }
  await page.fill('#access-code', ACCESS);
  await page.click('#unlock-button');
  check('unlock → W2 Pair your glasses', await waitFor(page, () => document.querySelector('h1')?.textContent === 'Pair your glasses' && !!document.getElementById('code')));
  check('Lock button shown when unlocked', !!(await page.$('#lock-button')));
  check('saved notes count from the owner route', await waitFor(page, () => /\d of 5/.test(document.querySelector('a.row[href="#notes"]')?.textContent ?? '')));
  check('no model name on the page', !/gpt|openai/i.test(await page.textContent('body')));
  check('no horizontal scroll (W2)', await noHScroll(page));
  await shot(page, `${tag}-02-unpaired`);

  if (first) {
    await page.fill('#code', '000000');
    check('unknown code → "That code isn’t active"', await waitFor(page, () => document.getElementById('pair-status')?.textContent.includes('That code isn’t active')));
    await shot(page, `${tag}-02b-inactive-code`);
    await page.fill('#code', '');
  }

  // glasses show a code; owner types it as "123 456"
  const { code, secret, expiresIn } = await phoneStart(call);
  check('device /api/pair/start gives a 6-digit code', /^\d{6}$/.test(code) && expiresIn > 0, `expiresIn ${expiresIn}`);
  await page.fill('#code', `${code.slice(0, 3)} ${code.slice(3)}`);
  check('code auto-submits; countdown + Cancel only', await waitFor(page, () => !!document.getElementById('countdown') && !!document.getElementById('pair-cancel') && !document.getElementById('connect')));
  check('countdown reads "Code changes in m:ss"', /Code changes in \d:\d\d/.test(await page.textContent('#countdown')));
  check('focus on Cancel after the code is accepted; countdown outside the live region', await page.evaluate(() => document.activeElement?.id === 'pair-cancel' && !document.querySelector('#pair-status #countdown')));
  await shot(page, `${tag}-03-waiting`);
  check('device sees the claim (awaitingApproval)', await phoneWaitClaim(call, secret));
  const approved = await call('POST', '/api/pair/approve', { secret, approved: true });
  check('device /api/pair/approve → paired + device token', approved.status === 200 && approved.json?.status === 'paired' && !!approved.json?.deviceToken);
  const token = approved.json?.deviceToken;
  check('page → Glasses connected.', await waitFor(page, () => document.querySelector('h1')?.textContent === 'Glasses connected.', null, 8000), await h1(page));
  const main = await page.textContent('main');
  check('status line Glasses paired.', main.includes('Glasses paired.'));
  check('device row "Glasses …xxxx" and a real "Last seen today, hh:mm"', /Glasses …\S{4}/.test(main) && /Last seen today, \d\d:\d\d/.test(main), main.replace(/\s+/g, ' ').slice(0, 160));
  check('lifetime line: until you disconnect, or 30 days unused', main.includes('or after 30 days unused.'));
  check('one pair of glasses: no per-row Disconnect', (await page.$$('[data-action="disconnect-one"]')).length === 0);
  check('no filled button on paired home', (await page.$$('.primary')).length === 0);
  check('no horizontal scroll (W4)', await noHScroll(page));
  await shot(page, `${tag}-04-paired`);

  // a note saved by the glasses through the device route
  const dev = { 'X-Aster-Device': token };
  const saved = await call('POST', '/api/device/assistant/save', { requestId: crypto.randomUUID(), title: 'Call Sam back', text: 'About the Friday demo.' }, dev);
  check('device save route stores a note', saved.status === 200 && saved.json?.saved?.length >= 1, `status ${saved.status}`);
  const listed = await call('GET', '/api/device/assistant', undefined, dev);
  check('device list shows it', listed.status === 200 && listed.json?.saved?.some((n) => n.title === 'Call Sam back'));

  // reload: still unlocked and paired
  await page.reload();
  check('reload keeps the session and shows paired', await waitFor(page, () => document.querySelector('h1')?.textContent === 'Glasses connected.'));
  check('home counts the note through the owner route', await waitFor(page, () => /[1-5] of 5/.test(document.querySelector('a.row[href="#notes"]')?.textContent ?? '')));
  await page.click('a[href="#notes"]');
  check('Saved notes screen lists the glasses\' note', await waitFor(page, () => document.querySelector('main')?.textContent.includes('Call Sam back')));
  check('the note shows the day it was saved (G2)', /\d{1,2} [A-Z][a-z]{2}/.test(await page.textContent('[data-k]')));
  await shot(page, `${tag}-05-notes`);

  // delete + undo on the page, through the owner routes
  const id = saved.json?.id;
  await page.click(`[data-action="note-delete"][data-id="${id}"]`);
  check('page Delete → Undo with focus', await waitFor(page, () => document.activeElement?.id === 'note-undo'));
  const gone = await call('GET', '/api/device/assistant', undefined, dev);
  check('the glasses no longer see the deleted note', gone.status === 200 && !gone.json?.saved?.some((n) => n.id === id));
  await page.click('#note-undo');
  check('page Undo → Note restored.', await waitFor(page, () => document.querySelector('main').textContent.includes('Note restored.')));
  const back = await call('GET', '/api/device/assistant', undefined, dev);
  check('the glasses see it again', back.status === 200 && back.json?.saved?.some((n) => n.id === id));
  await page.click('[data-action="back"]');
  await waitFor(page, () => document.querySelector('h1')?.textContent === 'Glasses connected.');

  // a second pair of glasses, then disconnect just that one
  const second = await phoneStart(call);
  await page.click('[data-action="pair-open"]');
  await page.fill('#code', second.code);
  check('second code claimed', await phoneWaitClaim(call, second.secret));
  const approved2 = await call('POST', '/api/pair/approve', { secret: second.secret, approved: true, name: 'Spare pair' });
  check('second approval with a name', approved2.status === 200 && approved2.json?.status === 'paired');
  check('page → 2 glasses connected.', await waitFor(page, () => document.querySelector('h1')?.textContent === '2 glasses connected.', null, 8000), await h1(page));
  check('the second pair shows its name', (await page.textContent('main')).includes('Spare pair'));
  await page.click(`[data-action="disconnect-one"][data-id="${approved2.json?.deviceId}"]`);
  check('per-device confirm names it', (await page.textContent('#dialog-title')) === 'Disconnect Spare pair?');
  await page.click('#dialog-ok');
  check('back to one pair of glasses', await waitFor(page, () => document.querySelector('h1')?.textContent === 'Glasses connected.' && !document.querySelector('main').textContent.includes('Spare pair')));
  const spare = await call('GET', '/api/device/assistant', undefined, { 'X-Aster-Device': approved2.json?.deviceToken });
  check('the disconnected pair is refused', spare.status === 401, `${spare.status}`);
  const kept = await call('GET', '/api/device/assistant', undefined, dev);
  check('the other pair still works and keeps its notes', kept.status === 200 && kept.json?.saved?.some((n) => n.id === id));

  // disconnect all
  await page.click('#disconnect');
  check('confirm opens with Cancel focused', await page.evaluate(() => document.getElementById('dialog').open && document.activeElement?.id === 'dialog-cancel'));
  check('confirm says saved notes stay', (await page.textContent('#dialog')).includes('Your saved notes stay.'));
  await shot(page, `${tag}-06-disconnect-confirm`);
  await page.click('#dialog-ok');
  check('disconnect → W2 with "Glasses disconnected."', await waitFor(page, () => document.querySelector('h1')?.textContent === 'Pair your glasses' && document.querySelector('main').textContent.includes('Glasses disconnected.')));
  await shot(page, `${tag}-07-disconnected`);
  const after = await call('GET', '/api/device/assistant', undefined, dev);
  check('glasses are refused after disconnect', after.status === 401, `${after.status} ${after.json?.error?.code}`);

  // lock
  await page.click('#lock-button');
  check('Lock → W1 and tab session cleared', await waitFor(page, () => !!document.getElementById('access-code') && sessionStorage.getItem('aster.companion-session.v1') === null));
  await shot(page, `${tag}-08-locked-again`);

  check('page never sent X-Aster-Device', w.deviceHeaders.length === 0, w.deviceHeaders.join(', '));
  check('no console errors / CSP violations', w.problems.length === 0, w.problems.join(' | '));
  await ctx.close();
}

// ---- notes Delete/Undo UI against the mock (several notes)
async function notesFlagPass(browser, { width, height, scheme }) {
  const tag = `${width}-${scheme}`;
  section = `mock+ownerSavedNotes ${tag}`;
  const ctx = await browser.newContext({ viewport: { width, height }, colorScheme: scheme });
  const page = await ctx.newPage();
  const w = watch(page);
  await page.goto(MOCK);
  await page.fill('#access-code', MOCK_ACCESS);
  await page.click('#unlock-button');
  await page.waitForSelector('#code');
  await fetch(`${MOCK}/__mock/add-note`, { method: 'POST' });
  await fetch(`${MOCK}/__mock/add-note`, { method: 'POST' });
  await page.click('a[href="#notes"]');
  check('notes list renders', await waitFor(page, () => document.querySelectorAll('[data-action="note-delete"]').length >= 2));
  const before = (await page.textContent('main')).match(/(\d) of 5/)?.[1];
  await shot(page, `${tag}-09-notes-list-flag`);
  await page.click('[data-action="note-delete"]');
  check('Delete → Undo bar with focus', await waitFor(page, () => document.activeElement?.id === 'note-undo'));
  check('count drops by one', (await page.textContent('main')).includes(`${Number(before) - 1} of 5`));
  await shot(page, `${tag}-10-notes-undo-flag`);
  await page.click('#note-undo');
  check('Undo → Note restored.', await waitFor(page, () => document.querySelector('main').textContent.includes('Note restored.')));
  check('count back', (await page.textContent('main')).includes(`${before} of 5`));
  check('no horizontal scroll (W5)', await noHScroll(page));
  await shot(page, `${tag}-11-notes-restored-flag`);
  check('no console errors / CSP violations', w.problems.length === 0, w.problems.join(' | '));
  await ctx.close();
}

// ---- plain local server.py (non-hosted): no unlock screen, pairing still works
async function localPass(browser) {
  section = 'local server.py 390-light';
  const call = device(LOCAL_API, false);
  const ctx = await browser.newContext({ viewport: { width: 390, height: 844 } });
  const page = await ctx.newPage();
  const w = watch(page);
  await page.goto(LOCAL_WEB);
  check('local mode opens straight to pairing', await waitFor(page, () => document.querySelector('h1')?.textContent === 'Pair your glasses'));
  check('no Lock button in local mode', !(await page.$('#lock-button')));
  const { code, secret } = await phoneStart(call);
  await page.fill('#code', code);
  check('device sees the claim', await phoneWaitClaim(call, secret));
  const ap = await call('POST', '/api/pair/approve', { secret, approved: true });
  check('approve ok', ap.status === 200 && ap.json?.status === 'paired');
  check('page → Glasses connected.', await waitFor(page, () => document.querySelector('h1')?.textContent === 'Glasses connected.'));
  await shot(page, '390-light-12-local-paired');
  await page.click('#disconnect'); await page.click('#dialog-ok');
  check('disconnect → Pair your glasses', await waitFor(page, () => document.querySelector('h1')?.textContent === 'Pair your glasses'));
  check('no console errors / CSP violations', w.problems.length === 0, w.problems.join(' | '));
  await ctx.close();
}

async function run() {
  // The mock uses its own default access code: don't hand it the real copy's code.
  const mockEnv = { ...process.env }; delete mockEnv.ASTER_DEV_ACCESS_CODE;
  const mockArgs = ['tools/dev-server.mjs', '--port', String(MOCK_PORT)];
  if (process.env.ASTER_E2E_HOSTING) mockArgs.push('--hosting', process.env.ASTER_E2E_HOSTING);
  const mock = spawn(process.execPath, mockArgs, { cwd: ROOT, stdio: 'ignore', env: mockEnv });
  await sleep(700);
  const browser = await chromium.launch();
  const matrix = [
    { width: 390, height: 844, scheme: 'light', first: true },
    { width: 390, height: 844, scheme: 'dark' },
    { width: 1440, height: 900, scheme: 'light' },
    { width: 1440, height: 900, scheme: 'dark' },
  ];
  try {
    for (const m of matrix) {
      try { await hostedPass(browser, m); } catch (e) { check('pass crashed', false, String(e).split('\n')[0]); }
    }
    for (const m of matrix) {
      try { await notesFlagPass(browser, m); } catch (e) { check('pass crashed', false, String(e).split('\n')[0]); }
    }
    if (LOCAL_WEB && LOCAL_API) {
      try { await localPass(browser); } catch (e) { check('pass crashed', false, String(e).split('\n')[0]); }
    }
  } finally {
    await browser.close();
    mock.kill();
  }
  const failed = results.filter((r) => !r.ok);
  console.log(`\n${results.length - failed.length}/${results.length} checks passed`);
  if (SHOTS) fs.writeFileSync(path.join(SHOTS, 'results.json'), JSON.stringify(results, null, 2));
  process.exit(failed.length ? 1 : 0);
}

run().catch((e) => { console.error(e); process.exit(1); });
