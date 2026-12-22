import test from 'node:test';
import assert from 'node:assert/strict';
import { memoryKind, memoryState, selectMemoryEvidence, memoryEvidenceIsCurrent,
  createMemoryRecord, memoryDependencies, personalMemoryToProvider, snapshotMemoryEvidence } from '../memory-core.js';

const note = (id, title, text, extra = {}) => ({ id, title, text, createdAt: '2026-09-29T10:00:00.000Z', ...extra });
const base = note('budget', 'API budget', 'The proposed budget is 80 pounds.', { sessionId: 'meeting-a', revision: 4 });
const correction = note('correction', 'Actually 120', 'The agreed figure is 120 pounds.', { memoryType: 'correction', replacesId: 'budget' });

test('reviewed-point support preserves fingerprints of previously saved ordinary evidence',()=>{
  const legacy={id:'legacy',title:'Budget',text:'80 pounds'},snapshot={id:'legacy',title:'Budget',text:'80 pounds',fingerprint:'memory-v1:8a1b645a079ec40e'};
  assert.equal(snapshotMemoryEvidence(legacy.id,[legacy]).fingerprint,snapshot.fingerprint);
  assert.equal(memoryEvidenceIsCurrent([snapshot],[legacy]),true);
  assert.equal(memoryEvidenceIsCurrent([snapshot],[{...legacy,text:'120 pounds'}]),false);
});

test('exact snapshots are independent of relevance and leave provider selection unchanged', () => {
  const parent = note('answer', 'Saved answer', 'A rare unqueried subject.', { kind: 'research', label: 'Saved research' });
  const preferences = [1, 2, 3].map(number => note(`pref-${number}`, `Style ${number}`, 'Use examples.', { memoryType: 'preference' }));
  const memories = [base, parent, ...preferences];
  const before = selectMemoryEvidence(memories, 'API budget');
  const snapshot = snapshotMemoryEvidence(parent.id, memories);
  assert.equal(snapshot.id, parent.id);
  assert.equal(snapshot.text, parent.text);
  assert.equal(snapshot.kind, 'note');
  assert.equal(snapshot.origin, 'Saved research');
  assert.equal(memoryEvidenceIsCurrent([snapshot], memories), true);
  assert.deepEqual(selectMemoryEvidence(memories, 'API budget'), before);
  assert.equal(before.some(item => item.id === parent.id), false);
  snapshot.relatedMemoryIds.push('local-only-change');
  assert.equal(parent.relatedMemoryIds, undefined);
  assert.deepEqual(snapshotMemoryEvidence(parent.id, memories).relatedMemoryIds, []);
});

test('exact snapshot fingerprints full text beyond the bounded excerpt and only used dependencies', () => {
  const parent = note('parent', 'Saved answer', 'x'.repeat(4000), { kind: 'research', relatedMemoryIds: [base.id] });
  const unrelated = note('other', 'Unrelated', 'Unrelated text.');
  const memories = [parent, base, unrelated];
  const snapshot = snapshotMemoryEvidence(parent.id, memories);
  assert.equal(snapshot.text.length, 2800);
  assert.ok(JSON.stringify(snapshot).length <= 8000);
  assert.equal(memoryEvidenceIsCurrent([snapshot], [parent, base, { ...unrelated, text: 'Changed.' }]), true);
  assert.equal(memoryEvidenceIsCurrent([snapshot], [{ ...parent, text: `${parent.text}suffix` }, base, unrelated]), false);
  assert.equal(memoryEvidenceIsCurrent([snapshot], [parent, { ...base, memoryVersion: 1 }, unrelated]), false);
  assert.equal(memoryEvidenceIsCurrent([snapshot], [{ ...parent, enabled: false }, base, unrelated]), false);
  assert.equal(memoryEvidenceIsCurrent([snapshot], [parent, base, unrelated, { ...correction, replacesId: parent.id }]), false);
});

test('exact snapshots reject unavailable or obsolete sources instead of replacing them with another memory', () => {
  const historical = note('history', 'Old budget answer', 'The figure is 80 pounds.', { memoryEvidence: selectMemoryEvidence([base], 'budget') });
  assert.throws(() => snapshotMemoryEvidence('missing', [base]), /no longer available/);
  assert.throws(() => snapshotMemoryEvidence(base.id, [{ ...base, enabled: false }]), /no longer available/);
  assert.throws(() => snapshotMemoryEvidence(base.id, [base, correction]), /no longer available/);
  assert.throws(() => snapshotMemoryEvidence(historical.id, [base, correction, historical]), /no longer available/);
  assert.throws(() => snapshotMemoryEvidence(correction.id, [correction]), /no longer available/);
  assert.throws(() => snapshotMemoryEvidence('empty', [note('empty', 'Empty', '   ')]), /no usable text/);
});

