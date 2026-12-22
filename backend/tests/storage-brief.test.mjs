import test from 'node:test';
import assert from 'node:assert/strict';
import {readFileSync} from 'node:fs';
import vm from 'node:vm';
import {EXAMPLE,isCurrentAnswer} from '../core.js';
import {memoryEvidenceIsCurrent,memoryState,snapshotMemoryEvidence} from '../memory-core.js';
import {memoryDeletionIds} from '../research-core.js';
import {briefSnapshot,createBriefDraft,briefToMemory,setBriefActionStatus,setBriefQuestionStatus,editReviewedBriefItem} from '../meeting-brief-core.js';
import {briefQuestionOrigin,briefOriginIsCurrent,linkBriefResearch,pruneBriefResearchLinks} from '../brief-research-core.js';
import {nextStepSnapshot,nextStepIsCurrent} from '../next-steps-core.js';

// A committed write is visible to the next transaction. Abort discards every
// pending write, and manual commit lets tests detect premature UI success.
class BriefDatabase{
  constructor(record,{autoCommit=true,session}={}){
    this.stores=new Map([['memories',new Map(record?[[record.id,structuredClone(record)]]:[])],
      ['sessions',new Map(session?[[session.id,structuredClone(session)]]:[])],['clips',new Map()],['chunks',new Map()],['settings',new Map()]]);
    this.autoCommit=autoCommit;this.queue=[];this.active=null;this.putCalls=0;this.failPut=false;this.transactions=[];
  }
  transaction(names,mode){
    const db=this,tx={names:Array.from(names),mode,state:'queued',operations:[],error:null};
    this.transactions.push(tx);
    const enqueue=execute=>{
      const request={};tx.operations.push(()=>{request.result=execute();request.onsuccess?.();});
      queueMicrotask(()=>db.pump());return request;
    };
    tx.objectStore=name=>{
      assert.ok(tx.names.includes(name));
      const records=()=>tx.view.get(name);
      return {
        get(id){return enqueue(()=>structuredClone(records().get(id)));},
        getAll(){return enqueue(()=>structuredClone([...records().values()]));},
        put(value){
          const saved=structuredClone(value);db.putCalls++;
          return enqueue(()=>{if(db.failPut||db.failPutId===saved.id)throw new DOMException('Storage quota exceeded.','QuotaExceededError');records().set(saved.id,saved);return saved.id;});
        },
        delete(id){return enqueue(()=>records().delete(id));},
        openCursor(){assert.equal(name,'clips');return enqueue(()=>{assert.equal(records().size,0);return null;});}
      };
    };
    tx.abort=()=>{
      if(['committed','aborted'].includes(tx.state))throw new DOMException('Transaction finished.','InvalidStateError');
      tx.state='aborted';queueMicrotask(()=>{tx.onabort?.();if(db.active===tx)db.active=null;db.pump();});
    };
    this.queue.push(tx);queueMicrotask(()=>this.pump());return tx;
  }
  pump(){
    if(!this.active){
      const tx=this.queue.shift();if(!tx)return;
      if(tx.state==='aborted'){this.pump();return;}
      this.active=tx;tx.state='active';tx.view=new Map(tx.names.map(name=>[name,structuredClone(this.stores.get(name))]));
    }
    const tx=this.active;if(tx.state!=='active')return;
    const operation=tx.operations.shift();
    if(operation){try{operation();}catch(error){tx.error=error;tx.abort();return;}queueMicrotask(()=>this.pump());}
    else{tx.state='ready';if(this.autoCommit)this.commit();}
  }
  commit(){
    const tx=this.active;assert.equal(tx.state,'ready');
    if(tx.mode==='readwrite')for(const [name,records] of tx.view)this.stores.set(name,records);
    tx.state='committed';this.active=null;queueMicrotask(()=>{tx.oncomplete?.();this.pump();});
  }
  get(id){return this.stores.get('memories').get(id);}
}
function storageWith(database){
  const source=readFileSync(new URL('../storage.js',import.meta.url),'utf8').replace(/^import .*$/gm,'').replace(/^export /gm,'');
  const context=vm.createContext({structuredClone,DOMException,EXAMPLE,isCurrentAnswer,memoryEvidenceIsCurrent,memoryState,memoryDeletionIds,
    setBriefActionStatus,setBriefQuestionStatus,editReviewedBriefItem,briefOriginIsCurrent,linkBriefResearch,pruneBriefResearchLinks,nextStepIsCurrent,testDatabase:database});
  vm.runInContext(source+'\ndatabase=testDatabase;',context);
  return vm.runInContext('({updateBriefAction,updateBriefQuestion,updateBriefItem,attachBriefResearch,deleteMemory,deleteSession,saveMemoryResult,undoBriefChange,put})',context);
}
const transcript='Jordan: I will sketch controls Thursday.\nMaya: I will review the design Friday.\nAlex: We decided to keep notes locally.\nAlex: What offline approach should we use?';
const meeting={id:'meeting',title:'Planning',revision:1,contextEpoch:0,transcript};
function fixture(){
  const lines=transcript.split('\n');
  const item=(kind,text,owner,due,line)=>({kind,text,owner,due,evidence:line,evidenceStart:transcript.indexOf(line),evidenceEnd:transcript.indexOf(line)+line.length});
  return briefToMemory(createBriefDraft(briefSnapshot(meeting),{items:[
    item('action','Sketch controls','Jordan','Thursday',lines[0]),
    item('action','Review the design','Maya','Friday',lines[1]),
    item('decision','Keep notes locally',null,null,lines[2]),
    item('question','What offline approach should we use?',null,null,lines[3])
  ]}));
}
const tick=()=>new Promise(resolve=>setImmediate(resolve));

