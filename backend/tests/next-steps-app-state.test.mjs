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
import * as nextStepsCore from '../next-steps-core.js';
import * as glanceUI from '../glance-ui.js';
import * as tools from '../tools.js';
import {icon} from '../icons.js';

const appSource=readFileSync(new URL('../app.js',import.meta.url),'utf8')
  .replace(/^import .*$/gm,'').replace(/^init\(\)\.catch\(failure\);$/m,'');
const sourceMeeting={id:'steps-meeting',title:'Offline prototype',kind:'meeting',revision:1,contextEpoch:0,
  createdAt:'2026-09-30T09:00:00Z',marks:[],transcript:''};
function reviewedRecord({id='steps-brief',sessionId=sourceMeeting.id,title=sourceMeeting.title,count=3,quote}={}){
  const lines=Array.from({length:count},(_,i)=>quote||`Jordan: I will sketch control ${i+1} for Thursday.`);
  const meeting={...sourceMeeting,id:sessionId,title,transcript:lines.join('\n')};
  const record=meetingBriefCore.briefToMemory(meetingBriefCore.createBriefDraft(meetingBriefCore.briefSnapshot(meeting),{
    provider:'test',model:'mock-model',elapsedMs:3,items:lines.map((evidence,i)=>({id:`step-${i+1}`,kind:'action',text:`Sketch control ${i+1}`,
      owner:quote?null:'Jordan',due:quote?null:'Thursday',evidence,evidenceStart:meeting.transcript.indexOf(evidence),
      evidenceEnd:meeting.transcript.indexOf(evidence)+evidence.length}))}));
  record.id=id;return record;
}
function deferred(){let resolve,reject;const promise=new Promise((yes,no)=>{resolve=yes;reject=no;});return {promise,resolve,reject};}