test('exact snapshots budget complete escaped evidence and reject oversized dependency metadata', () => {
  const escaped = note('escaped', 'Escaped', '\\'.repeat(5000));
  const snapshot = snapshotMemoryEvidence(escaped.id, [escaped]);
  assert.ok(snapshot.text.length <= 2800);
  assert.ok(JSON.stringify(snapshot).length <= 8000);
  const huge = note('huge', 'Huge dependency list', 'Small body.', { relatedMemoryIds: Array.from({ length: 100 }, (_, i) => `${i}-${'x'.repeat(100)}`) });
  assert.throws(() => snapshotMemoryEvidence(huge.id, [huge]), /evidence budget/);
});

test('legacy records stay enabled notes and preference language does not infer a preference', () => {
  const legacy = note('a', 'Writing', 'I prefer concise answers.', { kind: 'research' });
  assert.equal(memoryKind(legacy), 'note');
  assert.equal(memoryState(legacy, [legacy]).status, 'enabled');
  assert.deepEqual(selectMemoryEvidence([legacy], 'what did we do'), []);
  assert.equal(memoryKind({ kind: 'preference' }), 'preference');
  assert.equal(memoryKind({ kind: 'correction', memoryType: 'note' }), 'note');
});

test('editing preserves provenance kind and source fields while making AI text user-authored', () => {
  const original = note('ai', 'Saved answer', 'Original answer.', { kind: 'research', label: 'Saved research', revision: 7,
    memoryVersion: 2, sourceSnapshot: 'Original supplied context.', sources: [{ title: 'Source', url: 'https://example.com' }],
    sessionId: 'meeting-a', relatedMemoryIds: ['source-note'], relatedSessionIds: ['meeting-b'], answerId: 'answer-a' });
  const edited = createMemoryRecord({ title: 'My checked note', text: 'I have corrected it.' }, original, [original]);
  assert.equal(edited.kind, 'research');
  assert.equal(edited.memoryType, 'note');
  assert.equal(edited.authoredBy, 'user');
  assert.equal(edited.label, 'Edited by you');
  assert.equal(edited.memoryVersion, 3);
  assert.equal(edited.revision, 7);
  assert.equal(edited.sourceSnapshot, original.sourceSnapshot);
  assert.deepEqual(edited.sources, original.sources);
  assert.deepEqual(edited.relatedMemoryIds, original.relatedMemoryIds);
  assert.deepEqual(edited.relatedSessionIds, original.relatedSessionIds);
  assert.equal(edited.createdAt, original.createdAt);
  edited.sources[0].title = 'Changed copy';
  assert.equal(original.sources[0].title, 'Source');
});

test('creation and explicit preference edits version user intent without rewriting meeting revision', () => {
  const created = createMemoryRecord({ title: 'Response style', text: 'Use bullet points.', kind: 'preference', enabled: false });
  assert.equal(created.memoryType, 'preference');
  assert.equal(created.memoryVersion, 1);
  assert.equal(created.enabled, false);
  const edited = createMemoryRecord({ title: created.title, text: created.text, memoryType: 'preference', enabled: true }, created, [created]);
  assert.equal(edited.memoryVersion, 2);
  assert.equal(edited.enabled, true);
  assert.equal(edited.id, created.id);
  assert.equal(edited.revision, undefined);
});

test('standalone corrections are permitted and are shared only when keyword relevant', () => {
  const standalone = createMemoryRecord({ title: 'Project owner', text: 'Alex owns the timeline.', kind: 'correction' });
  assert.equal(standalone.replacesId, undefined);
  assert.equal(memoryState(standalone, [standalone]).status, 'enabled');
  assert.deepEqual(selectMemoryEvidence([standalone], 'weather'), []);
  assert.equal(selectMemoryEvidence([standalone], 'project timeline')[0].id, standalone.id);
});

