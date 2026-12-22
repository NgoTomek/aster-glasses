// aster.example Hosting config (hosting/firebase.json, hosting/build.mjs).
// Local checks only: nothing here talks to Firebase or Cloud Run.

import test from 'node:test';
import assert from 'node:assert/strict';
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import http from 'node:http';
import { spawn } from 'node:child_process';
import { fileURLToPath } from 'node:url';
import { build, deployableFiles, checkReferences } from '../hosting/build.mjs';
import { globToRegExp, headersFor, redirectFor, rewriteFor } from '../tools/firebase-hosting.mjs';
import { DB_NAME, DB_VERSION, STORES } from '../lib/archive.js';
import { OWNER_KEY, SESSION_KEY } from '../lib/api.js';

const ROOT = path.resolve(path.dirname(fileURLToPath(import.meta.url)), '..');
const HOSTING_DIR = path.join(ROOT, 'hosting');
const config = JSON.parse(fs.readFileSync(path.join(HOSTING_DIR, 'firebase.json'), 'utf8'));
const hosting = config.hosting;
const OLD_APP = path.resolve(ROOT, '../backend');

function csp() {
  const value = headersFor(hosting, '/')['Content-Security-Policy'];
  return Object.fromEntries(value.split(';').map((d) => d.trim()).filter(Boolean).map((d) => { const [k, ...v] = d.split(/\s+/); return [k, v.join(' ')]; }));
}

test('project and site: the default Hosting site of your-aster-project (aster.example is its custom domain)', () => {
  const rc = JSON.parse(fs.readFileSync(path.join(HOSTING_DIR, '.firebaserc'), 'utf8'));
  assert.equal(rc.projects.default, 'your-aster-project');
  assert.ok(!Array.isArray(config.hosting), 'one site');
  assert.equal(hosting.site, undefined, 'default site, as the old config');
  assert.equal(hosting.public, 'public');
  assert.equal(config.firestore, undefined, 'a hosting-only deploy config');
});

test('/api/** is rewritten to Cloud Run aster-api in europe-west2, pinned as the old config', () => {
  const r = rewriteFor(hosting, '/api/pair/owner');
  assert.deepEqual(r, { source: '/api/**', run: { serviceId: 'aster-api', region: 'europe-west2', pinTag: true } });
  assert.equal(hosting.rewrites.length, 1, 'no SPA catch-all, no /glasses rewrite');
  assert.equal(rewriteFor(hosting, '/'), null);
});

test('CSP is strict and same-origin only', () => {
  const c = csp();
  assert.equal(c['default-src'], "'none'");
  assert.equal(c['script-src'], "'self'");
  assert.equal(c['style-src'], "'self'");
  assert.equal(c['connect-src'], "'self'", 'the page only calls relative /api');
  assert.equal(c['img-src'], "'self'");
  assert.equal(c['object-src'], "'none'");
  assert.equal(c['base-uri'], "'none'");
  assert.equal(c['frame-ancestors'], "'none'");
  assert.equal(c['form-action'], "'self'");
  const all = hosting.headers.flatMap((b) => b.headers.map((x) => x.value)).join('\n');
  assert.ok(!/unsafe-inline|unsafe-eval|https?:\/\/|\*\.|blob:|data:/.test(all), 'no external origin, wildcard or unsafe source');
  const h = headersFor(hosting, '/');
  assert.equal(h['Permissions-Policy'].split(',')[0].trim(), 'microphone=()', 'this page never records');
  assert.match(h['Permissions-Policy'], /camera=\(\)/);
  assert.equal(h['X-Frame-Options'], 'DENY');
  assert.equal(h['X-Content-Type-Options'], 'nosniff');
  assert.equal(h['Referrer-Policy'], 'no-referrer');
});

test('every published file and the root revalidate (no-cache); /api is no-store; all get the CSP', () => {
  const paths = ['/', ...deployableFiles().map(([p]) => `/${p}`)];
  for (const p of paths) {
    const h = headersFor(hosting, p);
    assert.equal(h['Cache-Control'], 'no-cache', p);
    assert.ok(h['Content-Security-Policy'], p);
  }
  assert.equal(headersFor(hosting, '/api/status')['Cache-Control'], 'no-store');
  assert.equal(headersFor(hosting, '/api/pair/saved/delete')['Cache-Control'], 'no-store');
});

test('glob reading matches Firebase forms used here', () => {
  assert.ok(globToRegExp('**/*.@(html|js|css|svg)').test('/lib/api.js'));
  assert.ok(globToRegExp('**/*.@(html|js|css|svg)').test('/index.html'));
  assert.ok(!globToRegExp('**/*.@(html|js|css|svg)').test('/api/status'));
  assert.ok(globToRegExp('/api/**').test('/api/pair/owner'));
  assert.ok(!globToRegExp('/').test('/index.html'));
});

test('old web-lens addresses go home (302), nothing else redirects', () => {
  assert.equal(redirectFor(hosting, '/glasses').destination, '/');
  assert.equal(redirectFor(hosting, '/glasses').type, 302);
  assert.equal(redirectFor(hosting, '/glasses.html').destination, '/');
  assert.equal(redirectFor(hosting, '/'), null);
  assert.equal(redirectFor(hosting, '/api/status'), null);
});

