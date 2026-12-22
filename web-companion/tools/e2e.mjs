#!/usr/bin/env node
// Optional browser walk-through against the MOCK dev server (never production).
// Needs Playwright, which this project does not depend on:
//   PLAYWRIGHT_DIR=/path/to/node_modules/playwright node tools/e2e.mjs [--shots dir]
// It starts two dev servers itself: :8791 mocks the deployed API from before the backend big round
// (--legacy-api: no lastSeen, no owner notes routes), :8792 mocks the new one (notes, last seen,
// per-device Disconnect). :8793 mocks the memory v2 backend with CONFIG.ownerMemory on (MEMORY_SPEC §7.5).

import { spawn } from 'node:child_process';
import { createRequire } from 'node:module';
import path from 'node:path';
import fs from 'node:fs';
import { fileURLToPath } from 'node:url';

const ROOT = path.resolve(path.dirname(fileURLToPath(import.meta.url)), '..');
const require = createRequire(import.meta.url);
const { chromium } = require(process.env.PLAYWRIGHT_DIR || 'playwright');
const shotsArg = process.argv.indexOf('--shots');
const SHOTS = shotsArg > 0 ? process.argv[shotsArg + 1] : '';
const ACCESS = 'aster-dev-access-code-0000000000000000';

const results = [];
const check = (name, ok, detail = '') => { results.push({ name, ok, detail }); console.log(`${ok ? 'ok  ' : 'FAIL'} ${name}${detail ? ` — ${detail}` : ''}`); };
const sleep = (ms) => new Promise((r) => setTimeout(r, ms));
// page.waitForFunction polls with eval, which this page's CSP (correctly) refuses.
async function waitFor(page, fn, arg, timeout = 5000) {
  const end = Date.now() + timeout;
  for (;;) {
    if (await page.evaluate(fn, arg)) return true;
    if (Date.now() > end) throw new Error(`waitFor timed out: ${fn}`);
    await sleep(100);
  }
}

function startServer(port, flags, extra = []) {
  const args = ['tools/dev-server.mjs', '--port', String(port), ...extra];
  if (flags) args.push('--flags', flags);
  // ASTER_E2E_HOSTING=hosting: serve the assembled hosting/public with hosting/firebase.json's headers.
  if (process.env.ASTER_E2E_HOSTING) args.push('--hosting', process.env.ASTER_E2E_HOSTING);
  const child = spawn(process.execPath, args, { cwd: ROOT, stdio: 'ignore' });
  return child;
}

async function mock(base, p) { return (await fetch(`${base}/__mock/${p}`, { method: 'POST' })).json(); }

async function seedLegacy(page) {
  await page.evaluate(async () => {
    await new Promise((resolve, reject) => {
      const req = indexedDB.open('aster-personal-assistant-v1', 1);
      req.onupgradeneeded = () => {
        const db = req.result;
        for (const n of ['sessions', 'clips', 'memories', 'settings']) db.createObjectStore(n, { keyPath: 'id' });
        db.createObjectStore('chunks', { keyPath: 'id', autoIncrement: true }).createIndex('clipId', 'clipId');
      };
      req.onsuccess = () => {
        const db = req.result;
        const tx = db.transaction(['sessions', 'clips', 'memories', 'settings', 'chunks'], 'readwrite');
        tx.objectStore('sessions').put({ id: 's1', title: 'Product sync', kind: 'meeting', createdAt: '2026-09-12T10:00:00Z', transcript: 'hello' });
        tx.objectStore('clips').put({ id: 'c1', sessionId: 's1', createdAt: '2026-09-12T10:00:00Z', status: 'saved', blob: new Blob([new Uint8Array([1, 2, 3, 4])], { type: 'audio/webm' }), mimeType: 'audio/webm', durationMs: 24 * 60_000 });
        tx.objectStore('clips').put({ id: 'c2', sessionId: 's1', createdAt: '2026-09-12T10:30:00Z', status: 'recording', mimeType: 'audio/webm', durationMs: null });
        tx.objectStore('chunks').add({ clipId: 'c2', blob: new Blob([new Uint8Array([5, 6])], { type: 'audio/webm' }) });
        tx.objectStore('memories').put({ id: 'm1', title: 'Loose note', text: 'Remember the milk', createdAt: '2026-09-03T09:00:00Z' });
        tx.objectStore('settings').put({ id: 'preferences', speed: 'quick' });
        // Findings round 2: a research note from s1, a note copied from it (listed under Older notes),
        // a surviving brief linking to it, the earlier page's undo copy of it, and a content setting.
        tx.objectStore('memories').put({ id: 'r1', kind: 'research', sessionId: 's1', title: 'Research', text: 'Answer', createdAt: '2026-09-12T11:00:00Z' });
        tx.objectStore('memories').put({ id: 'd1', title: 'Copied from research', relatedMemoryIds: ['r1'], createdAt: '2026-09-13T09:00:00Z' });
        tx.objectStore('memories').put({ id: 'b1', kind: 'meeting-brief', title: 'Brief', createdAt: '2026-09-14T09:00:00Z', brief: { reviewed: true, items: [{ id: 'i1', researchLinks: [{ researchId: 'r1' }, { researchId: 'keep' }] }] } });
        tx.objectStore('settings').put({ id: 'last-glasses-undo', before: { id: 'r1', text: 'Answer' }, after: { id: 'r1', text: 'Answer v2' } });
        tx.objectStore('settings').put({ id: 'draft-context', text: 'Leftover text' });
        tx.oncomplete = () => { db.close(); resolve(); };
        tx.onerror = () => reject(tx.error);
      };
      req.onerror = () => reject(req.error);
    });
  });
}