test('targeted corrections replace selection without copying stale body or destructive dependencies', () => {
  const created = createMemoryRecord({ title: 'Actually 120', text: 'The figure is 120 pounds.', kind: 'correction', replacesId: base.id }, null, [base]);
  assert.equal(created.relatedMemoryIds, undefined);
  assert.equal(created.relatedSessionIds, undefined);
  const all = [base, created], selected = selectMemoryEvidence(all, 'API budget');
  assert.deepEqual(selected.map(item => item.id), [created.id]);
  assert.equal(memoryState(base, all).status, 'superseded');
  assert.match(selected[0].text, /120/);
  assert.doesNotMatch(JSON.stringify(personalMemoryToProvider(selected)), /80 pounds/);
  assert.deepEqual(selected[0].relatedMemoryIds, [base.id]);
  assert.deepEqual(selected[0].relatedSessionIds, ['meeting-a']);
});

test('disabling corrections restores their parent and disabled notes are excluded', () => {
  const off = { ...correction, enabled: false };
  assert.deepEqual(selectMemoryEvidence([base, off], 'API budget').map(item => item.id), ['budget']);
  assert.equal(memoryState(off, [base, off]).status, 'disabled');
  const disabled = { ...base, enabled: false };
  assert.deepEqual(selectMemoryEvidence([disabled], 'API budget'), []);
});

test('enabled descendants replace the full chain and inherit ancestor titles for relevance', () => {
  const second = note('second', 'Confirmed', 'It is now 140 pounds.', { memoryType: 'correction', replacesId: correction.id });
  const all = [base, { ...correction, enabled: false }, second];
  assert.deepEqual(selectMemoryEvidence(all, 'API budget').map(item => item.id), ['second']);
  assert.equal(memoryState(base, all).status, 'superseded');
  assert.deepEqual(memoryDependencies(second, all).memoryIds, ['budget', 'correction']);
  assert.deepEqual(memoryDependencies(second, all).sessionIds, ['meeting-a']);
});

test('enabled sibling corrections are both selected and conflict is visible', () => {
  const sibling = { ...correction, id: 'sibling', text: 'The figure is 150 pounds.' };
  const all = [base, correction, sibling];
  const selected = selectMemoryEvidence(all, 'API budget');
  assert.deepEqual(selected.map(item => item.id).sort(), ['correction', 'sibling']);
  assert.ok(selected.every(item => item.conflict));
  assert.deepEqual(memoryState(correction, all).conflictingWith, ['sibling']);
});

test('save rejects missing targets, self links, cycles and invalid field types', () => {
  for (const target of ['missing', base.id]) {
    const original = target === base.id ? base : null;
    assert.throws(() => createMemoryRecord({ title: 'Correction', text: 'New value', kind: 'correction', replacesId: target }, original, [base]), /existing|itself/);
  }
  assert.throws(() => createMemoryRecord({ title: base.title, text: base.text, kind: 'correction', replacesId: correction.id }, base, [base, correction]), /cycle/);
  for (const fields of [{ kind: 'inferred' }, { enabled: 'false' }, { kind: 'correction', replacesId: 4 }, { title: '' }, { text: '' }]) {
    assert.throws(() => createMemoryRecord({ title: 'Valid title', text: 'Valid text', ...fields }));
  }
});

test('deleted targets leave corrections visibly invalid, retained and relinkable', () => {
  const remaining = [correction];
  assert.equal(memoryState(correction, remaining).status, 'invalid');
  assert.match(memoryState(correction, remaining).reason, /missing/);
  assert.deepEqual(selectMemoryEvidence(remaining, '120 figure'), []);
  const newParent = { ...base, id: 'new-parent' };
  const relinked = createMemoryRecord({ title: correction.title, text: correction.text, replacesId: newParent.id }, correction, [correction, newParent]);
  assert.equal(memoryState(relinked, [newParent, relinked]).status, 'enabled');
  assert.equal(remaining[0], correction);
});

test('selection includes at most two explicit preferences and keyword-matching other records', () => {
  const prefs = Array.from({ length: 4 }, (_, i) => note(`p${i}`, 'Response style', `Preference ${i}`, { memoryType: 'preference' }));
  const all = [...prefs, base, note('irrelevant', 'Holidays', 'Visit Norway.')];
  const selected = selectMemoryEvidence(all, 'API budget');
  assert.equal(selected.filter(item => item.kind === 'preference').length, 2);
  assert.deepEqual(selected.filter(item => item.kind !== 'preference').map(item => item.id), ['budget']);
  assert.deepEqual(selectMemoryEvidence(all, 'API budget', { includePreferences: false }).map(item => item.id), ['budget']);
});

