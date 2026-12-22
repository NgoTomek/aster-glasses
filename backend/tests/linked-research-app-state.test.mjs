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
import {streamAnswer as realStreamAnswer} from '../research-client.js';
import {icon} from '../icons.js';

const appSource=readFileSync(new URL('../app.js',import.meta.url),'utf8')
  .replace(/^import .*$/gm,'').replace(/^init\(\)\.catch\(failure\);$/m,'');
const transcript='Maya: We have not chosen an offline retrieval approach.\nAlex: Who will investigate the offline approach?';
const sourceMeeting={id:'origin-meeting',title:'Offline prototype',kind:'meeting',revision:1,contextEpoch:0,transcript,
  createdAt:'2026-09-30T09:00:00Z',marks:[]};
const otherMeeting={...sourceMeeting,id:'other-meeting',title:'Another conversation',transcript:'Private unrelated current meeting text.'};
const evidence=transcript.split('\n')[0];
function reviewedRecord(){
  return meetingBriefCore.briefToMemory(meetingBriefCore.createBriefDraft(meetingBriefCore.briefSnapshot(sourceMeeting),{
    provider:'test',model:'mock-model',elapsedMs:5,items:[{id:'offline-question',kind:'question',text:'How should offline retrieval work?',owner:null,due:null,
      evidence,evidenceStart:0,evidenceEnd:evidence.length}]}));
}
const completed=(overrides={})=>({type:'done',answer:'A local index can retrieve saved notes; web research still needs a connection.',
  sources:[{title:'Official retrieval documentation',url:'https://example.com/retrieval'}],toolsUsed:['web_search'],provider:'test',model:'mock-model',elapsedMs:25,...overrides});
const standardEvents=()=>[{type:'status',stage:'searching',message:'Checking sources'},
  {type:'delta',text:'A local index can retrieve saved notes.'},completed()];
function sseResponse(events){
  // Split frames across chunks so launch exercises the real byte/SSE parser.
  const bytes=new TextEncoder().encode(events.map(event=>`event: ${event.type}\ndata: ${JSON.stringify(event)}\n\n`).join(''));
  const body=new ReadableStream({start(controller){for(let i=0;i<bytes.length;i+=47)controller.enqueue(bytes.slice(i,i+47));controller.close();}});
  return new Response(body,{status:200,headers:{'Content-Type':'text/event-stream; charset=utf-8'}});
}
function deferred(){let resolve,reject;const promise=new Promise((yes,no)=>{resolve=yes;reject=no;});return {promise,resolve,reject};}
const undoReceipt=(before,after,extra={})=>({id:'last-glasses-undo',before:structuredClone(before),after:structuredClone(after),...structuredClone(extra)});