test('queued action completions preserve both items and original source evidence',async()=>{
  const record=fixture(),original=structuredClone(record),database=new BriefDatabase(record),storage=storageWith(database);
  const [first,second]=record.brief.items;
  const results=await Promise.all([storage.updateBriefAction(record.id,first.id,true),storage.updateBriefAction(record.id,second.id,true)]);
  const saved=database.get(record.id);
  assert.equal(saved.brief.items[0].status,'done');assert.equal(saved.brief.items[1].status,'done');
  assert.equal(saved.memoryVersion,record.memoryVersion+2);
  assert.equal(results[0].brief.items[1].status,'open');assert.equal(results[1].brief.items[0].status,'done');
  assert.equal(saved.sourceSnapshot,original.sourceSnapshot);assert.deepEqual(saved.brief.source,original.brief.source);
  assert.deepEqual(saved.brief.items.map(item=>item.original),original.brief.items.map(item=>item.original));
  assert.deepEqual(saved.brief.items.map(item=>item.evidence),original.brief.items.map(item=>item.evidence));
  assert.deepEqual(record,original);
});

test('completion reads the latest title and provenance instead of a stale caller object',async()=>{
  const record=fixture(),database=new BriefDatabase(record),storage=storageWith(database);
  const edited={...structuredClone(record),title:'Renamed after review',label:'Reviewed with Jordan',memoryVersion:7};
  await Promise.all([storage.put('memories',edited),storage.updateBriefAction(record.id,record.brief.items[0].id,true)]);
  const saved=database.get(record.id);
  assert.equal(saved.title,edited.title);assert.equal(saved.label,edited.label);assert.equal(saved.memoryVersion,8);
  assert.equal(saved.sourceSnapshot,edited.sourceSnapshot);
  await assert.rejects(storage.updateBriefAction(record,record.brief.items[0].id,true),/existing meeting brief/);
});

test('queued item edits and completion preserve each other in either order',async()=>{
  for(const editFirst of [true,false]){
    const record=fixture(),database=new BriefDatabase(record),storage=storageWith(database),item=record.brief.items[0];
    const patch={text:'Sketch the final controls',owner:'Jordan and Maya',due:'Friday'};
    const edit=()=>storage.updateBriefItem(record.id,item.id,patch),complete=()=>storage.updateBriefAction(record.id,item.id,true);
    await Promise.all(editFirst?[edit(),complete()]:[complete(),edit()]);
    const saved=database.get(record.id),action=saved.brief.items[0];
    assert.equal(action.text,patch.text);assert.equal(action.owner,patch.owner);assert.equal(action.due,patch.due);
    assert.equal(action.status,'done');assert.ok(action.completedAt);assert.equal(saved.memoryVersion,record.memoryVersion+2);
    assert.deepEqual(action.original,item.original);assert.equal(action.evidence,item.evidence);
    assert.equal(saved.sourceSnapshot,record.sourceSnapshot);assert.deepEqual(saved.brief.source,record.brief.source);
  }
});

test('edit patches are detached before waiting for storage',async()=>{
  const record=fixture(),database=new BriefDatabase(record),storage=storageWith(database),patch={text:'The intended edit'};
  const pending=storage.updateBriefItem(record.id,record.brief.items[0].id,patch);patch.text='A later caller mutation';
  const saved=await pending;assert.equal(saved.brief.items[0].text,'The intended edit');
});

test('already-completed actions and identical edits do not write or advance timestamps or versions',async()=>{
  const record=fixture(),completed=setBriefActionStatus(record,record.brief.items[0].id,true);
  for(const legacy of [false,true]){
    const original=structuredClone(completed);if(legacy)delete original.memoryVersion;
    const database=new BriefDatabase(original),storage=storageWith(database);database.failPut=true;
    const same=await storage.updateBriefAction(original.id,original.brief.items[0].id,true);
    const unchanged=await storage.updateBriefItem(original.id,original.brief.items[0].id,{text:original.brief.items[0].text});
    assert.deepEqual(same,original);assert.deepEqual(unchanged,original);assert.equal(database.putCalls,0);
    same.title='Mutated returned object';assert.equal(database.get(original.id).title,original.title);
  }
});

test('invalid status, draft records, non-brief records, and non-action items cannot be completed',async()=>{
  const record=fixture(),database=new BriefDatabase(record),storage=storageWith(database),item=record.brief.items[0];
  for(const done of ['true',1,null,undefined])await assert.rejects(storage.updateBriefAction(record.id,item.id,done),/true or false/);
  await assert.rejects(storage.updateBriefAction(record.id,'missing',true));
  await assert.rejects(storage.updateBriefAction(record.id,record.brief.items[2].id,true));
  await assert.rejects(storage.updateBriefAction('deleted',item.id,true),/no longer exists/);
  for(const invalid of [{...record,kind:'note'},{...record,brief:{...record.brief,reviewed:false}}]){
    const badDB=new BriefDatabase(invalid),badStorage=storageWith(badDB);
    await assert.rejects(badStorage.updateBriefAction(record.id,item.id,true));assert.deepEqual(badDB.get(record.id),invalid);
  }
  assert.equal(database.putCalls,0);assert.deepEqual(database.get(record.id),record);
});

test('item edits cannot change completion or provenance and invalid edits leave the brief intact',async()=>{
  const record=fixture(),database=new BriefDatabase(record),storage=storageWith(database),item=record.brief.items[0];
  for(const patch of [{status:'done'},{evidence:'Invented source'},{sourceSnapshot:'Replaced'},{text:'Valid',done:true},null,[]])
    await assert.rejects(storage.updateBriefItem(record.id,item.id,patch),/Only the item/);
  for(const patch of [{},{text:''},{text:'x'.repeat(501)},{owner:42}])await assert.rejects(storage.updateBriefItem(record.id,item.id,patch));
  await assert.rejects(storage.updateBriefItem(record.id,'missing',{text:'Changed'}));
  await assert.rejects(storage.updateBriefItem(record.id,record.brief.items[2].id,{owner:'Invented owner'}));
  assert.equal(database.putCalls,0);assert.deepEqual(database.get(record.id),record);
});

test('action and item updates cannot resurrect a deleted brief in either transaction order',async()=>{
  for(const kind of ['completion','edit'])for(const updateFirst of [true,false]){
    const record=fixture(),database=new BriefDatabase(record),storage=storageWith(database),id=record.brief.items[0].id;
    const update=()=>kind==='completion'?storage.updateBriefAction(record.id,id,true):storage.updateBriefItem(record.id,id,{text:'Updated'});
    if(updateFirst)await Promise.all([update(),storage.deleteMemory(record.id)]);
    else await Promise.all([storage.deleteMemory(record.id),assert.rejects(update(),/no longer exists/)]);
    assert.equal(database.get(record.id),undefined);
  }
});

