/** Explicit, inspectable personal memory selection. No inferred preferences. */
import {briefOriginIsCurrent} from './brief-research-core.js';
const KINDS = new Set(['note', 'preference', 'correction']);
const STOP_WORDS = new Set('a an and are as at be can did do does for from had has have how i in is it me my of on or our please the their this to us was we what when where which who why with you your'.split(' '));
const version = value => Number.isSafeInteger(value) && value >= 0 ? value : 0;
const ids = values => Array.isArray(values) ? values.filter(value => typeof value === 'string' && value && value.length <= 150) : [];
const own = (value, key) => Object.prototype.hasOwnProperty.call(value, key);
const words = text => [...new Set((String(text || '').normalize('NFKC').toLowerCase().match(/[\p{L}\p{N}]+/gu) || []).filter(word => word.length > 1 && !STOP_WORDS.has(word)))];

export function memoryKind(record) {
  if (KINDS.has(record?.memoryType)) return record.memoryType;
  if (record?.memoryType !== undefined) return 'note';
  return KINDS.has(record?.kind) ? record.kind : 'note';
}

function evidenceOf(record) {
  const snapshots = [];
  for (const evidence of [record?.memoryEvidence, record?.evidence?.memories]) {
    if (evidence == null) continue;
    if (!Array.isArray(evidence)) return null;
    snapshots.push(...evidence);
  }
  return snapshots;
}

/** Source dependencies for derived answers; never copies target links into a correction. */
export function memoryDependencies(recordOrId, memories = []) {
  const index = new Map(memories.filter(record => record && typeof record.id === 'string').map(record => [record.id, record]));
  const root = typeof recordOrId === 'string' ? index.get(recordOrId) : recordOrId;
  const memoryIds = new Set(), sessionIds = new Set(), visited = new Set();
  if (!root) return { memoryIds: [], sessionIds: [] };
  const queue = [root];
  const includeSessions = record => {
    for (const id of ids([record?.sessionId,record?.briefOrigin?.sessionId,record?.evidence?.briefOrigin?.sessionId, ...ids(record?.relatedSessionIds), record?.evidence?.sessionId, ...ids(record?.evidence?.relatedSessionIds)])) sessionIds.add(id);
  };
  while (queue.length) {
    const record = queue.shift();
    if (!record || visited.has(record.id)) continue;
    visited.add(record.id);
    includeSessions(record);
    const direct = [record.replacesId,record.briefOrigin?.memoryId,record.evidence?.briefOrigin?.memoryId, ...ids(record.relatedMemoryIds), ...ids(record.dependencyIds), ...ids(record.evidence?.relatedMemoryIds)];
    for (const snapshot of evidenceOf(record) || []) {
      includeSessions(snapshot);
      direct.push(snapshot?.id, snapshot?.replacesId,snapshot?.briefOrigin?.memoryId, ...ids(snapshot?.relatedMemoryIds), ...ids(snapshot?.dependencyIds));
    }
    for (const id of ids(direct)) {
      if (id === root.id) continue;
      memoryIds.add(id);
      if (index.has(id) && !visited.has(id)) queue.push(index.get(id));
    }
  }
  return { memoryIds: [...memoryIds].sort(), sessionIds: [...sessionIds].sort() };
}

function targetChain(record, index) {
  const targets = [], seen = new Set([record.id]);
  let current = record;
  while (memoryKind(current) === 'correction' && current.replacesId) {
    if (typeof current.replacesId !== 'string' || current.replacesId.length > 150) return { targets, problem: 'The correction target is invalid.' };
    if (seen.has(current.replacesId)) return { targets, problem: 'Correction targets cannot form a cycle.' };
    const target = index.get(current.replacesId);
    if (!target) return { targets, problem: 'The original note is missing. Relink this correction to use it.' };
    seen.add(target.id);
    targets.push(target);
    current = target;
  }
  return { targets, problem: '' };
}