// Real app + pure modules + real stream parser. Transport is an in-memory
// Response and storage is a controlled commit; no HTTP, paid calls or devices.
function createApp({events=standardEvents(),fetchResponse,attachImpl,storage:overrides={}}={}){
  const elements=new Map(),listeners=new Map(),records=new Map(),requests=[],streamOptions=[],writes=[],attachmentCalls=[],questionWrites=[];
  const element=()=>({innerHTML:'',textContent:'',className:'',style:{},dataset:{},open:false,
    classList:{add(){},remove(){},toggle(){}},querySelector(){return null;},addEventListener(){},
    showModal(){this.open=true;},close(){this.open=false;},focus(){},closest(){return null;},
    contains(node){return [...elements.values()].includes(node);},setSelectionRange(){}});
  const document={activeElement:null,
    querySelector(selector){if(!elements.has(selector))elements.set(selector,element());return elements.get(selector);},
    getElementById(id){return elements.get(`#${id}`)||null;},querySelectorAll(){return [];},
    addEventListener(type,listener){if(!listeners.has(type))listeners.set(type,[]);listeners.get(type).push(listener);}};
  const storage={
    async put(store,record){writes.push({store,value:structuredClone(record)});if(store==='memories')records.set(record.id,structuredClone(record));},
    async saveMemoryResult(record,options={}){writes.push({store:'memories',value:structuredClone(record)});records.set(record.id,structuredClone(record));return options.withUndo?undoReceipt(null,record):structuredClone(record);},
    async attachBriefResearch(origin,research,options){
      attachmentCalls.push({origin:structuredClone(origin),research:structuredClone(research),options:structuredClone(options)});
      const commit=()=>{
        const original=records.get(origin.memoryId),updated=briefResearchCore.linkBriefResearch(original,origin,research),existing=records.has(research.id);
        records.set(updated.id,updated);records.set(research.id,structuredClone(research));
        writes.push({store:'memories',value:structuredClone(updated)},{store:'memories',value:structuredClone(research)});
        return {brief:structuredClone(updated),research:structuredClone(research),...(options.withUndo?{undo:undoReceipt(original,updated,existing?{}:{created:research})}:{})};
      };
      return attachImpl?attachImpl(origin,research,options,commit):commit();
    },
    async updateBriefQuestion(id,itemId,resolved,options={}){
      questionWrites.push({id,itemId,resolved,options:structuredClone(options)});const original=records.get(id);
      if(!original)throw new Error('The saved question no longer exists.');
      if(options.expectedRecord&&JSON.stringify(original)!==JSON.stringify(options.expectedRecord))throw new Error('The saved question changed.');
      const updated=meetingBriefCore.setBriefQuestionStatus(original,itemId,resolved);records.set(id,updated);return options.withUndo?undoReceipt(original,updated):structuredClone(updated);
    },
    async deleteMemory(id){
      const removed=researchCore.memoryDeletionIds([...records.values()],id);for(const key of removed)records.delete(key);
      for(const [key,record] of records)if(record.kind==='meeting-brief')records.set(key,briefResearchCore.pruneBriefResearchLinks(record,removed));
      return removed;
    },
    ...overrides
  };
  const fakeFetch=(path,options)=>{
    requests.push({path,body:JSON.parse(options.body),headers:options.headers,signal:options.signal});
    return fetchResponse?fetchResponse(path,options):Promise.resolve(sseResponse(events));
  };
  const context=vm.createContext({...core,...researchCore,...liveContext,...memoryCore,...meetingBriefCore,...meetingBriefUI,...briefResearchCore,...briefResearchUI,...glanceUI,...nextStepsCore,...tools,e:core.escapeHTML,icon,
    document,window:{addEventListener(){}},structuredClone,crypto:webcrypto,performance,AbortController,DOMException,URL,Blob,
    setTimeout:()=>1,clearTimeout(){},setInterval:()=>1,clearInterval(){},storage,
    api(){throw new Error('Ordinary HTTP is forbidden in linked research app tests.');},
    fetch(){throw new Error('HTTP is forbidden in linked research app tests.');},
    streamAnswer(task,options){streamOptions.push(options);return realStreamAnswer(task,{...options,fetchImpl:fakeFetch});},
    testSource:structuredClone(sourceMeeting),testOther:structuredClone(otherMeeting)});
  vm.runInContext(appSource,context,{filename:'app.js'});const run=code=>vm.runInContext(code,context);
  run('status={configured:true,token:"test-token"};storageReady=true;current=structuredClone(testOther);sessions=[structuredClone(testSource),current];');
  return {run,context,elements,records,requests,streamOptions,writes,attachmentCalls,questionWrites,
    seed(...values){for(const record of values)records.set(record.id,structuredClone(record));context.testMemories=values.map(value=>structuredClone(value));run('memories=structuredClone(testMemories)');},
    prepare(record){context.testBrief=structuredClone(record);run('prepareBriefResearch(testBrief.id,"offline-question")');},
    async event(type,target){for(const listener of listeners.get(type)||[])await listener({target,preventDefault(){}});}};
}

