import test from 'node:test';
import assert from 'node:assert/strict';
import {readFileSync} from 'node:fs';
import vm from 'node:vm';
import {webcrypto} from 'node:crypto';
import * as core from '../core.js';
import * as researchCore from '../research-core.js';
import * as liveContext from '../live-context.js';
import * as memoryCore from '../memory-core.js';
import * as meetingBriefCore from '../meeting-brief-core.js';
import * as meetingBriefUI from '../meeting-brief-ui.js';
import * as briefResearchCore from '../brief-research-core.js';
import * as briefResearchUI from '../brief-research-ui.js';
import * as glanceUI from '../glance-ui.js';
import * as nextStepsCore from '../next-steps-core.js';
import * as tools from '../tools.js';
import {icon} from '../icons.js';

const appSource=readFileSync(new URL('../app.js',import.meta.url),'utf8')
  .replace(/^import .*$/gm,'').replace(/^init\(\)\.catch\(failure\);$/m,'');
const transcript='Jordan: I will sketch controls Thursday.\nMaya: We decided to keep the notes locally.\nAlex: Who will investigate the offline approach?';
const meeting={id:'brief-meeting',title:'Planning',kind:'meeting',revision:1,contextEpoch:0,transcript,
  createdAt:'2026-09-29T09:00:00Z',marks:[]};
function response(){
  const lines=transcript.split('\n');
  const item=(kind,text,owner,due,evidence)=>({kind,text,owner,due,evidence,evidenceStart:transcript.indexOf(evidence),evidenceEnd:transcript.indexOf(evidence)+evidence.length});
  return {items:[item('action','Sketch controls','Jordan','Thursday',lines[0]),
    item('decision','Keep the notes locally',null,null,lines[1]),
    item('question','Who will investigate the offline approach?',null,null,lines[2])],provider:'test',model:'mock-model',elapsedMs:25};
}
function deferred(){let resolve,reject;const promise=new Promise((yes,no)=>{resolve=yes;reject=no;});return {promise,resolve,reject};}
const undoReceipt=(before,after)=>({id:'last-glasses-undo',before:structuredClone(before),after:structuredClone(after)});

// Real app logic, pure renderers, and controlled transport/storage. No bootstrap,
// HTTP, microphone, browser tab, or timer callback is permitted in this harness.
function createApp({apiImpl=async()=>response(),storage:overrides={}}={}){
  const elements=new Map(),listeners=new Map(),records=new Map(),writes=[],calls=[];
  const element=()=>({innerHTML:'',textContent:'',className:'',style:{},dataset:{},open:false,
    classList:{add(){},remove(){},toggle(){}},querySelector(){return null;},addEventListener(){},
    showModal(){this.open=true;},close(){this.open=false;},focus(){},closest(){return null;},
    contains(node){return [...elements.values()].includes(node);},
    setSelectionRange(start,end){this.selectionStart=start;this.selectionEnd=end;}});
  const document={activeElement:null,
    querySelector(selector){if(!elements.has(selector))elements.set(selector,element());return elements.get(selector);},
    getElementById(id){return elements.get(`#${id}`)||null;},querySelectorAll(){return [];},
    addEventListener(type,listener){if(!listeners.has(type))listeners.set(type,[]);listeners.get(type).push(listener);}};
  const storage={
    async put(store,record){writes.push({store,value:structuredClone(record)});if(store==='memories')records.set(record.id,structuredClone(record));},
    async saveMemoryResult(record){writes.push({store:'memories',value:structuredClone(record)});records.set(record.id,structuredClone(record));return structuredClone(record);},
    async updateBriefAction(id,itemId,done,options={}){const record=records.get(id);if(!record)throw new Error('The saved meeting brief no longer exists.');const updated=meetingBriefCore.setBriefActionStatus(record,itemId,done);records.set(id,updated);return options.withUndo?undoReceipt(record,updated):structuredClone(updated);},
    async updateBriefItem(id,itemId,patch){const record=records.get(id);if(!record)throw new Error('The saved meeting brief no longer exists.');const updated=meetingBriefCore.editReviewedBriefItem(record,itemId,patch);records.set(id,updated);return structuredClone(updated);},
    async deleteMemory(id){const ids=researchCore.memoryDeletionIds([...records.values()],id);for(const key of ids)records.delete(key);return ids;},
    async deleteSession(id){const ids=[...records.values()].filter(record=>record.sessionId===id).map(record=>record.id);for(const key of ids)records.delete(key);return ids;},
    ...overrides
  };
  const context=vm.createContext({...core,...researchCore,...liveContext,...memoryCore,...meetingBriefCore,...meetingBriefUI,...briefResearchCore,...briefResearchUI,...glanceUI,...nextStepsCore,...tools,e:core.escapeHTML,icon,
    document,window:{addEventListener(){}},structuredClone,crypto:webcrypto,performance,AbortController,DOMException,URL,Blob,
    setTimeout:()=>1,clearTimeout(){},setInterval:()=>1,clearInterval(){},storage,
    apiImpl(...args){calls.push(args);return apiImpl(...args);},
    fetch(){throw new Error('HTTP is forbidden in brief app-state tests.');},
    streamAnswer(){throw new Error('Meeting briefs must not call the general research stream.');},
    testMeeting:structuredClone(meeting)});
  vm.runInContext(appSource,context,{filename:'app.js'});
  const run=code=>vm.runInContext(code,context);
  run(`api=apiImpl;status={configured:true,token:'test-token'};storageReady=true;current=structuredClone(testMeeting);sessions=[current];`);
  return {run,context,document,elements,listeners,records,writes,calls,
    seed(record){records.set(record.id,structuredClone(record));context.testRecord=structuredClone(record);run('memories=[structuredClone(testRecord)]');},
    async event(type,target){for(const listener of listeners.get(type)||[])await listener({target,preventDefault(){}});}};
}
function reviewedRecord(){return meetingBriefCore.briefToMemory(meetingBriefCore.createBriefDraft(meetingBriefCore.briefSnapshot(meeting),response()));}

