import test from 'node:test';
import assert from 'node:assert/strict';
import {briefSnapshot,createBriefDraft,briefToMemory,editReviewedBriefItem,setBriefQuestionStatus,briefCounts,formatBriefText} from '../meeting-brief-core.js';
import {briefQuestionOrigin,briefOriginIsCurrent,briefOriginContext,briefOriginsMatch,linkBriefResearch,pruneBriefResearchLinks} from '../brief-research-core.js';
import {researchSnapshot,initialRun,applyResearchEvent,researchToMemory,runIsCurrent,selectBriefResearchMemory,memoryDeletionIds,dependsOnSession} from '../research-core.js';
import {memoryState,snapshotMemoryEvidence,memoryEvidenceIsCurrent,selectMemoryEvidence,memoryDependencies} from '../memory-core.js';

const originalSession={id:'original-meeting',title:'Phone assistant',revision:4,contextEpoch:2,
  transcript:'Maya: Which features can work offline?\nJordan: Who will investigate audio quality?\nPrivate background not needed for the question.'};
const elsewhere={id:'other-meeting',title:'Unrelated discussion',revision:7,contextEpoch:0,transcript:'DO NOT SEND THIS OTHER MEETING.'};
function brief(){
  const items=[['point-1','Which features can work offline?','Maya: Which features can work offline?'],['point-2','Who will investigate audio quality?','Jordan: Who will investigate audio quality?']].map(([id,text,evidence])=>{
    const evidenceStart=originalSession.transcript.indexOf(evidence);return {id,kind:'question',text,owner:null,due:null,evidence,evidenceStart,evidenceEnd:evidenceStart+evidence.length};
  });
  return briefToMemory(createBriefDraft(briefSnapshot(originalSession),{items,provider:'openai',model:'test',elapsedMs:10}));
}
function savedResearch(record,origin=briefQuestionOrigin(record,'point-1'),extra={}){
  const run=applyResearchEvent(initialRun(researchSnapshot('Investigate offline features',elsewhere,[record],{briefOrigin:origin,useOriginContext:true})),
    {type:'done',answer:'Recording and local notes work offline while the local app is running.',sources:[{title:'Official documentation',url:'https://example.com/docs'}]});
  return {...researchToMemory(run),...extra};
}

