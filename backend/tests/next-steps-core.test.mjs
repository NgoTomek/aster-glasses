import test from 'node:test';
import assert from 'node:assert/strict';
import {briefSnapshot,createBriefDraft,briefToMemory,editReviewedBriefItem,setBriefActionStatus} from '../meeting-brief-core.js';
import {snapshotMemoryEvidence} from '../memory-core.js';
import {reviewedNextSteps,nextStepWindow,nextStepSnapshot,nextStepIsCurrent,nextStepPages,nextStepDisplayPages} from '../next-steps-core.js';

function fixture({id='brief-a',sessionId='meeting-a',title='Design review',count=3}={}){
  const lines=Array.from({length:count},(_,i)=>`Jordan: I will prepare sketch ${i+1} on Thursday.`);
  const context=lines.join('\n'),source=briefSnapshot({id:sessionId,title,transcript:context,revision:2,contextEpoch:0});
  const items=lines.map((evidence,i)=>({id:`action-${i+1}`,kind:'action',text:`Prepare sketch ${i+1}.`,owner:'Jordan',due:'Thursday',
    evidence,evidenceStart:context.indexOf(evidence),evidenceEnd:context.indexOf(evidence)+evidence.length}));
  const record=briefToMemory(createBriefDraft(source,{items,provider:'example'}));
  record.id=id;return record;
}
const capture=record=>nextStepSnapshot(record,record.brief.items[0].id);
const clone=value=>structuredClone(value);

test('projection freezes exact reviewed values without changing their order or interpreting a due date',()=>{
  const first=fixture(),second=fixture({id:'brief-b',sessionId:'meeting-b',title:'Second meeting',count:2});
  const records=[first,second],before=clone(records),steps=reviewedNextSteps(records);
  assert.equal(steps.length,5);
  assert.deepEqual(steps.map(step=>[step.memoryId,step.itemId]),[
    ['brief-a','action-1'],['brief-a','action-2'],['brief-a','action-3'],['brief-b','action-1'],['brief-b','action-2']]);
  assert.equal(steps[0].text,first.brief.items[0].text);assert.equal(steps[0].owner,'Jordan');assert.equal(steps[0].due,'Thursday');
  assert.equal(steps[0].evidence,first.brief.items[0].evidence);assert.equal(steps[0].version,0);
  assert.ok(Object.isFrozen(steps)&&steps.every(Object.isFrozen));assert.deepEqual(records,before);
  assert.throws(()=>{steps[0].status='done';},TypeError);
});

test('filtering by exact meeting identity does not mix another meeting or reorder its items',()=>{
  const a=fixture(),b=fixture({id:'brief-b',sessionId:'meeting-b'});
  assert.deepEqual(reviewedNextSteps([b,a],{sessionId:'meeting-a'}).map(step=>step.memoryId),['brief-a','brief-a','brief-a']);
  assert.equal(reviewedNextSteps([a,b],{sessionId:'missing'}).length,0);
  for(const value of ['',{},1])assert.equal(reviewedNextSteps([a],{sessionId:value}).length,0);
});

test('only explicit open or done tracked actions appear in their selected status view',()=>{
  const record=fixture();record.brief.items[1].status='done';
  assert.deepEqual(reviewedNextSteps([record]).map(step=>step.itemId),['action-1','action-3']);
  assert.deepEqual(reviewedNextSteps([record],{status:'done'}).map(step=>step.itemId),['action-2']);
  assert.equal(reviewedNextSteps([record],{status:'all'}).length,3);
  for(const status of ['resolved','invalid',null])assert.equal(reviewedNextSteps([record],{status}).length,0);
});

test('draft, unreviewed, excluded, non-action, and structurally ambiguous items do not become next steps',()=>{
  const base=fixture({count:1});
  for(const mutate of [
    record=>{record.kind='note';},record=>{record.brief.reviewed=false;},record=>{record.brief.items[0].reviewed=false;},
    record=>{record.brief.items[0].include=false;},record=>{record.brief.items[0].include='yes';},
    record=>{record.brief.items[0].kind='question';},record=>{record.brief.items[0].status=null;},
    record=>{record.brief.items.push(clone(record.brief.items[0]));}
  ]){const changed=clone(base);mutate(changed);assert.equal(reviewedNextSteps([changed]).length,0);}
  assert.equal(reviewedNextSteps([base,clone(base)]).length,0);
});

