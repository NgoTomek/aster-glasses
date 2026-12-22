// Workspace session and the few routes the web page uses (API_CONTRACT.md).
//
// Storage keys are the existing ones, so a browser that already used the
// earlier page keeps its workspace (and its paired glasses):
//   localStorage   aster.pairing-owner.v1        workspace key (never deleted here)
//   sessionStorage aster.companion-session.v1    signed session, this tab only
//   sessionStorage aster.companion-session-expires.v1  ms epoch, to tell "7 days" from "rotated"

export const OWNER_KEY = 'aster.pairing-owner.v1';
export const SESSION_KEY = 'aster.companion-session.v1';
export const EXPIRES_KEY = 'aster.companion-session-expires.v1';

// Constant card: repeat owner reads must not bump the workspace version.
export const OWNER_DISPLAY = Object.freeze({ kind: 'idle', label: 'Ready', title: 'Aster', total: 1, page: 0 });

const validOwner = (v) => typeof v === 'string' && /^[a-f0-9]{64}$/.test(v);
const validToken = (v) => typeof v === 'string' && v.length >= 32 && v.length <= 2048 && /^[A-Za-z0-9_.-]+$/.test(v);
const LOCK_CODES = new Set(['auth_required', 'invalid_token', 'owner_required']);

export class StorageUnavailableError extends Error {
  constructor() { super('storage_unavailable'); this.name = 'StorageUnavailableError'; }
}

/** @typedef {{ok:true, status:number, data:any} | {ok:false, status:number, code:string, network?:boolean, stale?:boolean}} Result */

export class Workspace {
  #fetch; #local; #session; #crypto; #now; #onLocked;
  #token = null; #expiresAt = 0; #generation = 0;
  /** 'hosted' | 'local' | 'unknown' */
  mode = 'unknown';