function contextFor(memories) {
  const index = new Map(memories.filter(record => record && typeof record.id === 'string').map(record => [record.id, record]));
  const chains = new Map(), base = new Map(), superseded = new Map();
  for (const record of index.values()) {
    const chain = targetChain(record, index);
    chains.set(record.id, chain);
    const invalid = !record.id || record.id.length > 150 || (record.memoryType !== undefined && !KINDS.has(record.memoryType))
      || (record.enabled !== undefined && typeof record.enabled !== 'boolean')
      || (memoryKind(record) === 'correction' && record.replacesId != null && typeof record.replacesId !== 'string');
    const problem = invalid ? 'This memory has invalid settings. Edit it before using it.' : chain.problem;
    base.set(record.id, { kind: memoryKind(record), enabled: record.enabled !== false,
      status: problem ? 'invalid' : record.enabled === false ? 'disabled' : 'enabled',
      supersededBy: [], conflictingWith: [], conflict: false, reason: problem });
    if (!problem && record.enabled !== false && memoryKind(record) === 'correction') {
      for (const target of chain.targets) {
        if (!superseded.has(target.id)) superseded.set(target.id, []);
        superseded.get(target.id).push(record.id);
      }
    }
  }
  for (const record of index.values()) {
    const state = base.get(record.id);
    state.supersededBy = (superseded.get(record.id) || []).sort();
    if (state.status === 'enabled' && state.supersededBy.length) {
      state.status = 'superseded';
      state.reason = 'An enabled correction replaces this note.';
    }
  }
  for (const record of index.values()) {
    const state = base.get(record.id);
    if (state.status !== 'enabled' || state.kind !== 'correction' || !record.replacesId) continue;
    const ancestors = new Set(chains.get(record.id).targets.map(target => target.id));
    state.conflictingWith = [...index.values()].filter(other => other.id !== record.id
      && base.get(other.id)?.status === 'enabled' && memoryKind(other) === 'correction'
      && chains.get(other.id).targets.some(target => ancestors.has(target.id))).map(other => other.id).sort();
    state.conflict = state.conflictingWith.length > 0;
    if (state.conflict) state.reason = 'Multiple enabled corrections target the same note; review them together.';
  }
  return { memories, index, chains, base, states: new Map(), visiting: new Set(), marks: new Map() };
}

// A deterministic change marker, not a signature or claim of factual authority.
function changeMark(value) {
  const text = JSON.stringify(value);
  let hash = 0xcbf29ce484222325n;
  for (let i = 0; i < text.length; i++) hash = BigInt.asUintN(64, (hash ^ BigInt(text.charCodeAt(i))) * 0x100000001b3n);
  return hash.toString(16).padStart(16, '0');
}

function recordMark(record, context) {
  if (!context.marks.has(record.id)) {
    const used = evidenceOf(record);
    context.marks.set(record.id, changeMark([
      record.id, record.title, record.text, memoryKind(record), record.enabled !== false,
      version(record.memoryVersion), record.replacesId || null, record.label || null, record.authoredBy || null,
      record.sourceTitle || null, record.sourceSnapshot || null, record.sessionId || null,
      record.revision ?? null, record.contextEpoch ?? null, record.sources || [],
      ids(record.relatedMemoryIds).sort(), ids(record.relatedSessionIds).sort(),
      used === null ? 'invalid-evidence' : used.map(snapshot => [snapshot?.id, snapshot?.fingerprint || null,
        snapshot?.title, snapshot?.text, version(snapshot?.memoryVersion)]),
      ...(record.briefOrigin||record.evidence?.briefOrigin?[['reviewed-point-origin',record.briefOrigin||record.evidence.briefOrigin]]:[]),
    ]));
  }
  return context.marks.get(record.id);
}