// Exercise the actual band dispatcher and display state. No HTTP, provider,
// microphone, device, or timer callback is available to this local-only flow.
function createApp({updateImpl,storage:overrides={}}={}){
  const elements=new Map(),records=new Map(),actionCalls=[],writes=[];
  const element=()=>({innerHTML:'',textContent:'',className:'',style:{},dataset:{},open:false,
    classList:{add(){},remove(){},toggle(){}},querySelector(){return null;},addEventListener(){},
    showModal(){this.open=true;},close(){this.open=false;},focus(){},closest(){return null;},
    contains(node){return [...elements.values()].includes(node);},setSelectionRange(){}});
  const document={activeElement:null,
    querySelector(selector){if(!elements.has(selector))elements.set(selector,element());return elements.get(selector);},
    getElementById(id){return elements.get(`#${id}`)||null;},querySelectorAll(){return [];},addEventListener(){}};
  const storage={
    async updateBriefAction(id,itemId,done,options={}){
      actionCalls.push({id,itemId,done,options:structuredClone(options)});
      const commit=()=>{
        const record=records.get(id);if(!record)throw new Error('The saved next step no longer exists.');
        if(options.expectedStep&&!nextStepsCore.nextStepIsCurrent(options.expectedStep,[...records.values()]))
          throw new Error('The next step changed. Review it again before updating.');
        const updated=meetingBriefCore.setBriefActionStatus(record,itemId,done);
        records.set(id,updated);writes.push(structuredClone(updated));return options.withUndo?{id:"last-glasses-undo",before:structuredClone(record),after:structuredClone(updated)}:structuredClone(updated);
      };
      return updateImpl?updateImpl(id,itemId,done,options,commit):commit();
    },
    async undoBriefChange(receipt){
      if(JSON.stringify(records.get(receipt.after.id))!==JSON.stringify(receipt.after))throw new Error('Changed since the action.');
      const restored={...structuredClone(receipt.before),memoryVersion:receipt.after.memoryVersion+1};records.set(restored.id,restored);writes.push(structuredClone(restored));return restored;
    },
    async all(store){return store==='memories'?[...records.values()].map(value=>structuredClone(value)):[];},
    ...overrides
  };
  const forbidden=()=>{throw new Error('Next steps are local; HTTP and AI requests are forbidden.');};
  const context=vm.createContext({...core,...researchCore,...liveContext,...memoryCore,...meetingBriefCore,...meetingBriefUI,
    ...briefResearchCore,...briefResearchUI,...nextStepsCore,...glanceUI,...tools,e:core.escapeHTML,icon,
    document,window:{addEventListener(){}},structuredClone,crypto:webcrypto,performance,AbortController,DOMException,URL,Blob,
    setTimeout:()=>1,clearTimeout(){},setInterval:()=>1,clearInterval(){},storage,api:forbidden,fetch:forbidden,
    streamAnswer:forbidden,testMeeting:structuredClone(sourceMeeting)});
  vm.runInContext(appSource,context,{filename:'app.js'});const run=code=>vm.runInContext(code,context);
  run('storageReady=true;status={configured:true,token:"test-token"};current=structuredClone(testMeeting);sessions=[current];');
  return {run,context,records,actionCalls,writes,elements,
    seed(...values){for(const value of values)records.set(value.id,structuredClone(value));context.testRecords=values.map(value=>structuredClone(value));
      run('memories=structuredClone(testRecords);sessions=[current,...memories.filter(value=>value.sessionId!==current.id).map(value=>({...current,id:value.sessionId,title:value.sourceTitle,transcript:value.sourceSnapshot}))]');},
    mutate(code){run(code);for(const record of run('memories'))records.set(record.id,structuredClone(record));}
  };
}
const pinch=app=>app.run('handleAction("hud-select",{dataset:{}})');
const choices=app=>Array.from(app.run('hudFlow.menu?.items||[]'),choice=>structuredClone(choice));
const steps=app=>choices(app).filter(choice=>choice.step);
async function choose(app,id){
  const index=choices(app).findIndex(choice=>choice.id===id);assert.notEqual(index,-1,`The visible menu must offer ${id}`);
  app.context.testIndex=index;app.run('hudFlow.menu.index=testIndex');await pinch(app);
}
async function openStep(app,index=0){const choice=steps(app)[index];assert.ok(choice,'A reviewed step must be visible.');await choose(app,choice.id);return choice.step;}
function noWrites(app){assert.equal(app.actionCalls.length,0);assert.equal(app.writes.length,0);}

test('Next steps opens from the glasses home without sending or saving anything',async()=>{
  const app=createApp();app.seed(reviewedRecord());
  const state=structuredClone(app.run('hudDisplayState()')),index=state.choices.findIndex(choice=>/next steps/i.test(choice.label));
  assert.notEqual(index,-1);app.context.testIndex=index;app.run('hudIndex=testIndex');await pinch(app);
  assert.equal(app.run('hudFlow.menu.kind'),'steps');assert.equal(steps(app).length,3);noWrites(app);
});

test('meeting scope, all meetings and completed filters keep only available reviewed actions',async()=>{
  const current=reviewedRecord(),other=reviewedRecord({id:'other-brief',sessionId:'other-meeting',title:'Other meeting',count:2});
  const paused={...reviewedRecord({id:'paused-brief'}),enabled:false},unreviewed=reviewedRecord({id:'draft-brief'});unreviewed.brief.reviewed=false;
  const completed=meetingBriefCore.setBriefActionStatus(current,'step-1',true),app=createApp();app.seed(completed,other,paused,unreviewed);
  app.run('hudNextSteps()');assert.equal(steps(app).length,2);assert.ok(steps(app).every(choice=>choice.step.memoryId===current.id));
  await choose(app,'steps-scope');assert.equal(app.run('hudFlow.menu.total'),4);assert.equal(steps(app).length,3);assert.equal(app.run('hudFlow.menu.scope'),'all');
  const firstGroup=steps(app).map(choice=>`${choice.step.memoryId}:${choice.step.itemId}`);
  await choose(app,'steps-more');assert.equal(steps(app).length,1);
  const all=[...firstGroup,...steps(app).map(choice=>`${choice.step.memoryId}:${choice.step.itemId}`)];
  assert.equal(new Set(all).size,4);assert.ok(all.some(value=>value.startsWith(`${other.id}:`)));
  await choose(app,'steps-status');assert.equal(app.run('hudFlow.menu.status'),'done');assert.equal(steps(app).length,1);
  assert.equal(steps(app)[0].step.itemId,'step-1');noWrites(app);
});