test('preparing a reviewed point makes no request and freezes its own source while another meeting is active',()=>{
  const app=createApp(),record=reviewedRecord();app.seed(record);app.prepare(record);
  assert.equal(app.requests.length,0);assert.equal(app.writes.length,0);
  assert.equal(app.run('current.id'),'other-meeting');assert.equal(app.run('view'),'research');
  assert.equal(app.run('research.useContext'),false);assert.equal(app.run('research.useMemory'),false);
  assert.equal(app.run('research.query'),'How should offline retrieval work?');
  assert.equal(app.run('research.briefOrigin.sessionId'),'origin-meeting');assert.equal(app.run('research.briefOrigin.evidence'),evidence);
  assert.equal(app.run('Object.isFrozen(research.briefOrigin)'),true);
  app.run('memories[0].brief.items[0].text="Edited after preparing"');
  assert.equal(app.run('research.briefOrigin.text'),'How should offline retrieval work?');
  assert.match(app.run('researchHTML()'),/Offline prototype/);assert.doesNotMatch(app.run('researchHTML()'),/Private unrelated current meeting text/);
});

test('sharing toggle off keeps origin locally but sends neither the quote nor the unrelated current meeting',async()=>{
  const app=createApp(),record=reviewedRecord();app.seed(record);app.prepare(record);
  await app.event('change',{id:'research-use-brief-context',checked:false});
  app.run('research.query="Compare the available offline retrieval options";research.useContext=true');
  await app.run('launchResearch()');
  assert.equal(app.requests.length,1);const request=app.requests[0];
  assert.equal(request.path,'/api/ask/stream');assert.equal(request.body.mode,'research');assert.equal(request.body.context,'');
  assert.deepEqual(request.body.memories,[]);assert.equal(request.body.briefOrigin,undefined);
  assert.doesNotMatch(JSON.stringify(request.body),/We have not chosen|Private unrelated|origin-meeting/);
  assert.equal(app.run('research.run.state'),'complete');assert.equal(app.run('research.run.briefOrigin.evidence'),evidence);
  assert.equal(app.run('research.run.useOriginContext'),false);assert.equal(app.run('research.run.sessionId'),null);
  assert.equal(app.run('research.run.sources.length'),1);assert.equal(app.writes.length,0);
});

test('explicit point sharing sends only the frozen question and quote through the actual SSE client',async()=>{
  const app=createApp(),record=reviewedRecord();app.seed(record);app.prepare(record);
  await app.event('change',{id:'research-use-brief-context',checked:true});await app.run('launchResearch()');
  const origin=app.run('structuredClone(research.run.briefOrigin)');
  assert.equal(app.requests[0].body.context,briefResearchCore.briefOriginContext(origin));
  assert.doesNotMatch(app.requests[0].body.context,/Private unrelated/);
  assert.equal(app.run('research.run.stage'),'complete');assert.equal(app.run('research.run.answer'),completed().answer);
  assert.equal(app.run('research.run.toolsUsed[0]'),'web_search');assert.equal(app.run('research.busy'),false);
});

test('optional memory selection excludes the originating brief and records derived from it',async()=>{
  const app=createApp(),record=reviewedRecord();
  const independent={id:'independent',title:'Offline retrieval notes',text:'A separate saved note about offline retrieval.',memoryType:'note',memoryVersion:1,enabled:true,createdAt:'2026-09-30T08:00:00Z'};
  const derived={...independent,id:'derived',title:'Offline retrieval earlier answer',text:'Derived private answer.',relatedMemoryIds:[record.id]};
  const transitive={...derived,id:'transitive',relatedMemoryIds:['derived']};
  app.seed(record,independent,derived,transitive);app.prepare(record);await app.event('change',{id:'research-memory',checked:true});
  assert.deepEqual(Array.from(app.run('researchMemoryPreview().map(item=>item.id)')),['independent']);
  await app.run('launchResearch()');assert.deepEqual(app.requests[0].body.memories.map(item=>item.id),['independent']);
  assert.doesNotMatch(JSON.stringify(app.requests[0].body.memories),/Derived private/);
});