function fingerprint(record, context) {
  const dependencies = memoryDependencies(record, context.memories),entries=[],visited=new Set();
  const scoped=[record,...dependencies.memoryIds.map(id=>context.index.get(id))].some(value=>value?.briefOrigin||value?.evidence?.briefOrigin);
  // Preserve existing fingerprints when no reviewed-point dependency is present.
  if(!scoped){
    const legacy=[record.id,...dependencies.memoryIds].map(id=>{
      const live=context.index.get(id),state=context.base.get(id);
      return [id,live?recordMark(live,context):'missing',state?.status||'missing',state?.supersededBy||[],state?.conflictingWith||[]];
    });
    return `memory-v1:${changeMark([legacy,dependencies.sessionIds])}`;
  }
  const walk=live=>{
    if(!live||visited.has(live.id))return;visited.add(live.id);
    const state=context.base.get(live.id);
    entries.push([live.id,recordMark(live,context),state?.status||'missing',state?.supersededBy||[],state?.conflictingWith||[]]);
    const evidence=evidenceOf(live)||[],origin=live.briefOrigin||live.evidence?.briefOrigin;
    const explained=new Set(),direct=[];
    if(origin){explained.add(origin.memoryId);entries.push(['reviewed-point',origin,briefOriginIsCurrent(origin,context.memories)]);}
    for(const snapshot of evidence){
      if(typeof snapshot?.id!=='string')continue;direct.push(snapshot.id);explained.add(snapshot.id);
      const source=context.index.get(snapshot.id);
      for(const id of memoryDependencies(source||snapshot,context.memories).memoryIds)explained.add(id);
    }
    const metadata=ids([live.replacesId,...ids(live.relatedMemoryIds),...ids(live.dependencyIds),...ids(live.evidence?.relatedMemoryIds),
      ...evidence.flatMap(snapshot=>[snapshot?.replacesId,...ids(snapshot?.relatedMemoryIds),...ids(snapshot?.dependencyIds)])]);
    for(const id of metadata)if(!explained.has(id))direct.push(id);
    for(const id of [...new Set(direct)].sort()){
      const source=context.index.get(id);
      if(source)walk(source);else entries.push([id,'missing']);
    }
  };
  walk(record);
  return `memory-v1:${changeMark([entries, dependencies.sessionIds])}`;
}

function stateFor(record, context) {
  const initial = context.base.get(record?.id);
  if (!initial) return { kind: memoryKind(record), enabled: false, status: 'invalid', supersededBy: [], conflictingWith: [], conflict: false, reason: 'This memory no longer exists.' };
  if (context.states.has(record.id)) return context.states.get(record.id);
  if (context.visiting.has(record.id)) return { ...initial, status: 'historical', reason: 'The saved evidence contains a circular dependency.' };
  let result = { ...initial };
  if (initial.status === 'enabled') {
    const evidence = evidenceOf(record);
    context.visiting.add(record.id);
    const origin=record.briefOrigin||record.evidence?.briefOrigin;
    const current = evidence !== null && evidenceCurrent(evidence, context)&&(!origin||briefOriginIsCurrent(origin,context.memories));
    context.visiting.delete(record.id);
    if (!current) result = { ...initial, status: 'historical', reason: 'The sources used for this saved answer have changed. Keep it as history or ask again.' };
  }
  context.states.set(record.id, result);
  return result;
}

function evidenceCurrent(evidence, context) {
  if (!Array.isArray(evidence)) return false;
  return evidence.every(snapshot => {
    if (!snapshot || typeof snapshot.id !== 'string') return false;
    const record = context.index.get(snapshot.id);
    if (!record || stateFor(record, context).status !== 'enabled') return false;
    if (snapshot.fingerprint) return snapshot.fingerprint === fingerprint(record, context);
    // Older saved research snapshots retain exact titles and a text prefix.
    if (typeof snapshot.title !== 'string' || typeof snapshot.text !== 'string' || !snapshot.text) return false;
    return String(record.title || 'Saved note').slice(0, 150) === snapshot.title
      && String(record.text || '').startsWith(snapshot.text)
      && version(record.memoryVersion) === version(snapshot.memoryVersion)
      && (!KINDS.has(snapshot.kind) || memoryKind(record) === snapshot.kind);
  });
}

export function memoryState(record, memories = []) { return stateFor(record, contextFor(memories)); }
export function memoryEvidenceIsCurrent(evidence, memories = []) { return evidenceCurrent(evidence, contextFor(memories)); }

function originFor(record, state) {
  const kind = memoryKind(record);
  if (kind === 'preference') return 'Explicit preference from you';
  if (kind === 'correction') return state?.conflict ? 'User correction; conflicting enabled corrections exist' : 'Correction supplied by you';
  return String(record.authoredBy === 'user' ? 'Your note' : record.label || 'Your note').slice(0, 80);
}