async function legacyRecord(page, store, id) {
  return page.evaluate(([store, id]) => new Promise((resolve) => {
    const req = indexedDB.open('aster-personal-assistant-v1', 1);
    req.onsuccess = () => {
      const db = req.result;
      const g = db.transaction([store], 'readonly').objectStore(store).get(id);
      g.onsuccess = () => { db.close(); resolve(g.result ?? null); };
    };
  }), [store, id]);
}

async function noHorizontalScroll(page) {
  return page.evaluate(() => document.documentElement.scrollWidth <= document.documentElement.clientWidth);
}

async function run() {
  // ASTER_E2E_PORT_BASE moves the three servers (default 8791-8793) when those ports are taken.
  const P = Number(process.env.ASTER_E2E_PORT_BASE || 8791);
  const A = `http://127.0.0.1:${P}`, B = `http://127.0.0.1:${P + 1}`;
  const C = `http://127.0.0.1:${P + 2}`;
  const s1 = startServer(P, '', ['--legacy-api']), s2 = startServer(P + 1), s3 = startServer(P + 2, 'ownerMemory');
  await sleep(700);
  const browser = await chromium.launch();
  try {
    const ctx = await browser.newContext({ viewport: { width: 390, height: 844 }, acceptDownloads: true });
    const page = await ctx.newPage();
    const problems = [];
    page.on('console', (m) => { if (m.type() === 'error' && !m.text().startsWith('Failed to load resource')) problems.push(m.text()); });
    page.on('pageerror', (e) => problems.push(String(e)));

    // ---- W1
    await page.goto(A);
    await seedLegacy(page);
    await page.evaluate(() => localStorage.setItem('aster-companion-enabled-v1', '1'));
    await page.reload();
    await page.waitForSelector('#access-code');
    check('W1 shows Unlock your workspace', (await page.textContent('h1')) === 'Unlock your workspace');
    check('W1 focus starts in the access code field', await page.evaluate(() => document.activeElement?.id === 'access-code'));
    check('no Lock button while locked', (await page.$('#lock-button')) === null);
    await page.click('#unlock-button');
    check('empty code is explained', (await page.textContent('#access-error')).includes('Type your access code'));
    await page.fill('#access-code', 'wrong-code');
    await page.click('#unlock-button');
    await waitFor(page, () => document.getElementById('access-error')?.textContent.includes('didn’t work'), null);
    check('wrong code shows the spec error', true);
    await page.click('[data-action="toggle-show"]');
    check('Show reveals the code', (await page.getAttribute('#access-code', 'type')) === 'text');
    await page.fill('#access-code', ACCESS);
    await page.press('#access-code', 'Enter');

    // ---- W2
    await page.waitForSelector('#code');
    check('W2 after unlock: Pair your glasses', (await page.textContent('h1')) === 'Pair your glasses');
    check('focus goes to the code field', await page.evaluate(() => document.activeElement?.id === 'code'));
    check('copy gate: Pinch Approve on your glasses', (await page.textContent('.steps')).includes('Pinch Approve on your glasses.'));
    check('one filled button on W2', (await page.$$('.primary')).length === 1);
    await waitFor(page, () => document.querySelector('a.row[href="#notes"]')?.textContent.includes('—'), null);
    check('older server: saved notes count is a dash (no owner notes route)', (await page.textContent('main')).includes('—'));
    await page.waitForSelector('a[href="#archive"]');
    check('archive row appears when old data exists', true);
    check('no meta.ai link anywhere', !(await page.content()).includes('meta.ai'));
    if (SHOTS) await page.screenshot({ path: `${SHOTS}/390-w2-unpaired.png`, fullPage: true });

    // wrong code
    await page.fill('#code', '000000');
    await page.waitForSelector('#pair-status .status.bad');
    check('inactive code message', (await page.textContent('#pair-status')).includes('That code isn’t active'));

    // ---- W3 waiting with paste normalisation and auto-submit
    let { code } = await mock(A, 'start');
    await page.fill('#code', '');
    await page.focus('#code');
    await page.evaluate((c) => {
      const dt = new DataTransfer(); dt.setData('text', `${c.slice(0, 3)}-${c.slice(3)}`);
      document.getElementById('code').dispatchEvent(new ClipboardEvent('paste', { clipboardData: dt, bubbles: true, cancelable: true }));
    }, code);
    await page.waitForSelector('#countdown');
    check('pasted "123-456" auto-submits and waits', (await page.textContent('#pair-status')).includes('Code accepted.'));
    check('Connect removed while waiting; Cancel shown', (await page.$('#connect')) === null && (await page.$('#pair-cancel')) !== null);
    check('countdown reads Code changes in', /Code changes in (0:[0-5]\d|1:00)/.test(await page.textContent('#countdown')));
    check('focus moves to Cancel when the code is accepted (not <body>)', await page.evaluate(() => document.activeElement?.id === 'pair-cancel'));
    check('countdown sits outside the polite live region, aria-live off', await page.evaluate(() => !document.querySelector('#pair-status #countdown') && document.getElementById('countdown')?.getAttribute('aria-live') === 'off'));
    check('waiting dot breathes at first', await page.evaluate(() => document.getElementById('wait-dot')?.classList.contains('wait')));
    await sleep(10_500);
    check('waiting dot stops breathing after 3 cycles despite re-renders', await page.evaluate(() => { const d = document.getElementById('wait-dot'); return d && !d.classList.contains('wait'); }));
    if (SHOTS) await page.screenshot({ path: `${SHOTS}/390-w3-waiting.png`, fullPage: true });
    await mock(A, 'approve');
    await page.waitForSelector('h1.state', { timeout: 6000 });
    check('approval → Glasses connected.', (await page.textContent('h1')) === 'Glasses connected.');
    check('focus on the paired heading', await page.evaluate(() => document.activeElement?.id === 'view-title'));
    check('status line Glasses paired.', (await page.textContent('main')).includes('Glasses paired.'));
    check('no filled button on paired home', (await page.$$('.primary')).length === 0);
    check('Last seen — without evidence', (await page.textContent('.fact')).includes('Last seen —'));
    check('device row Glasses …', /Glasses …\S{4}/.test(await page.textContent('main')));
    check('footer Privacy hidden on paired home', (await page.textContent('#footer')).trim() === '');
    if (SHOTS) await page.screenshot({ path: `${SHOTS}/390-w4-paired.png`, fullPage: true });

    // ---- pair more + decline → not approved in time (short code life)
    await page.click('[data-action="pair-open"]');
    check('Pair more glasses card opens with focus in the field', await page.evaluate(() => document.activeElement?.id === 'code'));
    ({ code } = await mock(A, 'start?ttl=3'));
    await page.fill('#code', code);
    await page.waitForSelector('#countdown');
    await mock(A, 'decline');
    await page.waitForSelector('#pair-again', { timeout: 9000 });
    check('declined looks like expiry: Not approved in time', (await page.textContent('#pair-status')).includes('Not approved in time'));
    check('Try again is the primary and has focus', await page.evaluate(() => document.activeElement?.id === 'pair-again'));
    await page.click('#pair-again');
    check('Try again clears and focuses the field', await page.evaluate(() => document.activeElement?.id === 'code' && document.getElementById('code').value === ''));
    await page.click('#pair-close');

    // ---- cancel
    ({ code } = await mock(A, 'start'));
    await page.click('[data-action="pair-open"]');
    await page.fill('#code', code);
    await page.waitForSelector('#pair-cancel');
    await page.click('#pair-cancel');
    check('cancel says the code still works', (await page.textContent('#pair-card')).includes('Stopped watching here'));
    await mock(A, 'approve');
    // No visibilitychange or focus event: the slow check after Cancel picks it up on its own.
    await waitFor(page, () => document.querySelector('h1')?.textContent === '2 glasses connected.', null, 7000);
    check('a late approval after cancel shows normally (slow check, tab stays visible)', (await page.textContent('main')).includes('Glasses paired.') && !(await page.$('#pair-card')));

    // ---- a 5xx on claim puts focus on Try again
    await page.route('**/api/pair/claim', (route) => route.fulfill({ status: 503, contentType: 'application/json', body: JSON.stringify({ error: { code: 'connection_unavailable', message: 'x' } }) }));
    await page.click('[data-action="pair-open"]');
    await page.fill('#code', '135790');
    await page.waitForSelector('#pair-retry');
    check('a failed claim (503) moves focus to Try again', await page.evaluate(() => document.activeElement?.id === 'pair-retry'));
    await page.unroute('**/api/pair/claim');
    await page.click('#pair-close');
    await page.keyboard.press('Tab');
    await page.evaluate(() => document.querySelector('a.row[href="#notes"]')?.focus());
    const ring = await page.evaluate(() => { const r = document.querySelector('a.row[href="#notes"]'); const cs = getComputedStyle(r); return [r.matches(':focus-visible') || document.activeElement === r, cs.outlineOffset]; });
    check('row focus ring is drawn inside the group (offset -3px)', ring[0] && ring[1] === '-3px', ring.join(' '));
    if (SHOTS) await page.screenshot({ path: `${SHOTS}/390-focus-row.png`, fullPage: true });

    // ---- privacy
    await page.click('a[href="#privacy"]');
    await waitFor(page, () => document.querySelector('h1')?.textContent === 'Privacy', null);
    check('privacy lists six facts', (await page.$$('.facts li')).length === 6);
    check('privacy shows Version 2026.10', (await page.textContent('main')).includes('Version 2026.10'));
    await page.click('[data-action="back"]');
    await page.waitForSelector('h1.state');

    // ---- archive
    await page.click('a[href="#archive"]');
    await waitFor(page, () => document.querySelector('h1')?.textContent === 'Older notes and recordings', null);
    const rows = await page.$$eval('main .group li .lbl', (els) => els.map((e) => e.textContent));
    check('archive rows from old data', rows.includes('Product sync') && rows.includes('Older notes'), rows.join(', '));
    const [one] = await Promise.all([page.waitForEvent('download'), page.click('[data-action="archive-download"][data-id="s1"]')]);
    const oneZip = fs.readFileSync(await one.path()).toString('latin1');
    check('one row\'s download includes notes made from it that are listed elsewhere', oneZip.includes('"id": "d1"') && oneZip.includes('"id": "r1"'));
    const [download] = await Promise.all([page.waitForEvent('download'), page.click('#archive-all')]);
    const saved = await download.path();
    const zip = fs.readFileSync(saved);
    check('download everything gives a .zip', /^aster-archive-\d{4}-\d{2}-\d{2}\.zip$/.test(download.suggestedFilename()) && zip.readUInt32LE(0) === 0x04034b50, download.suggestedFilename());
    check('zip has the JSON and both recordings (one rebuilt from chunks)', zip.includes(Buffer.from('aster-archive.json')) && zip.includes(Buffer.from('audio/c1.webm')) && zip.includes(Buffer.from('audio/c2.webm')));
    if (SHOTS) await page.screenshot({ path: `${SHOTS}/390-w6-archive.png`, fullPage: true });
    await page.click('[data-action="archive-delete"][data-id="s1"]');
    check('row delete asks first, Cancel focused', await page.evaluate(() => document.getElementById('dialog').open && document.activeElement?.id === 'dialog-cancel'));
    check('row delete names the note made from it that is listed elsewhere', (await page.textContent('#dialog-body')).includes('also removes 1 note made from it'), await page.textContent('#dialog-body'));
    await page.click('#dialog-ok');
    try { await waitFor(page, () => !document.querySelector('[data-id="s1"]'), null); } catch (e) { console.log('STATUS', await page.textContent('#archive-status'), problems, await page.evaluate(() => [document.getElementById('dialog').returnValue, document.getElementById('dialog').open])); throw e; }
    check('row delete removes the meeting', true);
    check('row delete removes the earlier page\'s undo copy of its note', (await legacyRecord(page, 'settings', 'last-glasses-undo')) === null);
    check('row delete removes the copied note', (await legacyRecord(page, 'memories', 'd1')) === null);
    const brief = await legacyRecord(page, 'memories', 'b1');
    check('surviving brief keeps no research link to a deleted note', JSON.stringify(brief?.brief?.items?.[0]?.researchLinks) === JSON.stringify([{ researchId: 'keep' }]), JSON.stringify(brief?.brief));
    // Delete the last row: the content setting keeps the archive (and Delete everything) reachable.
    await page.click('[data-action="archive-delete"][data-id="__loose-notes__"]');
    await page.click('#dialog-ok');
    await waitFor(page, () => !document.querySelector('[data-action="archive-delete"]'), null);
    check('after the last row: residual line and Delete everything still shown', (await page.textContent('main')).includes('Some saved settings') && (await page.$('#archive-wipe')) !== null);
    if (SHOTS) await page.screenshot({ path: `${SHOTS}/390-w6-residual.png`, fullPage: true });
    await page.click('[data-action="back"]');
    await page.waitForSelector('h1.state');
    check('home still lists Older notes and recordings while data remains', (await page.$('a[href="#archive"]')) !== null);
    await page.click('a[href="#archive"]');
    await page.waitForSelector('#archive-wipe');
    // Another tab holds the database open: the delete waits instead of failing.
    const holder = await ctx.newPage();
    await holder.goto(`${A}/__mock/`);
    await holder.evaluate(() => new Promise((resolve) => { const r = indexedDB.open('aster-personal-assistant-v1', 1); r.onsuccess = () => { globalThis.__held = r.result; resolve(); }; }));
    await page.click('#archive-wipe');
    await page.keyboard.press('Escape');
    check('Esc cancels the confirm', await page.evaluate(() => !document.getElementById('dialog').open));
    await page.click('#archive-wipe');
    await page.click('#dialog-ok');
    await waitFor(page, () => document.getElementById('archive-status')?.textContent.includes('Close other Aster tabs to finish deleting'), null);
    check('blocked delete says to close other tabs and keeps waiting', true);
    check('legacy on/off key removed even while blocked', await page.evaluate(() => localStorage.getItem('aster-companion-enabled-v1') === null));
    await holder.close();
    await page.waitForSelector('h1.state');
    check('closing the other tab finishes the delete and returns home', (await page.textContent('main')).includes('were deleted from this browser'));
    check('delete everything returns home without the archive row', (await page.$('a[href="#archive"]')) === null);
    check('workspace key survives delete everything', await page.evaluate(() => /^[a-f0-9]{64}$/.test(localStorage.getItem('aster.pairing-owner.v1') || '')));
    check('old database is gone', await page.evaluate(async () => !(await indexedDB.databases()).some((d) => d.name === 'aster-personal-assistant-v1')));

    // ---- offline
    await ctx.setOffline(true);
    await page.waitForSelector('.offline');
    check('offline banner', (await page.textContent('.offline')).includes('You’re offline.'));
    check('offline line lives in one persistent status region', await page.evaluate(() => { const s = document.getElementById('offline-slot'); return s.getAttribute('role') === 'status' && !s.querySelector('[role="status"]'); }));
    check('Disconnect disabled with a reason', await page.evaluate(() => { const b = document.getElementById('disconnect'); return b.disabled && document.getElementById(b.getAttribute('aria-describedby'))?.textContent.includes('Last checked'); }));
    if (SHOTS) await page.screenshot({ path: `${SHOTS}/390-offline-paired.png`, fullPage: true });
    await ctx.setOffline(false);
    await waitFor(page, () => !document.querySelector('.offline'), null);

    check('older server: no per-row Disconnect (it would read {id} as "all")', (await page.$$('[data-action="disconnect-one"]')).length === 0);
    check('older server: no lifetime line without last seen', !(await page.textContent('main')).includes('30 days unused'));

    // ---- disconnect
    await page.click('#disconnect');
    check('disconnect confirm copy', (await page.textContent('#dialog')).includes('Your saved notes stay.'));
    await page.click('#dialog-ok');
    await waitFor(page, () => document.querySelector('h1')?.textContent === 'Pair your glasses', null);
    check('focus moves to the code field after disconnect', await page.evaluate(() => document.activeElement?.id === 'code'));
    const afterDisc = await page.textContent('main');
    check('after disconnect: W2 with Glasses disconnected.', afterDisc.includes('Glasses disconnected.'), afterDisc.replace(/\s+/g, ' '));

    // ---- session expiry (early) and Lock
    await mock(A, 'expire-sessions');
    await page.evaluate(() => document.dispatchEvent(new Event('visibilitychange')));
    await page.waitForSelector('#access-code');
    check('a rejected session locks with an honest note', (await page.textContent('main')).includes('Locked. Unlock to continue.'));
    await page.fill('#access-code', ACCESS);
    await page.click('#unlock-button');
    await page.waitForSelector('#lock-button');
    await page.click('#lock-button');
    await page.waitForSelector('#access-code');
    check('Lock returns to W1 and clears the tab session', await page.evaluate(() => sessionStorage.getItem('aster.companion-session.v1') === null));
    // ---- first read fails: "Your workspace" shows Privacy once
    await page.route('**/api/pair/owner', (route) => route.fulfill({ status: 503, contentType: 'application/json', body: JSON.stringify({ error: { code: 'connection_unavailable', message: 'x' } }) }));
    await page.fill('#access-code', ACCESS); await page.click('#unlock-button');
    await waitFor(page, () => document.querySelector('h1')?.textContent === 'Your workspace' && document.querySelector('[data-action="refresh"]'), null);
    check('unknown home: one Privacy link (row), footer empty', (await page.$$('a[href="#privacy"]')).length === 1 && (await page.textContent('#footer')).trim() === '');
    await page.unroute('**/api/pair/owner');
    await page.click('#lock-button'); await page.waitForSelector('#access-code');
    check('no console errors or CSP violations', problems.filter((p) => !p.includes('503')).length === 0, problems.join(' | '));

    // ---- responsive
    for (const width of [320, 768, 1440]) {
      await page.setViewportSize({ width, height: 900 });
      await page.fill('#access-code', ACCESS); await page.click('#unlock-button');
      try { await page.waitForSelector('#code', { timeout: 5000 }); } catch (e) { console.log('MAIN', await page.textContent('main')); throw e; }
      check(`no horizontal scroll at ${width}px`, await noHorizontalScroll(page));
      const btn = await page.$eval('#lock-button', (b) => b.getBoundingClientRect().height);
      check(`text buttons are 44px tall at ${width}px`, btn >= 44, String(btn));
      if (SHOTS) await page.screenshot({ path: `${SHOTS}/${width}-w2.png`, fullPage: true });
      await page.click('#lock-button'); await page.waitForSelector('#access-code');
    }
    await ctx.close();

    // ---- notes (proposed route, flag on), dark mode
    const ctx2 = await browser.newContext({ viewport: { width: 1440, height: 900 }, colorScheme: 'dark' });
    const p2 = await ctx2.newPage();
    await p2.goto(B);
    await p2.fill('#access-code', ACCESS); await p2.click('#unlock-button'); await p2.waitForSelector('#code');
    const bg = await p2.evaluate(() => getComputedStyle(document.body).backgroundColor);
    check('dark tokens applied', bg === 'rgb(18, 21, 18)', bg);
    await mock(B, 'add-note'); await mock(B, 'add-note');
    await p2.click('a[href="#notes"]');
    await p2.waitForSelector('[data-action="note-delete"]');
    check('notes count line', (await p2.textContent('main')).includes('2 of 5 · on Aster’s server'));
    await p2.click('[data-action="note-delete"]');
    await p2.waitForSelector('#note-undo');
    check('delete → Note deleted. Undo, focus on Undo', await p2.evaluate(() => document.activeElement?.id === 'note-undo'));
    check('count drops to 1 of 5', (await p2.textContent('main')).includes('1 of 5'));
    await p2.click('#note-undo');
    await waitFor(p2, () => document.querySelector('main').textContent.includes('Note restored.'), null);
    check('undo restores', (await p2.textContent('main')).includes('2 of 5'));
    await p2.click('[data-action="note-delete"]');
    await p2.waitForSelector('#note-undo');
    await waitFor(p2, () => !document.getElementById('note-undo'), null, 10_000);
    check('when Undo times out, focus goes to the heading, not <body>', await p2.evaluate(() => document.activeElement?.id === 'view-title'));
    if (SHOTS) await p2.screenshot({ path: `${SHOTS}/1440-dark-w5-notes.png`, fullPage: true });

    // ---- new server: last seen, lifetime line, per-device Disconnect (G3, G6, G7, G10)
    await mock(B, 'add-device?name=Kitchen%20glasses'); await mock(B, 'add-device');
    await p2.click('[data-action="back"]');
    await p2.evaluate(() => document.dispatchEvent(new Event('visibilitychange')));
    await p2.waitForSelector('[data-action="disconnect-one"]');
    const home = await p2.textContent('main');
    check('new server: 2 glasses connected', home.includes('2 glasses connected.'), home.replace(/\s+/g, ' ').slice(0, 200));
    check('new server: last seen is a real time', /Last seen today, \d\d:\d\d/.test(home));
    check('new server: lifetime line', home.includes('They stay paired until you disconnect them, or after 30 days unused.'));
    check('new server: device name shown', home.includes('Kitchen glasses'));
    check('new server: one Disconnect per row', (await p2.$$('[data-action="disconnect-one"]')).length === 2);
    const target = await p2.getAttribute('[data-action="disconnect-one"]', 'data-id');
    const targetLabel = await p2.getAttribute('[data-action="disconnect-one"]', 'aria-label');
    await p2.click('[data-action="disconnect-one"]');
    check('per-device confirm names the glasses and keeps the others', (await p2.textContent('#dialog')).includes('Your other glasses and your saved notes stay.')
      && (await p2.textContent('#dialog-title')).startsWith('Disconnect '), targetLabel);
    await p2.click('#dialog-ok');
    await waitFor(p2, () => document.querySelector('h1')?.textContent === 'Glasses connected.', null);
    const after = await p2.textContent('main');
    check('per-device Disconnect leaves the other glasses', !after.includes(target) && (await p2.$$('[data-k]')).length >= 1 && after.includes('Glasses disconnected.'));
    check('one device left: no per-row Disconnect, Disconnect all stays', (await p2.$$('[data-action="disconnect-one"]')).length === 0 && (await p2.$('#disconnect')) !== null);
    if (SHOTS) await p2.screenshot({ path: `${SHOTS}/1440-dark-w4-per-device.png`, fullPage: true });
    await ctx2.close();

    // ---- older server: the notes page falls back to the iPhone pointer
    const ctx5 = await browser.newContext({ viewport: { width: 390, height: 844 } });
    const p5 = await ctx5.newPage();
    await p5.goto(`${A}/#notes`);
    await p5.fill('#access-code', ACCESS); await p5.click('#unlock-button');
    await waitFor(p5, () => document.querySelector('main')?.textContent.includes('can’t show your saved notes yet'), null);
    check('older server: notes page points to the iPhone app', true);
    await ctx5.close();

    // ---- memory v2 (flag ownerMemory on): summary, Forget everything, saved answers; no note text
    const ctx6 = await browser.newContext({ viewport: { width: 390, height: 844 } });
    const p6 = await ctx6.newPage();
    p6.on('pageerror', (e) => problems.push(String(e)));
    await p6.goto(C);
    await p6.fill('#access-code', ACCESS); await p6.click('#unlock-button'); await p6.waitForSelector('#code');
    check('memory flag, before the move: Saved notes row stays, no Memory row',
      (await p6.$('a[href="#notes"]')) !== null && (await p6.$('a[href="#memory"]')) === null);
    await mock(C, 'memory-moved'); await mock(C, 'add-clip');
    await p6.reload();
    await p6.waitForSelector('a[href="#memory"]');
    check('after the move: Memory replaces Saved notes', (await p6.$('a[href="#notes"]')) === null
      && (await p6.textContent('a[href="#memory"]')).includes('On your iPhone, encrypted'));
    const answersRow = (await p6.textContent('a[href="#answers"]')).replace(/\s+/g, ' ');
    check('Saved answers row on Aster’s server with its count', answersRow.includes('On Aster’s server') && /1\s*›?$/.test(answersRow.trim()), answersRow);
    await p6.click('a[href="#memory"]');
    await p6.waitForSelector('#memory-summary');
    const line = await p6.textContent('#memory-summary');
    check('summary line follows the spec', /^Memory: on your phone · 143 encrypted items · last change \d{1,2} [A-Z][a-z]{2} · backup on$/.test(line), line);
    check('no horizontal scroll on Memory at 390px', await noHorizontalScroll(p6));
    if (SHOTS) await p6.screenshot({ path: `${SHOTS}/390-memory-summary.png`, fullPage: true });
    await p6.click('#memory-wipe');
    check('Forget everything confirms first', (await p6.textContent('#dialog-title')) === 'Forget everything?');
    await p6.click('#dialog-ok');
    await waitFor(p6, () => document.querySelector('main')?.textContent.includes('Backup erased.'), null);
    const wiped = await p6.textContent('main');
    check('wipe says the exact copy', wiped.includes('Backup erased. Your phone still has an encrypted copy until it next connects; it will be erased then. Notes already used in conversations may be kept by OpenAI under its own retention.'));
    check('summary is read again after the wipe', (await p6.textContent('#memory-summary')).includes('0 encrypted items'));
    await p6.goto(`${C}/#answers`);
    await p6.waitForSelector('[data-action="answer-delete"]');
    check('saved answers list shows the answer', (await p6.textContent('main')).includes('Test answer'));
    await p6.click('[data-action="answer-delete"]');
    await p6.click('#dialog-ok');
    await waitFor(p6, () => document.querySelector('main')?.textContent.includes('Saved answer deleted.'), null);
    check('saved answer deleted, list empty', (await p6.textContent('main')).includes('No saved answers.'));
    await p6.goto(`${C}/#privacy`);
    await waitFor(p6, () => document.querySelector('.facts')?.textContent.includes('on your iPhone, encrypted'), null);
    check('privacy facts follow the move', !(await p6.textContent('.facts')).includes('up to 5,'));
    await mock(C, 'memory-phone-only');
    await p6.goto(`${C}/#memory`);
    await p6.reload();
    await waitFor(p6, () => document.querySelector('main')?.textContent.includes('no backup on Aster’s server'), null);
    check('phone-only: no wipe button, points to the iPhone', (await p6.$('#memory-wipe')) === null
      && (await p6.textContent('#memory-summary')) === 'Memory: on your phone · backup off');
    await ctx6.close();

    // ---- Increase Contrast in dark mode
    const ctx4 = await browser.newContext({ colorScheme: 'dark', contrast: 'more' });
    const p4 = await ctx4.newPage();
    await p4.goto(A);
    await p4.waitForSelector('#access-code');
    const tokens = await p4.evaluate(() => { const cs = getComputedStyle(document.documentElement); return [matchMedia('(prefers-contrast: more)').matches, cs.getPropertyValue('--muted').trim(), cs.getPropertyValue('--line').trim(), cs.getPropertyValue('--focus-w').trim()]; });
    const muted = await p4.$eval('.meta', (e) => getComputedStyle(e).color);
    check('dark + Increase Contrast: muted text uses ink, lines use control', tokens[0] && muted === 'rgb(244, 247, 237)' && tokens[3] === '3px', `${tokens.join(' ')} ${muted}`);
    if (SHOTS) await p4.screenshot({ path: `${SHOTS}/390-dark-contrast-locked.png`, fullPage: true });
    await ctx4.close();

    // ---- reduced motion
    const ctx3 = await browser.newContext({ reducedMotion: 'reduce' });
    const p3 = await ctx3.newPage();
    await p3.goto(A);
    await p3.fill('#access-code', ACCESS); await p3.click('#unlock-button'); await p3.waitForSelector('#code');
    ({ code } = await mock(A, 'start'));
    await p3.fill('#code', code);
    await p3.waitForSelector('#wait-dot');
    check('reduced motion: waiting dot is solid', (await p3.$eval('#wait-dot', (d) => getComputedStyle(d).animationName)) === 'none');
    await ctx3.close();
  } finally {
    await browser.close();
    s1.kill(); s2.kill(); s3.kill();
  }
  const failed = results.filter((r) => !r.ok);
  console.log(`\n${results.length - failed.length}/${results.length} checks passed`);
  process.exit(failed.length ? 1 : 0);
}

run().catch((e) => { console.error(e); process.exit(1); });