test('tracking a reviewed action does not depend on the meeting context still being current',async()=>{
  const record=fixture(),database=new BriefDatabase(record,{session:{...meeting,revision:10,contextEpoch:3}}),storage=storageWith(database);
  const saved=await storage.updateBriefAction(record.id,record.brief.items[0].id,true);
  assert.equal(saved.brief.items[0].status,'done');assert.deepEqual(saved.brief.source,record.brief.source);
  assert.deepEqual(database.transactions.map(tx=>tx.names),[['memories']]);
});

test('updates resolve only on commit and quota or abort errors roll back pending changes',async()=>{
  const record=fixture(),database=new BriefDatabase(record,{autoCommit:false}),storage=storageWith(database);let settled=false;
  const pending=storage.updateBriefAction(record.id,record.brief.items[0].id,true).then(value=>{settled=true;return value;});
  await tick();assert.equal(settled,false);assert.deepEqual(database.get(record.id),record);
  database.commit();const saved=await pending;assert.equal(saved.brief.items[0].status,'done');
  saved.brief.items[0].text='Caller mutation';assert.equal(database.get(record.id).brief.items[0].text,record.brief.items[0].text);
  const failed=new BriefDatabase(record),failedStorage=storageWith(failed);failed.failPut=true;
  await assert.rejects(failedStorage.updateBriefAction(record.id,record.brief.items[0].id,true),{name:'QuotaExceededError'});
  assert.deepEqual(failed.get(record.id),record);
  const aborted=new BriefDatabase(record,{autoCommit:false}),abortedStorage=storageWith(aborted);
  const rejected=assert.rejects(abortedStorage.updateBriefItem(record.id,record.brief.items[0].id,{text:'Uncommitted'}),/interrupted/);
  await tick();aborted.active.abort();await rejected;assert.deepEqual(aborted.get(record.id),record);
});

test('band confirmation commits the displayed action and preserves other items and provenance',async()=>{
  const record=fixture(),item=record.brief.items[0];
  record.brief.items[3].researchLinks=[{researchId:'linked-answer',linkedAt:'2026-09-30T10:00:00Z'}];
  const original=structuredClone(record),expectedStep=nextStepSnapshot(record,item.id);
  assert.ok(expectedStep);
  const database=new BriefDatabase(record,{autoCommit:false}),storage=storageWith(database);let settled=false;
  const pending=storage.updateBriefAction(record.id,item.id,true,{expectedStep}).then(value=>{settled=true;return value;});
  await tick();assert.equal(settled,false);assert.deepEqual(database.get(record.id),original);
  assert.deepEqual(database.transactions.map(tx=>tx.names),[['memories']]);
  database.commit();const saved=await pending;
  assert.equal(saved.brief.items[0].status,'done');assert.equal(saved.memoryVersion,(original.memoryVersion??0)+1);
  assert.deepEqual(saved.brief.items.slice(1),original.brief.items.slice(1));
  assert.deepEqual(saved.brief.items[0].original,original.brief.items[0].original);
  assert.equal(saved.brief.items[0].evidence,original.brief.items[0].evidence);
  assert.equal(saved.sourceSnapshot,original.sourceSnapshot);assert.deepEqual(saved.brief.source,original.brief.source);
  saved.brief.items[0].text='Caller mutation';assert.equal(database.get(record.id).brief.items[0].text,item.text);
});

test('band confirmation rejects an action edited before its transaction without overwriting the edit',async()=>{
  for(const patch of [{text:'Sketch the final controls'},{owner:'Maya'},{due:'Next Friday'}]){
    const record=fixture(),item=record.brief.items[0],expectedStep=nextStepSnapshot(record,item.id);
    const database=new BriefDatabase(record),storage=storageWith(database);
    await Promise.all([
      storage.updateBriefItem(record.id,item.id,patch),
      assert.rejects(storage.updateBriefAction(record.id,item.id,true,{expectedStep}),/changed|no longer available/)
    ]);
    const latest=database.get(record.id);assert.equal(latest.brief.items[0].status,'open');
    for(const [field,value] of Object.entries(patch))assert.equal(latest.brief.items[0][field],value);
    assert.equal(database.putCalls,1);
  }
});

test('band confirmation rejects status races and never inverts a different current status',async()=>{
  const record=fixture(),item=record.brief.items[0],expectedStep=nextStepSnapshot(record,item.id);
  const database=new BriefDatabase(record),storage=storageWith(database);
  await Promise.all([
    storage.updateBriefAction(record.id,item.id,true),
    assert.rejects(storage.updateBriefAction(record.id,item.id,true,{expectedStep}),/changed|no longer available/)
  ]);
  const completed=structuredClone(database.get(record.id));assert.equal(completed.brief.items[0].status,'done');assert.equal(database.putCalls,1);
  // A confirmation cannot be used to request the inverse of the shown action.
  await assert.rejects(storage.updateBriefAction(record.id,item.id,false,{expectedStep}),/completion status shown/);
  assert.deepEqual(database.get(record.id),completed);
  await storage.updateBriefAction(record.id,item.id,false);
  const reopened=structuredClone(database.get(record.id));
  await assert.rejects(storage.updateBriefAction(record.id,item.id,true,{expectedStep}),/changed|no longer available/);
  assert.deepEqual(database.get(record.id),reopened);
  const latest=nextStepSnapshot(reopened,item.id);await storage.updateBriefAction(record.id,item.id,true,{expectedStep:latest});
  const done=database.get(record.id),undo=nextStepSnapshot(done,item.id);
  const restored=await storage.updateBriefAction(record.id,item.id,false,{expectedStep:undo});assert.equal(restored.brief.items[0].status,'open');
});