test('attaching waits for an atomic commit, ignores duplicates, and never resolves or assigns the question',async()=>{
  const gate=deferred(),app=createApp({attachImpl:async(origin,research,options,commit)=>{await gate.promise;return commit();}}),record=reviewedRecord();
  app.seed(record);app.prepare(record);await app.run('launchResearch()');
  const attaching=app.run('attachBriefResearch()');await app.run('attachBriefResearch()');
  assert.equal(app.attachmentCalls.length,1);assert.equal(app.writes.length,0);assert.equal(app.run('memories.length'),1);
  assert.equal(app.run('briefWorkspace.attaching'),true);assert.equal(app.run('memories[0].brief.items[0].researchLinks?.length||0'),0);
  gate.resolve();await attaching;
  assert.equal(app.run('memories.length'),2);assert.equal(app.run('researchIsAttached()'),true);assert.equal(app.run('briefWorkspace.attaching'),false);
  const item=app.run('memories.find(value=>value.kind==="meeting-brief").brief.items[0]');
  assert.equal(item.researchLinks.length,1);assert.notEqual(item.status,'resolved');assert.equal(item.owner,null);assert.equal(item.due,null);
  assert.equal(app.questionWrites.length,0);assert.equal(app.run('research.run.savedMemoryId'),item.researchLinks[0].researchId);
  assert.equal(app.writes.length,2);assert.equal(app.attachmentCalls[0].options.requireExisting,false);
});

test('failed attachment preserves the prior brief and exposes the failure without a phantom link',async()=>{
  const app=createApp({attachImpl:()=>{throw new Error('Atomic save failed.');}}),record=reviewedRecord();app.seed(record);app.prepare(record);await app.run('launchResearch()');
  await assert.rejects(app.run('attachBriefResearch()'),/Atomic save failed/);
  assert.equal(app.run('memories.length'),1);assert.equal(app.run('memories[0].brief.items[0].researchLinks?.length||0'),0);
  assert.equal(app.run('briefWorkspace.attaching'),false);assert.equal(app.run('briefWorkspace.pendingIds.size'),0);assert.equal(app.writes.length,0);
});

for(const condition of ['no citation','incomplete','stale question','paused brief']){
  test(`${condition} prevents attaching linked research`,async()=>{
    const events=condition==='no citation'?[completed({sources:[{url:'javascript:alert(1)'}]})]:condition==='incomplete'?[{type:'delta',text:'Partial answer'}]:standardEvents();
    const app=createApp({events}),record=reviewedRecord();app.seed(record);app.prepare(record);await app.run('launchResearch()');
    if(condition==='stale question')app.run('memories=memories.map(value=>editReviewedBriefItem(value,"offline-question",{text:"A changed reviewed question"}))');
    if(condition==='paused brief')app.run('memories=memories.map(value=>({...value,enabled:false,memoryVersion:value.memoryVersion+1}))');
    assert.equal(app.run('canAttachBriefResearch()'),false);await app.run('attachBriefResearch()');
    assert.equal(app.attachmentCalls.length,0);assert.equal(app.writes.length,0);assert.equal(app.questionWrites.length,0);
    if(condition==='incomplete')assert.equal(app.run('research.run.state'),'error');
  });
}

test('read-only mode denies attachment and resolution through helpers and dispatchers',async()=>{
  const app=createApp(),record=reviewedRecord();app.seed(record);app.prepare(record);await app.run('launchResearch()');
  app.run('storageReady=false;storageError="Read-only workspace"');
  await app.run('attachBriefResearch()');await app.run('toggleReviewedQuestion(testBrief.id,"offline-question")');
  await app.run('handleAction("attach-brief-research",{dataset:{}})');
  await app.run('handleAction("toggle-brief-question",{dataset:{memoryId:testBrief.id,itemId:"offline-question"}})');
  assert.equal(app.attachmentCalls.length,0);assert.equal(app.questionWrites.length,0);assert.equal(app.writes.length,0);
  assert.match(app.elements.get('#toast').textContent,/Read-only/);
});