test('build: exactly the page files, nothing from the old app or the dev tree', () => {
  const out = fs.mkdtempSync(path.join(os.tmpdir(), 'aster-hosting-'));
  try {
    const published = build(out, { log: () => {} });
    const onDisk = [];
    const walk = (d, pre = '') => { for (const e of fs.readdirSync(d, { withFileTypes: true })) e.isDirectory() ? walk(path.join(d, e.name), `${pre}${e.name}/`) : onDisk.push(`${pre}${e.name}`); };
    walk(out);
    assert.deepEqual(onDisk.sort(), [...published].sort());
    for (const top of ['index.html', 'app.css', 'app.js', 'aster-mark.svg', '404.html', 'lib/api.js', 'lib/archive.js']) assert.ok(published.includes(top), top);
    const banned = /^(tests|tools|shots|hosting|node_modules)\/|README|API_CONTRACT|TEST_REPORT|package\.json|firebase\.json|^\./;
    assert.ok(!published.some((p) => banned.test(p)), published.join(','));
    const oldApp = ['glasses.html', 'glasses.js', 'glasses.css', 'styles.css', 'storage.js', 'core.js', 'manifest.webmanifest', 'companion-auth.js', 'pairing-client.js', 'recorder.js', 'aster-icon.svg'];
    for (const f of oldApp) assert.ok(!onDisk.includes(f), `old app file ${f}`);
    assert.ok(!onDisk.some((f) => f.startsWith('assets/')), 'no old hashed assets');
    for (const [p] of deployableFiles()) assert.deepEqual(fs.readFileSync(path.join(out, p)), fs.readFileSync(deployableFiles().find(([q]) => q === p)[1]), p);
    assert.deepEqual(checkReferences(deployableFiles()), []);
  } finally {
    fs.rmSync(out, { recursive: true, force: true });
  }
});

test('the shipped page calls only relative /api paths (same origin on aster.example)', () => {
  const js = ['app.js', ...fs.readdirSync(path.join(ROOT, 'lib')).map((f) => `lib/${f}`)].map((f) => fs.readFileSync(path.join(ROOT, f), 'utf8')).join('\n');
  const routes = [...js.matchAll(/['"`](\/api\/[^'"`]*)['"`]/g)].map((m) => m[1]);
  assert.ok(routes.length >= 8);
  assert.ok(!/run\.app|web\.app|firebaseapp\.com|aster\.example/.test(js), 'no hard-coded API or site host');
});

test('Older notes export reads the old app\'s same-origin data: same IndexedDB and workspace keys', { skip: !fs.existsSync(path.join(OLD_APP, 'storage.js')) && 'old app not present' }, () => {
  const storage = fs.readFileSync(path.join(OLD_APP, 'storage.js'), 'utf8');
  assert.match(storage, new RegExp(`DB_NAME='${DB_NAME}'`));
  assert.equal(DB_NAME, 'aster-personal-assistant-v1');
  assert.match(storage, new RegExp(`indexedDB\\.open\\(DB_NAME,${DB_VERSION}\\)`));
  for (const s of STORES) assert.ok(storage.includes(`'${s}'`), `old app has store ${s}`);
  const pairing = fs.readFileSync(path.join(OLD_APP, 'pairing-client.js'), 'utf8');
  assert.match(pairing, new RegExp(`OWNER_KEY='${OWNER_KEY.replace(/\./g, '\\.')}'`));
  assert.match(fs.readFileSync(path.join(OLD_APP, 'companion-auth.js'), 'utf8'), new RegExp(`SESSION_KEY='${SESSION_KEY.replace(/\./g, '\\.')}'`));
});

function get(port, p) {
  return new Promise((resolve, reject) => {
    http.get({ host: '127.0.0.1', port, path: p }, (res) => {
      let body = ''; res.on('data', (c) => { body += c; }); res.on('end', () => resolve({ status: res.statusCode, headers: res.headers, body }));
    }).on('error', reject);
  });
}

test('dev server --hosting serves hosting/public with firebase.json headers, redirects and 404', async () => {
  build(undefined, { log: () => {} });
  const port = 18000 + Math.floor(Math.random() * 1000);
  const child = spawn(process.execPath, ['tools/dev-server.mjs', '--port', String(port), '--hosting', 'hosting'], { cwd: ROOT, stdio: 'ignore' });
  try {
    let root;
    for (let i = 0; i < 50; i++) { try { root = await get(port, '/'); break; } catch { await new Promise((r) => setTimeout(r, 100)); } }
    assert.equal(root.status, 200);
    assert.equal(root.headers['content-security-policy'], headersFor(hosting, '/')['Content-Security-Policy']);
    assert.equal(root.headers['cache-control'], 'no-cache');
    assert.equal(root.headers['permissions-policy'], headersFor(hosting, '/')['Permissions-Policy']);
    const lib = await get(port, '/lib/api.js');
    assert.equal(lib.status, 200);
    assert.equal(lib.headers['cache-control'], 'no-cache');
    const old = await get(port, '/glasses');
    assert.equal(old.status, 302);
    assert.equal(old.headers.location, '/');
    const missing = await get(port, '/styles.css');
    assert.equal(missing.status, 404);
    assert.match(missing.body, /This page isn/);
    assert.equal((await get(port, '/README.md')).status, 404);
    assert.equal((await get(port, '/tools/dev-server.mjs')).status, 404);
  } finally {
    child.kill();
  }
});