test('band confirmation rejects mismatched identities and detached caller mutations',async()=>{
  const record=fixture(),item=record.brief.items[0],snapshot=nextStepSnapshot(record,item.id);
  const database=new BriefDatabase(record),storage=storageWith(database);
  for(const expectedStep of [null,{...snapshot,memoryId:'another-brief'},{...snapshot,itemId:record.brief.items[1].id},{...snapshot,status:'resolved'}]){
    await assert.rejects(storage.updateBriefAction(record.id,item.id,true,{expectedStep}),/completion status shown/);
  }
  assert.equal(database.putCalls,0);assert.deepEqual(database.get(record.id),record);
  const expectedStep=structuredClone(snapshot),pending=storage.updateBriefAction(record.id,item.id,true,{expectedStep});
  expectedStep.text='A later caller mutation';expectedStep.status='done';expectedStep.memoryId='different';
  const saved=await pending;assert.equal(saved.brief.items[0].status,'done');assert.equal(saved.brief.items[0].text,item.text);
});

test('band confirmation observes source, quote, version, and title changes in the latest saved brief',async()=>{
  const changes=[
    value=>{value.sourceSnapshot+='\nNew quote';},
    value=>{value.brief.source.revision++;},
    value=>{value.brief.items[0].evidence='Replaced source quote';},
    value=>{value.brief.items[0].evidenceStart++;},
    value=>{value.memoryVersion=(value.memoryVersion??0)+1;},
    value=>{value.sourceTitle='Another meeting';}
  ];
  for(const change of changes){
    const record=fixture(),item=record.brief.items[0],expectedStep=nextStepSnapshot(record,item.id),changed=structuredClone(record);change(changed);
    const database=new BriefDatabase(record),storage=storageWith(database);
    await Promise.all([
      storage.put('memories',changed),
      assert.rejects(storage.updateBriefAction(record.id,item.id,true,{expectedStep}),/changed|no longer available/)
    ]);
    assert.deepEqual(database.get(record.id),changed);assert.equal(database.putCalls,1);
  }
});

test('band confirmation reads paused, superseded, and historical source state atomically',async()=>{
  for(const state of ['paused','superseded','historical']){
    const record=fixture(),item=record.brief.items[0],expectedStep=nextStepSnapshot(record,item.id);
    const database=new BriefDatabase(record),storage=storageWith(database);
    const queued=state==='paused'?{...record,enabled:false}:state==='superseded'?{
      id:'source-correction',memoryType:'correction',text:'Corrected meeting brief.',replacesId:record.id,enabled:true
    }:{...record,memoryEvidence:[{id:'missing-evidence',title:'Missing source',text:'Source no longer exists'}]};
    await Promise.all([
      storage.put('memories',queued),
      assert.rejects(storage.updateBriefAction(record.id,item.id,true,{expectedStep}),/changed|no longer available/)
    ]);
    const latest=database.get(record.id);assert.equal(latest.brief.items[0].status,'open');assert.equal(database.putCalls,1);
    assert.deepEqual(latest,state==='superseded'?record:queued);
  }
});

test('band confirmation and deletion serialize without recreating the source in either order',async()=>{
  for(const deleteMeeting of [false,true])for(const updateFirst of [false,true]){
    const record=fixture(),item=record.brief.items[0],expectedStep=nextStepSnapshot(record,item.id);
    const database=new BriefDatabase(record,{session:meeting}),storage=storageWith(database);
    const update=()=>storage.updateBriefAction(record.id,item.id,true,{expectedStep});
    const remove=()=>deleteMeeting?storage.deleteSession(meeting.id):storage.deleteMemory(record.id);
    if(updateFirst)await Promise.all([update(),remove()]);
    else await Promise.all([remove(),assert.rejects(update(),/no longer exists/)]);
    assert.equal(database.get(record.id),undefined);
  }
});

test('failed band confirmation rolls back every pending mutation and rejects before success',async()=>{
  const record=fixture(),item=record.brief.items[0],expectedStep=nextStepSnapshot(record,item.id);
  const quotaDB=new BriefDatabase(record),quotaStorage=storageWith(quotaDB);quotaDB.failPut=true;
  await assert.rejects(quotaStorage.updateBriefAction(record.id,item.id,true,{expectedStep}),{name:'QuotaExceededError'});
  assert.deepEqual(quotaDB.get(record.id),record);
  const aborted=new BriefDatabase(record,{autoCommit:false}),abortedStorage=storageWith(aborted);
  const rejected=assert.rejects(abortedStorage.updateBriefAction(record.id,item.id,true,{expectedStep}),/interrupted/);
  await tick();assert.deepEqual(aborted.get(record.id),record);aborted.active.abort();await rejected;
  assert.deepEqual(aborted.get(record.id),record);
});

test('initial reviewed brief saves retain atomic meeting freshness checks',async()=>{
  const record=fixture(),database=new BriefDatabase(null,{session:meeting}),storage=storageWith(database);
  await storage.saveMemoryResult(record);assert.deepEqual(database.get(record.id),record);
  for(const session of [undefined,{...meeting,revision:2,contextEpoch:1}]){
    const badDB=new BriefDatabase(null,{session}),badStorage=storageWith(badDB);
    await assert.rejects(badStorage.saveMemoryResult(record),/no longer exists|meeting context changed/);
    assert.equal(badDB.get(record.id),undefined);
  }
});

test('meeting deletion and action completion serialize without recreating the saved brief',async()=>{
  for(const updateFirst of [true,false]){
    const record=fixture(),database=new BriefDatabase(record,{session:meeting}),storage=storageWith(database);
    const update=()=>storage.updateBriefAction(record.id,record.brief.items[0].id,true);
    if(updateFirst)await Promise.all([update(),storage.deleteSession(meeting.id)]);
    else await Promise.all([storage.deleteSession(meeting.id),assert.rejects(update(),/no longer exists/)]);
    assert.equal(database.get(record.id),undefined);assert.equal(database.stores.get('sessions').size,0);
  }
});

function linkedFixture(id='research-1'){
  const brief=fixture(),question=brief.brief.items.find(item=>item.kind==='question'),origin=briefQuestionOrigin(brief,question.id);
  const research={id,kind:'research',runId:`run-${id}`,title:origin.text,text:'A supported research answer.',
    sources:[{title:'Official source',url:'https://example.com/docs'}],briefOrigin:structuredClone(origin),
    evidence:{briefOrigin:structuredClone(origin),memories:[]},memoryEvidence:[],
    relatedMemoryIds:[brief.id],relatedSessionIds:[brief.sessionId]};
  return {brief,question,origin,research};
}
const questionOf=record=>record.brief.items.find(item=>item.kind==='question');