test('an empty scoped list offers broader scope and completed items without an implicit update',async()=>{
  const app=createApp();app.seed(reviewedRecord({sessionId:'other-meeting'}));app.run('hudNextSteps()');
  assert.equal(steps(app).length,0);assert.ok(choices(app).some(choice=>choice.id==='steps-scope'));
  assert.ok(choices(app).some(choice=>choice.id==='steps-status'));assert.ok(choices(app).some(choice=>choice.id==='read'));
  assert.match(app.run('deviceHTML()'),/No open|None|No next|nothing|reviewed/i);await choose(app,'read');noWrites(app);
});

test('reading shows literal reviewed owner and due with separately preserved original quote',async()=>{
  const quote='Jordan:  I will sketch controls\nfor Thursday. '+('The boundary needs a careful review. '.repeat(8));
  let record=reviewedRecord({count:1,quote});record=meetingBriefCore.editReviewedBriefItem(record,'step-1',{owner:'Jordan and Maya',due:'Next Thursday'});
  const app=createApp();app.seed(record);app.run('hudNextSteps()');await openStep(app);
  const pages=structuredClone(app.run('nextStepDisplayPages(hudStep.snapshot)'));
  assert.ok(pages.every(page=>page.text.length<=170));
  const joined=pages.map(page=>`${page.text} ${page.detail||''}`).join(' ');assert.match(joined,/Jordan and Maya/);assert.match(joined,/Next Thursday/);
  assert.equal(app.run('hudDisplayState().detail'),'Owner: Jordan and Maya\nDue: Next Thursday');
  assert.match(app.run('deviceHTML()'),/Owner: Jordan and Maya\nDue: Next Thursday/);
  assert.ok(!pages.some(page=>page.kind==='owner'||page.kind==='due'));
  assert.doesNotMatch(joined,/\d{4}-\d{2}-\d{2}|overdue/i);
  const quotePages=pages.filter(page=>/quote/i.test(page.label));assert.ok(quotePages.length>1);
  assert.equal(quotePages.map(page=>page.text).join(''),quote);noWrites(app);
});

test('reading and source navigation stay passive and stop at both card boundaries',async()=>{
  const app=createApp();app.seed(reviewedRecord());app.run('hudNextSteps()');await openStep(app);
  const total=app.run('hudDisplayState().total');assert.ok(total>1);await app.run('hudMove(-1)');assert.equal(app.run('hudPage'),0);
  for(let i=0;i<total+2;i++)await app.run('hudMove(1)');assert.equal(app.run('hudPage'),total-1);
  assert.equal(app.run('hudDisplayState().nextDisabled'),true);app.run('hudDetails()');
  assert.match(app.run('hudDisplayState().label'),/quote|source/i);noWrites(app);
});

test('long reviewed metadata remains readable on separate cards without changing source navigation',async()=>{
  const owner='Jordan and the full design review group '.repeat(2).trim(),due='The Thursday following the next design review';
  const record=meetingBriefCore.editReviewedBriefItem(reviewedRecord({count:1}),'step-1',{owner,due});
  const app=createApp();app.seed(record);app.run('hudNextSteps()');await openStep(app);
  assert.equal(app.run('hudDisplayState().detail'),'');await app.run('hudMove(1)');
  assert.equal(app.run('hudDisplayState().label'),'Reviewed owner');assert.equal(app.run('hudDisplayState().copy'),owner);
  await app.run('hudMove(1)');assert.equal(app.run('hudDisplayState().copy'),due);
  app.run('hudDetails()');assert.equal(app.run('hudDisplayState().copy'),record.brief.items[0].evidence);noWrites(app);
});