function snapshotOf(record, context) {
  const dependencies = memoryDependencies(record, context.memories), state = stateFor(record, context);
  return { id: record.id, title: String(record.title || 'Saved note').slice(0, 150), text: '',
    kind: memoryKind(record), origin: originFor(record, state), memoryVersion: version(record.memoryVersion),
    revision: Number.isSafeInteger(record.revision) ? record.revision : null,
    sessionId: typeof record.sessionId === 'string' ? record.sessionId : null,
    sourceTitle: String(record.sourceTitle || '').slice(0, 150),
    relatedMemoryIds: dependencies.memoryIds, relatedSessionIds: dependencies.sessionIds,
    fingerprint: fingerprint(record, context),
    ...(record.briefOrigin||record.evidence?.briefOrigin?{briefOrigin:structuredClone(record.briefOrigin||record.evidence.briefOrigin)}:{}),
    ...(memoryKind(record) === 'correction' && record.replacesId ? { replacesId: record.replacesId } : {}),
    ...(state.conflict ? { conflict: true, conflictingWith: [...state.conflictingWith] } : {}) };
}

function boundedSnapshot(record, context, selected = [], budget = 8000) {
  const snapshot = snapshotOf(record, context), raw = record.text.trim().slice(0, 2800);
  let low = 0, high = raw.length;
  // Bound the complete retrieval snapshot, including provenance metadata and escaping.
  while (low < high) {
    const middle = Math.ceil((low + high) / 2);
    snapshot.text = raw.slice(0, middle);
    if (JSON.stringify([...selected, snapshot]).length <= budget) low = middle;
    else high = middle - 1;
  }
  snapshot.text = raw.slice(0, low).trim();
  return snapshot.text && JSON.stringify([...selected, snapshot]).length <= budget ? snapshot : null;
}

/** Freeze one exact, currently usable source without running relevance selection. */
export function snapshotMemoryEvidence(id, memories = []) {
  const context = contextFor(memories), record = context.index.get(id);
  if (!record || stateFor(record, context).status !== 'enabled') throw new Error('This saved memory is no longer available for use.');
  if (typeof record.text !== 'string' || !record.text.trim()) throw new Error('This saved memory has no usable text.');
  const snapshot = boundedSnapshot(record, context);
  if (!snapshot) throw new Error('This saved memory exceeds the evidence budget.');
  return snapshot;
}

export function selectMemoryEvidence(memories, query, { includePreferences = true, maxItems = 6, maxChars = 8000,excludeIds=[] } = {}) {
  const count = Math.max(0, Math.min(6, Number.isFinite(maxItems) ? Math.floor(maxItems) : 6));
  const budget = Math.max(0, Math.min(8000, Number.isFinite(maxChars) ? Math.floor(maxChars) : 8000));
  const context = contextFor(memories), tokens = words(String(query || '').slice(0, 2000));
  const excluded=new Set(ids(excludeIds));
  const eligible = [...context.index.values()].filter(record => !excluded.has(record.id)&&stateFor(record, context).status === 'enabled' && typeof record.text === 'string' && record.text.trim());
  const recent = (left, right) => String(right.updatedAt || right.createdAt || '').localeCompare(String(left.updatedAt || left.createdAt || '')) || left.id.localeCompare(right.id);
  const preferences = includePreferences ? eligible.filter(record => memoryKind(record) === 'preference').sort(recent).slice(0, 2) : [];
  const matching = eligible.filter(record => memoryKind(record) !== 'preference').map(record => {
    const titles = new Set(words([record.title, record.sourceTitle, ...(context.chains.get(record.id)?.targets || []).map(target => target.title)].join(' ')));
    const body = new Set(words(record.text));
    return { record, score: tokens.reduce((score, token) => score + (titles.has(token) ? 3 : 0) + (body.has(token) ? 1 : 0), 0) };
  }).filter(candidate => candidate.score > 0).sort((left, right) => right.score - left.score || recent(left.record, right.record));
  const selected = [];
  for (const record of [...preferences, ...matching.map(candidate => candidate.record)]) {
    if (selected.length >= count) break;
    const snapshot = boundedSnapshot(record, context, selected, budget);
    if (snapshot) selected.push(snapshot);
  }
  return selected;
}