test('question resolution treats legacy null as open and commits only explicit transitions',async()=>{
  const {brief,question}=linkedFixture();question.status=null;
  const database=new BriefDatabase(brief),storage=storageWith(database);
  database.failPut=true;const noChange=await storage.updateBriefQuestion(brief.id,question.id,false);
  assert.deepEqual(noChange,brief);assert.equal(database.putCalls,0);database.failPut=false;
  const resolved=await storage.updateBriefQuestion(brief.id,question.id,true);
  assert.equal(questionOf(resolved).status,'resolved');assert.ok(questionOf(resolved).resolvedAt);
  assert.equal(resolved.memoryVersion,brief.memoryVersion+1);
  assert.equal(resolved.sourceSnapshot,brief.sourceSnapshot);assert.deepEqual(questionOf(resolved).original,question.original);
  const reopened=await storage.updateBriefQuestion(brief.id,question.id,false);
  assert.equal(questionOf(reopened).status,'open');assert.equal(questionOf(reopened).resolvedAt,null);
  assert.equal(reopened.memoryVersion,brief.memoryVersion+2);
  await assert.rejects(storage.updateBriefQuestion(brief.id,question.id,'true'),/true or false/);
  await assert.rejects(storage.updateBriefQuestion(brief.id,brief.brief.items[0].id,true));
  await assert.rejects(storage.updateBriefQuestion('deleted',question.id,true),/no longer exists/);
});

test('linked research and its navigation link appear together only after commit',async()=>{
  const {brief,origin,research}=linkedFixture(),database=new BriefDatabase(brief,{autoCommit:false,session:{...meeting,revision:8,contextEpoch:4}}),storage=storageWith(database);
  const callerOrigin=structuredClone(origin),callerResearch=structuredClone(research);let settled=false;
  const pending=storage.attachBriefResearch(callerOrigin,callerResearch).then(value=>{settled=true;return value;});
  callerOrigin.text='Changed caller input';callerResearch.text='Changed caller answer';
  await tick();assert.equal(settled,false);assert.equal(database.get(research.id),undefined);
  assert.deepEqual(database.get(brief.id),brief);database.commit();const saved=await pending;
  assert.equal(saved.research.text,research.text);assert.deepEqual(questionOf(saved.brief).researchLinks.map(link=>link.researchId),[research.id]);
  assert.notEqual(questionOf(saved.brief).status,'resolved');assert.equal(saved.brief.memoryVersion,brief.memoryVersion+1);
  assert.equal(saved.brief.text,brief.text);assert.equal(saved.brief.sourceSnapshot,brief.sourceSnapshot);
  assert.deepEqual(saved.research.memoryEvidence,[]);assert.deepEqual(saved.research.relatedMemoryIds,[brief.id]);
  assert.equal(briefOriginIsCurrent(origin,[saved.brief]),true);
  saved.brief.title='Changed returned brief';saved.research.text='Changed returned research';
  assert.equal(database.get(brief.id).title,brief.title);assert.equal(database.get(research.id).text,research.text);
});

test('a queued question edit rejects the old origin before either attachment write',async()=>{
  const {brief,question,origin,research}=linkedFixture(),database=new BriefDatabase(brief,{session:meeting}),storage=storageWith(database);
  await Promise.all([storage.updateBriefItem(brief.id,question.id,{text:'Which offline system should we choose?'}),
    assert.rejects(storage.attachBriefResearch(origin,research),/question changed/)]);
  assert.equal(database.get(research.id),undefined);assert.equal(questionOf(database.get(brief.id)).researchLinks,undefined);
  assert.equal(briefOriginIsCurrent(origin,[database.get(brief.id)]),false);
});

test('question resolution and attaching research preserve each other in either transaction order',async()=>{
  for(const resolveFirst of [true,false]){
    const {brief,question,origin,research}=linkedFixture(),database=new BriefDatabase(brief,{session:meeting}),storage=storageWith(database);
    const resolve=()=>storage.updateBriefQuestion(brief.id,question.id,true),attach=()=>storage.attachBriefResearch(origin,research);
    await Promise.all(resolveFirst?[resolve(),attach()]:[attach(),resolve()]);
    const current=database.get(brief.id);assert.equal(questionOf(current).status,'resolved');
    assert.equal(questionOf(current).researchLinks[0].researchId,research.id);assert.equal(current.memoryVersion,brief.memoryVersion+2);
    assert.equal(briefOriginIsCurrent(origin,[current]),true);assert.equal(questionOf(current).researchVersion??0,origin.itemVersion);
  }
});

test('attachment validates the source question, session existence, complete research, and citations',async()=>{
  const {brief,origin,research}=linkedFixture();
  for(const source of [null,{...brief,enabled:false}]){
    const database=new BriefDatabase(source,{session:meeting}),storage=storageWith(database);
    await assert.rejects(storage.attachBriefResearch(origin,research),/question changed|no longer exists/);assert.equal(database.get(research.id),undefined);
  }
  const noMeeting=new BriefDatabase(brief),noMeetingStorage=storageWith(noMeeting);
  await assert.rejects(noMeetingStorage.attachBriefResearch(origin,research),/meeting no longer exists/);
  const variants=[{kind:'note'},{state:'running'},{enabled:false},{text:''},{runId:''},{sources:[]},
    {sources:[{title:'Unsafe',url:'javascript:alert(1)'}]},
    {relatedMemoryIds:[]},{relatedSessionIds:[]},
    {briefOrigin:{...origin,text:'Different question'}},{evidence:{briefOrigin:{...origin,text:'Different question'}}}];
  for(const changes of variants){
    const database=new BriefDatabase(brief,{session:meeting}),storage=storageWith(database);
    await assert.rejects(storage.attachBriefResearch(origin,{...research,...changes}));
    assert.equal(database.get(research.id),undefined);assert.deepEqual(database.get(brief.id),brief);
  }
});