test('invalid text, source identity, quote offsets, and oversized records are excluded',()=>{
  const base=fixture({count:1});
  for(const mutate of [
    record=>{record.id='';},record=>{record.memoryVersion=-1;},record=>{record.brief.id='different';},
    record=>{record.brief.items[0].text=' ';},record=>{record.brief.items[0].text='x'.repeat(501);},
    record=>{record.brief.items[0].owner='x'.repeat(121);},record=>{record.brief.items[0].due={};},
    record=>{record.brief.items[0].evidence='made up';},record=>{record.brief.items[0].evidenceStart=-1;},
    record=>{record.brief.items[0].evidenceEnd++;},record=>{record.brief.source.context='changed';},
    record=>{record.brief.source.sourceTitle='changed';},record=>{record.brief.source.sessionId='another';},
    record=>{record.brief.source.revision++;},record=>{record.brief.source.contextEpoch++;},
    record=>{record.brief.items=Array.from({length:25},(_,i)=>({...record.brief.items[0],id:`action-${i}`}));}
  ]){const changed=clone(base);mutate(changed);assert.equal(reviewedNextSteps([changed]).length,0);}
});

test('Unicode content at the permitted bounds is kept intact; overlong values are excluded',()=>{
  const record=fixture({count:1}),text='🚶'.repeat(250),evidence='🌿'.repeat(300);
  record.brief.items[0]={...record.brief.items[0],text,owner:'é'.repeat(120),due:'九'.repeat(120),evidence,evidenceStart:0,evidenceEnd:evidence.length};
  record.brief.source.context=record.sourceSnapshot=evidence;
  const step=capture(record);assert.ok(step);assert.equal(step.text,text);assert.equal(step.evidence,evidence);
  assert.equal(nextStepIsCurrent(step,[record]),true);
  const over=clone(record);over.brief.items[0].text+='x';assert.equal(capture(over),null);
});

test('paused, superseded, invalid, and historical memory records are excluded using the entire record set',()=>{
  const base=fixture({count:1}),paused={...clone(base),enabled:false};
  assert.equal(reviewedNextSteps([paused]).length,0);
  const correction={id:'replacement',memoryType:'correction',enabled:true,title:'Correction',text:'Use the corrected note.',replacesId:base.id};
  assert.equal(reviewedNextSteps([base,correction]).length,0);
  assert.equal(reviewedNextSteps([base,{...correction,enabled:false}]).length,1);
  const invalid={...clone(base),enabled:'true'};assert.equal(reviewedNextSteps([invalid]).length,0);
  const source={id:'source',memoryType:'note',enabled:true,memoryVersion:0,title:'Source',text:'Captured source'};
  const historical={...clone(base),memoryEvidence:[snapshotMemoryEvidence(source.id,[source])]};
  assert.equal(reviewedNextSteps([source,historical]).length,1);
  assert.equal(reviewedNextSteps([{...source,text:'Edited source'},historical]).length,0);
  assert.equal(reviewedNextSteps([historical]).length,0);
});

test('the reviewed projection is bounded and invalid numeric options do not expand its output',()=>{
  const a=fixture({count:24}),b=fixture({id:'brief-b',sessionId:'meeting-b',count:24});
  assert.equal(reviewedNextSteps([a,b]).length,8);
  assert.equal(reviewedNextSteps([a,b],{limit:500}).length,24);
  assert.equal(reviewedNextSteps([a,b],{limit:0}).length,0);
  for(const limit of [-1,Infinity,NaN,'20'])assert.equal(reviewedNextSteps([a,b],{limit}).length,8);
  assert.equal(reviewedNextSteps([a,b],{limit:6,offset:24})[0].memoryId,'brief-b');
  assert.deepEqual(reviewedNextSteps(null),[]);
});

test('the paging window counts every action and exposes previous and next groups',()=>{
  const records=[fixture({count:14})],first=nextStepWindow(records),middle=nextStepWindow(records,{offset:6}),last=nextStepWindow(records,{offset:12});
  assert.deepEqual([first.total,first.offset,first.steps.length,first.hasPrevious,first.hasMore],[14,0,6,false,true]);
  assert.deepEqual([middle.total,middle.offset,middle.steps.length,middle.hasPrevious,middle.hasMore],[14,6,6,true,true]);
  assert.deepEqual([last.total,last.offset,last.steps.length,last.hasPrevious,last.hasMore],[14,12,2,true,false]);
  assert.ok(Object.isFrozen(first)&&Object.isFrozen(first.steps));
  assert.deepEqual([...first.steps,...middle.steps,...last.steps].map(step=>step.itemId),records[0].brief.items.map(item=>item.id));
});