test('one pinch completes a reviewed step and Continue returns to the rebuilt open list',async()=>{
  const app=createApp();app.seed(reviewedRecord());app.run('hudNextSteps()');const selected=await openStep(app,1);
  await pinch(app);assert.equal(app.actionCalls.length,1);assert.equal(app.actionCalls[0].done,true);
  assert.equal(app.actionCalls[0].options.expectedStep.itemId,selected.itemId);assert.equal(app.writes.length,1);
  assert.match(app.run('deviceHTML()'),/complete/i);await pinch(app);
  assert.equal(app.run('hudFlow.menu.kind'),'steps');assert.equal(steps(app).length,2);assert.ok(steps(app).every(choice=>choice.step.itemId!==selected.itemId));
  assert.equal(app.actionCalls.length,1);assert.equal(app.run('hudStep'),null);
});

test('one pinch reopens and Back from the result preserves the completed filter',async()=>{
  const record=meetingBriefCore.setBriefActionStatus(reviewedRecord(),'step-1',true),app=createApp();app.seed(record);
  app.run('hudNextSteps({scope:"all",status:"done"})');await openStep(app);assert.match(app.run('deviceHTML()'),/reopen/i);noWrites(app);await pinch(app);
  assert.equal(app.actionCalls.length,1);assert.equal(app.actionCalls[0].done,false);await app.run('hudBack()');
  assert.equal(app.run('hudFlow.menu.kind'),'steps');assert.equal(app.run('hudFlow.menu.scope'),'all');assert.equal(app.run('hudFlow.menu.status'),'done');
  assert.equal(steps(app).length,0);assert.equal(app.actionCalls.length,1);
});

test('completing the last visible item returns focus to a remaining step rather than a scope control',async()=>{
  const app=createApp();app.seed(reviewedRecord());app.run('hudNextSteps()');await openStep(app,2);
  await pinch(app);await pinch(app);
  assert.equal(steps(app).length,2);const focused=choices(app)[app.run('hudFlow.menu.index')];
  assert.ok(focused.step,'Focus should stay on a remaining next step after the completed item leaves this list.');
  assert.equal(focused.step.itemId,'step-2');assert.equal(app.actionCalls.length,1);
});

test('Back from Details returns to the selected step and then its originating list position',async()=>{
  const app=createApp();app.seed(reviewedRecord());app.run('hudNextSteps()');const selected=await openStep(app,1);
  app.run('hudDetails()');assert.ok(app.run('hudPage')>0);await app.run('hudBack()');
  assert.equal(app.run('hudFlow.menu'),null);assert.equal(app.run('hudPage'),0);await app.run('hudBack()');
  assert.equal(app.run('hudFlow.menu.kind'),'steps');assert.equal(choices(app)[app.run('hudFlow.menu.index')].step.itemId,selected.itemId);noWrites(app);
});

test('paged step lists expose every item and return to the originating page',async()=>{
  const app=createApp();app.seed(reviewedRecord({count:17}));app.run('hudNextSteps()');
  const visited=new Set();let pages=0;
  while(true){assert.ok(steps(app).length<=3,'Filters stay within a short group of tasks.');for(const choice of steps(app))visited.add(choice.step.itemId);pages++;assert.ok(pages<10);
    if(!choices(app).some(choice=>choice.id==='steps-more'))break;await choose(app,'steps-more');}
  assert.equal(visited.size,17);assert.ok(pages>1);const offset=app.run('hudFlow.menu.offset'),selected=await openStep(app);
  await app.run('hudBack()');assert.equal(app.run('hudFlow.menu.offset'),offset);assert.equal(choices(app)[app.run('hudFlow.menu.index')].step.itemId,selected.itemId);
  await choose(app,'steps-previous');assert.ok(app.run('hudFlow.menu.offset')<offset);noWrites(app);
});