test('selected memory must remain current and cannot copy the source brief back into its linked answer',async()=>{
  const {brief,origin,research}=linkedFixture(),note={id:'note',title:'Offline costs',text:'Budget is 50.'};
  const database=new BriefDatabase(brief,{session:meeting}),storage=storageWith(database);database.stores.get('memories').set(note.id,structuredClone(note));
  const selected={...research,memoryEvidence:[snapshotMemoryEvidence(note.id,[note])],relatedMemoryIds:[brief.id,note.id]};
  await Promise.all([storage.put('memories',{...note,text:'Budget is 75.'}),assert.rejects(storage.attachBriefResearch(origin,selected),/saved information changed/)]);
  assert.equal(database.get(research.id),undefined);
  for(const source of [brief,{id:'derived-note',title:'Copied brief',text:'Derived note',relatedMemoryIds:[brief.id]}]){
    const all=[brief,...(source.id===brief.id?[]:[source])],badDB=new BriefDatabase(brief,{session:meeting}),badStorage=storageWith(badDB);
    for(const record of all)badDB.stores.get('memories').set(record.id,record);
    await assert.rejects(badStorage.attachBriefResearch(origin,{...research,memoryEvidence:[snapshotMemoryEvidence(source.id,all)]}),/without also including its source brief/);
    assert.equal(badDB.get(research.id),undefined);
  }
});

test('exact existing results deduplicate by id or run without a second save or duplicate link',async()=>{
  const {brief,origin,research}=linkedFixture(),database=new BriefDatabase(brief,{session:meeting}),storage=storageWith(database);
  const first=await storage.attachBriefResearch(origin,research);database.putCalls=0;database.failPut=true;
  for(const candidate of [research,{...research,id:'new-id-for-the-same-run',sources:[{url:'https://example.com/docs',title:'Official source'}]}]){
    const again=await storage.attachBriefResearch(origin,candidate,{requireExisting:true});
    assert.equal(again.research.id,research.id);assert.deepEqual(again.brief,first.brief);
  }
  assert.equal(database.putCalls,0);assert.equal(database.stores.get('memories').size,2);
});

test('existing-result conflicts reject without overwriting, duplicating, or reviving research',async()=>{
  const {brief,origin,research}=linkedFixture(),database=new BriefDatabase(brief,{session:meeting}),storage=storageWith(database);
  await storage.attachBriefResearch(origin,research);
  for(const changes of [{title:'Another question'},{text:'A different answer'},
    {sources:[{title:'Different',url:'https://example.org'}]},{runId:'another-run'}]){
    await assert.rejects(storage.attachBriefResearch(origin,{...research,...changes},{requireExisting:true}),/research changed/);
    assert.deepEqual(database.get(research.id),research);
  }
  await storage.deleteMemory(research.id);
  await assert.rejects(storage.attachBriefResearch(origin,research,{requireExisting:true}),/saved research no longer exists/);
  assert.equal(database.get(research.id),undefined);assert.deepEqual(questionOf(database.get(brief.id)).researchLinks,[]);
});

test('a failed link write rolls back the new research write, and abort confirms neither record',async()=>{
  const {brief,origin,research}=linkedFixture(),database=new BriefDatabase(brief,{session:meeting}),storage=storageWith(database);
  database.failPutId=brief.id;
  await assert.rejects(storage.attachBriefResearch(origin,research),{name:'QuotaExceededError'});
  assert.equal(database.get(research.id),undefined);assert.deepEqual(database.get(brief.id),brief);
  const aborted=new BriefDatabase(brief,{session:meeting,autoCommit:false}),abortedStorage=storageWith(aborted);
  const rejected=assert.rejects(abortedStorage.attachBriefResearch(origin,research),/interrupted/);
  await tick();aborted.active.abort();await rejected;
  assert.equal(aborted.get(research.id),undefined);assert.deepEqual(aborted.get(brief.id),brief);
});

test('deleting research prunes its link and descendants while preserving the reviewed resolved question',async()=>{
  const {brief,question,origin,research}=linkedFixture(),database=new BriefDatabase(brief,{session:meeting}),storage=storageWith(database);
  await storage.attachBriefResearch(origin,research);await storage.updateBriefQuestion(brief.id,question.id,true);
  const before=structuredClone(database.get(brief.id));
  await storage.put('memories',{id:'derived',title:'Derived answer',text:'Copied research',relatedMemoryIds:[research.id]});
  const removed=await storage.deleteMemory(research.id);
  assert.deepEqual(Array.from(removed).sort(),[research.id,'derived'].sort());
  const current=database.get(brief.id);assert.deepEqual(questionOf(current).researchLinks,[]);
  assert.equal(questionOf(current).status,'resolved');assert.equal(questionOf(current).resolvedAt,questionOf(before).resolvedAt);
  assert.equal(current.text,before.text);assert.equal(current.sourceSnapshot,before.sourceSnapshot);
  assert.equal(current.memoryVersion,before.memoryVersion+1);assert.equal(briefOriginIsCurrent(origin,[current]),true);
});

test('deleting a research evidence note cascades and prunes links on retained briefs',async()=>{
  const {brief,origin,research}=linkedFixture(),database=new BriefDatabase(brief,{session:meeting}),storage=storageWith(database);
  const note={id:'evidence-note',title:'Cost',text:'Costs 50.'};await storage.put('memories',note);
  await storage.attachBriefResearch(origin,{...research,memoryEvidence:[snapshotMemoryEvidence(note.id,[note])],relatedMemoryIds:[brief.id,note.id]});
  const removed=await storage.deleteMemory(note.id);
  assert.ok(Array.from(removed).includes(research.id));assert.deepEqual(questionOf(database.get(brief.id)).researchLinks,[]);
  assert.equal(database.get(brief.id).sourceSnapshot,brief.sourceSnapshot);
});

test('deleting a brief or its meeting removes linked research and descendants without following reverse navigation links',async()=>{
  for(const removeMeeting of [false,true]){
    const {brief,origin,research}=linkedFixture(),database=new BriefDatabase(brief,{session:meeting}),storage=storageWith(database);
    await storage.attachBriefResearch(origin,research);
    await storage.put('memories',{id:'derived',relatedMemoryIds:[research.id]});await storage.put('memories',{id:'unrelated',text:'Keep'});
    const removed=removeMeeting?await storage.deleteSession(meeting.id):await storage.deleteMemory(brief.id);
    assert.deepEqual(Array.from(removed).sort(),[brief.id,research.id,'derived'].sort());
    assert.deepEqual([...database.stores.get('memories').keys()],['unrelated']);
  }
});