test('brief extraction shares only frozen meeting text and does not save a draft automatically',async()=>{
  const pending=deferred(),app=createApp({apiImpl:()=>pending.promise});
  app.run(`askUseMemory=true;research.useMemory=true;memories=[{id:'private-note',title:'Budget',text:'Private saved information',memoryType:'preference'}]`);
  const generating=app.run('generateMeetingBrief()');
  assert.equal(app.calls.length,1);assert.equal(app.run('briefWorkspace.busy'),true);
  const [path,body,,signal]=app.calls[0];
  assert.equal(path,'/api/meeting-brief');assert.deepEqual(structuredClone(body),{context:transcript});assert.equal(signal.aborted,false);
  app.run('current={...current,transcript:current.transcript+"\\nLater confirmed speech",revision:2};sessions=[current]');
  pending.resolve(response());await generating;
  assert.equal(app.run('briefWorkspace.draft.context'),transcript);
  assert.equal(app.run('briefWorkspace.draft.revision'),1);
  assert.equal(app.run('briefWorkspace.draft.reviewed'),false);
  assert.equal(app.run('briefWorkspace.busy'),false);assert.equal(app.writes.length,0);
  assert.equal(app.run('memories.length'),1);
});

test('the authored example creates a labelled draft without HTTP or storage writes',async()=>{
  const app=createApp({apiImpl:()=>{throw new Error('Example must not use AI.');}});
  app.run('current=structuredClone(EXAMPLE);status.configured=false');
  await app.run('generateMeetingBrief()');
  assert.equal(app.calls.length,0);assert.equal(app.writes.length,0);
  assert.equal(app.run('briefWorkspace.draft.provider'),'example');
  assert.match(app.run('briefWorkspace.draft.label'),/example/i);
  assert.equal(app.run('briefWorkspace.draft.items.every(item=>item.authoredBy==="example")'),true);
});

test('explicit cancellation rejects late generation output without restoring a discarded draft',async()=>{
  const pending=deferred(),app=createApp({apiImpl:()=>pending.promise});
  const generating=app.run('generateMeetingBrief()'),signal=app.calls[0][3];
  await app.run('handleAction("cancel-brief",{dataset:{}})');
  assert.equal(signal.aborted,true);assert.equal(app.run('briefWorkspace.busy'),false);
  const cancellationMessage=app.run('briefWorkspace.error');
  pending.resolve(response());await generating;
  assert.equal(app.run('briefWorkspace.draft'),null);assert.equal(app.run('briefWorkspace.error'),cancellationMessage);assert.equal(app.writes.length,0);
});