test('deleting the origin aborts research and late stream callbacks cannot restore its result',async()=>{
  const response=deferred(),app=createApp({fetchResponse:()=>response.promise}),record=reviewedRecord();app.seed(record);app.prepare(record);
  const researching=app.run('launchResearch()'),oldCallback=app.streamOptions[0].onEvent,signal=app.requests[0].signal;
  oldCallback({type:'delta',text:'Early provisional answer'});
  await app.run('handleAction("confirm-delete-memory",{dataset:{id:testBrief.id}})');
  assert.equal(signal.aborted,true);assert.equal(app.run('research.run'),null);assert.equal(app.run('research.briefOrigin'),null);
  oldCallback(completed());response.resolve(sseResponse(standardEvents()));await researching;
  assert.equal(app.run('research.run'),null);assert.equal(app.run('memories.length'),0);assert.equal(app.writes.length,0);
});

test('a late attachment return cannot reinsert an origin removed while the write was pending',async()=>{
  const gate=deferred(),app=createApp({attachImpl:(origin,research)=>{
    const source=app.records.get(origin.memoryId);const result={brief:briefResearchCore.linkBriefResearch(source,origin,research),research:structuredClone(research)};
    return gate.promise.then(()=>result);
  }}),record=reviewedRecord();app.seed(record);app.prepare(record);await app.run('launchResearch()');
  const attaching=app.run('attachBriefResearch()');await app.run('handleAction("confirm-delete-memory",{dataset:{id:testBrief.id}})');
  gate.resolve();await attaching;
  assert.equal(app.run('memories.length'),0);assert.equal(app.run('research.run'),null);assert.equal(app.run('briefWorkspace.pendingIds.size'),0);
});

test('opening saved linked research restores its frozen source and does not rerun the provider',async()=>{
  const app=createApp(),record=reviewedRecord();app.seed(record);app.prepare(record);await app.event('change',{id:'research-use-brief-context',checked:true});
  await app.run('launchResearch()');await app.run('attachBriefResearch()');
  const saved=app.run('structuredClone(memories.find(value=>value.kind==="research"))'),before=app.requests.length;
  app.context.testSavedId=saved.id;app.run('clearResearch();openSavedResearch(testSavedId)');
  assert.equal(app.requests.length,before);assert.equal(app.run('research.run.savedMemoryId'),saved.id);
  assert.deepEqual(structuredClone(app.run('research.run.briefOrigin')),saved.briefOrigin);
  assert.equal(app.run('research.run.originalContextSnapshot'),saved.sourceSnapshot);assert.equal(app.run('research.run.briefOrigin.evidence'),evidence);
  assert.equal(app.run('research.run.state'),'complete');assert.equal(app.run('researchIsAttached()'),true);
});