test('edited, paused, deleted or already completed steps cannot use an earlier displayed action',async()=>{
  for(const mutation of ['text','owner','due','pause','delete','status']){
    const app=createApp();app.seed(reviewedRecord());app.run('hudNextSteps()');await openStep(app);
    const change={text:'memories=memories.map(value=>editReviewedBriefItem(value,"step-1",{text:"Revised sketch"}))',
      owner:'memories=memories.map(value=>editReviewedBriefItem(value,"step-1",{owner:"Maya"}))',
      due:'memories=memories.map(value=>editReviewedBriefItem(value,"step-1",{due:"Friday"}))',
      pause:'memories=memories.map(value=>({...value,enabled:false}))',delete:'memories=[]',
      status:'memories=memories.map(value=>setBriefActionStatus(value,"step-1",true))'}[mutation];
    app.mutate(change);await pinch(app);assert.equal(app.writes.length,0,mutation);assert.equal(app.actionCalls.length,0,mutation);
  }
});

test('an atomic storage rejection keeps changed data and shows the failed update in the display',async()=>{
  const app=createApp();const record=reviewedRecord();app.seed(record);app.run('hudNextSteps()');await openStep(app);
  // The application still sees the preview, but another committed change is
  // checked by the transaction before writing the exact previewed action.
  app.records.set(record.id,meetingBriefCore.editReviewedBriefItem(record,'step-1',{owner:'Maya'}));await pinch(app);
  assert.equal(app.actionCalls.length,1);assert.equal(app.writes.length,0);assert.equal(app.records.get(record.id).brief.items[0].owner,'Maya');
  assert.notEqual(app.records.get(record.id).brief.items[0].status,'done');assert.match(app.run('deviceHTML()'),/Could not|changed|unavailable/i);
});

test('a pending completion blocks repeated pinches until the local commit finishes',async()=>{
  const gate=deferred(),app=createApp({updateImpl:async(id,itemId,done,options,commit)=>{await gate.promise;return commit();}});
  app.seed(reviewedRecord());app.run('hudNextSteps()');await openStep(app);
  const operation=pinch(app);await Promise.resolve();assert.equal(app.actionCalls.length,1);assert.equal(app.run('hudFlow.pending'),true);
  await pinch(app);await pinch(app);assert.equal(app.actionCalls.length,1);gate.resolve();await operation;
  assert.equal(app.writes.length,1);assert.equal(app.run('hudFlow.pending'),false);assert.ok(app.run('hudFlow.notice'));
});

test('a late completion cannot reopen an abandoned step preview or replace its later navigation',async()=>{
  const gate=deferred(),app=createApp({updateImpl:async(id,itemId,done,options,commit)=>{await gate.promise;return commit();}});
  app.seed(reviewedRecord());app.run('hudNextSteps()');await openStep(app);
  const operation=pinch(app);await Promise.resolve();
  await app.run('hudBack()');await app.run('hudBack()');await app.run('hudBack()');assert.equal(app.run('hudStep'),null);
  const before=structuredClone(app.run('hudFlow.menu'));gate.resolve();await operation;
  assert.equal(app.writes.length,1);assert.equal(app.run('hudStep'),null);assert.equal(app.run('hudFlow.notice'),null);
  assert.equal(app.run('hudFlow.menu?.scope'),before?.scope);assert.equal(app.run('hudFlow.menu?.status'),before?.status);
});

test('read-only storage permits inspection but offers no enabled completion',async()=>{
  const app=createApp();app.seed(reviewedRecord());app.run('storageReady=false;hudNextSteps()');await openStep(app);await pinch(app);
  const complete=choices(app).find(choice=>choice.id==='complete-step');assert.ok(!complete||complete.disabled);
  if(complete)await choose(app,'complete-step');noWrites(app);
});