  constructor({ fetchImpl, localStorage, sessionStorage, cryptoImpl, now = () => Date.now(), onLocked = () => {} } = {}) {
    this.#fetch = fetchImpl || ((...a) => globalThis.fetch(...a));
    this.#local = localStorage;
    this.#session = sessionStorage;
    this.#crypto = cryptoImpl || globalThis.crypto;
    this.#now = now;
    this.#onLocked = onLocked;
    try {
      const token = this.#session?.getItem(SESSION_KEY);
      if (validToken(token)) {
        this.#token = token;
        const exp = Number(this.#session.getItem(EXPIRES_KEY));
        this.#expiresAt = Number.isFinite(exp) ? exp : 0;
      }
    } catch { /* blocked storage: start locked */ }
  }

  get unlocked() { return Boolean(this.#token); }
  get expiresAt() { return this.#expiresAt; }

  /** True when a stored session is known to be past its 7 days. */
  sessionLapsed() {
    return Boolean(this.#token && this.#expiresAt && this.#now() >= this.#expiresAt);
  }

  /** Can this browser keep a workspace at all? */
  storageWorks() {
    try { this.owner(); return true; } catch { return false; }
  }

  owner() {
    try {
      let owner = this.#local.getItem(OWNER_KEY);
      if (!validOwner(owner)) {
        const bytes = new Uint8Array(32);
        this.#crypto.getRandomValues(bytes);
        owner = Array.from(bytes, (b) => b.toString(16).padStart(2, '0')).join('');
        this.#local.setItem(OWNER_KEY, owner);
        if (this.#local.getItem(OWNER_KEY) !== owner) throw new Error('not kept');
      }
      return owner;
    } catch {
      throw new StorageUnavailableError();
    }
  }

  /** Why the session ended, for the W1 note. */
  lockReason() {
    if (this.#expiresAt && this.#now() >= this.#expiresAt - 5000) return 'expired7';
    return 'expiredEarly';
  }

  /** Browser-only lock. There is no server logout; the token just stops being kept. */
  lock() {
    this.#generation++;
    this.#token = null;
    this.#expiresAt = 0;
    try { this.#session?.removeItem(SESSION_KEY); this.#session?.removeItem(EXPIRES_KEY); } catch { /* ignore */ }
  }

  #store(token, expiresIn) {
    this.#token = token;
    this.#expiresAt = this.mode === 'hosted' && Number.isFinite(expiresIn) ? this.#now() + expiresIn * 1000 : 0;
    if (this.mode !== 'hosted') return; // the local server's token is per process; keep it in memory
    try {
      this.#session?.setItem(SESSION_KEY, token);
      this.#session?.setItem(EXPIRES_KEY, String(this.#expiresAt));
    } catch { /* this open tab still works */ }
  }

  async #raw(path, { method = 'GET', body, auth = true } = {}) {
    const headers = {};
    if (body !== undefined) headers['Content-Type'] = 'application/json';
    if (auth && this.#token) {
      headers['X-Aster-Token'] = this.#token;
      headers['X-Aster-Owner'] = this.owner();
    }
    let response;
    try {
      response = await this.#fetch(path, {
        method, headers, cache: 'no-store', credentials: 'same-origin',
        body: body === undefined ? undefined : JSON.stringify(body),
      });
    } catch {
      return { ok: false, status: 0, code: 'network', network: true };
    }
    let data = null;
    try { data = await response.json(); } catch { /* non-JSON */ }
    if (response.ok) return { ok: true, status: response.status, data };
    const code = data && data.error && typeof data.error.code === 'string' ? data.error.code : '';
    return { ok: false, status: response.status, code };
  }

  /**
   * First call on load. Tells hosted from local, and whether a stored session
   * still works. Returns 'unlocked' | 'locked' | 'lapsed' | 'unreachable'.
   */
  async check() {
    const generation = this.#generation;
    if (this.sessionLapsed()) { this.lock(); return 'lapsed'; }
    const res = await this.#raw('/api/status', { auth: true });
    if (generation !== this.#generation) return 'locked';
    if (!res.ok) return res.network || res.status >= 500 ? 'unreachable' : 'locked';
    const data = res.data || {};
    if (data.authorizationRequired === true) {
      this.mode = 'hosted';
      if (this.#token && data.authorized === true) return 'unlocked';
      if (this.#token) { const lapsed = this.lockReason() === 'expired7'; this.lock(); return lapsed ? 'lapsed' : 'locked-early'; }
      return 'locked';
    }
    // Local development server: no access code, it hands out a per-process token.
    if (validToken(data.token)) {
      this.mode = 'local';
      this.#store(data.token);
      return 'unlocked';
    }
    return 'unreachable';
  }

  /** @returns {Promise<Result>} */
  async unlock(code) {
    const generation = ++this.#generation;
    const owner = this.owner();
    const res = await this.#raw('/api/auth/session', { method: 'POST', body: { code: String(code).trim(), owner }, auth: false });
    if (generation !== this.#generation) return { ok: false, status: 0, code: 'cancelled', stale: true };
    if (!res.ok) return res;
    if (!validToken(res.data?.token)) return { ok: false, status: 500, code: 'invalid_session' };
    this.mode = 'hosted';
    this.#store(res.data.token, Number(res.data.expiresIn) || 604800);
    return { ok: true, status: res.status, data: { expiresIn: res.data.expiresIn } };
  }

  /** Authorised call. Ends the session on a lock code; refreshes once in local mode. */
  async request(path, options = {}, retried = false) {
    if (!this.#token) return { ok: false, status: 401, code: 'auth_required' };
    const generation = this.#generation;
    const sent = this.#token;
    const res = await this.#raw(path, options);
    if (generation !== this.#generation) return { ok: false, status: 0, code: 'cancelled', stale: true };
    if (!res.ok && LOCK_CODES.has(res.code) && sent === this.#token) {
      if (this.mode === 'local' && !retried) {
        const again = await this.check();
        if (again === 'unlocked') return this.request(path, options, true);
      }
      const reason = this.lockReason();
      this.lock();
      this.#onLocked(reason);
    }
    return res;
  }

  /** The only owner read: attach + constant card. Returns {devices:[{id,pairedAt,lastSeen?}]}. */
  async readWorkspace() {
    const res = await this.request('/api/pair/owner', { method: 'POST', body: { display: OWNER_DISPLAY } });
    if (!res.ok) return res;
    const devices = Array.isArray(res.data?.devices)
      ? res.data.devices
        .filter((d) => d && typeof d.id === 'string')
        .map((d) => ({
          id: d.id,
          pairedAt: Number.isFinite(d.pairedAt) ? d.pairedAt : null,
          // Only if the server ever sends it (gap G3). Never derived from `connection`.
          lastSeen: Number.isFinite(d.lastSeen) ? d.lastSeen : null,
          expiresAt: Number.isFinite(d.expiresAt) ? d.expiresAt : null,
          // G7: optional, set on the glasses or by the rename route; plain text, at most 40 characters.
          name: typeof d.name === 'string' && d.name.trim() && d.name.length <= 40 ? d.name.trim() : null,
        }))
      : [];
    return { ok: true, status: res.status, data: { devices } };
  }

  async claim(code) {
    const send = () => this.request('/api/pair/claim', { method: 'POST', body: { code, assistant: true } });
    let res = await send();
    if (!res.ok && res.code === 'workspace_unavailable') {
      const attached = await this.readWorkspace();
      if (attached.ok) res = await send();
    }
    return res;
  }

  /** One device by id (G6). Only call this when `supportsPerDeviceRevoke(devices)` is true. */
  async revokeDevice(id) {
    if (typeof id !== 'string' || !/^[A-Za-z0-9_-]{8,64}$/.test(id)) return { ok: false, status: 400, code: 'invalid_device_id' };
    return this.request('/api/pair/revoke', { method: 'POST', body: { id } });
  }

  async revoke() {
    let res = await this.request('/api/pair/revoke', { method: 'POST', body: {} });
    if (!res.ok && res.code === 'workspace_unavailable') {
      const attached = await this.readWorkspace();
      if (!attached.ok) return attached;
      if (!attached.data.devices.length) return { ok: true, status: 200, data: { revoked: 0 } };
      res = await this.request('/api/pair/revoke', { method: 'POST', body: {} });
    }
    return res;
  }

  // Owner saved-notes routes (gap G1). Used only when CONFIG.ownerSavedNotes is on.
  async savedNotes() {
    const res = await this.request('/api/pair/saved');
    // A server from before the owner routes answers 404: say so, so the page can fall back.
    if (!res.ok && res.status === 404) return { ...res, unsupported: true };
    if (!res.ok) return res;
    return { ok: true, status: res.status, data: normaliseSaved(res.data) };
  }
  async deleteNote(id) {
    const res = await this.request('/api/pair/saved/delete', { method: 'POST', body: { id } });
    return res.ok ? { ...res, data: normaliseSaved(res.data) } : res;
  }
  async restoreNote(id) {
    const res = await this.request('/api/pair/saved/restore', { method: 'POST', body: { id } });
    return res.ok ? { ...res, data: normaliseSaved(res.data) } : res;
  }

  // Memory v2 owner routes (gap G13, MEMORY_SPEC §7.5). Used only when CONFIG.ownerMemory is on.
  // The server never sees note text: the summary is counts and dates only.
  async memorySummary() {
    const res = await this.request('/api/pair/memory');
    if (!res.ok && res.status === 404) return { ...res, unsupported: true };
    if (!res.ok) return res;
    return { ok: true, status: res.status, data: normaliseMemorySummary(res.data) };
  }
  /** Erases the encrypted backup; the phone erases its copy when it next connects. */
  async wipeMemory() {
    const res = await this.request('/api/pair/memory/wipe', { method: 'POST', body: { confirm: 'wipe' } });
    return res.ok ? { ...res, data: { wipedAt: toMs(res.data?.wipedAt) } } : res;
  }
  async clips() {
    const res = await this.request('/api/pair/clips');
    if (!res.ok && res.status === 404) return { ...res, unsupported: true };
    return res.ok ? { ...res, data: normaliseClips(res.data) } : res;
  }
  async deleteClip(id) {
    if (typeof id !== 'string' || !id || id.length > 64) return { ok: false, status: 400, code: 'invalid_request' };
    const res = await this.request('/api/pair/clips/delete', { method: 'POST', body: { id } });
    return res.ok ? { ...res, data: normaliseClips(res.data) } : res;
  }
}

/** Epoch seconds, epoch ms or an RFC 3339 string → ms epoch; anything else → null. */
export function toMs(v) {
  if (Number.isFinite(v)) return v < 1e12 ? v * 1000 : v;
  if (typeof v === 'string' && v) { const t = Date.parse(v); return Number.isFinite(t) ? t : null; }
  return null;
}

/** {backup, items, lastChange?, wipedAt?, memoryMoved} (no type counts: the server has none). */
export function normaliseMemorySummary(data) {
  return {
    backup: data?.backup === true,
    items: Number.isInteger(data?.items) && data.items >= 0 ? data.items : null,
    lastChange: toMs(data?.lastChange),
    wipedAt: toMs(data?.wipedAt),
    memoryMoved: data?.memoryMoved === true,
  };
}

export function normaliseClips(data) {
  const limit = Number.isInteger(data?.limit) && data.limit > 0 ? data.limit : 50;
  const clips = Array.isArray(data?.clips)
    ? data.clips
      .filter((c) => c && typeof c.id === 'string')
      .map((c) => ({
        id: c.id,
        title: typeof c.title === 'string' ? c.title : '',
        text: typeof c.text === 'string' ? c.text : '',
        savedAt: toMs(c.savedAt),
      }))
    : [];
  return { clips, limit };
}

/**
 * Per-device Disconnect is safe only on a server that knows `revoke {id}`. Such a server also
 * reports `lastSeen` for every device; an older one returns only `id` and `pairedAt`, and would
 * read `{id}` as "disconnect everything".
 */
export function supportsPerDeviceRevoke(devices) {
  return Array.isArray(devices) && devices.length > 0 && devices.every((d) => d && Number.isFinite(d.lastSeen));
}

export function normaliseSaved(data) {
  const limit = Number.isInteger(data?.limit) && data.limit > 0 ? data.limit : 5;
  const saved = Array.isArray(data?.saved)
    ? data.saved
      .filter((n) => n && typeof n.id === 'string')
      .map((n) => ({
        id: n.id,
        title: typeof n.title === 'string' ? n.title : '',
        text: typeof n.text === 'string' ? n.text : '',
        savedAt: Number.isFinite(n.savedAt) ? n.savedAt : null,
      }))
    : [];
  return { saved, limit };
}
