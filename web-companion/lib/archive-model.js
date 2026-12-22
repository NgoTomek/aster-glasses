// Pure model of the earlier version's browser data (API_CONTRACT §8).
// Input: plain arrays read from IndexedDB. Output: rows, deletion plans and
// export manifests. No IndexedDB, no DOM.

import { formatDay, formatDuration, slug } from './format.js';

const strings = (v) => (Array.isArray(v) ? v.filter((x) => typeof x === 'string' && x) : []);
const unique = (v) => [...new Set(strings(v))];

/** Session ids a memory came from (mirrors storage.js sourceSessionIds). */
export function sourceSessionIds(memory) {
  if (!memory || typeof memory !== 'object') return [];
  const values = [memory.sessionId, ...strings(memory.relatedSessionIds), memory.evidence?.sessionId,
    ...strings(memory.evidence?.relatedSessionIds), memory.briefOrigin?.sessionId, memory.evidence?.briefOrigin?.sessionId];
  if (Array.isArray(memory.parentContextEvidence)) for (const s of memory.parentContextEvidence) values.push(s?.sessionId);
  for (const evidence of [memory.memoryEvidence, memory.evidence?.memories]) {
    if (Array.isArray(evidence)) for (const s of evidence) values.push(s?.sessionId, ...strings(s?.relatedSessionIds));
  }
  return unique(values);
}

/** Memory ids a memory copied content from (mirrors research-core copiedMemoryIds). */
export function copiedMemoryIds(memory) {
  const evidence = [...(Array.isArray(memory?.memoryEvidence) ? memory.memoryEvidence : []),
    ...(Array.isArray(memory?.evidence?.memories) ? memory.evidence.memories : [])];
  return unique([memory?.briefOrigin?.memoryId, memory?.evidence?.briefOrigin?.memoryId, ...strings(memory?.relatedMemoryIds),
    ...strings(memory?.dependencyIds), ...strings(memory?.evidence?.relatedMemoryIds),
    ...evidence.flatMap((s) => [s?.id, s?.replacesId, ...strings(s?.relatedMemoryIds), ...strings(s?.dependencyIds)])]);
}

/** Roots plus every memory derived from them (mirrors memoryDeletionIds). */
export function memoryDeletionIds(memories, roots) {
  const removed = new Set(strings(roots));
  let changed = true;
  while (changed) {
    changed = false;
    for (const m of memories) {
      if (m?.id && !removed.has(m.id) && copiedMemoryIds(m).some((id) => removed.has(id))) { removed.add(m.id); changed = true; }
    }
  }
  return [...removed];
}

const clipBelongs = (clip, sessionId) => clip?.sessionId === sessionId || strings(clip?.relatedSessionIds).includes(sessionId);

export const LOOSE_ID = '__loose-notes__';
const COPY_LOOSE = 'Older notes';

/**
 * Rows for W6: one per meeting, plus one "Older notes" row for notes that
 * aren't tied to any remaining meeting.
 * @param {{sessions?:any[], clips?:any[], memories?:any[], chunks?:any[]}} data
 */
export function archiveItems(data, { now = new Date(), timeZone } = {}) {
  const sessions = Array.isArray(data.sessions) ? data.sessions.filter((s) => s && typeof s.id === 'string') : [];
  const clips = Array.isArray(data.clips) ? data.clips.filter((c) => c && typeof c.id === 'string') : [];
  const memories = Array.isArray(data.memories) ? data.memories.filter((m) => m && typeof m.id === 'string') : [];
  const sessionIds = new Set(sessions.map((s) => s.id));

  const items = sessions
    .map((s) => {
      const own = clips.filter((c) => clipBelongs(c, s.id));
      const durationMs = own.reduce((n, c) => n + (Number.isFinite(c.durationMs) ? c.durationMs : 0), 0);
      const notes = memories.filter((m) => sourceSessionIds(m).includes(s.id));
      const title = typeof s.title === 'string' && s.title.trim() ? s.title.trim().slice(0, 120) : 'Untitled meeting';
      const meta = [formatDay(s.createdAt, { now, timeZone }), formatDuration(durationMs),
        own.length && !durationMs ? `${own.length} recording${own.length === 1 ? '' : 's'}` : '',
        notes.length ? `${notes.length} note${notes.length === 1 ? '' : 's'}` : ''].filter(Boolean).join(' · ');
      return { id: s.id, kind: 'session', title, meta, createdAt: s.createdAt || '', clipIds: own.map((c) => c.id), memoryIds: notes.map((m) => m.id) };
    })
    .sort((a, b) => String(b.createdAt).localeCompare(String(a.createdAt)));

  const loose = memories.filter((m) => !sourceSessionIds(m).some((id) => sessionIds.has(id)));
  if (loose.length) {
    const firstDay = loose.map((m) => m.createdAt).filter(Boolean).sort()[0];
    items.push({
      id: LOOSE_ID, kind: 'notes', title: COPY_LOOSE,
      meta: [firstDay ? `Since ${formatDay(firstDay, { now, timeZone })}` : '', `${loose.length} note${loose.length === 1 ? '' : 's'}`].filter(Boolean).join(' · '),
      createdAt: firstDay || '', clipIds: [], memoryIds: loose.map((m) => m.id),
    });
  }
  // Recordings whose meeting is gone still belong to the person: list them too.
  const orphanClips = clips.filter((c) => !strings([c.sessionId, ...strings(c.relatedSessionIds)]).some((id) => sessionIds.has(id)));
  if (orphanClips.length) {
    items.push({ id: '__loose-recordings__', kind: 'recordings', title: 'Other recordings',
      meta: `${orphanClips.length} recording${orphanClips.length === 1 ? '' : 's'}`, createdAt: '', clipIds: orphanClips.map((c) => c.id), memoryIds: [] });
  }
  return items;
}
/**
 * What one row's Delete removes. Chunks are found by clip id at delete time.
 * `extraMemoryIds` are notes copied from this row's notes that are listed under
 * another row: the confirm names how many, and the row's download includes them.
 */