test('changing meetings aborts generation and ignores a late answer for the previous meeting',async()=>{
  const pending=deferred(),app=createApp({apiImpl:()=>pending.promise});
  const generating=app.run('generateMeetingBrief()'),signal=app.calls[0][3];
  app.run('sessions.push({...current,id:"another-meeting",title:"Another meeting"})');
  await app.run('handleAction("session",{dataset:{id:"another-meeting"}})');
  assert.equal(signal.aborted,true);assert.equal(app.run('current.id'),'another-meeting');
  pending.resolve(response());await generating;
  assert.equal(app.run('briefWorkspace.draft'),null);assert.equal(app.run('briefWorkspace.busy'),false);
});
test('returning to the already selected meeting preserves its pending request and reviewed draft',async()=>{
  const pending=deferred(),app=createApp({apiImpl:()=>pending.promise});
  const generating=app.run('generateMeetingBrief()'),signal=app.calls[0][3];
  await app.run('handleAction("session",{dataset:{id:current.id}})');
  assert.equal(signal.aborted,false);assert.equal(app.run('briefWorkspace.busy'),true);
  pending.resolve(response());await generating;
  const id=app.run('briefWorkspace.draft.id');
  await app.run('handleAction("session",{dataset:{id:current.id}})');
  assert.equal(app.run('briefWorkspace.draft.id'),id);
});

test('meeting deletion cancels generation before its storage wait and late output cannot return',async()=>{
  const pending=deferred(),deletion=deferred();let abortedBeforeDelete=false,signal;
  const app=createApp({apiImpl:()=>pending.promise,storage:{deleteSession(){abortedBeforeDelete=signal.aborted;return deletion.promise;}}});
  const generating=app.run('generateMeetingBrief()');signal=app.calls[0][3];
  const deleting=app.run('handleAction("confirm-delete-session",{dataset:{id:"brief-meeting"}})');
  assert.equal(abortedBeforeDelete,true);
  pending.resolve(response());await generating;assert.equal(app.run('briefWorkspace.draft'),null);
  deletion.resolve([]);await deleting;
  assert.equal(app.run('current.id'),core.EXAMPLE.id);assert.equal(app.run('briefWorkspace.draft'),null);
});

test('manual context changes invalidate a draft before save while later live speech preserves its snapshot',async()=>{
  const edited=createApp();await edited.run('generateMeetingBrief()');
  edited.run('editing=true;editDraft="Corrected manual notes"');await edited.run('saveContext()');
  await edited.run('saveReviewedBrief()');
  assert.equal(edited.writes.filter(write=>write.store==='memories').length,0);
  assert.equal(edited.run('briefIsCurrent(briefWorkspace.draft,current)'),false);
  const live=createApp();await live.run('generateMeetingBrief()');
  live.run('current={...current,transcript:current.transcript+"\\nLater live speech",revision:2};sessions=[current]');
  await live.run('saveReviewedBrief()');
  assert.equal(live.writes.length,1);assert.equal(live.writes[0].value.sourceSnapshot,transcript);
  assert.equal(live.writes[0].value.revision,1);assert.equal(live.writes[0].value.contextEpoch,0);
});

test('empty and fully excluded drafts never create a saved brief',async()=>{
  const empty=createApp({apiImpl:async()=>({...response(),items:[]})});await empty.run('generateMeetingBrief()');
  await empty.run('saveReviewedBrief()');assert.equal(empty.writes.length,0);
  const excluded=createApp();await excluded.run('generateMeetingBrief()');
  excluded.run('for(const item of briefWorkspace.draft.items)briefWorkspace.draft=reviewBriefItem(briefWorkspace.draft,item.id,{include:false})');
  await excluded.run('saveReviewedBrief()');assert.equal(excluded.writes.length,0);
});

test('explicit review edits and exclusions are applied only when Save is chosen',async()=>{
  const app=createApp();await app.run('generateMeetingBrief()');
  app.run(`briefWorkspace.draft=reviewBriefItem(briefWorkspace.draft,briefWorkspace.draft.items[0].id,{text:'Sketch the revised controls',owner:'Jordan and Maya',due:'Friday'});`);
  await app.event('change',{dataset:{briefInclude:app.run('briefWorkspace.draft.items[1].id')},checked:false});
  assert.equal(app.writes.length,0);assert.equal(app.run('memories.length'),0);
  await app.run('saveReviewedBrief()');
  assert.equal(app.writes.length,1);const saved=app.writes[0].value;
  assert.equal(saved.kind,'meeting-brief');assert.equal(saved.brief.reviewed,true);assert.equal(saved.brief.items.length,2);
  const action=saved.brief.items[0];assert.equal(action.text,'Sketch the revised controls');assert.equal(action.authoredBy,'user');
  assert.equal(action.original.text,'Sketch controls');assert.equal(action.status,'open');assert.equal(action.owner,'Jordan and Maya');
  assert.equal(saved.sourceSnapshot,transcript);assert.equal(app.run('briefWorkspace.savedId'),saved.id);
});

