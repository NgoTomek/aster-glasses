// In-memory stand-in for the hosted Aster API, for local clicking-through only.
// It follows API_CONTRACT.md: same routes, fields, error codes and limits, including the
// backend big round (2026-10-01): devices[].lastSeen/expiresAt/name, revoke {id}, rename,
// and the owner saved-notes routes. `legacy: true` emulates the deployed server from before
// that round (no lastSeen, no owner notes routes, revoke ignores `id`), so the page's
// fallbacks can be exercised.
// Memory v2 (MEMORY_SPEC §7.5, BUILD_PLAN §3.4): GET /api/pair/memory, POST /api/pair/memory/wipe,
// GET /api/pair/clips, POST /api/pair/clips/delete. The mock holds counts only, like the server.
//
// Never deploy this. It has no persistence and a printed development access code.

import crypto from 'node:crypto';

const json = (res, status, body, extra = {}) => {
  const data = JSON.stringify(body);
  res.writeHead(status, { 'Content-Type': 'application/json', 'Cache-Control': 'no-store', 'Content-Length': Buffer.byteLength(data), ...extra });
  res.end(data);
};
const fail = (res, status, code, message = code) =>
  json(res, status, { error: { code, message } }, status === 429 ? { 'Retry-After': '60' } : {});

async function readBody(req, limit) {
  const chunks = [];
  let size = 0;
  for await (const chunk of req) {
    size += chunk.length;
    if (size > limit) return { tooLarge: true };
    chunks.push(chunk);
  }
  try { return { value: JSON.parse(Buffer.concat(chunks).toString('utf8') || 'null') }; } catch { return { invalid: true }; }
}

