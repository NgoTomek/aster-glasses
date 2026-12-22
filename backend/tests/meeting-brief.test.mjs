import test from 'node:test';
import assert from 'node:assert/strict';
import {EXAMPLE} from '../core.js';
import {appendLiveContext} from '../live-context.js';
import {briefSnapshot,createBriefDraft,briefIsCurrent,reviewBriefItem,briefCounts,formatBriefText,briefToMemory,
  setBriefActionStatus,editReviewedBriefItem,createExampleBrief} from '../meeting-brief-core.js';

const transcript='Maya: Start with a short recording.\nJordan: I will sketch controls Thursday.\nMaya: Who will investigate offline access?';
function session(overrides={}){return {id:'meeting-1',title:'Recording plan',revision:2,contextEpoch:0,transcript,...overrides};}
function quote(context,evidence){const evidenceStart=context.indexOf(evidence);return {evidence,evidenceStart,evidenceEnd:evidenceStart+evidence.length};}
function response(context=transcript){return {provider:'openai',model:'test-model',elapsedMs:120,
  items:[{id:'decision-1',kind:'decision',text:'Start with a short recording.',owner:null,due:null,...quote(context,'Maya: Start with a short recording.')},
    {id:'action-1',kind:'action',text:'Sketch controls.',owner:'Jordan',due:'Thursday',...quote(context,'Jordan: I will sketch controls Thursday.')},
    {id:'question-1',kind:'question',text:'Who will investigate offline access?',owner:null,due:null,...quote(context,'Maya: Who will investigate offline access?')}]};}
const draft=()=>createBriefDraft(briefSnapshot(session()),response());
const saved=()=>briefToMemory(draft());