test('double save is blocked while storage commits and the UI receives only the committed brief',async()=>{
  const commit=deferred();let count=0,saved;
  const app=createApp({storage:{saveMemoryResult(record){count++;saved=structuredClone(record);return commit.promise;}}});
  await app.run('generateMeetingBrief()');
  const first=app.run('saveReviewedBrief()');await app.run('saveReviewedBrief()');
  assert.equal(count,1);assert.equal(app.run('briefWorkspace.saving'),true);assert.equal(app.run('memories.length'),0);assert.equal(app.run('briefWorkspace.savedId'),null);
  commit.resolve(saved);await first;
  assert.equal(app.run('briefWorkspace.saving'),false);assert.equal(app.run('memories.length'),1);assert.equal(app.run('briefWorkspace.savedId'),saved.id);
  await app.run('saveReviewedBrief()');assert.equal(count,1);
});

test('completion waits for storage, preserves old status on failure, and reports the failed write',async()=>{
  const record=reviewedRecord(),commit=deferred();let count=0;
  const app=createApp({storage:{updateBriefAction(id,itemId,done,options){count++;assert.equal(options.withUndo,true);return commit.promise;}}});app.seed(record);
  app.context.testItemId=record.brief.items[0].id;
  const updating=app.run('toggleReviewedAction(testRecord.id,testItemId,true)');
  assert.equal(count,1);assert.equal(app.run('memories[0].brief.items[0].status'),'open');
  assert.equal(app.run('briefWorkspace.pendingIds.has(`${testRecord.id}:${testItemId}`)'),true);
  commit.resolve(undoReceipt(record,meetingBriefCore.setBriefActionStatus(record,record.brief.items[0].id,true)));await updating;
  assert.equal(app.run('memories[0].brief.items[0].status'),'done');assert.equal(app.run('briefWorkspace.pendingIds.size'),0);
  const failed=createApp({storage:{updateBriefAction(){throw new Error('Storage quota exceeded.');}}});failed.seed(record);failed.context.testItemId=record.brief.items[0].id;
  let error;try{await failed.run('toggleReviewedAction(testRecord.id,testItemId,true)');}catch(value){error=value;}
  assert.equal(failed.run('memories[0].brief.items[0].status'),'open');assert.equal(failed.run('briefWorkspace.pendingIds.size'),0);
  assert.match([error?.message,failed.elements.get('#toast')?.textContent,failed.run('briefWorkspace.error')].filter(Boolean).join(' '),/quota exceeded/);
});
test('duplicate completion requests are ignored and edits wait for the same pending item',async()=>{
  const record=reviewedRecord(),commit=deferred();let calls=0;
  const app=createApp({storage:{updateBriefAction(){calls++;return commit.promise;}}});app.seed(record);app.context.testItemId=record.brief.items[0].id;
  const pending=app.run('toggleReviewedAction(testRecord.id,testItemId,true)');
  await app.run('toggleReviewedAction(testRecord.id,testItemId,true)');
  await assert.rejects(app.run('editReviewedBrief(testRecord.id,testItemId,{text:"Too early"})'),/Wait/);
  assert.equal(calls,1);assert.equal(app.run('memories[0].brief.items[0].text'),'Sketch controls');
  commit.resolve(undoReceipt(record,meetingBriefCore.setBriefActionStatus(record,record.brief.items[0].id,true)));await pending;
});
test('pausing a brief memory during completion cannot write a stale copy over its action status',async()=>{
  const record=reviewedRecord(),commit=deferred();
  const app=createApp({storage:{updateBriefAction(){return commit.promise;}}});app.seed(record);app.context.testItemId=record.brief.items[0].id;
  const completing=app.run('toggleReviewedAction(testRecord.id,testItemId,true)');
  await app.run('toggleMemoryEnabled(testRecord.id)');
  assert.equal(app.writes.length,0);assert.equal(app.run('memories[0].enabled'),true);
  commit.resolve(undoReceipt(record,meetingBriefCore.setBriefActionStatus(record,record.brief.items[0].id,true)));await completing;
  assert.equal(app.run('memories[0].brief.items[0].status'),'done');assert.equal(app.run('memories[0].enabled'),true);
});