test('retrieval snapshots are detached, privacy-bounded and provider payloads contain no full source bodies', () => {
  const all = Array.from({ length: 9 }, (_, i) => note(`large-${i}`, 'Budget', `Budget ${i}. ` + 'Long text. '.repeat(1500),
    { sourceSnapshot: 'SECRET meeting body', sourceTitle: 'Budget discussion', sessionId: `session-${i}` }));
  const evidence = selectMemoryEvidence(all, 'budget', { maxItems: 100, maxChars: 90000 });
  assert.ok(evidence.length <= 6 && evidence.length > 0);
  assert.ok(JSON.stringify(evidence).length <= 8000);
  assert.ok(evidence.every(item => item.text.length <= 2800 && !('sourceSnapshot' in item)));
  const provider = personalMemoryToProvider(evidence);
  assert.ok(JSON.stringify(provider).length <= 8000);
  assert.doesNotMatch(JSON.stringify(evidence), /SECRET/);
  assert.ok(provider.every(item => Object.keys(item).every(key => ['id', 'title', 'text', 'kind', 'origin', 'replacesId'].includes(key))));
  const oldTitle = evidence[0].title;
  all.find(item => item.id === evidence[0].id).title = 'Changed';
  assert.equal(evidence[0].title, oldTitle);
  assert.deepEqual(selectMemoryEvidence(all, 'budget', { maxChars: 10 }), []);
});

test('freshness rejects source edits, disabled or superseded sources, but ignores unrelated edits', () => {
  const other = note('other', 'Walking', 'Walk outside.');
  const evidence = selectMemoryEvidence([base, other], 'API budget');
  assert.equal(memoryEvidenceIsCurrent(evidence, [base, { ...other, text: 'Changed unrelated note.' }]), true);
  for (const changed of [{ ...base, text: 'New budget.' }, { ...base, enabled: false }, { ...base, memoryVersion: 1 }]) {
    assert.equal(memoryEvidenceIsCurrent(evidence, [changed, other]), false);
  }
  assert.equal(memoryEvidenceIsCurrent(evidence, [base, other, correction]), false);
  assert.equal(memoryEvidenceIsCurrent(evidence, [other]), false);
});

test('target-chain changes invalidate used correction snapshots and never mutate historical evidence', () => {
  const evidence = selectMemoryEvidence([base, correction], 'API budget');
  const captured = JSON.stringify(evidence);
  assert.equal(memoryEvidenceIsCurrent(evidence, [base, correction]), true);
  assert.equal(memoryEvidenceIsCurrent(evidence, [{ ...base, title: 'Changed source topic' }, correction]), false);
  assert.equal(memoryEvidenceIsCurrent(evidence, [correction]), false);
  assert.equal(JSON.stringify(evidence), captured);
});

test('legacy evidence checks source prefix and memoryVersion zero', () => {
  const legacy = [{ id: base.id, title: base.title, text: 'The proposed budget' }];
  assert.equal(memoryEvidenceIsCurrent(legacy, [base]), true);
  assert.equal(memoryEvidenceIsCurrent(legacy, [{ ...base, memoryVersion: 1 }]), false);
  assert.equal(memoryEvidenceIsCurrent(legacy, [base, correction]), false);
});

test('obsolete AI-derived answers cannot reintroduce superseded claims through retrieval', () => {
  const evidence = selectMemoryEvidence([base], 'API budget');
  const meetingAnswer = note('answer', 'Budget recap', 'The budget was 80 pounds.', { memoryEvidence: evidence });
  const research = note('research', 'Budget research', 'The budget is 80 pounds.', { kind: 'research', evidence: { memories: evidence } });
  assert.equal(memoryState(meetingAnswer, [base, meetingAnswer]).status, 'enabled');
  const all = [base, correction, meetingAnswer, research];
  assert.equal(memoryState(meetingAnswer, all).status, 'historical');
  assert.equal(memoryState(research, all).status, 'historical');
  assert.deepEqual(selectMemoryEvidence(all, 'API budget').map(item => item.id), ['correction']);
  assert.equal(meetingAnswer.text, 'The budget was 80 pounds.');
});

test('historical saved-answer checks support legacy snapshots and terminate on evidence cycles', () => {
  const legacy = note('legacy', 'Budget explanation', 'Old explanation', { evidence: { memories: [{ id: base.id, title: base.title, text: 'The proposed budget' }] } });
  assert.equal(memoryState(legacy, [base, legacy]).status, 'enabled');
  assert.equal(memoryState(legacy, [{ ...base, enabled: false }, legacy]).status, 'historical');
  const a = note('a', 'A', 'Alpha'), b = note('b', 'B', 'Beta');
  a.memoryEvidence = [{ id: 'b', title: 'B', text: 'Beta' }];
  b.memoryEvidence = [{ id: 'a', title: 'A', text: 'Alpha' }];
  assert.equal(memoryState(a, [a, b]).status, 'historical');
  assert.deepEqual(selectMemoryEvidence([a, b], 'Alpha Beta'), []);
});