/** Accept one snapshot or an array; return only the bounded fields sent to the provider. */
export function personalMemoryToProvider(evidence) {
  if (Array.isArray(evidence)) {
    if (evidence.length > 6) throw new Error('Include at most six personal memories.');
    const result = evidence.map(item => personalMemoryToProvider(item));
    if (JSON.stringify(result).length > 8000) throw new Error('Personal memories exceed the request budget.');
    return result;
  }
  const item = evidence;
  if (!item || !KINDS.has(item.kind)) throw new Error('Choose an explicit memory type.');
  for (const [field, limit] of [['id', 150], ['title', 150], ['text', 3000], ['origin', 80]]) {
    if (typeof item[field] !== 'string' || !item[field].trim() || item[field].length > limit) throw new Error(`Personal memory ${field} is invalid.`);
  }
  if (item.replacesId !== undefined && (item.kind !== 'correction' || typeof item.replacesId !== 'string' || !item.replacesId || item.replacesId.length > 150)) throw new Error('The correction target is invalid.');
  return { id: item.id, title: item.title, text: item.text, kind: item.kind, origin: item.origin,
    ...(item.replacesId ? { replacesId: item.replacesId } : {}) };
}

export function createMemoryRecord(form, original = null, memories = []) {
  if (!form || typeof form !== 'object') throw new Error('Provide the memory fields.');
  const title = typeof form.title === 'string' ? form.title.trim() : '';
  const text = typeof form.text === 'string' ? form.text.trim() : '';
  if (!title || title.length > 150) throw new Error('Give the memory a title of at most 150 characters.');
  if (!text || text.length > 20000) throw new Error('Write a memory of at most 20,000 characters.');
  const explicitType = own(form, 'memoryType') ? form.memoryType : own(form, 'kind') ? form.kind : undefined;
  const aiDerived = Boolean(original && original.authoredBy !== 'user' && (original.answerId || original.kind === 'research' || /^(AI|Scripted|Saved research)/i.test(original.label || '')));
  const type = explicitType === undefined ? aiDerived ? 'note' : memoryKind(original) : explicitType;
  if (!KINDS.has(type)) throw new Error('Choose note, preference, or correction.');
  if (own(form, 'enabled') && typeof form.enabled !== 'boolean') throw new Error('Enabled must be true or false.');
  const stamp = new Date().toISOString();
  const record = { ...(original ? structuredClone(original) : {}), id: original?.id || globalThis.crypto.randomUUID(),
    title, text, memoryType: type, enabled: own(form, 'enabled') ? form.enabled : original?.enabled !== false,
    memoryVersion: version(original?.memoryVersion) + 1, authoredBy: 'user',
    createdAt: original?.createdAt || stamp, updatedAt: stamp,
    label: type === 'preference' ? 'Your preference' : type === 'correction' ? 'Your correction' : original ? 'Edited by you' : 'Your note' };
  if (original?.label && !record.sourceLabel) record.sourceLabel = original.label;
  if (type !== 'correction') delete record.replacesId;
  else if (own(form, 'replacesId')) {
    if (form.replacesId !== null && typeof form.replacesId !== 'string') throw new Error('Choose an existing note to correct.');
    const target = form.replacesId?.trim();
    if (target) record.replacesId = target;
    else delete record.replacesId;
  }
  if (record.replacesId) {
    if (typeof record.replacesId !== 'string' || record.replacesId.length > 150 || record.replacesId === record.id) throw new Error('A correction cannot replace itself or use an invalid target.');
    const index = new Map(memories.map(memory => [memory.id, memory]));
    index.set(record.id, record);
    if (!index.has(record.replacesId)) throw new Error('Choose an existing note to correct.');
    const chain = targetChain({ ...record, memoryType: 'correction' }, index);
    if (chain.problem) throw new Error(chain.problem);
  }
  // replacesId is a visible relationship, not copied data: deleting the target must
  // retain an independently authored correction for relinking or review.
  return record;
}