const DAY_MS = 86_400_000;
const UUID = /^[0-9a-f]{8}-[0-9a-f]{4}-[1-8][0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$/;
const IDLE_MS = 30 * DAY_MS;

export function createMockApi({ accessCode = 'aster-dev-access-code-0000000000000000', now = () => Date.now(), log = () => {}, legacy = false } = {}) {
  const tokens = new Map();      // token -> {ownerHash, expires}
  const owners = new Map();      // ownerHash -> {devices:[], claims:[], saved:[], lastDeleted:null, version}
  const pending = new Map();     // code -> {expires, owner:null|hash, decided:null}
  const authTimes = [];
  const sha = (v) => crypto.createHash('sha256').update(v).digest('hex');
  const S = { failNext: '', offlineApi: false };

  const ownerRecord = (hash) => {
    if (!owners.has(hash)) owners.set(hash, { devices: [], claims: [], saved: [], lastDeleted: null, version: 1,
      memory: { backup: false, items: 0, lastChange: null, wipedAt: null, memoryMoved: false }, clips: [] });
    return owners.get(hash);
  };
  const prune = () => {
    const t = now();
    for (const [code, p] of pending) if (p.expires <= t) pending.delete(code);
    for (const rec of owners.values()) rec.devices = rec.devices.filter((d) => d.expires > t);
  };
  const deviceView = (d) => (legacy ? { id: d.id, pairedAt: d.pairedAt }
    : { id: d.id, pairedAt: d.pairedAt, lastSeen: d.lastSeen, expiresAt: d.expires / 1000, ...(d.name ? { name: d.name } : {}) });
  const authorised = (req) => {
    const token = req.headers['x-aster-token'];
    const owner = req.headers['x-aster-owner'];
    if (typeof token !== 'string' || typeof owner !== 'string') return null;
    const entry = tokens.get(token);
    if (!entry || entry.expires <= now() || entry.ownerHash !== sha(owner)) return null;
    return entry.ownerHash;
  };

  /** Mock lens/phone side: show a code on the "lens". */
  function startCode(ttlSeconds = 60) {
    prune();
    let code;
    do code = String(crypto.randomInt(0, 1_000_000)).padStart(6, '0'); while (pending.has(code));
    const ttl = Math.min(Math.max(Number(ttlSeconds) || 60, 1), 60);
    pending.set(code, { expires: now() + ttl * 1000, owner: null, decided: null });
    log(`lens shows code ${code}`);
    return { code, expiresIn: ttl };
  }
  /** Mock phone side: approve or decline the most recent claimed code. */
  function decide(approved) {
    prune();
    const claimed = [...pending.entries()].filter(([, p]) => p.owner && !p.decided).pop();
    if (!claimed) return { ok: false, reason: 'No claimed code is waiting.' };
    const [code, p] = claimed;
    pending.delete(code);
    const rec = ownerRecord(p.owner);
    rec.claims = rec.claims.filter((c) => c !== code);
    if (!approved) return { ok: true, decided: 'declined' };
    const t = now();
    rec.devices.push({ id: crypto.randomBytes(12).toString('base64url'), pairedAt: t / 1000, lastSeen: t / 1000,
      expires: t + (legacy ? DAY_MS : IDLE_MS), name: null });
    rec.version++;
    return { ok: true, decided: 'approved' };
  }

  async function handle(req, res, path) {
    const method = req.method;
    if (S.offlineApi) { req.socket.destroy(); return; }
    if (S.failNext && path !== '/api/status') { const code = S.failNext; S.failNext = ''; return fail(res, code === 'connection_unavailable' ? 503 : 429, code); }

    if (method === 'GET' && path === '/api/health') return json(res, 200, { status: 'ready' });
    if (method === 'GET' && path === '/api/status') {
      return json(res, 200, { configured: true, verified: false, model: 'mock', provider: 'openai', authorizationRequired: true, authorized: Boolean(authorised(req)) });
    }
    if (method === 'GET' && path === '/api/pair/saved') {
      if (legacy) return fail(res, 404, 'not_found');
      if (req.headers['x-aster-device']) return fail(res, 403, 'owner_scope');
      const hash = authorised(req);
      if (!hash) return fail(res, 401, 'auth_required');
      const rec = ownerRecord(hash);
      return json(res, 200, { saved: rec.saved, limit: 5, version: rec.version });
    }
    if (method === 'GET' && (path === '/api/pair/memory' || path === '/api/pair/clips')) {
      if (legacy) return fail(res, 404, 'not_found');
      if (req.headers['x-aster-device']) return fail(res, 403, 'owner_scope');
      const hash = authorised(req);
      if (!hash) return fail(res, 401, 'auth_required');
      const rec = ownerRecord(hash);
      if (path === '/api/pair/clips') return json(res, 200, { clips: rec.clips, limit: 50 });
      const m = rec.memory;
      return json(res, 200, { backup: m.backup, items: m.items, memoryMoved: m.memoryMoved,
        ...(m.lastChange ? { lastChange: m.lastChange } : {}), ...(m.wipedAt ? { wipedAt: m.wipedAt } : {}) });
    }
    if (method !== 'POST') return fail(res, 404, 'not_found');

    if (legacy && (path.startsWith('/api/pair/saved') || path.startsWith('/api/pair/memory') || path.startsWith('/api/pair/clips')
      || path === '/api/pair/device/name')) return fail(res, 404, 'not_found');
    if (req.headers['x-aster-device']) return fail(res, 403, path.startsWith('/api/pair/saved') ? 'owner_scope' : 'device_scope');
    if (!req.headers.origin) return fail(res, 403, 'invalid_origin');
    if (String(req.headers['content-type'] || '').split(';')[0].trim() !== 'application/json') return fail(res, 415, 'invalid_content_type');
    const body = await readBody(req, path === '/api/auth/session' ? 2048 : 65536);
    if (body.tooLarge) return fail(res, 413, 'request_too_large');
    if (body.invalid || !body.value || typeof body.value !== 'object' || Array.isArray(body.value)) return fail(res, 400, 'invalid_request');
    const payload = body.value;

    if (path === '/api/auth/session') {
      const t = now();
      while (authTimes.length && authTimes[0] <= t - 60_000) authTimes.shift();
      if (authTimes.length >= 12) return fail(res, 429, 'auth_rate_limited');
      authTimes.push(t);
      const keys = Object.keys(payload).sort().join(',');
      if (keys !== 'code,owner') return fail(res, 400, 'invalid_request');
      if (typeof payload.owner !== 'string' || !/^[A-Za-z0-9_-]{32,128}$/.test(payload.owner)) return fail(res, 400, 'invalid_workspace');
      if (payload.code !== accessCode) return fail(res, 401, 'invalid_access_code');
      const token = `${crypto.randomBytes(48).toString('base64url')}.${crypto.randomBytes(32).toString('base64url')}`;
      tokens.set(token, { ownerHash: sha(payload.owner), expires: t + 604_800_000 });
      return json(res, 200, { token, expiresIn: 604800 });
    }

    const hash = authorised(req);
    if (!hash) return fail(res, 401, 'auth_required');
    prune();
    const rec = ownerRecord(hash);

    switch (path) {
      case '/api/pair/owner':
        if (payload.display !== undefined && (typeof payload.display !== 'object' || Array.isArray(payload.display))) return fail(res, 400, 'invalid_display');
        return json(res, 200, { sessionId: hash.slice(0, 12), version: rec.version, connection: 'waiting', devices: rec.devices.map(deviceView) });
      case '/api/pair/claim': {
        if (typeof payload.assistant !== 'boolean') return fail(res, 400, 'invalid_assistant_grant');
        if (typeof payload.code !== 'string' || !/^[0-9]{6}$/.test(payload.code)) return fail(res, 400, 'invalid_code');
        const t = now();
        rec.attempts = (rec.attempts || []).filter((x) => x > t - 60_000);
        if (rec.attempts.length >= 10) return fail(res, 429, 'too_many_attempts');
        rec.attempts.push(t);
        if (rec.devices.length + rec.claims.length >= 5) return fail(res, 429, 'device_limit');
        const p = pending.get(payload.code);
        if (!p || p.owner) return fail(res, 404, 'code_unavailable');
        p.owner = hash;
        rec.claims.push(payload.code);
        log(`code ${payload.code} claimed; approve or decline it on the mock phone page`);
        return json(res, 200, { status: 'claimed', expiresIn: Math.max(0, Math.ceil((p.expires - t) / 1000)) });
      }
      case '/api/pair/revoke': {
        if (!legacy && payload.id !== undefined) {
          if (typeof payload.id !== 'string' || !/^[A-Za-z0-9_-]{8,64}$/.test(payload.id)) return fail(res, 400, 'invalid_device_id');
          const before = rec.devices.length;
          rec.devices = rec.devices.filter((d) => d.id !== payload.id);
          if (rec.devices.length === before) return fail(res, 404, 'device_unknown');
          rec.version++;
          return json(res, 200, { revoked: 1, version: rec.version });
        }
        // The deployed server ignores `id`: every device goes.
        const revoked = rec.devices.length;
        rec.devices = [];
        for (const code of rec.claims) pending.delete(code);
        rec.claims = [];
        rec.version++;
        return json(res, 200, { revoked, version: rec.version });
      }
      case '/api/pair/device/name': {
        const keys = Object.keys(payload).sort().join(',');
        if (keys !== 'id,name') return fail(res, 400, 'invalid_request');
        const device = rec.devices.find((d) => d.id === payload.id);
        if (!device) return fail(res, 404, 'device_unknown');
        const name = payload.name === null ? '' : String(payload.name).split(/\s+/).filter(Boolean).join(' ');
        if (name.length > 40 || /[\u0000-\u001f\u007f]/.test(String(payload.name ?? ''))) return fail(res, 400, 'invalid_device_name');
        device.name = name || null;
        return json(res, 200, { device: deviceView(device) });
      }
      case '/api/pair/saved/delete': {
        if (Object.keys(payload).join() !== 'id' || !UUID.test(String(payload.id))) return fail(res, 400, 'invalid_request');
        // Like the server: deleting an id that isn't there changes nothing and still answers 200.
        const i = rec.saved.findIndex((n) => n.id === payload.id);
        if (i >= 0) {
          rec.lastDeleted = { note: rec.saved[i], index: i, version: rec.version + 1 };
          rec.saved.splice(i, 1);
          rec.version++;
        }
        return json(res, 200, { saved: rec.saved, limit: 5, version: rec.version });
      }
      case '/api/pair/saved/restore': {
        const last = rec.lastDeleted;
        if (!last || last.note.id !== payload.id || last.version !== rec.version) return fail(res, 409, 'undo_unavailable');
        if (rec.saved.length >= 5) return fail(res, 409, 'saved_notes_full');
        // The server appends a restored note (insertion order); keep that order here too.
        rec.saved.push(last.note);
        rec.lastDeleted = null;
        rec.version++;
        return json(res, 200, { saved: rec.saved, limit: 5, version: rec.version });
      }
      case '/api/pair/memory/wipe': {
        if (Object.keys(payload).join() !== 'confirm' || payload.confirm !== 'wipe') return fail(res, 400, 'invalid_request');
        const t = Math.floor(now() / 1000);
        Object.assign(rec.memory, { items: 0, wipedAt: t, lastChange: t });
        return json(res, 200, { wipedAt: t });
      }
      case '/api/pair/clips/delete': {
        if (Object.keys(payload).join() !== 'id' || typeof payload.id !== 'string') return fail(res, 400, 'invalid_request');
        rec.clips = rec.clips.filter((c) => c.id !== payload.id);
        return json(res, 200, { clips: rec.clips, limit: 50 });
      }
      default:
        return fail(res, 404, 'not_found');
    }
  }

  // Controls used by the mock phone page (tools/mock/) and by tests.
  const control = {
    startCode,
    approve: () => decide(true),
    decline: () => decide(false),
    expireSessions() { for (const entry of tokens.values()) entry.expires = now() - 1; },
    addDevice(name = null) {
      const t = now();
      for (const rec of owners.values()) {
        rec.devices.push({ id: crypto.randomBytes(12).toString('base64url'), pairedAt: t / 1000 - 3600, lastSeen: t / 1000,
          expires: t + (legacy ? DAY_MS : IDLE_MS), name });
        rec.version++;
      }
    },
    addNote(text) {
      for (const rec of owners.values()) {
        if (rec.saved.length >= 5) continue;
        rec.saved.push({ id: crypto.randomUUID(), title: text.slice(0, 40), text, savedAt: now() / 1000 });
        rec.version++;
      }
    },
    /** Memory v2: the summary the server would report (counts only). */
    setMemory(fields) {
      for (const rec of owners.values()) Object.assign(rec.memory, fields);
    },
    addClip(text) {
      for (const rec of owners.values()) {
        if (rec.clips.length >= 50) continue;
        rec.clips.push({ id: crypto.randomUUID(), title: text.slice(0, 40), text, savedAt: Math.floor(now() / 1000) });
      }
    },
    failNext(code) { S.failNext = code; },
    setApiDown(down) { S.offlineApi = Boolean(down); },
    snapshot() {
      prune();
      return {
        codes: [...pending.entries()].map(([code, p]) => ({ code, expiresIn: Math.ceil((p.expires - now()) / 1000), claimed: Boolean(p.owner) })),
        workspaces: [...owners.values()].map((r) => ({ devices: r.devices.length, claims: r.claims.length, notes: r.saved.length })),
      };
    },
  };

  return { handle, control };
}