test('paired display contains only visible fields, without action identity or hidden meeting context',async()=>{
  const app=createApp();app.seed(reviewedRecord());app.run('hudNextSteps()');
  const projection=structuredClone(app.run('pairedDisplaySnapshot()'));
  assert.equal(projection.kind,'idle');assert.equal(projection.title,'Choose on your phone');assert.deepEqual(projection.choices,[]);assert.equal(projection.panelOpen,false);
  const serialized=JSON.stringify(projection);
  for(const privateValue of ['steps-brief','steps-meeting','contentKey','evidenceStart','sourceSnapshot','commandId','test-token'])assert.ok(!serialized.includes(privateValue),privateValue);
  await openStep(app);assert.equal(app.run('pairedDisplaySnapshot().detail'),'Owner: Jordan\nDue: Thursday');
  assert.equal(app.run('pairedDisplaySnapshot().choices.length'),0);noWrites(app);
});

test('paired Details and reading navigation are passive while selected primary completes once',async()=>{
  const app=createApp();app.seed(reviewedRecord());app.run('hudNextSteps()');await openStep(app);
  assert.equal(await app.run('pairedHUDCommand("up")'),false);assert.equal(app.run('hudPage'),0);
  const panelId=app.run('pairedDisplaySnapshot().panelId');assert.ok(panelId);
  assert.equal(await app.run('pairedHUDCommand("details")'),'applied');assert.ok(app.run('hudPage')>0);noWrites(app);
  assert.equal(app.run('pairedDisplaySnapshot().panelId'),panelId);
  await app.run('pairedHUDCommand("select")');await new Promise(resolve=>setImmediate(resolve));assert.equal(app.run('hudPage'),0);noWrites(app);
  await app.run('pairedHUDCommand("select")');await new Promise(resolve=>setImmediate(resolve));assert.equal(app.writes.length,1);assert.equal(app.run('hudCanUndo()'),true);
  await app.run('pairedHUDCommand("select")');await new Promise(resolve=>setImmediate(resolve));assert.equal(app.writes.length,1);assert.equal(app.run('pairedDisplaySnapshot().kind'),'idle');
  await app.run('pairedHUDCommand("undo")');await new Promise(resolve=>setImmediate(resolve));assert.equal(app.records.get('steps-brief').brief.items[0].status,'open');
  assert.equal(app.run('hudCanUndo()'),false);
});

test('paired input acknowledges started work while preserving its busy guard and allowing Back',async()=>{
  const app=createApp(),gate=deferred();app.seed(reviewedRecord());app.run('hudNextSteps()');await openStep(app);app.context.commandGate=gate.promise;
  app.run('hudSelect=async()=>{hudFlow.pending=true;await commandGate;hudFlow.pending=false;};');
  assert.equal(await app.run('pairedHUDCommand("select")'),'applied');
  assert.equal(app.run('hudFlow.pending'),true);assert.equal(app.run('remoteHUDOperations'),1);
  assert.equal(await app.run('pairedHUDCommand("select")'),false);
  assert.equal(await app.run('pairedHUDCommand("back")'),'applied');
  gate.resolve();await new Promise(resolve=>setImmediate(resolve));
  assert.equal(app.run('hudFlow.pending'),false);assert.equal(app.run('remoteHUDOperations'),0);noWrites(app);
});


test('Undo restores the prior exact item and rejects a later edit instead of overwriting it',async()=>{
  const record=reviewedRecord(),app=createApp();app.seed(record);app.run('hudNextSteps()');await openStep(app);await pinch(app);
  assert.equal(app.run('hudDisplayState().undoAvailable'),true);await app.run('hudUndo()');
  assert.deepEqual(app.records.get(record.id).brief.items[0],record.brief.items[0]);assert.equal(app.run('hudCanUndo()'),false);
  await pinch(app);await pinch(app); // Continue, then complete the restored step.
  assert.equal(app.run('hudCanUndo()'),true);
  app.mutate('memories=memories.map(record=>editReviewedBriefItem(record,"step-1",{due:"Monday"}))');
  assert.equal(app.run('hudCanUndo()'),false);await app.run('hudUndo()');assert.equal(app.records.get(record.id).brief.items[0].due,'Monday');
});
