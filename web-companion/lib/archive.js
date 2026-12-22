// Read, export and delete the earlier version's browser data (API_CONTRACT §8).
// Never creates the database, never migrates it, never touches the workspace key.

import { buildZip, ZipTooLargeError } from './zip.js';
import { exportManifest, audioEntryName, deletionPlan, contentSettings, receiptTouches, briefsToPrune, UNDO_RECEIPT_ID } from './archive-model.js';

export const DB_NAME = 'aster-personal-assistant-v1';
export const DB_VERSION = 1;
export const STORES = ['sessions', 'clips', 'memories', 'settings', 'chunks'];
export const WRITER_LOCK = 'aster-workspace-writer';
// The earlier page's on/off switch. Removed with "Delete everything".
export const LEGACY_LOCAL_KEYS = ['aster-companion-enabled-v1'];

export class ArchiveBlockedError extends Error {
  constructor() { super('archive_blocked'); this.name = 'ArchiveBlockedError'; }
}

/** Open the existing database, or resolve null if it doesn't exist. */
export async function openExisting(idb = globalThis.indexedDB) {
  if (!idb) return null;
  if (typeof idb.databases === 'function') {
    try {
      const list = await idb.databases();
      if (!list.some((d) => d && d.name === DB_NAME)) return null;
    } catch { /* fall through to the open-and-abort probe */ }
  }
  return new Promise((resolve, reject) => {
    let created = false;
    let request;
    try { request = idb.open(DB_NAME, DB_VERSION); } catch { resolve(null); return; }
    request.onupgradeneeded = () => {
      // It didn't exist: abort so no empty database is left behind.
      created = true;
      try { request.transaction.abort(); } catch { /* ignore */ }
    };
    request.onsuccess = () => {
      const db = request.result;
      if (created) { db.close(); resolve(null); return; }
      if (!STORES.every((s) => db.objectStoreNames.contains(s))) { db.close(); resolve(null); return; }
      db.onversionchange = () => db.close();
      resolve(db);
    };
    request.onerror = (e) => {
      if (created) { try { e.preventDefault(); } catch { /* ignore */ } resolve(null); return; }
      reject(request.error || new Error('open failed'));
    };
    request.onblocked = () => reject(new ArchiveBlockedError());
  });
}

function getAll(db, store) {
  return new Promise((resolve, reject) => {
    const tx = db.transaction([store], 'readonly');
    const req = tx.objectStore(store).getAll();
    req.onsuccess = () => resolve(req.result || []);
    req.onerror = () => reject(req.error);
  });
}

/** Everything except recording chunks' audio (those are read on export). */
export async function readArchive(idb = globalThis.indexedDB) {
  const db = await openExisting(idb);
  if (!db) return null;
  try {
    const [sessions, clips, memories, settings] = await Promise.all(['sessions', 'clips', 'memories', 'settings'].map((s) => getAll(db, s)));
    return { sessions, clips, memories, settings };
  } finally {
    db.close();
  }
}

/**
 * True while the earlier version left anything but preferences here: rows, or
 * content in `settings` (such as its undo copy of a note). While this is true
 * the page keeps "Older notes and recordings" and "Delete everything" reachable.
 */
export function hasData(data) {
  return Boolean(data && (data.sessions.length || data.clips.length || data.memories.length || contentSettings(data.settings).length));
}

/** A recording that never finished lives in chunks: join them in memory only. */
async function clipAudio(db, clip) {
  if (clip.blob instanceof Blob && clip.blob.size) return clip.blob;
  const chunks = await new Promise((resolve, reject) => {
    const tx = db.transaction(['chunks'], 'readonly');
    const req = tx.objectStore('chunks').index('clipId').getAll(clip.id);
    req.onsuccess = () => resolve(req.result || []);
    req.onerror = () => reject(req.error);
  });
  const parts = chunks.sort((a, b) => a.id - b.id).map((c) => c.blob).filter((b) => b instanceof Blob);
  if (!parts.length) return null;
  return new Blob(parts, { type: parts[0].type || clip.mimeType || 'audio/webm' });
}