test('dependency snapshots include transitive copied sources and targets for derived-answer deletion', () => {
  const original = note('original', 'Original', 'Source', { sessionId: 'old-session' });
  const copied = note('copied', 'Copied', 'Source recap', { relatedMemoryIds: ['original'], relatedSessionIds: ['another-session'] });
  const fix = note('fix', 'Correction', 'New assertion', { memoryType: 'correction', replacesId: 'copied' });
  assert.deepEqual(memoryDependencies(fix, [original, copied, fix]), {
    memoryIds: ['copied', 'original'], sessionIds: ['another-session', 'old-session'],
  });
  assert.equal(fix.relatedMemoryIds, undefined);
  assert.deepEqual(memoryDependencies({ id: 'answer', memoryEvidence: selectMemoryEvidence([base, correction], 'API budget') }, [base, correction]).memoryIds, ['budget', 'correction']);
});

test('provider helper rejects malformed, excessive and implicitly typed evidence', () => {
  const one = selectMemoryEvidence([base], 'API budget')[0];
  assert.deepEqual(personalMemoryToProvider(one), { id: base.id, title: base.title, text: base.text, kind: 'note', origin: 'Your note' });
  for (const bad of [{ ...one, kind: 'research' }, { ...one, text: '' }, { ...one, title: 'x'.repeat(151) }, { ...one, replacesId: 'unexpected' }]) assert.throws(() => personalMemoryToProvider(bad));
  assert.throws(() => personalMemoryToProvider(Array(7).fill(one)), /six/);
  assert.throws(() => personalMemoryToProvider(Array(4).fill({ ...one, text: 'x'.repeat(2800) })), /budget/);
});

test('conflicting correction branches remain labelled when the retrieval budget includes only one', () => {
  const latest = note('latest', 'Confirmed', 'The figure is 140.', { memoryType: 'correction', replacesId: correction.id });
  const sibling = { ...correction, id: 'sibling', text: 'The figure is 150.' };
  const all = [base, correction, latest, sibling];
  assert.deepEqual(memoryState(latest, all).conflictingWith, ['sibling']);
  const selected = selectMemoryEvidence(all, 'API budget', { maxItems: 1 });
  assert.equal(selected.length, 1);
  assert.equal(selected[0].conflict, true);
  assert.match(personalMemoryToProvider(selected)[0].origin, /conflicting/);
});

test('later edits preserve an explicitly chosen user preference even when its provenance was AI research', () => {
  const original = note('research', 'Style', 'Original', { kind: 'research', label: 'Saved research' });
  const preference = createMemoryRecord({ title: 'My style', text: 'Be concise.', kind: 'preference' }, original, [original]);
  const edited = createMemoryRecord({ title: preference.title, text: 'Be concise and clear.' }, preference, [preference]);
  assert.equal(edited.memoryType, 'preference');
  assert.equal(edited.kind, 'research');
  assert.equal(edited.memoryVersion, 2);
});

test('changing a correction to a note clears a dormant missing target while preserving provenance', () => {
  const orphan = { ...correction, kind: 'research', sourceSnapshot: 'Original evidence', revision: 6,
    sourceTitle: 'A prior answer', sources: [{ title: 'Source', url: 'https://example.com' }], relatedMemoryIds: ['copied-source'] };
  for (const kind of ['note', 'preference']) {
    const changed = createMemoryRecord({ title: orphan.title, text: orphan.text, kind, replacesId: orphan.replacesId }, orphan, [orphan]);
    assert.equal(changed.replacesId, undefined);
    assert.equal(changed.memoryType, kind);
    assert.equal(changed.kind, 'research');
    assert.equal(changed.sourceSnapshot, orphan.sourceSnapshot);
    assert.equal(changed.revision, 6);
    assert.deepEqual(changed.relatedMemoryIds, ['copied-source']);
    assert.deepEqual(changed.sources, orphan.sources);
    assert.equal(memoryState(changed, [changed]).status, 'enabled');
  }
  assert.equal(orphan.replacesId, 'budget');
});

test('a linked correction inherits its target title for ranking, never its superseded body', () => {
  const all = [base, correction];
  assert.deepEqual(selectMemoryEvidence(all, 'API').map(item => item.id), ['correction']);
  assert.deepEqual(selectMemoryEvidence(all, 'proposed'), []);
});
