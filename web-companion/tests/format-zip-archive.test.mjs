import test from 'node:test';
import assert from 'node:assert/strict';
import { formatPairedAt, formatLastSeen, formatTime, formatDay, formatDuration, deviceLabel, sortDevices, datedName, slug } from '../lib/format.js';
import { crc32, buildZip, readStoredZip, safeEntryName } from '../lib/zip.js';
import { archiveItems, deletionPlan, exportManifest, audioExtension, LOOSE_ID, memoryDeletionIds, receiptTouches, contentSettings, pruneBriefResearchLinks, briefsToPrune, UNDO_RECEIPT_ID } from '../lib/archive-model.js';
import { hasData, deleteEverything, LEGACY_LOCAL_KEYS } from '../lib/archive.js';

const TZ = 'Europe/London';
const NOW = new Date('2026-10-01T15:00:00Z');

test('paired-at and last-seen formatting', () => {
  const t = Date.parse('2026-10-01T08:12:00Z') / 1000; // 09:12 BST
  assert.equal(formatPairedAt(t, { now: NOW, timeZone: TZ }), '1 Oct, 09:12');
  assert.equal(formatPairedAt(Date.parse('2025-12-31T23:30:00Z') / 1000, { now: NOW, timeZone: TZ }), '31 Dec 2025, 23:30');
  assert.equal(formatPairedAt(null), '—');
  assert.equal(formatLastSeen(null), '—');
  assert.equal(formatLastSeen(Date.parse('2026-10-01T13:02:00Z') / 1000, { now: NOW, timeZone: TZ }), 'today, 14:02');
  assert.equal(formatLastSeen(Date.parse('2026-09-30T17:40:00Z') / 1000, { now: NOW, timeZone: TZ }), '30 Sep, 18:40');
  assert.equal(formatTime(new Date('2026-10-01T08:12:00Z'), TZ), '09:12');
  assert.equal(formatTime(new Date('nope')), '—');
});

test('days, durations, labels, names', () => {
  assert.equal(formatDay('2026-09-12T10:00:00Z', { now: NOW, timeZone: TZ }), '12 Sep');
  assert.equal(formatDay('', { now: NOW }), '');
  assert.equal(formatDuration(24 * 60_000), '24 min');
  assert.equal(formatDuration(40_000), '40 s');
  assert.equal(formatDuration(65 * 60_000), '1 h 05 min');
  assert.equal(formatDuration(null), '');
  assert.equal(deviceLabel('GS43ULtcZ-iN3a41f'), 'Glasses …a41f');
  assert.equal(deviceLabel('GS43ULtcZ-iN3a41f', ' Kitchen glasses '), 'Kitchen glasses');
  assert.equal(deviceLabel('GS43ULtcZ-iN3a41f', '   '), 'Glasses …a41f');
  assert.equal(deviceLabel('GS43ULtcZ-iN3a41f', null), 'Glasses …a41f');
  assert.deepEqual(sortDevices([{ id: 'a', pairedAt: 1 }, { id: 'b', pairedAt: 3 }, { id: 'c' }, null]).map((d) => d.id), ['b', 'a', 'c']);
  assert.equal(datedName('aster-archive', NOW, TZ), 'aster-archive-2026-10-01');
  assert.equal(slug('Product sync / Q3!'), 'product-sync-q3');
  assert.equal(slug('???'), 'item');
});

test('crc32 matches known vectors', () => {
  const enc = new TextEncoder();
  assert.equal(crc32(enc.encode('123456789')), 0xcbf43926);
  assert.equal(crc32(new Uint8Array(0)), 0);
  const whole = crc32(enc.encode('hello world'));
  assert.equal(crc32(enc.encode(' world'), crc32(enc.encode('hello'))), whole);
});

