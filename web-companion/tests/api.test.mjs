import test from 'node:test';
import assert from 'node:assert/strict';
import { Workspace, OWNER_KEY, SESSION_KEY, EXPIRES_KEY, OWNER_DISPLAY, supportsPerDeviceRevoke, normaliseSaved } from '../lib/api.js';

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
    if (status === 'network') throw new TypeError('Failed to fetch');
    return new Response(JSON.stringify(body), { status, headers: { 'Content-Type': 'application/json' } });
  };
  fn.calls = calls;
  return fn;
}

const crypto = { getRandomValues: (b) => { b.fill(171); return b; } };

test('reuses the existing workspace key and never replaces it', () => {
  const local = new MemoryStorage({ [OWNER_KEY]: OWNER });
  const w = new Workspace({ localStorage: local, sessionStorage: new MemoryStorage(), cryptoImpl: crypto, fetchImpl: fakeFetch({}) });
  assert.equal(w.owner(), OWNER);
  const fresh = new Workspace({ localStorage: new MemoryStorage(), sessionStorage: new MemoryStorage(), cryptoImpl: crypto, fetchImpl: fakeFetch({}) });
  assert.equal(fresh.owner(), 'ab'.repeat(32));
});

test('storage that throws is reported, not worked around', () => {
  const broken = { getItem() { throw new Error('denied'); }, setItem() { throw new Error('denied'); } };
  const w = new Workspace({ localStorage: broken, sessionStorage: undefined, cryptoImpl: crypto, fetchImpl: fakeFetch({}) });
  assert.equal(w.storageWorks(), false);
});

test('unlock sends exactly {code, owner} and keeps the session in sessionStorage only', async () => {
  const local = new MemoryStorage({ [OWNER_KEY]: OWNER });
  const session = new MemoryStorage();
  const fetchImpl = fakeFetch({ '/api/auth/session': () => [200, { token: TOKEN, expiresIn: 604800 }] });
  const w = new Workspace({ localStorage: local, sessionStorage: session, cryptoImpl: crypto, fetchImpl, now: () => 1000 });
  const res = await w.unlock('  secret-code  ');
  assert.equal(res.ok, true);
  const call = fetchImpl.calls[0];
  assert.deepEqual(call.body, { code: 'secret-code', owner: OWNER });
  assert.equal(call.init.method, 'POST');
  assert.equal(call.init.cache, 'no-store');
  assert.equal(call.init.credentials, 'same-origin');
  assert.equal(call.headers['Content-Type'], 'application/json');
  assert.equal(call.headers['X-Aster-Token'], undefined);
  assert.equal(session.getItem(SESSION_KEY), TOKEN);
  assert.equal(session.getItem(EXPIRES_KEY), String(1000 + 604800 * 1000));
  assert.equal([...local.m.keys()].join(), OWNER_KEY, 'nothing but the workspace key in localStorage');
});

test('wrong code surfaces the server code, not its message', async () => {
  const fetchImpl = fakeFetch({ '/api/auth/session': () => [401, { error: { code: 'invalid_access_code', message: 'nope' } }] });
  const w = new Workspace({ localStorage: new MemoryStorage({ [OWNER_KEY]: OWNER }), sessionStorage: new MemoryStorage(), cryptoImpl: crypto, fetchImpl });
  const res = await w.unlock('x');
  assert.deepEqual(res, { ok: false, status: 401, code: 'invalid_access_code' });
  assert.equal(w.unlocked, false);
});

test('owner read sends both headers and a constant card; ignores `connection`', async () => {
  const fetchImpl = fakeFetch({ '/api/pair/owner': () => [200, { sessionId: 'x', version: 2, connection: 'connected', devices: [{ id: 'GS43ULtcZ-iN3t3N', pairedAt: 1759310112.4 }, { nope: 1 }] }] });
  const w = new Workspace({ localStorage: new MemoryStorage({ [OWNER_KEY]: OWNER }), sessionStorage: new MemoryStorage({ [SESSION_KEY]: TOKEN }), cryptoImpl: crypto, fetchImpl });
  w.mode = 'hosted';
  const res = await w.readWorkspace();
  assert.equal(res.ok, true);
  assert.deepEqual(res.data, { devices: [{ id: 'GS43ULtcZ-iN3t3N', pairedAt: 1759310112.4, lastSeen: null, expiresAt: null, name: null }] });
  const call = fetchImpl.calls[0];
  assert.equal(call.headers['X-Aster-Token'], TOKEN);
  assert.equal(call.headers['X-Aster-Owner'], OWNER);
  assert.equal(call.headers['X-Aster-Device'], undefined);
  assert.deepEqual(call.body, { display: OWNER_DISPLAY });
});