export function deletionPlan(data, item) {
  const memories = Array.isArray(data.memories) ? data.memories : [];
  const sessionIds = item.kind === 'session' ? [item.id] : [];
  const memoryIds = memoryDeletionIds(memories, item.memoryIds);
  const own = new Set(item.memoryIds);
  const extraMemoryIds = memoryIds.filter((id) => !own.has(id));
  return { sessionIds, clipIds: [...item.clipIds], memoryIds, extraMemoryIds };
}

// The earlier page's one-step undo record in `settings` (storage.js). It holds
// full copies of a note as `before`, `after` and sometimes `created`.
export const UNDO_RECEIPT_ID = 'last-glasses-undo';
// Settings records that are preferences, not content.
export const PREFERENCE_SETTING_IDS = Object.freeze(['preferences']);

/** True when the undo receipt copies any note in `removedIds`. */
export function receiptTouches(receipt, removedIds) {
  if (!receipt || typeof receipt !== 'object') return false;
  const removed = new Set(strings(removedIds));
  return [receipt.before, receipt.after, receipt.created].some((r) => r && typeof r.id === 'string' && removed.has(r.id));
}

/** Settings records that hold content (anything but preferences), e.g. the undo receipt. */
export function contentSettings(settings) {
  return (Array.isArray(settings) ? settings : []).filter((s) => s && !PREFERENCE_SETTING_IDS.includes(s.id));
}

/**
 * Drop research links to removed notes from a surviving meeting brief
 * (mirrors brief-research-core pruneBriefResearchLinks). Returns the updated
 * copy, or null when nothing changes. Never edits the input.
 */
export function pruneBriefResearchLinks(record, removedIds) {
  if (record?.kind !== 'meeting-brief' || !Array.isArray(record.brief?.items)) return null;
  const removed = new Set(strings(removedIds));
  const linksTo = (item) => Array.isArray(item?.researchLinks) && item.researchLinks.some((l) => removed.has(l?.researchId));
  if (!record.brief.items.some(linksTo)) return null;
  const copy = structuredClone(record);
  copy.brief.items = copy.brief.items.map((item) => (Array.isArray(item?.researchLinks)
    ? { ...item, researchLinks: item.researchLinks.filter((l) => !removed.has(l?.researchId)) } : item));
  return copy;
}

/** Every surviving brief that needs its research links pruned after removing `removedIds`. */
export function briefsToPrune(memories, removedIds) {
  const removed = new Set(strings(removedIds));
  const out = [];
  for (const m of Array.isArray(memories) ? memories : []) {
    if (!m || removed.has(m.id)) continue;
    const updated = pruneBriefResearchLinks(m, removedIds);
    if (updated) out.push(updated);
  }
  return out;
}

export function audioExtension(mimeType) {
  const t = String(mimeType || '').toLowerCase();
  if (t.includes('mp4') || t.includes('m4a') || t.includes('aac')) return 'm4a';
  if (t.includes('ogg')) return 'ogg';
  if (t.includes('mpeg')) return 'mp3';
  if (t.includes('wav')) return 'wav';
  return 'webm';
}

/** Clip metadata without its audio, for the JSON part of an export. */
export function clipMetadata(clip) {
  if (!clip || typeof clip !== 'object') return clip;
  const { blob, ...rest } = clip; // eslint-disable-line no-unused-vars
  return rest;
}

/**
 * The JSON manifest of an export. `settings` is included verbatim (never displayed).
 * Superset of the earlier aster-memory.json.
 */
export function exportManifest(data, { item = null, exportedAt = new Date() } = {}) {
  const pick = (arr, ids) => (Array.isArray(arr) ? arr.filter((x) => ids.has(x?.id)) : []);
  if (!item) {
    return {
      product: 'Aster', exportedAt: exportedAt.toISOString(),
      sessions: data.sessions || [], clips: (data.clips || []).map(clipMetadata),
      memories: data.memories || [], settings: data.settings || [],
    };
  }
  return {
    product: 'Aster', exportedAt: exportedAt.toISOString(),
    sessions: item.kind === 'session' ? pick(data.sessions, new Set([item.id])) : [],
    clips: pick(data.clips, new Set(item.clipIds)).map(clipMetadata),
    // Everything that row's Delete would remove, so download-then-delete loses nothing.
    memories: pick(data.memories, new Set(deletionPlan(data, item).memoryIds)),
  };
}

/** File name of a clip's audio inside a zip. */
export function audioEntryName(clip) {
  return `audio/${slug(clip.id, 'recording')}.${audioExtension(clip.mimeType || clip.blob?.type)}`;
}
