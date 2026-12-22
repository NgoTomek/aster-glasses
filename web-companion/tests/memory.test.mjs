// Memory v2 on the web page (MEMORY_SPEC §7.5; BUILD_PLAN §6 M4 item 5): owner memory summary,
// Forget everything (backup wipe) and the Saved answers shelf. Behind CONFIG.ownerMemory (off).
import test from 'node:test';
import assert from 'node:assert/strict';
import { Workspace, SESSION_KEY, EXPIRES_KEY, OWNER_KEY, normaliseMemorySummary, normaliseClips, toMs } from '../lib/api.js';
import { COPY, PRIVACY_FACTS, memorySummaryLine, privacyFacts } from '../lib/copy.js';
import { CONFIG } from '../lib/config.js';
import { createMockApi } from '../tools/mock-api.mjs';

class MemoryStorage {
  constructor(init = {}) { this.m = new Map(Object.entries(init)); }
  getItem(k) { return this.m.has(k) ? this.m.get(k) : null; }
  setItem(k, v) { this.m.set(k, String(v)); }
  removeItem(k) { this.m.delete(k); }
}
const TOKEN = `${'a'.repeat(40)}.${'b'.repeat(43)}`;
const OWNER = 'f'.repeat(64);

function fakeFetch(routes) {
  const calls = [];
  const fn = async (path, init) => {
    calls.push({ path, init, headers: init.headers, body: init.body ? JSON.parse(init.body) : undefined });
    const handler = routes[path];
    if (!handler) return new Response(JSON.stringify({ error: { code: 'not_found' } }), { status: 404 });
    const [status, body] = await handler(calls.at(-1));
    return new Response(JSON.stringify(body), { status, headers: { 'Content-Type': 'application/json' } });
  };
  fn.calls = calls;
  return fn;
}

function hosted(fetchImpl) {
  const session = new MemoryStorage({ [SESSION_KEY]: TOKEN, [EXPIRES_KEY]: String(Date.now() + 3_600_000) });
  return new Workspace({ localStorage: new MemoryStorage({ [OWNER_KEY]: OWNER }), sessionStorage: session, fetchImpl });
}

test('ownerMemory stays off until the founder deploys the memory backend', () => {
  assert.equal(CONFIG.ownerMemory, false);
});

test('memory summary uses the owner route and keeps counts and dates only', async () => {
  const fetchImpl = fakeFetch({
    '/api/pair/memory': () => [200, { backup: true, items: 143, lastChange: 1759140000, memoryMoved: true, kinds: { fact: 3 } }],
  });
  const res = await hosted(fetchImpl).memorySummary();
  assert.equal(res.ok, true);
  assert.deepEqual(res.data, { backup: true, items: 143, lastChange: 1759140000 * 1000, wipedAt: null, memoryMoved: true });
  assert.equal(fetchImpl.calls[0].init.method, 'GET');
  assert.equal(fetchImpl.calls[0].headers['X-Aster-Owner'], OWNER);
  assert.ok(!('kinds' in res.data), 'no type counts, even if a server sent them');
});

test('an older server without the memory routes reports `unsupported`', async () => {
  const w = hosted(fakeFetch({}));
  assert.equal((await w.memorySummary()).unsupported, true);
  assert.equal((await w.clips()).unsupported, true);
  const down = hosted(fakeFetch({ '/api/pair/memory': () => [503, { error: { code: 'connection_unavailable' } }] }));
  const res = await down.memorySummary();
  assert.equal(res.ok, false);
  assert.equal(res.unsupported, undefined);
});

test('Forget everything sends exactly {confirm:"wipe"}', async () => {
  const fetchImpl = fakeFetch({ '/api/pair/memory/wipe': () => [200, { wipedAt: '2026-10-01T12:00:00Z' }] });
  const res = await hosted(fetchImpl).wipeMemory();
  assert.equal(res.ok, true);
  assert.deepEqual(fetchImpl.calls[0].body, { confirm: 'wipe' });
  assert.equal(fetchImpl.calls[0].init.method, 'POST');
  assert.equal(res.data.wipedAt, Date.parse('2026-10-01T12:00:00Z'));
});

test('saved answers: list and delete use the owner clip routes', async () => {
  const clip = { id: 'c1', title: 'Train times', text: 'AI answer saved by you. 09:10 to Leeds', savedAt: 1759400000 };
  const fetchImpl = fakeFetch({
    '/api/pair/clips': () => [200, { clips: [clip, null, { nope: 1 }], limit: 50 }],
    '/api/pair/clips/delete': () => [200, { clips: [], limit: 50 }],
  });
  const w = hosted(fetchImpl);
  const listed = await w.clips();
  assert.deepEqual(listed.data, { clips: [{ ...clip, savedAt: 1759400000 * 1000 }], limit: 50 });
  assert.deepEqual((await w.deleteClip('c1')).data, { clips: [], limit: 50 });
  assert.deepEqual(fetchImpl.calls[1].body, { id: 'c1' });
  const bad = await w.deleteClip('');
  assert.equal(bad.ok, false);
  assert.equal(fetchImpl.calls.length, 2, 'a malformed id never reaches the server');
});