test('a 401 auth_required ends the session and reports why', async () => {
  let locked = '';
  const fetchImpl = fakeFetch({ '/api/pair/owner': () => [401, { error: { code: 'auth_required' } }] });
  const session = new MemoryStorage({ [SESSION_KEY]: TOKEN, [EXPIRES_KEY]: String(1000 + 6 * 86400_000) });
  const w = new Workspace({ localStorage: new MemoryStorage({ [OWNER_KEY]: OWNER }), sessionStorage: session, cryptoImpl: crypto, fetchImpl, now: () => 1000, onLocked: (r) => { locked = r; } });
  w.mode = 'hosted';
  await w.readWorkspace();
  assert.equal(locked, 'expiredEarly', 'before the 7 days were up it must not claim 7 days');
  assert.equal(session.getItem(SESSION_KEY), null);
  assert.equal(w.unlocked, false);
});

test('a lapsed session is detected before any call', async () => {
  const fetchImpl = fakeFetch({});
  const w = new Workspace({ localStorage: new MemoryStorage({ [OWNER_KEY]: OWNER }), sessionStorage: new MemoryStorage({ [SESSION_KEY]: TOKEN, [EXPIRES_KEY]: '5000' }), cryptoImpl: crypto, fetchImpl, now: () => 6000 });
  assert.equal(await w.check(), 'lapsed');
  assert.equal(fetchImpl.calls.length, 0);
});

test('check(): hosted authorised, hosted rejected, local token', async () => {
  const mk = (status, session = { [SESSION_KEY]: TOKEN, [EXPIRES_KEY]: '999999999' }) => new Workspace({
    localStorage: new MemoryStorage({ [OWNER_KEY]: OWNER }), sessionStorage: new MemoryStorage(session), cryptoImpl: crypto,
    fetchImpl: fakeFetch({ '/api/status': () => [200, status] }), now: () => 1000,
  });
  assert.equal(await mk({ authorizationRequired: true, authorized: true }).check(), 'unlocked');
  assert.equal(await mk({ authorizationRequired: true, authorized: false }).check(), 'locked-early');
  assert.equal(await mk({ authorizationRequired: true, authorized: false }, {}).check(), 'locked');
  const local = mk({ token: TOKEN }, {});
  assert.equal(await local.check(), 'unlocked');
  assert.equal(local.mode, 'local');
});

test('network failure is a result, not a throw', async () => {
  const w = new Workspace({ localStorage: new MemoryStorage({ [OWNER_KEY]: OWNER }), sessionStorage: new MemoryStorage({ [SESSION_KEY]: TOKEN }), cryptoImpl: crypto, fetchImpl: fakeFetch({ '/api/pair/owner': () => ['network'] }) });
  const res = await w.readWorkspace();
  assert.equal(res.ok, false);
  assert.equal(res.network, true);
});

test('claim sends {code, assistant:true} and re-attaches once on workspace_unavailable', async () => {
  let first = true;
  const fetchImpl = fakeFetch({
    '/api/pair/claim': () => { if (first) { first = false; return [401, { error: { code: 'workspace_unavailable' } }]; } return [200, { status: 'claimed', expiresIn: 48 }]; },
    '/api/pair/owner': () => [200, { devices: [] }],
  });
  const w = new Workspace({ localStorage: new MemoryStorage({ [OWNER_KEY]: OWNER }), sessionStorage: new MemoryStorage({ [SESSION_KEY]: TOKEN }), cryptoImpl: crypto, fetchImpl });
  w.mode = 'hosted';
  const res = await w.claim('481207');
  assert.equal(res.ok, true);
  assert.deepEqual(fetchImpl.calls.map((c) => c.path), ['/api/pair/claim', '/api/pair/owner', '/api/pair/claim']);
  assert.deepEqual(fetchImpl.calls[0].body, { code: '481207', assistant: true });
});

test('revoke always calls the server with an empty body', async () => {
  const fetchImpl = fakeFetch({ '/api/pair/revoke': () => [200, { revoked: 2, version: 4 }] });
  const w = new Workspace({ localStorage: new MemoryStorage({ [OWNER_KEY]: OWNER }), sessionStorage: new MemoryStorage({ [SESSION_KEY]: TOKEN }), cryptoImpl: crypto, fetchImpl });
  const res = await w.revoke();
  assert.equal(res.ok, true);
  assert.deepEqual(fetchImpl.calls[0].body, {});
});

test('lock is browser-only and discards in-flight answers', async () => {
  let release;
  const fetchImpl = fakeFetch({ '/api/pair/owner': () => new Promise((r) => { release = () => r([200, { devices: [] }]); }) });
  const session = new MemoryStorage({ [SESSION_KEY]: TOKEN });
  const w = new Workspace({ localStorage: new MemoryStorage({ [OWNER_KEY]: OWNER }), sessionStorage: session, cryptoImpl: crypto, fetchImpl });
  const pending = w.readWorkspace();
  await new Promise((r) => setTimeout(r, 0));
  w.lock();
  release();
  const res = await pending;
  assert.equal(res.stale, true);
  assert.equal(session.getItem(SESSION_KEY), null);
  assert.equal(fetchImpl.calls.length, 1, 'no logout route is called');
});