test('reviewed item edits wait for commit and preserve completion, originals, and source context',async()=>{
  const open=reviewedRecord(),record=meetingBriefCore.setBriefActionStatus(open,open.brief.items[0].id,true),commit=deferred();
  const app=createApp({storage:{updateBriefItem(){return commit.promise;}}});app.seed(record);app.context.testItemId=record.brief.items[0].id;
  const editing=app.run('editReviewedBrief(testRecord.id,testItemId,{text:"Revised controls",owner:"Maya",due:"Monday"})');
  assert.equal(app.run('memories[0].brief.items[0].text'),'Sketch controls');
  const updated=meetingBriefCore.editReviewedBriefItem(record,record.brief.items[0].id,{text:'Revised controls',owner:'Maya',due:'Monday'});
  commit.resolve(updated);await editing;
  const saved=app.run('structuredClone(memories[0])');assert.equal(saved.brief.items[0].text,'Revised controls');assert.equal(saved.brief.items[0].status,'done');
  assert.equal(saved.sourceSnapshot,record.sourceSnapshot);assert.deepEqual(saved.brief.items[0].original,record.brief.items[0].original);
});
test('failed saved-item edits leave the prior text and completion intact',async()=>{
  const record=reviewedRecord(),app=createApp({storage:{updateBriefItem(){throw new Error('Edit could not be saved.');}}});app.seed(record);app.context.testItemId=record.brief.items[0].id;
  await assert.rejects(app.run('editReviewedBrief(testRecord.id,testItemId,{text:"Unsaved edit"})'),/could not be saved/);
  assert.equal(app.run('memories[0].brief.items[0].text'),'Sketch controls');assert.equal(app.run('memories[0].brief.items[0].status'),'open');
  assert.equal(app.run('briefWorkspace.pendingIds.size'),0);
});

test('a late action update cannot restore a brief removed from the app while the write was pending',async()=>{
  const record=reviewedRecord(),commit=deferred(),app=createApp({storage:{updateBriefAction(){return commit.promise;}}});
  app.seed(record);app.context.testItemId=record.brief.items[0].id;
  const updating=app.run('toggleReviewedAction(testRecord.id,testItemId,true)');
  await app.run('handleAction("confirm-delete-memory",{dataset:{id:testRecord.id}})');
  assert.equal(app.run('memories.length'),0);
  commit.resolve(undoReceipt(record,meetingBriefCore.setBriefActionStatus(record,record.brief.items[0].id,true)));await updating;
  assert.equal(app.run('memories.length'),0);assert.equal(app.run('briefWorkspace.pendingIds.size'),0);
});

test('read-only storage blocks saves, completion, and edits through their helpers and save dispatcher',async()=>{
  let writes=0;const record=reviewedRecord();
  const app=createApp({storage:{saveMemoryResult(){writes++;},updateBriefAction(){writes++;},updateBriefItem(){writes++;}}});
  app.seed(record);app.context.testItemId=record.brief.items[0].id;await app.run('generateMeetingBrief()');
  app.run('storageReady=false;storageError="Read-only workspace"');
  await app.run('saveReviewedBrief()');await app.run('handleAction("save-reviewed-brief",{dataset:{}})');
  await app.run('toggleReviewedAction(testRecord.id,testItemId,true)');await assert.rejects(app.run('editReviewedBrief(testRecord.id,testItemId,{text:"Cannot save"})'),/Read-only/);
  await app.event('change',{dataset:{briefComplete:record.brief.items[0].id,memoryId:record.id},checked:true});
  assert.equal(writes,0);assert.equal(app.run('memories[0].brief.items[0].status'),'open');assert.equal(app.run('memories[0].brief.items[0].text'),'Sketch controls');
});
test('a failed new extraction clears the previous draft and cannot save the earlier result as new work',async()=>{
  let requests=0;const app=createApp({apiImpl:async()=>{if(requests++)throw new Error('Provider unavailable.');return response();}});
  await app.run('generateMeetingBrief()');assert.ok(app.run('briefWorkspace.draft'));
  await app.run('generateMeetingBrief()');
  assert.equal(app.run('briefWorkspace.draft'),null);assert.match(app.run('briefWorkspace.error'),/Provider unavailable/);
  assert.equal(app.run('briefWorkspace.busy'),false);
  await app.run('saveReviewedBrief()');assert.equal(app.writes.length,0);
});

test('follow-through overview counts reviewed decisions and questions alongside actions',async()=>{
  const app=createApp();app.seed(reviewedRecord());
  await app.run('handleAction("follow-through",{dataset:{}})');
  const html=app.elements.get('#app').innerHTML;
  assert.match(html,/<strong>1<\/strong><span>Reviewed decisions<\/span>/);
  assert.match(html,/<strong>1<\/strong><span>Unresolved questions<\/span>/);
  assert.match(html,/<strong>1<\/strong><span>Open next steps<\/span>/);
});