test('paging clamps an obsolete offset after actions disappear and handles empty results',()=>{
  const record=fixture({count:14});record.brief.items.slice(10).forEach(item=>{item.status='done';});
  const window=nextStepWindow([record],{offset:12});
  assert.deepEqual([window.total,window.offset,window.steps.length,window.hasMore],[10,6,4,false]);
  assert.deepEqual(nextStepWindow([],{offset:100}),{steps:[],total:0,offset:0,hasMore:false,hasPrevious:false});
  assert.equal(nextStepWindow([record],{limit:100}).steps.length,10);
});

test('currentness rejects every edited reviewed field and both completion and reopening',()=>{
  const record=fixture({count:1}),step=capture(record);
  assert.equal(nextStepIsCurrent(step,[record]),true);
  for(const patch of [{text:'Share the sketch.'},{owner:'Maya'},{due:'Next week'}]){
    assert.equal(nextStepIsCurrent(step,[editReviewedBriefItem(record,step.itemId,patch)]),false);
  }
  const done=setBriefActionStatus(record,step.itemId,true);
  assert.equal(nextStepIsCurrent(step,[done]),false);
  const doneStep=capture(done);assert.equal(nextStepIsCurrent(doneStep,[done]),true);
  const reopened=setBriefActionStatus(done,step.itemId,false);
  assert.equal(nextStepIsCurrent(doneStep,[reopened]),false);assert.equal(nextStepIsCurrent(step,[reopened]),false);
});

test('currentness conservatively invalidates version changes including an edit reverted to its old value',()=>{
  const record=fixture(),step=capture(record);
  const edited=editReviewedBriefItem(record,step.itemId,{text:'A temporary edit.'});
  const reverted=editReviewedBriefItem(edited,step.itemId,{text:step.text});
  assert.equal(nextStepIsCurrent(step,[reverted]),false);
  const otherActionDone=setBriefActionStatus(record,'action-2',true);
  assert.equal(nextStepIsCurrent(step,[otherActionDone]),false);
  const legacy=clone(record);delete legacy.memoryVersion;const legacyStep=capture(legacy);
  assert.equal(legacyStep.version,0);assert.equal(nextStepIsCurrent(legacyStep,[legacy]),true);
});

test('changed source metadata, exact quote, or captured source context invalidates a displayed step',()=>{
  const record=fixture({count:1}),step=capture(record);
  for(const mutate of [
    value=>{value.sourceTitle=value.brief.source.sourceTitle='Renamed meeting';},
    value=>{value.sessionId=value.brief.source.sessionId='another-meeting';},
    value=>{value.revision=value.brief.source.revision=3;},
    value=>{value.contextEpoch=value.brief.source.contextEpoch=1;},
    value=>{value.sourceSnapshot=value.brief.source.context+='\nMore context.';},
    value=>{value.briefId=value.brief.id='different-brief';},
    value=>{value.brief.items[0].evidence=value.sourceSnapshot=value.brief.source.context='New quoted evidence.';value.brief.items[0].evidenceEnd=value.sourceSnapshot.length;}
  ]){const changed=clone(record);mutate(changed);assert.equal(nextStepIsCurrent(step,[changed]),false);}
});

test('deletion, pause, replacement, duplicate identity, and a forged snapshot cannot be current',()=>{
  const record=fixture({count:1}),step=capture(record);
  assert.equal(nextStepIsCurrent(step,[]),false);
  assert.equal(nextStepIsCurrent(step,[{...record,enabled:false}]),false);
  assert.equal(nextStepIsCurrent(step,[record,{id:'correction',memoryType:'correction',enabled:true,title:'Corrected',text:'Use corrected action',replacesId:record.id}]),false);
  assert.equal(nextStepIsCurrent(step,[record,clone(record)]),false);
  for(const patch of [{status:'done'},{text:'Wrong'},{owner:null},{version:1},{contentKey:'wrong'},{evidenceStart:1},{itemId:'missing'}])
    assert.equal(nextStepIsCurrent({...step,...patch},[record]),false);
  for(const snapshot of [null,{},'bad'])assert.equal(nextStepIsCurrent(snapshot,[record]),false);
});