// --- Backend big round (2026-10-01): last seen, names, per-device revoke, owner notes -------------

function hosted(fetchImpl) {
  const w = new Workspace({ localStorage: new MemoryStorage({ [OWNER_KEY]: OWNER }), sessionStorage: new MemoryStorage({ [SESSION_KEY]: TOKEN }), cryptoImpl: crypto, fetchImpl });
  w.mode = 'hosted';
  return w;
}

test('owner read keeps lastSeen, expiresAt and a bounded name from a new server', async () => {
  const devices = [
    { id: 'GS43ULtcZ-iN3t3N', pairedAt: 1759310112.4, lastSeen: 1759400000, expiresAt: 1762000000, name: '  Kitchen glasses ' },
    { id: 'HS43ULtcZ-iN3t3N', pairedAt: 1759310112.4, lastSeen: 1759400000, expiresAt: 1762000000, name: 'x'.repeat(41) },
    { id: 'IS43ULtcZ-iN3t3N', pairedAt: 1759310112.4, lastSeen: 1759400000, expiresAt: 1762000000, name: 7 },
  ];
  const w = hosted(fakeFetch({ '/api/pair/owner': () => [200, { devices }] }));
  const res = await w.readWorkspace();
  assert.deepEqual(res.data.devices.map((d) => [d.lastSeen, d.expiresAt, d.name]),
    [[1759400000, 1762000000, 'Kitchen glasses'], [1759400000, 1762000000, null], [1759400000, 1762000000, null]]);
});

test('per-device revoke is offered only when every device carries lastSeen (a new server)', () => {
  assert.equal(supportsPerDeviceRevoke([]), false);
  assert.equal(supportsPerDeviceRevoke([{ id: 'a', lastSeen: null }]), false);
  assert.equal(supportsPerDeviceRevoke([{ id: 'a', lastSeen: 1 }, { id: 'b', lastSeen: null }]), false);
  assert.equal(supportsPerDeviceRevoke([{ id: 'a', lastSeen: 1 }, { id: 'b', lastSeen: 2 }]), true);
  assert.equal(supportsPerDeviceRevoke(null), false);
});

test('revokeDevice sends exactly {id} and refuses a malformed id without a call', async () => {
  const fetchImpl = fakeFetch({ '/api/pair/revoke': () => [200, { revoked: 1, version: 3 }] });
  const w = hosted(fetchImpl);
  const res = await w.revokeDevice('GS43ULtcZ-iN3t3N');
  assert.equal(res.ok, true);
  assert.deepEqual(fetchImpl.calls[0].body, { id: 'GS43ULtcZ-iN3t3N' });
  for (const bad of ['', '../x', 7, null, 'a'.repeat(65)]) {
    assert.equal((await w.revokeDevice(bad)).code, 'invalid_device_id');
  }
  assert.equal(fetchImpl.calls.length, 1);
});

test('saved notes: list, delete and restore use the owner routes and keep savedAt', async () => {
  const note = { id: '4f8a3b8e-2c1d-4d5e-9f6a-0b1c2d3e4f50', title: 'Locker', text: '4812', savedAt: 1759400000 };
  const fetchImpl = fakeFetch({
    '/api/pair/saved': () => [200, { saved: [note, { ...note, id: 'x2', savedAt: null }], limit: 5, version: 2 }],
    '/api/pair/saved/delete': () => [200, { saved: [], limit: 5, version: 3 }],
    '/api/pair/saved/restore': () => [200, { saved: [note], limit: 5, version: 4 }],
  });
  const w = hosted(fetchImpl);
  const listed = await w.savedNotes();
  assert.deepEqual(listed.data.saved.map((n) => n.savedAt), [1759400000, null]);
  assert.equal(fetchImpl.calls[0].init.method, 'GET');
  assert.equal(fetchImpl.calls[0].headers['X-Aster-Token'], TOKEN);
  assert.deepEqual((await w.deleteNote(note.id)).data, { saved: [], limit: 5 });
  assert.deepEqual(fetchImpl.calls[1].body, { id: note.id });
  assert.equal((await w.restoreNote(note.id)).data.saved[0].id, note.id);
});

test('saved notes on a server without the owner routes report `unsupported`', async () => {
  const w = hosted(fakeFetch({}));
  const res = await w.savedNotes();
  assert.equal(res.ok, false);
  assert.equal(res.unsupported, true);
  const other = hosted(fakeFetch({ '/api/pair/saved': () => [503, { error: { code: 'connection_unavailable' } }] }));
  assert.equal((await other.savedNotes()).unsupported, undefined);
});

test('normaliseSaved defaults the limit and drops malformed rows', () => {
  assert.deepEqual(normaliseSaved({ saved: [{ id: 'a', title: 1 }, null, { nope: 1 }] }), { saved: [{ id: 'a', title: '', text: '', savedAt: null }], limit: 5 });
});