test('brief snapshots retain exact whitespace and are detached from the live session',()=>{
  const meeting=session({transcript:`  ${transcript}\n`}),snapshot=briefSnapshot(meeting);
  meeting.title='Changed';meeting.transcript='Rewritten';meeting.revision=8;
  assert.equal(snapshot.sourceTitle,'Recording plan');assert.equal(snapshot.context,`  ${transcript}\n`);
  assert.equal(snapshot.revision,2);assert.equal(snapshot.contextEpoch,0);assert.equal(snapshot.capturedThroughMs,null);
});
test('brief snapshots capture the latest confirmed live cutoff rather than request time',()=>{
  const meeting=appendLiveContext(session(),{id:'live-1',runId:'r',sequence:0,startMs:0,endMs:12000,
    startedAt:'2026-09-29T10:00:00Z',endedAt:'2026-09-29T10:00:12Z'},'New confirmed speech');
  const snapshot=briefSnapshot(meeting);assert.equal(snapshot.capturedThroughMs,12000);
  assert.equal(snapshot.capturedThroughAt,'2026-09-29T10:00:12.000Z');assert.equal(snapshot.revision,3);
  assert.match(snapshot.context,/New confirmed speech/);
});
test('empty, oversized, missing or invalid meeting identity/revisions reject before extraction',()=>{
  for(const patch of [{transcript:''},{transcript:' '.repeat(5)},{transcript:'x'.repeat(40001)},{id:''},{revision:-1},{contextEpoch:0.5}])
    assert.throws(()=>briefSnapshot(session(patch)));
  assert.equal(briefSnapshot(session({transcript:'x'.repeat(40000)})).context.length,40000);
});
test('drafts retain exact source and original extraction while canonicalizing missing metadata to null',()=>{
  const snapshot=briefSnapshot(session()),upstream=response();delete upstream.items[2].owner;delete upstream.items[2].due;
  const result=createBriefDraft(snapshot,upstream);upstream.items[1].text='Changed elsewhere';snapshot.context='Edited elsewhere';
  assert.equal(result.state,'draft');assert.equal(result.reviewed,false);assert.equal(result.sourceSnapshot,transcript);
  assert.equal(result.items[1].text,'Sketch controls.');assert.deepEqual(result.items[1].original,{text:'Sketch controls.',owner:'Jordan',due:'Thursday'});
  assert.equal(result.items[1].status,'open');assert.equal(result.items[2].owner,null);assert.equal(result.items[2].due,null);
});
test('one invalid quote rejects the entire response rather than quietly dropping an item',()=>{
  const upstream=response();upstream.items[2].evidence='This was never said';
  assert.throws(()=>createBriefDraft(briefSnapshot(session()),upstream),/does not match/);
  assert.equal(upstream.items.length,3);
});
test('evidence offsets use JavaScript UTF-16 slices even when preceding text contains emoji',()=>{
  const context=`🕶️\n${transcript}`,result=createBriefDraft(briefSnapshot(session({transcript:context})),response(context));
  const action=result.items[1];assert.equal(context.slice(action.evidenceStart,action.evidenceEnd),action.evidence);
  assert.equal(result.items[0].evidenceStart,4);
});
test('evidence rejects whitespace-only quotes, malformed offsets and quotes beyond the context',()=>{
  for(const patch of [{evidence:' '},{evidenceStart:-1},{evidenceStart:1.5},{evidenceEnd:transcript.length+1},
    {evidenceStart:0,evidenceEnd:0},{evidence:'x'.repeat(601)}]){
    const upstream=response();Object.assign(upstream.items[0],patch);assert.throws(()=>createBriefDraft(briefSnapshot(session()),upstream));
  }
});
test('initial owner and due metadata must be explicit inside the action quote',()=>{
  for(const patch of [{owner:'Alex'},{due:'2026-10-01'},{owner:12},{due:false}]){
    const upstream=response();Object.assign(upstream.items[1],patch);assert.throws(()=>createBriefDraft(briefSnapshot(session()),upstream));
  }
  const upstream=response();upstream.items[1].owner=null;upstream.items[1].due=null;
  const result=createBriefDraft(briefSnapshot(session()),upstream);assert.equal(result.items[1].owner,null);assert.equal(result.items[1].due,null);
});
test('decisions and questions cannot carry action metadata, and unknown kinds reject',()=>{
  for(const patch of [{owner:'Maya'},{due:'Thursday'},{kind:'observation'}]){
    const upstream=response();Object.assign(upstream.items[0],patch);assert.throws(()=>createBriefDraft(briefSnapshot(session()),upstream));
  }
});
test('items and fields remain bounded with unique identities',()=>{
  const upstream=response();upstream.items[0].text='x'.repeat(500);assert.equal(createBriefDraft(briefSnapshot(session()),upstream).items[0].text.length,500);
  upstream.items[0].text+='x';assert.throws(()=>createBriefDraft(briefSnapshot(session()),upstream),/500/);
  const duplicates=response();duplicates.items[2].id='action-1';assert.throws(()=>createBriefDraft(briefSnapshot(session()),duplicates),/unique/);
  const oversized=response();oversized.items=Array.from({length:25},(_,i)=>({...oversized.items[0],id:`d-${i}`}));
  assert.throws(()=>createBriefDraft(briefSnapshot(session()),oversized),/24/);
  const maximum=response();maximum.items=Array.from({length:24},(_,i)=>({...maximum.items[0],id:`d-${i}`}));
  assert.equal(createBriefDraft(briefSnapshot(session()),maximum).items.length,24);
});
test('field bounds count UTF-16 units consistently with browser maxlength and evidence offsets',()=>{
  const upstream=response();upstream.items[0].text='🙂'.repeat(251);
  assert.throws(()=>createBriefDraft(briefSnapshot(session()),upstream),/500/);
  const owner='🙂'.repeat(61),context=`${owner}: Do this Friday.`;
  const action={kind:'action',text:'Do this.',owner,due:'Friday',...quote(context,context)};
  assert.throws(()=>createBriefDraft(briefSnapshot(session({transcript:context})),{items:[action]}),/120/);
  assert.throws(()=>briefSnapshot(session({transcript:'🙂'.repeat(20001)})),/40,000/);
});
test('invalid response structures and timing reject without overwriting snapshot provenance',()=>{
  for(const upstream of [null,[],{items:null},{items:[] ,elapsedMs:-1},{items:[],provider:{}},{items:[],model:12}])
    assert.throws(()=>createBriefDraft(briefSnapshot(session()),upstream));
  const result=createBriefDraft(briefSnapshot(session()),{...response(),sessionId:'wrong',context:'wrong',sourceTitle:'wrong',revision:999});
  assert.equal(result.sessionId,'meeting-1');assert.equal(result.sourceSnapshot,transcript);assert.equal(result.revision,2);
});
test('appended live speech keeps a draft current while context edits and other meetings invalidate it',()=>{
  const result=draft();assert.equal(briefIsCurrent(result,session()),true);
  assert.equal(briefIsCurrent(result,session({revision:3,transcript:`${transcript}\nMore speech`})),true);
  assert.equal(briefIsCurrent(result,session({revision:3,contextEpoch:1})),false);
  assert.equal(briefIsCurrent(result,session({id:'different'})),false);assert.equal(briefIsCurrent(result,null),false);
  assert.equal(briefIsCurrent(result,session({revision:1})),false);
  const legacy=createExampleBrief();assert.equal(briefIsCurrent(legacy,EXAMPLE),true);
  assert.equal(briefIsCurrent(legacy,{...EXAMPLE,revision:2}),false);
});
test('review edits are explicitly user-authored and retain original metadata and exact evidence',()=>{
  const original=draft(),before=structuredClone(original);
  const reviewed=reviewBriefItem(original,'action-1',{text:'Sketch and share the controls.',owner:'Alex',due:'Next Tuesday'}),item=reviewed.items[1];
  assert.equal(item.authoredBy,'user');assert.equal(item.reviewed,true);assert.equal(item.owner,'Alex');assert.equal(item.due,'Next Tuesday');
  assert.deepEqual(item.original,{text:'Sketch controls.',owner:'Jordan',due:'Thursday'});assert.equal(item.evidence,before.items[1].evidence);
  assert.equal(reviewed.sourceSnapshot,transcript);assert.deepEqual(original,before);
  const memory=briefToMemory(reviewed);assert.equal(memory.brief.items[1].owner,'Alex');assert.equal(memory.brief.items[1].original.owner,'Jordan');
});
test('review can clear an owner and due date without inventing replacements or parsing dates',()=>{
  const reviewed=reviewBriefItem(draft(),'action-1',{owner:'',due:''});assert.equal(reviewed.items[1].owner,null);assert.equal(reviewed.items[1].due,null);
  assert.match(briefToMemory(reviewed).text,/Owner: Not specified · Due: Not specified/);
});
test('review rejects unsupported edits, missing items and malformed field values',()=>{
  for(const patch of [{},{evidence:'New quote'},{status:'done'},{kind:'question'},{include:'false'},{text:''},{text:'x'.repeat(501)},
    {owner:'x'.repeat(121)},{due:'x'.repeat(121)}])assert.throws(()=>reviewBriefItem(draft(),'action-1',patch));
  assert.throws(()=>reviewBriefItem(draft(),'missing',{text:'New'}),/no longer exists/);
  assert.throws(()=>reviewBriefItem(draft(),'decision-1',{owner:'Alex'}),/Only action/);
  assert.throws(()=>reviewBriefItem({...draft(),state:'saved'},'action-1',{text:'New'}),/unsaved draft/);
});
test('excluding an item preserves the draft but keeps it out of saved brief text and task counts',()=>{
  const original=draft(),reviewed=reviewBriefItem(original,'action-1',{include:false});
  assert.equal(original.items[1].include,true);assert.equal(reviewed.items[1].authoredBy,'ai');
  assert.deepEqual(briefCounts(reviewed),{total:2,decisions:1,actions:0,questions:1,open:0,done:0,excluded:1,unresolved:1,resolved:0});
  const memory=briefToMemory(reviewed);assert.equal(memory.brief.items.length,2);assert.doesNotMatch(memory.text,/Sketch controls/);
  assert.match(memory.sourceSnapshot,/sketch controls/);
});
test('an empty extraction is inspectable but cannot be saved as a reviewed brief',()=>{
  const empty=createBriefDraft(briefSnapshot(session()),{items:[]});assert.equal(briefCounts(empty).total,0);
  assert.throws(()=>briefToMemory(empty),/at least one/);
  let excluded=draft();for(const item of excluded.items)excluded=reviewBriefItem(excluded,item.id,{include:false});
  assert.throws(()=>briefToMemory(excluded),/at least one/);
});
test('saving records explicit review with immutable source, provider and cutoff provenance',()=>{
  const source=draft(),memory=briefToMemory(source);source.items[1].text='Later local edit';source.context='Later transcript';
  assert.equal(memory.kind,'meeting-brief');assert.equal(memory.memoryType,'note');assert.equal(memory.memoryVersion,0);assert.equal(memory.enabled,true);
  assert.equal(memory.briefId,source.id);assert.equal(memory.runId,source.id);assert.equal(memory.brief.reviewed,true);
  assert.ok(memory.brief.items.every(item=>item.reviewed));assert.equal(memory.brief.provider,'openai');assert.equal(memory.brief.model,'test-model');
  assert.equal(memory.sourceSnapshot,transcript);assert.equal(memory.brief.source.context,transcript);assert.equal(memory.brief.items[1].text,'Sketch controls.');
  assert.equal(memory.sessionId,'meeting-1');assert.equal(memory.contextEpoch,0);assert.match(memory.text,/Owner: Jordan · Due: Thursday/);
});
test('saving rejects altered provenance and duplicate item identities in a tampered draft',()=>{
  const altered=draft();altered.items[1].evidence='Not in source';assert.throws(()=>briefToMemory(altered),/does not match/);
  const duplicate=draft();duplicate.items[2].id='action-1';assert.throws(()=>briefToMemory(duplicate),/unique/);
});
test('completing and reopening actions regenerate readable text but leave prior records and evidence intact',()=>{
  const original=saved(),before=structuredClone(original),done=setBriefActionStatus(original,'action-1',true);
  assert.deepEqual(original,before);assert.equal(done.memoryVersion,1);assert.match(done.text,/\[x\] Sketch controls/);
  assert.equal(done.brief.items[1].status,'done');assert.ok(done.brief.items[1].completedAt);assert.equal(briefCounts(done).done,1);
  assert.equal(done.sourceSnapshot,before.sourceSnapshot);assert.deepEqual(done.brief.source,before.brief.source);
  assert.deepEqual(done.brief.items[1].original,before.brief.items[1].original);assert.equal(done.brief.items[1].evidence,before.brief.items[1].evidence);
  const reopened=setBriefActionStatus(done,'action-1',false);assert.equal(reopened.memoryVersion,2);assert.equal(reopened.brief.items[1].completedAt,null);
  assert.match(reopened.text,/\[ \] Sketch controls/);assert.equal(done.brief.items[1].status,'done');assert.equal(briefCounts(reopened).open,1);
});
test('status no-ops return detached clones with the entire record and legacy version untouched',()=>{
  const original=saved(),unchanged=setBriefActionStatus(original,'action-1',false);
  assert.deepEqual(unchanged,original);assert.notEqual(unchanged,original);assert.notEqual(unchanged.brief.items,original.brief.items);
  const legacy=saved();delete legacy.memoryVersion;assert.deepEqual(setBriefActionStatus(legacy,'action-1',false),legacy);
  assert.equal(setBriefActionStatus(legacy,'action-1',true).memoryVersion,1);
});
test('status changes reject decisions, questions, non-brief memories and nonboolean completion',()=>{
  for(const kind of ['decision-1','question-1','missing'])assert.throws(()=>setBriefActionStatus(saved(),kind,true));
  for(const value of ['true',1,null])assert.throws(()=>setBriefActionStatus(saved(),'action-1',value),/true or false/);
  assert.throws(()=>setBriefActionStatus({...saved(),kind:'note'},'action-1',true),/not a reviewed/);
  const unreviewed=saved();unreviewed.brief.reviewed=false;assert.throws(()=>setBriefActionStatus(unreviewed,'action-1',true),/not a reviewed/);
});
test('editing a reviewed item preserves completion, review source and original authored evidence',()=>{
  const original=setBriefActionStatus(saved(),'action-1',true),before=structuredClone(original);
  const edited=editReviewedBriefItem(original,'action-1',{text:'Share a sketch.',owner:'Alex',due:'When approved'});
  assert.equal(edited.memoryVersion,2);assert.equal(edited.brief.items[1].authoredBy,'user');assert.match(edited.text,/\[x\] Share a sketch/);
  assert.equal(edited.brief.items[1].status,'done');assert.equal(edited.brief.items[1].completedAt,before.brief.items[1].completedAt);
  assert.deepEqual(edited.brief.items[1].original,before.brief.items[1].original);assert.equal(edited.brief.items[1].evidence,before.brief.items[1].evidence);
  assert.equal(edited.sourceSnapshot,transcript);assert.deepEqual(edited.brief.source,before.brief.source);assert.deepEqual(original,before);
});
test('reviewed edits distinguish exact no-op from actual user changes and reject structural patches',()=>{
  const original=saved();assert.deepEqual(editReviewedBriefItem(original,'action-1',{text:original.brief.items[1].text,owner:'Jordan',due:'Thursday'}),original);
  const legacy=saved();delete legacy.memoryVersion;assert.deepEqual(editReviewedBriefItem(legacy,'action-1',{text:'Sketch controls.'}),legacy);
  assert.equal(editReviewedBriefItem(legacy,'action-1',{text:'Share controls.'}).memoryVersion,1);
  for(const patch of [{include:false},{status:'done'},{evidence:'Changed'},{text:''},{owner:42},{due:'x'.repeat(121)}])
    assert.throws(()=>editReviewedBriefItem(original,'action-1',patch));
  assert.throws(()=>editReviewedBriefItem(original,'question-1',{due:'Friday'}),/Only action/);
});
test('version overflow rejects changes rather than losing freshness precision',()=>{
  const record=saved();record.memoryVersion=Number.MAX_SAFE_INTEGER;
  assert.throws(()=>setBriefActionStatus(record,'action-1',true),/too large/);
  assert.throws(()=>editReviewedBriefItem(record,'action-1',{text:'Changed'}),/too large/);
  assert.deepEqual(setBriefActionStatus(record,'action-1',false),record);
});
test('authored example fixture clearly identifies its provenance and keeps Thursday as spoken',()=>{
  const example=createExampleBrief(),memory=briefToMemory(example);
  assert.equal(example.provider,'example');assert.equal(example.model,null);assert.equal(example.label,'Scripted example · meeting brief');
  assert.ok(example.items.every(item=>item.authoredBy==='example'));assert.equal(memory.label,'Reviewed example meeting brief');assert.equal(memory.brief.items[1].due,'Thursday');
  assert.equal(memory.brief.items[1].owner,'Jordan');assert.equal(memory.brief.items[2].owner,null);assert.match(memory.brief.label,/Scripted example/);
  assert.match(formatBriefText(example.items),/OPEN QUESTIONS/);
});