test('failure to prune a research link rolls back deletion as well as the retained brief update',async()=>{
  const {brief,origin,research}=linkedFixture(),database=new BriefDatabase(brief,{session:meeting}),storage=storageWith(database);
  await storage.attachBriefResearch(origin,research);const before=structuredClone(database.get(brief.id));database.failPutId=brief.id;
  await assert.rejects(storage.deleteMemory(research.id),{name:'QuotaExceededError'});
  assert.deepEqual(database.get(brief.id),before);assert.deepEqual(database.get(research.id),research);
});

test('saving origin-bearing research separately still rejects an edited question and permits its captured old meeting quote',async()=>{
  const {brief,question,origin,research}=linkedFixture(),database=new BriefDatabase(brief,{session:{...meeting,revision:5,contextEpoch:3}}),storage=storageWith(database);
  await storage.saveMemoryResult({...research,sessionId:meeting.id,revision:meeting.revision});
  await storage.updateBriefItem(brief.id,question.id,{text:'Changed question'});
  await assert.rejects(storage.saveMemoryResult({...research,id:'later-research'}),/question changed/);
  assert.equal(database.get('later-research'),undefined);
  assert.equal(briefOriginIsCurrent(origin,[database.get(brief.id)]),false);
});

test('origin deletion racing with attachment cannot leave research or recreate the source',async()=>{
  for(const removeMeeting of [false,true])for(const attachFirst of [false,true]){
    const {brief,origin,research}=linkedFixture(),database=new BriefDatabase(brief,{session:meeting}),storage=storageWith(database);
    const remove=()=>removeMeeting?storage.deleteSession(meeting.id):storage.deleteMemory(brief.id);
    if(attachFirst)await Promise.all([storage.attachBriefResearch(origin,research),remove()]);
    else await Promise.all([remove(),assert.rejects(storage.attachBriefResearch(origin,research),/question changed|no longer exists/)]);
    assert.equal(database.get(brief.id),undefined);assert.equal(database.get(research.id),undefined);
  }
});

test('deleting an existing result and attaching it serialize without reviving that result',async()=>{
  for(const attachFirst of [false,true]){
    const {brief,origin,research}=linkedFixture(),database=new BriefDatabase(brief,{session:meeting}),storage=storageWith(database);
    await storage.attachBriefResearch(origin,research);
    const attach=()=>storage.attachBriefResearch(origin,research,{requireExisting:true});
    if(attachFirst)await Promise.all([attach(),storage.deleteMemory(research.id)]);
    else await Promise.all([storage.deleteMemory(research.id),assert.rejects(attach(),/saved research no longer exists/)]);
    assert.equal(database.get(research.id),undefined);assert.deepEqual(questionOf(database.get(brief.id)).researchLinks,[]);
  }
});

test('same-question follow-up research retains valid parent evidence across attachment and resolution',async()=>{
  const {brief,origin,research}=linkedFixture(),database=new BriefDatabase(brief,{session:meeting}),storage=storageWith(database);
  await storage.attachBriefResearch(origin,research);
  const parentSnapshot=snapshotMemoryEvidence(research.id,[...database.stores.get('memories').values()]);
  const child={...structuredClone(research),id:'child-research',runId:'child-run',title:'Explain the tradeoffs',text:'A cited follow-up answer.',
    memoryEvidence:[parentSnapshot],relatedMemoryIds:[brief.id,research.id]};
  await storage.attachBriefResearch(origin,child);
  assert.deepEqual(questionOf(database.get(brief.id)).researchLinks.map(link=>link.researchId),[research.id,child.id]);
  assert.equal(memoryEvidenceIsCurrent(child.memoryEvidence,[...database.stores.get('memories').values()]),true);
  await storage.updateBriefQuestion(brief.id,origin.itemId,true);
  assert.equal(memoryEvidenceIsCurrent(child.memoryEvidence,[...database.stores.get('memories').values()]),true);
});

test('prospective attachment rejects a parent research snapshot that actually copied the full source brief',async()=>{
  const {brief,origin,research}=linkedFixture(),database=new BriefDatabase(brief,{session:meeting}),storage=storageWith(database);
  const unsafeParent={...research,memoryEvidence:[snapshotMemoryEvidence(brief.id,[brief])]};
  // Model a legacy/imported record that predates the source-brief exclusion.
  await storage.put('memories',unsafeParent);
  const child={...structuredClone(research),id:'child-research',runId:'child-run',text:'A cited follow-up.',
    memoryEvidence:[snapshotMemoryEvidence(research.id,[brief,unsafeParent])],relatedMemoryIds:[brief.id,research.id]};
  await assert.rejects(storage.attachBriefResearch(origin,child),/saved information changed/);
  assert.equal(database.get(child.id),undefined);assert.deepEqual(database.get(brief.id),brief);
});

test('existing superseded, paused, and historical research cannot be attached even with matching text and origin',async()=>{
  for(const state of ['superseded','paused','historical']){
    const {brief,origin,research}=linkedFixture(),database=new BriefDatabase(brief,{session:meeting}),storage=storageWith(database);
    const existing=structuredClone(research);
    if(state==='paused')existing.enabled=false;
    if(state==='historical'){
      const old={id:'old-evidence',title:'Original source',text:'Original claim'};
      existing.memoryEvidence=[snapshotMemoryEvidence(old.id,[old])];
      database.stores.get('memories').set(old.id,{...old,text:'Corrected claim'});
    }
    database.stores.get('memories').set(existing.id,structuredClone(existing));
    if(state==='superseded')database.stores.get('memories').set('correction',{
      id:'correction',memoryType:'correction',title:'Research correction',text:'This answer was corrected.',replacesId:research.id,enabled:true});
    // Pass the exact stored object, as the UI does for a previously saved run.
    await assert.rejects(storage.attachBriefResearch(origin,existing,{requireExisting:true}),/paused|corrected|historical|saved information changed/);
    assert.deepEqual(database.get(brief.id),brief);assert.deepEqual(database.get(research.id),existing);assert.equal(database.putCalls,0);
  }
});