test('zip round-trips names and bytes', () => {
  const enc = new TextEncoder();
  const parts = buildZip([
    { name: 'aster-archive.json', data: enc.encode('{"a":1}'), date: NOW },
    { name: 'audio/clip.webm', data: new Uint8Array([1, 2, 3, 255]) },
    { name: 'audio/clip.webm', data: new Uint8Array([9]) },
    { name: '../../etc/naïve.txt', data: enc.encode('x') },
  ]);
  const bytes = new Uint8Array(parts.reduce((n, p) => n + p.length, 0));
  let o = 0; for (const p of parts) { bytes.set(p, o); o += p.length; }
  const entries = readStoredZip(bytes);
  assert.deepEqual(entries.map((e) => e.name), ['aster-archive.json', 'audio/clip.webm', 'audio/clip-2.webm', 'etc/naïve.txt']);
  assert.ok(entries.every((e) => e.crcOk));
  assert.deepEqual([...entries[1].data], [1, 2, 3, 255]);
  assert.equal(new TextDecoder().decode(entries[0].data), '{"a":1}');
  assert.equal(safeEntryName('/a\\b/../c'), 'a/b/c');
});

const DATA = {
  sessions: [
    { id: 's1', title: 'Product sync', createdAt: '2026-09-12T10:00:00Z' },
    { id: 's2', title: '', createdAt: '2026-09-20T10:00:00Z' },
  ],
  clips: [
    { id: 'c1', sessionId: 's1', durationMs: 20 * 60_000, mimeType: 'audio/webm', blob: { size: 3 } },
    { id: 'c2', sessionId: 's1', durationMs: 4 * 60_000, mimeType: 'audio/mp4' },
    { id: 'c3', sessionId: 'gone', durationMs: null },
  ],
  memories: [
    { id: 'm1', sessionId: 's1', title: 'Brief', createdAt: '2026-09-12T11:00:00Z' },
    { id: 'm2', title: 'Loose', createdAt: '2026-09-03T09:00:00Z' },
    { id: 'm3', title: 'Derived from m1', relatedMemoryIds: ['m1'] },
  ],
  settings: [{ id: 'preferences', speed: 'quick' }],
};

test('archive rows: meetings newest first, then loose notes and orphan recordings', () => {
  const items = archiveItems(DATA, { now: NOW, timeZone: TZ });
  assert.deepEqual(items.map((i) => i.title), ['Untitled meeting', 'Product sync', 'Older notes', 'Other recordings']);
  const sync = items[1];
  assert.equal(sync.meta, '12 Sep · 24 min · 1 note');
  assert.deepEqual(sync.clipIds, ['c1', 'c2']);
  const loose = items.find((i) => i.id === LOOSE_ID);
  assert.deepEqual(loose.memoryIds, ['m2', 'm3']);
  assert.equal(loose.meta, 'Since 3 Sep · 2 notes');
});

test('deleting a meeting removes derived notes too (mirrors storage.js)', () => {
  const items = archiveItems(DATA, { now: NOW, timeZone: TZ });
  const plan = deletionPlan(DATA, items[1]);
  assert.deepEqual(plan.sessionIds, ['s1']);
  assert.deepEqual(plan.clipIds, ['c1', 'c2']);
  assert.deepEqual(plan.memoryIds.sort(), ['m1', 'm3']);
  assert.deepEqual(plan.extraMemoryIds, ['m3']); // named in the confirm
  assert.deepEqual(deletionPlan(DATA, items.find((i) => i.id === LOOSE_ID)).extraMemoryIds, []);
  assert.deepEqual(memoryDeletionIds(DATA.memories, []), []);
});

test('export manifest keeps records verbatim and strips audio blobs', () => {
  const all = exportManifest(DATA, { exportedAt: NOW });
  assert.equal(all.product, 'Aster');
  assert.equal(all.exportedAt, NOW.toISOString());
  assert.equal(all.sessions.length, 2);
  assert.ok(all.clips.every((c) => !('blob' in c)));
  assert.deepEqual(all.settings, DATA.settings);
  const items = archiveItems(DATA, { now: NOW, timeZone: TZ });
  const one = exportManifest(DATA, { item: items[1], exportedAt: NOW });
  assert.deepEqual(one.sessions.map((s) => s.id), ['s1']);
  // A row's download holds everything its Delete removes, incl. m3 (listed under Older notes).
  assert.deepEqual(one.memories.map((m) => m.id), ['m1', 'm3']);
  assert.ok(!('settings' in one));
  assert.equal(audioExtension('audio/mp4'), 'm4a');
  assert.equal(audioExtension('audio/ogg; codecs=opus'), 'ogg');
  assert.equal(audioExtension(''), 'webm');
});