test('glasses cards keep question, answer and sources separate and change status only on explicit selection',async()=>{
  const app=createApp(),record=reviewedRecord();app.seed(record);app.prepare(record);await app.run('launchResearch()');await app.run('attachBriefResearch()');
  const beforeRequests=app.requests.length,beforeWrites=app.writes.length,beforeResolution=structuredClone(app.records.get(record.id));
  app.run('showBriefQuestionPreview(testBrief.id,"offline-question")');
  const state=app.run('briefHUDState()');
  assert.equal(state.pages[0].label,'Reviewed question');assert.ok(state.pages.some(page=>/answer/.test(page.label)));
  const sources=state.pages.find(page=>page.label==='Sources');assert.ok(sources);assert.match(sources.copy,/example.com/);
  assert.ok(state.pages.every(page=>page.copy.length<=170));
  assert.equal(state.pages.at(-1).action,'resolve');assert.match(app.run('deviceHTML()'),/Question open/);
  await app.run('hudMove(1)');await app.run('hudMove(1)');
  assert.equal(app.questionWrites.length,0);assert.equal(app.requests.length,beforeRequests);assert.equal(app.writes.length,beforeWrites);
  app.run('hudPage=briefHUDState().pages.length-1');await app.run('handleAction("hud-select",{dataset:{}})');
  assert.equal(app.questionWrites.length,0);
  app.run('hudFlow.menu.index=hudFlow.menu.items.findIndex(choice=>choice.id==="resolve")');await app.run('handleAction("hud-select",{dataset:{}})');
  assert.equal(app.questionWrites.length,1);assert.equal(app.run('selectedBriefQuestion(testBrief.id,"offline-question").item.status'),'resolved');
  assert.equal(app.questionWrites[0].options.withUndo,true);assert.equal(app.questionWrites[0].options.expectedRecord.id,record.id);
  assert.deepEqual(app.questionWrites[0].options.expectedRecord,beforeResolution);assert.equal(app.run('hudCanUndo()'),true);
  assert.match(app.run('deviceHTML()'),/Question resolved/);
  await app.run('handleAction("hud-select",{dataset:{}})');
  assert.equal(app.questionWrites.length,1);assert.equal(app.run('selectedBriefQuestion(testBrief.id,"offline-question").item.status'),'resolved');
  await app.run('handleAction("hud-select",{dataset:{}})');
  app.run('hudFlow.menu.index=hudFlow.menu.items.findIndex(choice=>choice.id==="resolve")');await app.run('handleAction("hud-select",{dataset:{}})');
  assert.equal(app.questionWrites.length,2);assert.equal(app.run('selectedBriefQuestion(testBrief.id,"offline-question").item.status'),'open');
});

test('historical question wording in glasses cannot resolve a newly edited reviewed point',async()=>{
  const app=createApp(),record=reviewedRecord();app.seed(record);app.prepare(record);await app.run('launchResearch()');
  app.run('view="research";hudAnswer=true;hudBrief=null;hudPage=briefHUDState().pages.length-1');
  const beforeEdit=app.run('briefHUDState()');
  assert.equal(beforeEdit.pages.at(-1).action,'resolve');
  app.run('memories=memories.map(value=>editReviewedBriefItem(value,"offline-question",{text:"Which offline index should we evaluate next?"}))');
  const historical=app.run('briefHUDState()');
  assert.equal(historical.pages[0].copy,'How should offline retrieval work?');
  assert.ok(historical.pages.some(page=>page.label==='Historical answer'));
  assert.equal(historical.pages.at(-1).label,'The question changed');
  assert.equal(historical.pages.at(-1).action,'return-point');
  assert.match(app.run('deviceHTML()'),/The question changed|earlier question wording/);
  assert.doesNotMatch(app.run('deviceHTML()'),/Pinch to mark this question resolved/);
  // The event recomputes state at selection time, even though the previously
  // displayed card and captured pre-edit state offered a resolution action.
  await app.run('handleAction("hud-select",{dataset:{}})');
  assert.equal(app.questionWrites.length,0);
  app.run('hudFlow.menu.index=hudFlow.menu.items.findIndex(choice=>choice.id==="return-point")');await app.run('handleAction("hud-select",{dataset:{}})');
  assert.equal(app.run('view'),'follow-through');assert.equal(app.run('briefWorkspace.filter'),'all');
  assert.equal(app.questionWrites.length,0);assert.equal(app.attachmentCalls.length,0);
  assert.equal(app.run('selectedBriefQuestion(testBrief.id,"offline-question").item.text'),'Which offline index should we evaluate next?');
  assert.notEqual(app.run('selectedBriefQuestion(testBrief.id,"offline-question").item.status'),'resolved');
});