/** Build a zip Blob: aster-archive.json plus audio/<clip>.<ext>. `item` null = everything. */
export async function exportZip(data, { item = null, idb = globalThis.indexedDB, now = new Date() } = {}) {
  const enc = new TextEncoder();
  const manifest = exportManifest(data, { item, exportedAt: now });
  const entries = [{ name: 'aster-archive.json', data: enc.encode(JSON.stringify(manifest, null, 2)), date: now }];
  const clipIds = new Set(manifest.clips.map((c) => c.id));
  const clips = data.clips.filter((c) => clipIds.has(c.id));
  if (clips.length) {
    const db = await openExisting(idb);
    try {
      let total = 0;
      for (const clip of clips) {
        const blob = db ? await clipAudio(db, clip) : null;
        if (!blob) continue;
        total += blob.size;
        if (total > 0xfff00000) throw new ZipTooLargeError();
        entries.push({ name: audioEntryName({ ...clip, mimeType: clip.mimeType || blob.type }), data: new Uint8Array(await blob.arrayBuffer()), date: new Date(clip.createdAt || now) });
      }
    } finally {
      db?.close();
    }
  }
  return new Blob(buildZip(entries), { type: 'application/zip' });
}

async function withWriterLock(run) {
  const locks = globalThis.navigator?.locks;
  if (!locks?.request) return run();
  return locks.request(WRITER_LOCK, { ifAvailable: true }, async (lock) => {
    if (!lock) throw new ArchiveBlockedError(); // an earlier Aster tab is writing
    return run();
  });
}

/** Delete one row's data in one transaction. */
export async function deleteItem(data, item, idb = globalThis.indexedDB) {
  const plan = deletionPlan(data, item);
  return withWriterLock(async () => {
    const db = await openExisting(idb);
    if (!db) return;
    try {
      await new Promise((resolve, reject) => {
        const tx = db.transaction(['sessions', 'clips', 'chunks', 'memories', 'settings'], 'readwrite');
        tx.oncomplete = () => resolve();
        tx.onerror = () => reject(tx.error);
        tx.onabort = () => reject(tx.error || new Error('aborted'));
        const memoryStore = tx.objectStore('memories');
        for (const id of plan.sessionIds) tx.objectStore('sessions').delete(id);
        for (const id of plan.memoryIds) memoryStore.delete(id);
        // Surviving meeting briefs keep no research links to removed notes (as storage.js removeAndPrune).
        const all = memoryStore.getAll();
        all.onsuccess = () => { for (const updated of briefsToPrune(all.result || [], plan.memoryIds)) memoryStore.put(updated); };
        // The earlier page's undo record holds full copies of a note: remove it with that note.
        const receipt = tx.objectStore('settings').get(UNDO_RECEIPT_ID);
        receipt.onsuccess = () => { if (receiptTouches(receipt.result, plan.memoryIds)) tx.objectStore('settings').delete(UNDO_RECEIPT_ID); };
        for (const id of plan.clipIds) {
          tx.objectStore('clips').delete(id);
          const cursor = tx.objectStore('chunks').index('clipId').openCursor(IDBKeyRange.only(id));
          cursor.onsuccess = () => { const c = cursor.result; if (c) { c.delete(); c.continue(); } };
        }
      });
    } finally {
      db.close();
    }
  });
}

/**
 * "Delete everything in this browser": the earlier database and its on/off key only.
 * A blocked delete isn't cancelled (IndexedDB keeps it queued until other tabs
 * close), so this keeps waiting and calls `onBlocked` to say why.
 */
export async function deleteEverything(idb = globalThis.indexedDB, local = globalThis.localStorage, { onBlocked } = {}) {
  const removeKeys = () => { try { for (const k of LEGACY_LOCAL_KEYS) local?.removeItem(k); } catch { /* ignore */ } };
  return withWriterLock(() => new Promise((resolve, reject) => {
    removeKeys(); // only an on/off flag: safe to remove first
    const req = idb.deleteDatabase(DB_NAME);
    req.onsuccess = () => { removeKeys(); resolve(); };
    req.onerror = () => reject(req.error);
    req.onblocked = () => { try { onBlocked?.(); } catch { /* ignore */ } };
  }));
}