test('a correction queued before existing-result attachment is observed inside its transaction',async()=>{
  const {brief,origin,research}=linkedFixture(),database=new BriefDatabase(brief,{session:meeting}),storage=storageWith(database);
  await storage.saveMemoryResult(research);
  await Promise.all([
    storage.put('memories',{id:'correction',memoryType:'correction',title:'Correction',text:'A corrected answer.',replacesId:research.id}),
    assert.rejects(storage.attachBriefResearch(origin,research,{requireExisting:true}),/corrected/)
  ]);
  assert.deepEqual(database.get(brief.id),brief);assert.deepEqual(database.get(research.id),research);
});


test('one Undo restores the exact prior user fields and timestamps while versions advance',async()=>{
  for(const resolved of [false,true]){
    const record=fixture();record.updatedAt='2026-01-02T03:04:05Z';
    const item=record.brief.items[resolved?3:0];item.statusUpdatedAt='2026-01-01T00:00:00Z';
    const database=new BriefDatabase(record),storage=storageWith(database);
    const receipt=resolved?await storage.updateBriefQuestion(record.id,item.id,true,{expectedRecord:record,withUndo:true}):await storage.updateBriefAction(record.id,item.id,true,{expectedStep:nextStepSnapshot(record,item.id,[record]),withUndo:true});
    assert.equal(database.stores.get('settings').get(receipt.id).after.memoryVersion,record.memoryVersion+1);
    const restored=await storage.undoBriefChange(receipt),expected={...record,memoryVersion:record.memoryVersion+2};
    assert.deepEqual(restored,expected);assert.deepEqual(database.get(record.id),expected);
    assert.equal(database.stores.get('settings').get(receipt.id),undefined);
    await assert.rejects(storage.undoBriefChange(receipt),/changed/);
  }
});

test('Undo cannot overwrite a later edit, pause, deletion, correction, or a newer receipt',async()=>{
  for(const change of ['edit','pause','delete','correction','next-action']){
    const record=fixture(),database=new BriefDatabase(record),storage=storageWith(database),item=record.brief.items[0];
    const receipt=await storage.updateBriefAction(record.id,item.id,true,{withUndo:true});
    if(change==='edit')await storage.updateBriefItem(record.id,item.id,{due:'Tomorrow'});
    if(change==='pause')await storage.put('memories',{...receipt.after,enabled:false,memoryVersion:receipt.after.memoryVersion+1});
    if(change==='delete')await storage.deleteMemory(record.id);
    if(change==='correction')await storage.put('memories',{id:'correction',memoryType:'correction',title:'Updated brief',text:'Corrected',replacesId:record.id});
    if(change==='next-action')await storage.updateBriefAction(record.id,record.brief.items[1].id,true,{withUndo:true});
    const before=structuredClone(database.get(record.id));await assert.rejects(storage.undoBriefChange(receipt),/changed/);
    assert.deepEqual(database.get(record.id),before);
  }
});

test('action and Undo receipt roll back together if either write fails',async()=>{
  for(const failId of ['last-glasses-undo','record']){
    const record=fixture(),database=new BriefDatabase(record),storage=storageWith(database);
    database.failPutId=failId==='record'?record.id:failId;
    await assert.rejects(storage.updateBriefAction(record.id,record.brief.items[0].id,true,{withUndo:true}),/quota|save|update/);
    assert.deepEqual(database.get(record.id),record);assert.equal(database.stores.get('settings').size,0);
  }
});

test('failed Undo leaves both the completed item and its receipt available to retry',async()=>{
  const record=fixture(),database=new BriefDatabase(record),storage=storageWith(database);
  const receipt=await storage.updateBriefAction(record.id,record.brief.items[0].id,true,{withUndo:true});
  database.failPut=true;await assert.rejects(storage.undoBriefChange(receipt),/quota|undo/);
  assert.deepEqual(database.get(record.id),receipt.after);assert.deepEqual(database.stores.get('settings').get(receipt.id),receipt);
  database.failPut=false;await storage.undoBriefChange(receipt);assert.equal(database.get(record.id).brief.items[0].status,'open');
});

test('saving an answer records one atomic Undo that removes only that unchanged answer',async()=>{
  const database=new BriefDatabase(null),storage=storageWith(database);
  const answer={id:'local-answer',kind:'answer',title:'Local answer',text:'An authored example.',createdAt:'2026-09-30T00:00:00Z'};
  const receipt=await storage.saveMemoryResult(answer,{withUndo:true});
  assert.deepEqual(receipt.after,answer);assert.equal(receipt.before,null);
  assert.equal(await storage.undoBriefChange(receipt),null);assert.equal(database.get(answer.id),undefined);
  assert.equal(database.stores.get('settings').size,0);
});

test('Undo of saving refuses a newer answer dependency or an edited answer',async()=>{
  for(const change of ['edit','dependent']){
    const database=new BriefDatabase(null),storage=storageWith(database);
    const answer={id:'local-answer',kind:'answer',title:'Local answer',text:'Authored.',createdAt:'2026-09-30T00:00:00Z'};
    const receipt=await storage.saveMemoryResult(answer,{withUndo:true});
    await storage.put('memories',change==='edit'?{...answer,text:'Edited later'}:{id:'dependent',kind:'answer',title:'Later answer',text:'Later.',relatedMemoryIds:[answer.id]});
    const before=structuredClone([...database.stores.get('memories')]);
    await assert.rejects(storage.undoBriefChange(receipt),/changed|newer work/);
    assert.deepEqual([...database.stores.get('memories')],before);
  }
});

test('Undo of attaching restores the prior question and removes only a newly saved answer',async()=>{
  for(const existing of [false,true]){
    const {brief,origin,research}=linkedFixture(),database=new BriefDatabase(brief,{session:meeting}),storage=storageWith(database);
    if(existing)await storage.saveMemoryResult(research);
    const result=await storage.attachBriefResearch(origin,research,{withUndo:true,requireExisting:existing});
    assert.ok(result.undo);assert.equal(Boolean(result.undo.created),!existing);
    const restored=await storage.undoBriefChange(result.undo);
    assert.deepEqual(restored,{...brief,memoryVersion:result.brief.memoryVersion+1});
    assert.equal(Boolean(database.get(research.id)),existing);
  }
});