test('card labels distinguish reviewed owner and due values from the original quote',()=>{
  const record=fixture({count:1}),step=capture(record),cards=nextStepPages(step);
  assert.deepEqual(cards.map(card=>[card.kind,card.label,card.text]),[
    ['action','Reviewed action',step.text],['owner','Reviewed owner','Jordan'],['due','Reviewed due','Thursday'],
    ['quote','Original meeting quote',step.evidence]]);
  assert.ok(Object.isFrozen(cards)&&cards.every(Object.isFrozen));
  const unassigned=nextStepPages({...step,owner:null,due:null});
  assert.equal(unassigned.find(card=>card.kind==='owner').text,'Not assigned');
  assert.equal(unassigned.find(card=>card.kind==='due').text,'Not set');
});

test('long card content preserves every character and emoji without exceeding glance or line bounds',()=>{
  const record=fixture({count:1}),step=capture(record);
  const text=`${'a'.repeat(169)}🚶 ${'b'.repeat(170)}  Ending.`,
    evidence='Jordan:\n\tFirst line.\n\nSecond   line.\r\n\tThird line.\nFourth line.\nFifth line.\n'.repeat(4);
  const cards=nextStepPages({...step,text,evidence});
  for(const [kind,original] of [['action',text],['quote',evidence]]){
    const selected=cards.filter(card=>card.kind===kind);assert.equal(selected.map(card=>card.text).join(''),original);
    assert.ok(selected.every(card=>card.text.length<=170));
    assert.ok(selected.every(card=>[...card.text.matchAll(/\r\n|[\r\n\u2028\u2029]/g)].length<=4));
    assert.ok(selected.every(card=>!/[\uD800-\uDBFF]$/.test(card.text)&&!/^[\uDC00-\uDFFF]/.test(card.text)));
  }
  assert.deepEqual(nextStepPages(null),[]);assert.deepEqual(nextStepPages({...step,text:'x'.repeat(501)}),[]);
});

test('ordinary prose cards keep words together while preserving the reviewed wording exactly',()=>{
  const step=capture(fixture({count:1})),text='Review the recording controls and confirm the preview. '.repeat(8);
  const pages=nextStepPages({...step,text}).filter(card=>card.kind==='action');
  assert.ok(pages.length>1);assert.equal(pages.map(page=>page.text).join(''),text);
  assert.ok(pages.slice(0,-1).every(page=>/\s$/.test(page.text)));
});

test('the display puts short literal owner and due wording on the action without extra metadata cards',()=>{
  const step=capture(fixture({count:1})),before=clone(step),cards=nextStepDisplayPages(step);
  assert.deepEqual(cards.map(card=>card.kind),['action','quote']);
  assert.deepEqual(cards[0],{kind:'action',label:'Reviewed action',text:step.text,detail:'Owner: Jordan\nDue: Thursday'});
  assert.deepEqual(cards[1],nextStepPages(step).find(card=>card.kind==='quote'));
  assert.ok(cards[0].text.length+cards[0].detail.length<=110);
  assert.equal([...`${cards[0].text}${cards[0].detail}`.matchAll(/\r\n|[\r\n\u2028\u2029]/g)].length,1);
  assert.deepEqual(step,before);assert.ok(Object.isFrozen(cards)&&cards.every(Object.isFrozen));
  assert.throws(()=>{cards[0].detail='Inferred metadata';},TypeError);
});

test('the display explicitly names missing metadata without inventing an owner or date',()=>{
  const step=capture(fixture({count:1}));
  for(const owner of [null,undefined])for(const due of [null,undefined]){
    const cards=nextStepDisplayPages({...step,owner,due});
    assert.deepEqual(cards.map(card=>card.kind),['action','quote']);
    assert.equal(cards[0].detail,'Owner: Not assigned\nDue: Not set');
    assert.equal(cards[0].text,step.text);assert.equal(cards[1].text,step.evidence);
  }
});