test('undo receipt is removed with the note it copies; preferences are not content', () => {
  const receipt = { id: UNDO_RECEIPT_ID, before: { id: 'm1' }, after: { id: 'm1', v: 2 } };
  assert.equal(receiptTouches(receipt, ['m1']), true);
  assert.equal(receiptTouches({ id: UNDO_RECEIPT_ID, before: null, after: { id: 'x' }, created: { id: 'm9' } }, ['m9']), true);
  assert.equal(receiptTouches(receipt, ['m2']), false);
  assert.equal(receiptTouches(null, ['m1']), false);
  assert.deepEqual(contentSettings([{ id: 'preferences' }, receipt]).map((s) => s.id), [UNDO_RECEIPT_ID]);
  const empty = { sessions: [], clips: [], memories: [] };
  assert.equal(hasData({ ...empty, settings: [{ id: 'preferences' }] }), false);
  assert.equal(hasData({ ...empty, settings: [{ id: 'preferences' }, receipt] }), true); // keeps Delete everything reachable
  assert.equal(hasData(null), false);
});

test('surviving briefs lose research links to deleted notes (mirrors pruneBriefResearchLinks)', () => {
  const brief = { id: 'b1', kind: 'meeting-brief', brief: { reviewed: true, items: [
    { id: 'i1', researchLinks: [{ researchId: 'r1' }, { researchId: 'r2' }] }, { id: 'i2' }] } };
  const out = pruneBriefResearchLinks(brief, ['r1']);
  assert.deepEqual(out.brief.items[0].researchLinks, [{ researchId: 'r2' }]);
  assert.deepEqual(out.brief.items[1], { id: 'i2' });
  assert.deepEqual(brief.brief.items[0].researchLinks.length, 2, 'input untouched');
  assert.equal(pruneBriefResearchLinks(brief, ['zz']), null);
  assert.equal(pruneBriefResearchLinks({ id: 'n', kind: 'note' }, ['r1']), null);
  const mems = [brief, { id: 'r1', kind: 'research' }, { id: 'b2', kind: 'meeting-brief', brief: { items: [{ researchLinks: [{ researchId: 'r1' }] }] } }];
  assert.deepEqual(briefsToPrune(mems, ['r1', 'b2']).map((m) => m.id), ['b1']); // b2 is itself removed
});

test('delete everything: a blocked delete keeps waiting, then removes the on/off key', async () => {
  const store = new Map([[LEGACY_LOCAL_KEYS[0], '1'], ['aster.pairing-owner.v1', 'k']]);
  const local = { removeItem: (k) => store.delete(k) };
  let req;
  const idb = { deleteDatabase: () => { req = {}; return req; } };
  let blocked = 0, settled = false;
  const done = deleteEverything(idb, local, { onBlocked: () => { blocked++; } }).then(() => { settled = true; });
  await new Promise((r) => setImmediate(r));
  assert.equal(store.has(LEGACY_LOCAL_KEYS[0]), false, 'key removed before the delete is queued');
  req.onblocked();
  await new Promise((r) => setImmediate(r));
  assert.equal(blocked, 1);
  assert.equal(settled, false, 'blocked does not reject or settle');
  store.set(LEGACY_LOCAL_KEYS[0], '1');
  req.onsuccess();
  await done;
  assert.equal(store.has(LEGACY_LOCAL_KEYS[0]), false);
  assert.equal(store.get('aster.pairing-owner.v1'), 'k', 'workspace key kept');
});