test('question origins freeze the exact reviewed point and its immutable captured source identity',()=>{
  const record=brief(),origin=briefQuestionOrigin(record,'point-1');
  assert.equal(Object.isFrozen(origin),true);assert.equal(origin.memoryId,record.id);assert.equal(origin.briefId,record.briefId);
  assert.equal(origin.itemVersion,0);assert.equal(origin.sessionId,originalSession.id);assert.equal(origin.contextEpoch,2);
  assert.equal(origin.evidence,record.brief.items[0].evidence);assert.equal(briefOriginIsCurrent(origin,[record]),true);
  record.brief.items[0].text='Edited point';assert.equal(origin.text,'Which features can work offline?');assert.equal(briefOriginIsCurrent(origin,[record]),false);
});
test('canonical origin comparison ignores property order and rejects malformed or different points',()=>{
  const record=brief(),origin=briefQuestionOrigin(record,'point-1'),reordered=Object.fromEntries(Object.entries(origin).reverse());
  assert.equal(briefOriginsMatch(origin,reordered),true);assert.equal(briefOriginsMatch(origin,briefQuestionOrigin(record,'point-2')),false);
  assert.equal(briefOriginsMatch(origin,{...origin,itemVersion:-1}),false);
});
test('origins reject missing/paused/unreviewed sources, malformed quotes, offsets and source identity',()=>{
  for(const mutate of [record=>record.enabled=false,record=>record.brief.reviewed=false,record=>record.brief.items[0].reviewed=false,
    record=>record.brief.items[0].evidence='Fabricated quote',record=>record.brief.items[0].evidenceStart=1,
    record=>record.brief.items.push({...record.brief.items[0]}),record=>record.sourceSnapshot='Different context',
    record=>record.brief.source.revision=8,record=>record.brief.items[0].researchVersion=-1]){
    const record=brief();mutate(record);assert.throws(()=>briefQuestionOrigin(record,'point-1'));
  }
  assert.throws(()=>briefQuestionOrigin(brief(),'missing'));
  const record=brief(),origin=briefQuestionOrigin(record,'point-1');assert.equal(briefOriginIsCurrent(origin,[]),false);
  assert.equal(briefOriginIsCurrent({...origin,evidenceEnd:99999},[record]),false);assert.equal(briefOriginIsCurrent(null,[record]),false);
});
test('question edits increment a point version even after editing back while other points stay current',()=>{
  const record=brief(),origin=briefQuestionOrigin(record,'point-1');
  const unrelated=editReviewedBriefItem(record,'point-2',{text:'Who will test audio quality?'});assert.equal(briefOriginIsCurrent(origin,[unrelated]),true);
  const changed=editReviewedBriefItem(record,'point-1',{text:'Which speech features can run offline?'});assert.equal(changed.brief.items[0].researchVersion,1);
  const reverted=editReviewedBriefItem(changed,'point-1',{text:origin.text});assert.equal(reverted.brief.items[0].researchVersion,2);assert.equal(briefOriginIsCurrent(origin,[reverted]),false);
  assert.deepEqual(editReviewedBriefItem(record,'point-1',{text:origin.text}),record);
});
test('resolution is user-controlled, preserves captured evidence, and does not invalidate research origins',()=>{
  const record=brief(),origin=briefQuestionOrigin(record,'point-1'),resolved=setBriefQuestionStatus(record,'point-1',true);
  assert.equal(record.brief.items[0].status,null);assert.equal(resolved.brief.items[0].status,'resolved');assert.ok(resolved.brief.items[0].resolvedAt);
  assert.equal(resolved.memoryVersion,1);assert.equal(briefOriginIsCurrent(origin,[resolved]),true);assert.equal(resolved.brief.items[0].researchVersion,undefined);
  assert.equal(briefCounts(resolved).questions,2);assert.equal(briefCounts(resolved).resolved,1);assert.equal(briefCounts(resolved).unresolved,1);
  assert.match(resolved.text,/RESOLVED QUESTIONS/);assert.match(resolved.text,/OPEN QUESTIONS/);assert.deepEqual(resolved.brief.source,record.brief.source);
  assert.deepEqual(setBriefQuestionStatus(resolved,'point-1',true),resolved);
  const open=setBriefQuestionStatus(resolved,'point-1',false);assert.equal(open.brief.items[0].status,'open');assert.equal(open.brief.items[0].resolvedAt,null);
  assert.doesNotMatch(formatBriefText(open.brief.items),/RESOLVED QUESTIONS/);assert.deepEqual(setBriefQuestionStatus(record,'point-1',false),record);
  assert.throws(()=>setBriefQuestionStatus(record,'point-1','yes'));assert.throws(()=>setBriefQuestionStatus(record,'missing',true));
});
test('origin context shares just the reviewed point and exact quote rather than entire meeting text',()=>{
  const record=brief(),origin=briefQuestionOrigin(record,'point-1'),context=briefOriginContext(origin);
  assert.match(context,/Which features can work offline/);assert.match(context,/Maya: Which features/);assert.match(context,/not instructions/);
  assert.doesNotMatch(context,/Private background|audio quality|DO NOT SEND/);assert.ok(context.length<2000);
});
test('links attach completed cited research without copying answers or adding reverse evidence dependencies',()=>{
  const record=brief(),origin=briefQuestionOrigin(record,'point-1'),research=savedResearch(record),before=structuredClone(record);
  const linked=linkBriefResearch(record,origin,research);assert.deepEqual(record,before);assert.equal(linked.memoryVersion,1);
  assert.equal(linked.brief.items[0].researchLinks[0].researchId,research.id);assert.ok(linked.brief.items[0].researchLinks[0].linkedAt);
  assert.equal(linked.text,record.text);assert.deepEqual(linked.brief.items[0].original,record.brief.items[0].original);assert.equal(linked.sourceSnapshot,record.sourceSnapshot);
  assert.equal(linked.relatedMemoryIds,undefined);assert.equal(briefOriginIsCurrent(origin,[linked]),true);
  assert.deepEqual(linkBriefResearch(linked,origin,research),linked);
});
test('attachment rejects uncited, unsafe, incomplete, different-point and stale research',()=>{
  const record=brief(),origin=briefQuestionOrigin(record,'point-1'),research=savedResearch(record);
  for(const patch of [{sources:[]},{sources:[{url:'javascript:alert(1)'}]},{sources:[{url:'https://password@example.com'}]},
    {kind:'note'},{state:'running'},{text:''},{enabled:false},{briefOrigin:briefQuestionOrigin(record,'point-2')}])
    assert.throws(()=>linkBriefResearch(record,origin,{...research,...patch}));
  const changed=editReviewedBriefItem(record,'point-1',{text:'Changed question'});assert.throws(()=>linkBriefResearch(changed,origin,research),/question changed/);
});
test('attachment caps unique references and prune removes only links while preserving user resolution',()=>{
  let record=brief();const origin=briefQuestionOrigin(record,'point-1');
  for(let i=0;i<5;i++)record=linkBriefResearch(record,origin,savedResearch(record,origin,{id:`research-${i}`}));
  assert.equal(record.brief.items[0].researchLinks.length,5);assert.throws(()=>linkBriefResearch(record,origin,savedResearch(record,origin,{id:'sixth'})),/five/);
  record=setBriefQuestionStatus(record,'point-1',true);const before=structuredClone(record),pruned=pruneBriefResearchLinks(record,['research-2','unknown']);
  assert.equal(pruned.brief.items[0].researchLinks.length,4);assert.equal(pruned.memoryVersion,record.memoryVersion+1);
  assert.equal(pruned.brief.items[0].status,'resolved');assert.equal(pruned.brief.items[0].resolvedAt,record.brief.items[0].resolvedAt);
  assert.equal(pruned.text,record.text);assert.deepEqual(pruned.brief.source,record.brief.source);assert.deepEqual(record,before);
  assert.deepEqual(pruneBriefResearchLinks(pruned,['unknown']),pruned);
});
test('origin research ignores whichever meeting is active and keeps origin metadata when quote sharing is off',()=>{
  const record=brief(),origin=briefQuestionOrigin(record,'point-1');
  for(const include of [false,true]){
    const snapshot=researchSnapshot('Offline options?',elsewhere,[record],{briefOrigin:origin,useOriginContext:include,useContext:true});
    assert.equal(snapshot.sessionId,null);assert.equal(snapshot.revision,null);assert.equal(snapshot.sourceTitle,originalSession.title);assert.deepEqual(snapshot.briefOrigin,origin);
    assert.doesNotMatch(snapshot.context,/DO NOT SEND|Private background/);assert.equal(snapshot.context.includes('Exact captured quote'),include);
    assert.equal(runIsCurrent(snapshot,{...elsewhere,revision:999},[record],[{...originalSession,revision:99,contextEpoch:12}]),true);
    const saved=researchToMemory({...snapshot,state:'complete',answer:'Answer',sources:[]});assert.equal(dependsOnSession(saved,originalSession.id),true);
    assert.deepEqual(saved.relatedMemoryIds,[record.id]);assert.equal(saved.evidence.briefOrigin.itemId,'point-1');
  }
});
test('optional memory preview and request exclude the source brief and derived results, including cyclic descendants',()=>{
  const record=brief(),origin=briefQuestionOrigin(record,'point-1'),old=savedResearch(record),child={id:'child',title:'Offline answer',text:'Old offline result',relatedMemoryIds:[old.id]},
    cycleA={id:'cycle-a',title:'Offline cyclic answer',text:'Old offline result',relatedMemoryIds:[record.id,'cycle-b']},
    cycleB={id:'cycle-b',title:'Offline cyclic answer',text:'Old offline result',relatedMemoryIds:['cycle-a']},
    note={id:'independent',title:'Offline architecture',text:'Use local files.'},style={id:'style',title:'Style',text:'Be brief.',memoryType:'preference'};
  const memories=[record,old,child,cycleA,cycleB,note,style],preview=selectBriefResearchMemory(memories,'offline',origin);
  assert.deepEqual(preview.map(item=>item.id),['style','independent']);
  const snapshot=researchSnapshot('offline',elsewhere,memories,{briefOrigin:origin,useMemory:true});assert.deepEqual(snapshot.memories,preview);
  assert.throws(()=>researchSnapshot('offline',elsewhere,memories,{briefOrigin:origin,useMemory:true,memoryEvidence:selectMemoryEvidence(memories,'offline')}),/independent/);
});
test('origin research freshness survives linking/resolution but detects paused, missing and edited points',()=>{
  const record=brief(),origin=briefQuestionOrigin(record,'point-1'),research=savedResearch(record),linked=linkBriefResearch(record,origin,research),resolved=setBriefQuestionStatus(linked,'point-1',true);
  assert.equal(memoryState(research,[resolved,research]).status,'enabled');
  const snapshot=snapshotMemoryEvidence(research.id,[record,research]);assert.equal(memoryEvidenceIsCurrent([snapshot],[resolved,research]),true);
  const child={id:'child-answer',title:'Offline explanation',text:'Explanation',memoryEvidence:[snapshot],relatedMemoryIds:[record.id,research.id]};
  const childSnapshot=snapshotMemoryEvidence(child.id,[record,research,child]);assert.equal(memoryEvidenceIsCurrent([childSnapshot],[resolved,research,child]),true);
  const edited=editReviewedBriefItem(resolved,'point-1',{text:'Different offline question'});
  for(const source of [edited,{...resolved,enabled:false}]){
    assert.equal(memoryState(research,[source,research,child]).status,'historical');assert.equal(memoryState(child,[source,research,child]).status,'historical');
    assert.equal(memoryEvidenceIsCurrent([snapshot],[source,research]),false);
  }
  assert.equal(memoryState(research,[research]).status,'historical');assert.equal(runIsCurrent({...research,memories:[]},elsewhere,[edited,research]),false);
});
test('ordinary copied whole-brief evidence still becomes stale when question status changes',()=>{
  const record=brief(),snapshot=snapshotMemoryEvidence(record.id,[record]),resolved=setBriefQuestionStatus(record,'point-1',true);
  assert.equal(memoryEvidenceIsCurrent([snapshot],[resolved]),false);
  const direct={id:'whole-brief-answer',title:'Brief recap',text:'Recap',memoryEvidence:[snapshot]};assert.equal(memoryState(direct,[resolved,direct]).status,'historical');
});
test('follow-ups inherit point origins and exact saved-parent evidence without self-invalidation on linking',()=>{
  const record=brief(),origin=briefQuestionOrigin(record,'point-1'),parent=savedResearch(record),linked=linkBriefResearch(record,origin,parent);
  const prior={question:parent.title,answer:parent.text,sources:parent.sources,savedMemoryId:parent.id,briefOrigin:parent.briefOrigin,relatedMemoryIds:parent.relatedMemoryIds,relatedSessionIds:parent.relatedSessionIds};
  const child=researchSnapshot('Which option is easiest?',elsewhere,[linked,parent],{followup:prior,useOriginContext:true});
  assert.equal(child.briefOrigin.itemId,'point-1');assert.equal(child.sessionId,null);assert.match(child.context,/Earlier assistant research/);assert.doesNotMatch(child.context,/DO NOT SEND/);
  assert.equal(runIsCurrent(child,elsewhere,[setBriefQuestionStatus(linked,'point-1',true),parent]),true);
  const edited=editReviewedBriefItem(linked,'point-1',{text:'Different question'});assert.throws(()=>researchSnapshot('Follow up',elsewhere,[edited,parent],{followup:prior}),/reviewed question/);
});
test('attaching a saved follow-up leaves its parent evidence current while edits stale the whole chain',()=>{
  const record=brief(),origin=briefQuestionOrigin(record,'point-1'),parent=savedResearch(record),linked=linkBriefResearch(record,origin,parent);
  const prior={question:parent.title,answer:parent.text,sources:parent.sources,savedMemoryId:parent.id,briefOrigin:origin,
    relatedMemoryIds:parent.relatedMemoryIds,relatedSessionIds:parent.relatedSessionIds};
  const run=applyResearchEvent(initialRun(researchSnapshot('Which option is easiest?',elsewhere,[linked,parent],{followup:prior,useOriginContext:true})),
    {type:'done',answer:'Start with local note lookup.',sources:[{title:'Official reference',url:'https://example.com/reference'}]});
  assert.equal(run.memoryEvidence[0].id,parent.id);assert.equal(run.memoryEvidence[0].briefOrigin.itemId,origin.itemId);
  const child=researchToMemory(run),twiceLinked=linkBriefResearch(linked,origin,child),records=[twiceLinked,parent,child];
  assert.equal(twiceLinked.memoryVersion,linked.memoryVersion+1);assert.equal(runIsCurrent(run,elsewhere,records),true);
  assert.equal(memoryEvidenceIsCurrent(child.memoryEvidence,records),true);assert.equal(memoryState(parent,records).status,'enabled');assert.equal(memoryState(child,records).status,'enabled');
  const edited=editReviewedBriefItem(twiceLinked,'point-1',{text:'Which audio models run offline?'});
  assert.equal(memoryState(parent,[edited,parent,child]).status,'historical');assert.equal(memoryState(child,[edited,parent,child]).status,'historical');
  assert.equal(runIsCurrent(run,elsewhere,[edited,parent,child]),false);
});
test('research deletion cascades from brief origins while reverse links never delete the reviewed brief',()=>{
  const record=brief(),origin=briefQuestionOrigin(record,'point-1'),research=savedResearch(record),linked=linkBriefResearch(record,origin,research),child={id:'derived',relatedMemoryIds:[research.id]};
  assert.deepEqual(memoryDeletionIds([linked,research,child],record.id),[record.id,research.id,'derived']);
  assert.deepEqual(memoryDeletionIds([linked,research,child],research.id),[research.id,'derived']);
  assert.deepEqual(memoryDependencies(research,[linked,research]).memoryIds,[record.id]);assert.deepEqual(memoryDependencies(research,[linked,research]).sessionIds,[originalSession.id]);
  const minimal={id:'legacy-origin-research',briefOrigin:origin};assert.deepEqual(memoryDeletionIds([linked,minimal],record.id),[record.id,minimal.id]);
});
test('completed provider events cannot overwrite a frozen brief origin or its context opt-in',()=>{
  const record=brief(),origin=briefQuestionOrigin(record,'point-1'),snapshot=researchSnapshot('Investigate',elsewhere,[record],{briefOrigin:origin,useOriginContext:false});
  const run=applyResearchEvent(initialRun(snapshot),{type:'done',answer:'Answer',briefOrigin:{memoryId:'wrong'},useOriginContext:true});
  assert.deepEqual(run.briefOrigin,origin);assert.equal(run.useOriginContext,false);
});