test('compact metadata respects the exact UTF-16 limit and preserves longer metadata on separate cards',()=>{
  const step=capture(fixture({count:1})),atLimit={...step,owner:'x'.repeat(70),due:'y'.repeat(7)};
  const compact=nextStepDisplayPages(atLimit);
  assert.equal(compact[0].detail.length,90);assert.equal(compact[0].detail,'Owner: '+atLimit.owner+'\nDue: '+atLimit.due);
  const overLimit={...atLimit,owner:'x'.repeat(71)};
  assert.deepEqual(nextStepDisplayPages(overLimit),nextStepPages(overLimit));
  const unicode={...step,owner:'🚶'.repeat(40),due:'Thursday'};
  assert.deepEqual(nextStepDisplayPages(unicode),nextStepPages(unicode));
});

test('line breaks in either metadata value retain the complete canonical deck without a detail projection',()=>{
  const step=capture(fixture({count:1}));
  for(const lineBreak of ['\n','\r','\r\n','\u000B','\u000C','\u0085','\u2028','\u2029'])for(const field of ['owner','due']){
    const value={...step,[field]:`Original${lineBreak}wording`},cards=nextStepDisplayPages(value);
    assert.deepEqual(cards,nextStepPages(value));
    assert.equal(cards.filter(card=>card.kind===field).map(card=>card.text).join(''),value[field]);
    assert.ok(cards.every(card=>!Object.hasOwn(card,'detail')));
    assert.ok(Object.isFrozen(cards)&&cards.every(Object.isFrozen));
  }
});

test('compact display preserves every action and quote character, card boundaries, labels, and bounds',()=>{
  const step={...capture(fixture({count:1})),text:'Review the controls carefully.',
    evidence:'Jordan:\n\tFirst line.\n\nSecond   line.\r\n\tThird line.\nFourth line.\nFifth line.\n'.repeat(4)};
  const canonical=nextStepPages(step),cards=nextStepDisplayPages(step);
  assert.ok(cards.filter(card=>card.kind==='quote').length>1);
  for(const [kind,original] of [['action',step.text],['quote',step.evidence]]){
    const selected=cards.filter(card=>card.kind===kind);
    assert.equal(selected.map(card=>card.text).join(''),original);
    assert.deepEqual(selected.map(({detail,...card})=>card),canonical.filter(card=>card.kind===kind));
    assert.ok(selected.every(card=>card.text.length<=170));
    assert.ok(selected.every(card=>[...card.text.matchAll(/\r\n|[\r\n\u2028\u2029]/g)].length<=4));
    assert.ok(selected.every(card=>!/[\uD800-\uDBFF]$/.test(card.text)&&!/^[\uDC00-\uDFFF]/.test(card.text)));
  }
  assert.ok(cards.filter(card=>card.kind==='action').every(card=>card.detail==='Owner: Jordan\nDue: Thursday'));
  assert.ok(cards.filter(card=>card.kind==='action').every(card=>card.text.length+card.detail.length<=110));
  assert.ok(cards.filter(card=>card.kind==='quote').every(card=>!Object.hasOwn(card,'detail')));
  assert.ok(Object.isFrozen(cards)&&cards.every(Object.isFrozen));
  assert.deepEqual(nextStepDisplayPages(null),[]);
  assert.deepEqual(nextStepDisplayPages({...step,text:'x'.repeat(501)}),[]);
});

test('long or multiline action cards keep the full canonical deck without adding compact metadata',()=>{
  const step=capture(fixture({count:1})),detail='Owner: Jordan\nDue: Thursday';
  const atLimit={...step,text:'x'.repeat(110-detail.length)},compact=nextStepDisplayPages(atLimit);
  assert.equal(compact[0].text.length+compact[0].detail.length,110);
  const textValues=['x'.repeat(111-detail.length),'Review the controls carefully. '.repeat(15)];
  for(const lineBreak of ['\n','\r','\r\n','\u000B','\u000C','\u0085','\u2028','\u2029'])
    textValues.push(`Review${lineBreak}controls.`);
  for(const text of textValues){
    const value={...step,text},cards=nextStepDisplayPages(value);
    assert.deepEqual(cards,nextStepPages(value));
    assert.equal(cards.filter(card=>card.kind==='action').map(card=>card.text).join(''),text);
    assert.equal(cards.filter(card=>card.kind==='quote').map(card=>card.text).join(''),step.evidence);
    assert.ok(cards.every(card=>!Object.hasOwn(card,'detail')));
    assert.ok(Object.isFrozen(cards)&&cards.every(Object.isFrozen));
  }
});