test('normalisers default safely', () => {
  assert.deepEqual(normaliseMemorySummary(null), { backup: false, items: null, lastChange: null, wipedAt: null, memoryMoved: false });
  assert.deepEqual(normaliseMemorySummary({ backup: 'yes', items: -1, memoryMoved: 1 }), { backup: false, items: null, lastChange: null, wipedAt: null, memoryMoved: false });
  assert.deepEqual(normaliseClips({}), { clips: [], limit: 50 });
  assert.equal(toMs(1759400000), 1759400000000);
  assert.equal(toMs(1759400000000), 1759400000000);
  assert.equal(toMs('not a date'), null);
  assert.equal(toMs(undefined), null);
});

test('summary line matches the spec and never shows type counts', () => {
  const day = () => '29 Sep';
  assert.equal(memorySummaryLine({ backup: true, items: 143, lastChange: 1 }, day),
    'Memory: on your phone · 143 encrypted items · last change 29 Sep · backup on');
  assert.equal(memorySummaryLine({ backup: true, items: 1, lastChange: null }, day), 'Memory: on your phone · 1 encrypted item · backup on');
  assert.equal(memorySummaryLine({ backup: false, items: 0, lastChange: 1 }, day), 'Memory: on your phone · backup off',
    'with no backup the server knows nothing about the memory');
});

test('the wipe copy is exact and honest', () => {
  assert.equal(COPY.memory.wiped,
    'Backup erased. Your phone still has an encrypted copy until it next connects; it will be erased then. Notes already used in conversations may be kept by OpenAI under its own retention.');
  assert.match(COPY.dialogs.memoryWipe.body, /next time it connects/);
  assert.match(COPY.memory.noBackup, /iPhone/);
  assert.match(COPY.answers.intro, /which can read them/, 'saved answers are labelled as readable by the server');
  assert.equal(COPY.rows.answersLives, 'On Aster’s server');
});

test('privacy facts follow the memory move', () => {
  assert.equal(privacyFacts(), PRIVACY_FACTS);
  const moved = privacyFacts({ memoryMoved: true });
  assert.equal(moved.length, 7);
  assert.match(moved[1], /on your iPhone, encrypted/);
  assert.ok(!moved.some((f) => /up to 5\b/.test(f)), 'the 5-note sentence is gone after the move');
  assert.match(moved[2], /Saved answers are kept on Aster’s server/);
});

test('mock API: summary, wipe and clips follow the contract; a legacy server has none', async () => {
  const fixed = 1_759_400_000_000;
  const { handle, control } = createMockApi({ now: () => fixed });
  const call = async (method, path, body, headers = {}) => {
    const chunks = body ? [Buffer.from(JSON.stringify(body))] : [];
    const req = { method, headers: { origin: 'http://x', 'content-type': 'application/json', ...headers }, socket: { destroy() {} },
      async *[Symbol.asyncIterator]() { yield* chunks; } };
    let out;
    const res = { writeHead(status) { out = { status }; }, end(data) { out.body = JSON.parse(data); } };
    await handle(req, res, path);
    return out;
  };
  const session = await call('POST', '/api/auth/session', { code: 'aster-dev-access-code-0000000000000000', owner: OWNER });
  const auth = { 'x-aster-token': session.body.token, 'x-aster-owner': OWNER };
  await call('POST', '/api/pair/owner', {}, auth);
  control.setMemory({ memoryMoved: true, backup: true, items: 3, lastChange: 1_759_000_000 });
  control.addClip('AI answer saved by you. Hello');
  const summary = await call('GET', '/api/pair/memory', null, auth);
  assert.deepEqual(summary.body, { backup: true, items: 3, memoryMoved: true, lastChange: 1_759_000_000 });
  assert.equal((await call('POST', '/api/pair/memory/wipe', { confirm: 'no' }, auth)).status, 400);
  const wiped = await call('POST', '/api/pair/memory/wipe', { confirm: 'wipe' }, auth);
  assert.equal(wiped.body.wipedAt, Math.floor(fixed / 1000));
  assert.equal((await call('GET', '/api/pair/memory', null, auth)).body.items, 0);
  const clips = await call('GET', '/api/pair/clips', null, auth);
  assert.equal(clips.body.clips.length, 1);
  const after = await call('POST', '/api/pair/clips/delete', { id: clips.body.clips[0].id }, auth);
  assert.deepEqual(after.body, { clips: [], limit: 50 });
  assert.equal((await call('GET', '/api/pair/memory', null, { ...auth, 'x-aster-device': 'd' })).status, 403);

  const legacy = createMockApi({ legacy: true });
  const res = { writeHead(status) { this.status = status; }, end() {} };
  await legacy.handle({ method: 'GET', headers: {}, socket: {} }, res, '/api/pair/memory');
  assert.equal(res.status, 404);
});
