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
import * as tools from '../tools.js';
import * as glanceUI from '../glance-ui.js';
import * as nextStepsCore from '../next-steps-core.js';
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

// Real app + pure modules + real stream parser. Transport is an in-memory
// Response and storage is a controlled commit; no HTTP, paid calls or devices.
function createApp({events=standardEvents(),fetchResponse,attachImpl,questionImpl,saveImpl,storage:overrides={}}={}){
  const elements=new Map(),listeners=new Map(),records=new Map(),requests=[],streamOptions=[],writes=[],attachmentCalls=[],questionWrites=[],undoWrites=[];
  let latestUndo=null;
  const rememberUndo=(before,after,extra={})=>{
    latestUndo={id:'last-glasses-undo',before:structuredClone(before),after:structuredClone(after),...structuredClone(extra)};
    return structuredClone(latestUndo);
  };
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
    async saveMemoryResult(record,options={}){
      const commit=()=>{writes.push({store:'memories',value:structuredClone(record)});records.set(record.id,structuredClone(record));return options.withUndo?rememberUndo(null,record):structuredClone(record);};
      return saveImpl?saveImpl(record,options,commit):commit();
    },
    async attachBriefResearch(origin,research,options){
      attachmentCalls.push({origin:structuredClone(origin),research:structuredClone(research),options:structuredClone(options)});
      const commit=()=>{
        const original=records.get(origin.memoryId),updated=briefResearchCore.linkBriefResearch(original,origin,research),existing=records.has(research.id);
        records.set(updated.id,updated);records.set(research.id,structuredClone(research));
        writes.push({store:'memories',value:structuredClone(updated)},{store:'memories',value:structuredClone(research)});
        return {brief:structuredClone(updated),research:structuredClone(research),...(options.withUndo?{undo:rememberUndo(original,updated,existing?{}:{created:research})}:{})};
      };
      return attachImpl?attachImpl(origin,research,options,commit):commit();
    },
    async updateBriefQuestion(id,itemId,resolved,options={}){
      questionWrites.push({id,itemId,resolved,options:structuredClone(options)});
      const commit=()=>{const original=records.get(id);if(!original)throw new Error('The saved question no longer exists.');
        if(options.expectedRecord&&JSON.stringify(original)!==JSON.stringify(options.expectedRecord))throw new Error('The saved question changed.');
        const updated=meetingBriefCore.setBriefQuestionStatus(original,itemId,resolved);records.set(id,updated);
        return options.withUndo?rememberUndo(original,updated):structuredClone(updated);};
      return questionImpl?questionImpl(id,itemId,resolved,commit,options):commit();
    },
    async undoBriefChange(receipt){
      undoWrites.push(structuredClone(receipt));
      const current=records.get(receipt.after?.id);
      if(JSON.stringify(receipt)!==JSON.stringify(latestUndo)||JSON.stringify(current)!==JSON.stringify(receipt.after)||current?.enabled===false)throw new Error('The saved record changed.');
      if(receipt.created){if(JSON.stringify(records.get(receipt.created.id))!==JSON.stringify(receipt.created))throw new Error('The saved research changed.');records.delete(receipt.created.id);}
      latestUndo=null;
      if(receipt.before===null){records.delete(receipt.after.id);return null;}
      const restored={...structuredClone(receipt.before),memoryVersion:current.memoryVersion+1};records.set(restored.id,restored);return structuredClone(restored);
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
  return {run,context,elements,records,requests,streamOptions,writes,attachmentCalls,questionWrites,undoWrites,
    seed(...values){for(const record of values)records.set(record.id,structuredClone(record));context.testMemories=values.map(value=>structuredClone(value));run('memories=structuredClone(testMemories)');},
    prepare(record){context.testBrief=structuredClone(record);run('prepareBriefResearch(testBrief.id,"offline-question")');},
    async event(type,target){for(const listener of listeners.get(type)||[])await listener({target,preventDefault(){}});}};
}

const pinch=app=>app.run('handleAction("hud-select",{dataset:{}})');
const choices=app=>Array.from(app.run('hudFlow.menu?.items||hudActionChoices()'),choice=>structuredClone(choice));
async function choose(app,id){
  assert.ok(app.run('hudFlow.menu'),`A visible menu is required before selecting ${id}.`);
  const index=choices(app).findIndex(choice=>choice.id===id);
  assert.notEqual(index,-1,`The menu must offer ${id}.`);
  app.context.testChoiceIndex=index;app.run('hudFlow.menu.index=testChoiceIndex');await pinch(app);
}
function showQuestion(app,record){app.context.testBrief=structuredClone(record);app.run('showBriefQuestionPreview(testBrief.id,"offline-question")');}
async function linkedResult(options={}){
  const app=createApp(options),record=reviewedRecord();app.seed(record);app.prepare(record);await app.run('launchResearch()');
  return {app,record};
}
function decisionCard(app){app.run('hudPage=briefHUDState().pages.length-1');}
function noActionsWritten(app){
  assert.equal(app.writes.length,0);assert.equal(app.attachmentCalls.length,0);assert.equal(app.questionWrites.length,0);
}

test('pinching a reading card opens choices without sending or writing',async()=>{
  const {app}=await linkedResult(),requestsBefore=app.requests.length;
  assert.equal(app.run('hudFlow.menu'),null);await pinch(app);
  assert.ok(app.run('hudFlow.menu'));assert.ok(choices(app).length);
  noActionsWritten(app);assert.equal(app.requests.length,requestsBefore);
  assert.match(app.run('deviceHTML()'),/Actions|Choose|Research|Attach|Resolve/);
});

test('reading navigation stops at both boundaries and never commits an action',async()=>{
  const {app}=await linkedResult(),last=app.run('briefHUDState().pages.length-1'),requestCount=app.requests.length;
  assert.ok(last>0);app.run('hudPage=0');await app.run('hudMove(-1)');assert.equal(app.run('hudPage'),0);
  app.context.testLast=last;app.run('hudPage=testLast');await app.run('hudMove(1)');assert.equal(app.run('hudPage'),last);
  for(let i=0;i<last+2;i++)await app.run('hudMove(-1)');assert.equal(app.run('hudPage'),0);
  noActionsWritten(app);assert.equal(app.requests.length,requestCount);
});

test('resolution requires opening actions and selecting the exact choice, then offers Undo',async()=>{
  const app=createApp(),record=reviewedRecord();app.seed(record);showQuestion(app,record);decisionCard(app);
  await pinch(app);noActionsWritten(app);
  await choose(app,'resolve');
  assert.equal(app.questionWrites.length,1);assert.equal(app.questionWrites[0].resolved,true);
  assert.equal(app.questionWrites[0].options.withUndo,true);assert.deepEqual(app.questionWrites[0].options.expectedRecord,record);
  assert.equal(app.run('selectedBriefQuestion(testBrief.id,"offline-question").item.status'),'resolved');
  assert.ok(app.run('hudFlow.notice'));assert.match(app.run('deviceHTML()'),/resolved/i);
  assert.equal(app.run('hudCanUndo()'),true);assert.match(app.run('bandHTML()'),/data-action="hud-undo"/);
});

test('a repeated pinch dismisses the outcome and does not reopen a resolved question',async()=>{
  const app=createApp(),record=reviewedRecord();app.seed(record);showQuestion(app,record);decisionCard(app);
  await pinch(app);await choose(app,'resolve');await pinch(app);
  assert.equal(app.questionWrites.length,1);assert.equal(app.run('hudFlow.notice'),null);
  assert.equal(app.run('selectedBriefQuestion(testBrief.id,"offline-question").item.status'),'resolved');
  assert.equal(app.run('hudFlow.menu'),null);
});

test('Undo restores a resolved question and its prior timestamps exactly once',async()=>{
  const app=createApp(),record=reviewedRecord();app.seed(record);showQuestion(app,record);decisionCard(app);
  await pinch(app);await choose(app,'resolve');const completedVersion=app.records.get(record.id).memoryVersion;
  await app.run('handleAction("hud-undo",{dataset:{}})');
  const restored=structuredClone(app.run('memories[0]'));
  assert.deepEqual({...restored,memoryVersion:record.memoryVersion},record);
  assert.equal(restored.memoryVersion,completedVersion+1);assert.deepEqual(app.records.get(record.id),restored);
  assert.equal(app.undoWrites.length,1);assert.equal(app.run('hudCanUndo()'),false);assert.match(app.run('deviceHTML()'),/Action undone/);
  await app.run('handleAction("hud-undo",{dataset:{}})');assert.equal(app.undoWrites.length,1);
  assert.equal(app.questionWrites.length,1);assert.equal(app.requests.length,0);
});

test('a question edited during a pending resolution fails its captured-record commit',async()=>{
  const gate=deferred(),app=createApp({questionImpl:async(id,itemId,resolved,commit)=>{await gate.promise;return commit();}}),record=reviewedRecord();
  app.seed(record);showQuestion(app,record);await pinch(app);const operation=choose(app,'resolve');await Promise.resolve();
  const edited=meetingBriefCore.editReviewedBriefItem(record,'offline-question',{text:'Who owns the revised offline test?'});
  app.records.set(record.id,structuredClone(edited));app.context.testEdited=edited;app.run('memories=[structuredClone(testEdited)]');
  gate.resolve();await operation;
  assert.equal(app.run('hudFlow.pending'),false);assert.equal(app.run('hudCanUndo()'),false);
  assert.deepEqual(structuredClone(app.run('memories[0]')),edited);assert.deepEqual(app.records.get(record.id),edited);
  assert.match(app.run('deviceHTML()'),/Could not update|changed/);assert.equal(app.requests.length,0);
});

test('Back exits an action menu to the same reading page without changing the question',async()=>{
  const {app}=await linkedResult();app.run('hudPage=1');const readingPage=app.run('hudPage');
  await pinch(app);assert.ok(app.run('hudFlow.menu'));await app.run('hudBack()');
  assert.equal(app.run('hudFlow.menu'),null);assert.equal(app.run('hudPage'),readingPage);
  noActionsWritten(app);assert.notEqual(app.run('memories[0].brief.items[0].status'),'resolved');
});

test('Back abandons the selected resolution choice before a pinch and restores the question card',async()=>{
  const app=createApp(),record=reviewedRecord();app.seed(record);showQuestion(app,record);decisionCard(app);
  const readingPage=app.run('hudPage');await pinch(app);
  app.context.testChoiceIndex=choices(app).findIndex(choice=>choice.id==='resolve');app.run('hudFlow.menu.index=testChoiceIndex');
  await app.run('hudBack()');assert.equal(app.run('hudFlow.menu'),null);assert.equal(app.run('hudPage'),readingPage);
  noActionsWritten(app);assert.notEqual(app.run('selectedBriefQuestion(testBrief.id,"offline-question").item.status'),'resolved');
});

test('editing a point while its action menu is visible cannot resolve the new wording',async()=>{
  const app=createApp(),record=reviewedRecord();app.seed(record);showQuestion(app,record);decisionCard(app);
  await pinch(app);
  app.run('memories=memories.map(value=>editReviewedBriefItem(value,"offline-question",{text:"Who should own the next offline test?"}))');
  // Selecting the already visible action must revalidate its captured point.
  await choose(app,'resolve');noActionsWritten(app);
  assert.notEqual(app.run('selectedBriefQuestion(testBrief.id,"offline-question").item.status'),'resolved');
  assert.equal(app.run('selectedBriefQuestion(testBrief.id,"offline-question").item.text'),'Who should own the next offline test?');
});

test('attaching requires an explicit action choice and shows its result in the display',async()=>{
  const {app}=await linkedResult();await pinch(app);noActionsWritten(app);await choose(app,'attach');
  assert.equal(app.attachmentCalls.length,1);assert.equal(app.writes.length,2);assert.equal(app.questionWrites.length,0);
  assert.ok(app.run('hudFlow.notice'));assert.match(app.run('deviceHTML()'),/attached|saved/i);
  await pinch(app);assert.equal(app.attachmentCalls.length,1);assert.equal(app.writes.length,2);
  assert.equal(app.run('researchIsAttached()'),true);assert.notEqual(app.run('memories.find(value=>value.kind==="meeting-brief").brief.items[0].status'),'resolved');
});

test('completed general research is saved only through its focused Save choice',async()=>{
  const app=createApp();app.run('view="research";research.query="Find offline retrieval documentation"');await app.run('launchResearch()');
  await pinch(app);noActionsWritten(app);await choose(app,'save');
  assert.equal(app.writes.length,1);assert.equal(app.writes[0].value.kind,'research');
  assert.ok(app.run('hudFlow.notice'));assert.match(app.run('deviceHTML()'),/saved|remembered/i);
  await pinch(app);assert.equal(app.writes.length,1);assert.equal(app.run('hudFlow.notice'),null);
});

test('Undo removes newly saved research and leaves its completed answer available',async()=>{
  const app=createApp();app.run('view="research";research.query="Find offline retrieval documentation"');await app.run('launchResearch()');
  await pinch(app);await choose(app,'save');const savedId=app.run('research.run.savedMemoryId'),requestCount=app.requests.length;
  assert.equal(app.run('hudCanUndo()'),true);assert.ok(app.records.has(savedId));
  await app.run('hudUndo()');
  assert.equal(app.records.has(savedId),false);assert.equal(app.run('memories.length'),0);assert.equal(app.run('research.run.savedMemoryId'),undefined);
  assert.equal(app.run('research.run.state'),'complete');assert.equal(app.run('hudCanUndo()'),false);
  assert.equal(app.requests.length,requestCount);assert.equal(app.undoWrites.length,1);assert.equal(app.writes.length,1);
});

test('Undo detaches an answer and removes research created by that attachment',async()=>{
  const {app,record}=await linkedResult();await pinch(app);await choose(app,'attach');
  const savedId=app.run('research.run.savedMemoryId'),attachedVersion=app.records.get(record.id).memoryVersion,requestCount=app.requests.length;
  assert.ok(app.records.has(savedId));assert.equal(app.run('researchIsAttached()'),true);assert.equal(app.run('hudCanUndo()'),true);
  await app.run('hudUndo()');
  const restored=structuredClone(app.run('memories.find(value=>value.id===testBrief.id)'));
  assert.deepEqual({...restored,memoryVersion:record.memoryVersion},record);assert.equal(restored.memoryVersion,attachedVersion+1);
  assert.equal(app.records.has(savedId),false);assert.equal(app.run('memories.some(value=>value.id===research.run.savedMemoryId)'),false);
  assert.equal(app.run('researchIsAttached()'),false);assert.equal(app.run('hudCanUndo()'),false);
  assert.equal(app.requests.length,requestCount);assert.equal(app.undoWrites.length,1);assert.equal(app.attachmentCalls.length,1);
});

test('a focused disabled attachment choice is inert',async()=>{
  const {app}=await linkedResult();await pinch(app);
  // Exercise the simulated control's disabled contract independently of the
  // availability guard, which normally omits unavailable attachment actions.
  app.run('hudFlow.menu.items.find(choice=>choice.id==="attach").disabled=true');
  const choice=choices(app).find(value=>value.id==='attach');assert.ok(choice);assert.equal(choice.disabled,true);
  await choose(app,'attach');noActionsWritten(app);
  assert.equal(app.run('researchIsAttached()'),false);assert.equal(app.run('hudDisplayState().selectDisabled'),true);
});

for(const condition of ['incomplete','stale origin']){
  test(`${condition} result offers no enabled save or attach action`,async()=>{
    const {app}=await linkedResult({events:condition==='incomplete'?[{type:'delta',text:'A partial finding'}]:standardEvents()});
    if(condition==='stale origin')app.run('memories=memories.map(value=>editReviewedBriefItem(value,"offline-question",{text:"A newly worded question"}))');
    await pinch(app);assert.ok(choices(app).filter(choice=>['attach','save'].includes(choice.id)).every(choice=>choice.disabled));
    // Navigation and repeated selection cannot bypass the result guard.
    await app.run('hudMove(1)');await app.run('hudBack()');noActionsWritten(app);
  });
}

test('research in progress stays on one passive card as streamed text grows',async()=>{
  const gate=deferred(),app=createApp({fetchResponse:()=>gate.promise}),record=reviewedRecord();app.seed(record);app.prepare(record);
  const operation=app.run('launchResearch()'),receive=app.streamOptions[0].onEvent;
  receive({type:'delta',text:'The first provisional sentence.'});const first=structuredClone(app.run('hudDisplayState()'));
  assert.match(app.run('deviceHTML()'),/Looking it up/i);await pinch(app);assert.equal(app.run('hudFlow.menu'),null);
  receive({type:'delta',text:' Additional unconfirmed text.'.repeat(40)});
  assert.deepEqual(structuredClone(app.run('hudDisplayState()')),first);
  await app.run('hudMove(1)');await app.run('hudMove(-1)');assert.equal(app.run('hudPage'),0);
  noActionsWritten(app);assert.equal(app.requests.length,1);
  gate.resolve(sseResponse(standardEvents()));await operation;
});

test('a pending resolution blocks duplicate pinches until its commit finishes',async()=>{
  const gate=deferred(),app=createApp({questionImpl:async(id,itemId,resolved,commit)=>{await gate.promise;return commit();}}),record=reviewedRecord();
  app.seed(record);showQuestion(app,record);decisionCard(app);await pinch(app);
  const operation=choose(app,'resolve');await Promise.resolve();
  assert.equal(app.questionWrites.length,1);assert.equal(app.run('hudFlow.pending'),true);await pinch(app);assert.equal(app.questionWrites.length,1);
  gate.resolve();await operation;assert.equal(app.run('hudFlow.pending'),false);assert.ok(app.run('hudFlow.notice'));
  assert.equal(app.run('selectedBriefQuestion(testBrief.id,"offline-question").item.status'),'resolved');
});

test('system Back during resolution keeps the wearer idle when the saved question and Undo arrive',async()=>{
  const gate=deferred(),app=createApp({questionImpl:async(id,itemId,resolved,commit)=>{await gate.promise;return commit();}}),record=reviewedRecord();
  app.seed(record);showQuestion(app,record);await pinch(app);
  assert.equal(app.run('pairedDisplaySnapshot().panelOpen'),true);
  const operation=choose(app,'resolve');await Promise.resolve();assert.equal(app.questionWrites.length,1);
  await app.run('pairedHUDCommand("back")');const during=structuredClone(app.run('pairedDisplaySnapshot()'));
  gate.resolve();await operation;
  assert.equal(during.kind,'idle');assert.equal(during.panelOpen,false);
  assert.equal(app.records.get(record.id).brief.items[0].status,'resolved');assert.equal(app.run('hudCanUndo()'),true);
  assert.equal(app.run('hudFlow.pending'),false);assert.equal(app.run('pairedDisplaySnapshot().kind'),'idle');
  assert.equal(app.run('pairedDisplaySnapshot().panelOpen'),false);assert.equal(app.run('pairedDisplaySnapshot().undoAvailable'),true);
  assert.equal(app.requests.length,0);assert.equal(app.questionWrites.length,1);
});

test('system Back during a research Save keeps its committed memory and Undo without reopening a panel',async()=>{
  const gate=deferred(),app=createApp({saveImpl:async(record,options,commit)=>{await gate.promise;return commit();}});
  app.run('view="research";research.query="Find offline retrieval documentation"');await app.run('launchResearch()');await pinch(app);
  const requestCount=app.requests.length,operation=choose(app,'save');await Promise.resolve();assert.equal(app.run('hudFlow.pending'),true);
  await app.run('pairedHUDCommand("back")');const during=structuredClone(app.run('pairedDisplaySnapshot()'));
  gate.resolve();await operation;
  assert.equal(during.kind,'idle');assert.equal(during.panelOpen,false);
  assert.equal(app.writes.length,1);assert.equal(app.run('memories.length'),1);assert.equal(app.run('hudCanUndo()'),true);
  assert.equal(app.run('pairedDisplaySnapshot().kind'),'idle');assert.equal(app.run('pairedDisplaySnapshot().panelOpen'),false);
  assert.equal(app.run('pairedDisplaySnapshot().undoAvailable'),true);assert.equal(app.requests.length,requestCount);
});

test('system Back during attachment preserves its saved link and Undo without reopening the old question',async()=>{
  const gate=deferred(),{app,record}=await linkedResult({attachImpl:async(origin,research,options,commit)=>{await gate.promise;return commit();}});
  await pinch(app);const requestCount=app.requests.length,operation=choose(app,'attach');await Promise.resolve();
  assert.equal(app.attachmentCalls.length,1);await app.run('pairedHUDCommand("back")');
  const during=structuredClone(app.run('pairedDisplaySnapshot()'));gate.resolve();await operation;
  assert.equal(during.kind,'idle');assert.equal(during.panelOpen,false);
  assert.ok(app.records.get(record.id).brief.items[0].researchLinks.length);assert.equal(app.writes.length,2);assert.equal(app.run('hudCanUndo()'),true);
  assert.equal(app.run('pairedDisplaySnapshot().kind'),'idle');assert.equal(app.run('pairedDisplaySnapshot().panelOpen'),false);
  assert.equal(app.run('pairedDisplaySnapshot().undoAvailable'),true);assert.equal(app.requests.length,requestCount);
});

test('system Back during research keeps both progress and its late answer off the wearer until the phone selects again',async()=>{
  const gate=deferred(),app=createApp({fetchResponse:()=>gate.promise}),record=reviewedRecord();app.seed(record);app.context.testBrief=record;
  app.run('hudResearchPreview(testBrief.id,"offline-question")');const operation=choose(app,'confirm-research');await Promise.resolve();
  assert.equal(app.requests.length,1);await app.run('pairedHUDCommand("back")');const during=structuredClone(app.run('pairedDisplaySnapshot()'));
  gate.resolve(sseResponse(standardEvents()));await operation;
  assert.equal(during.kind,'idle');assert.equal(during.panelOpen,false);assert.equal(app.run('research.run.state'),'complete');
  assert.equal(app.run('pairedDisplaySnapshot().kind'),'idle');assert.equal(app.run('pairedDisplaySnapshot().panelOpen'),false);
  app.run('showBriefQuestionPreview(testBrief.id,"offline-question")');assert.equal(app.run('pairedDisplaySnapshot().panelOpen'),true);
  assert.equal(app.requests.length,1);noActionsWritten(app);
});

for(const mode of ['research','context']){
  test(`a late ${mode} failure cannot replace a fresh task selected on the phone after system Back`,async()=>{
    const gate=deferred(),app=createApp({fetchResponse:()=>gate.promise}),record=reviewedRecord();app.seed(record);app.context.testBrief=record;
    if(mode==='research')app.run('hudResearchPreview(testBrief.id,"offline-question")');
    else{app.run('hudIndex=0;view="meeting"');await pinch(app);}
    const operation=choose(app,mode==='research'?'confirm-research':'confirm-context');await Promise.resolve();
    await app.run('pairedHUDCommand("back")');showQuestion(app,record);
    gate.resolve(sseResponse([{type:'error',error:{message:'Old request failed after the wearer moved on.'}}]));await operation;
    assert.equal(app.run('pairedDisplaySnapshot().kind'),'reading');assert.equal(app.run('pairedDisplaySnapshot().panelOpen'),true);
    assert.equal(app.run('pairedDisplaySnapshot().copy'),'How should offline retrieval work?');
    assert.equal(app.run('hudFlow.notice'),null);assert.equal(app.requests.length,1);noActionsWritten(app);
  });
}

test('band research prepares a question-only sharing preview without a request',()=>{
  const app=createApp(),record=reviewedRecord();app.seed(record);app.context.testBrief=structuredClone(record);
  app.run('hudResearchPreview(testBrief.id,"offline-question")');
  assert.equal(app.requests.length,0);noActionsWritten(app);
  assert.equal(app.run('hudFlow.menu.kind'),'research-preview');assert.equal(choices(app)[0].id,'confirm-research');
  assert.equal(app.run('hudFlow.menu.query'),'How should offline retrieval work?');
  assert.equal(app.run('research.useOriginContext'),false);assert.equal(app.run('research.useMemory'),false);assert.equal(app.run('research.useContext'),false);
  assert.equal(app.run('research.briefOrigin.evidence'),evidence);assert.equal(app.run('current.id'),'other-meeting');
  assert.match(app.run('deviceHTML()'),/question only|No meeting quote or saved notes/i);
});

for(const query of ['A?\n'.repeat(20),'W'.repeat(140),'界'.repeat(140),'a\t'.repeat(50),'a'.repeat(141),
  ...['\u0085','\u2028','\u2029'].map(separator=>`A?${separator}`.repeat(20))]){
  test(`visually oversized research question requires companion review: ${JSON.stringify(query.slice(0,8))}`,()=>{
    const app=createApp(),record=reviewedRecord();
    record.brief.items.find(item=>item.id==='offline-question').text=query;
    app.seed(record);app.context.testBrief=structuredClone(record);
    app.run('hudResearchPreview(testBrief.id,"offline-question")');
    assert.equal(app.run('hudFlow.menu.query'),query);
    assert.equal(app.run('hudFlow.menu.label'),'Review on companion');
    assert.equal(choices(app).some(item=>item.id==='confirm-research'),false);
    assert.equal(app.requests.length,0);noActionsWritten(app);
  });
}

test('compact source labels cannot add forced lines and preserve original provenance',()=>{
  const app=createApp(),record=reviewedRecord();
  const title='A\u2028B\u2029C\u0085D\n'.repeat(10).trim();record.sourceTitle=title;record.brief.source.sourceTitle=title;
  app.seed(record);app.context.testBrief=structuredClone(record);
  app.run('hudResearchPreview(testBrief.id,"offline-question")');
  const display=app.run('pairedDisplaySnapshot()');
  assert.equal(display.kind,'menu');
  assert.equal(display.source,title.replace(/[\s\u0085]+/gu,' ').trim().slice(0,55));
  assert.doesNotMatch(display.source,/[\r\n\u0085\u2028\u2029]/u);
  assert.equal(app.run('memories.find(record=>record.id===testBrief.id).sourceTitle'),title);
  assert.equal(app.requests.length,0);noActionsWritten(app);
});

test('confirming band research sends only its previewed question and keeps the origin locally',async()=>{
  const app=createApp(),record=reviewedRecord();app.seed(record);app.context.testBrief=structuredClone(record);
  app.run('hudResearchPreview(testBrief.id,"offline-question")');await choose(app,'confirm-research');
  assert.equal(app.requests.length,1);const request=app.requests[0].body;
  assert.equal(request.question,'How should offline retrieval work?');assert.equal(request.context,'');assert.deepEqual(request.memories,[]);
  assert.doesNotMatch(JSON.stringify(request),/We have not chosen|Private unrelated current meeting text/);
  assert.equal(app.run('research.run.briefOrigin.memoryId'),record.id);assert.equal(app.run('research.run.useOriginContext'),false);
  assert.equal(app.run('research.run.state'),'complete');noActionsWritten(app);
});

for(const change of ['query','quote sharing','memory sharing','meeting sharing','source wording']){
  test(`changing ${change} after the band preview prevents sending`,async()=>{
    const app=createApp(),record=reviewedRecord();app.seed(record);app.context.testBrief=structuredClone(record);
    app.run('hudResearchPreview(testBrief.id,"offline-question")');
    const mutation={query:'research.query="A different question"','quote sharing':'research.useOriginContext=true',
      'memory sharing':'research.useMemory=true','meeting sharing':'research.useContext=true',
      'source wording':'memories=memories.map(value=>editReviewedBriefItem(value,"offline-question",{text:"A newly reviewed question"}))'}[change];
    app.run(mutation);await choose(app,'confirm-research');assert.equal(app.requests.length,0);noActionsWritten(app);
    assert.ok(app.run('hudFlow.notice'));assert.match(app.run('deviceHTML()'),/changed|Nothing was sent/i);
  });
}

test('the home context shortcut previews sharing before any provider request',async()=>{
  const app=createApp();app.run('hudIndex=0;view="meeting";showPreview()');await pinch(app);
  assert.equal(app.run('hudFlow.menu.kind'),'context-preview');assert.equal(choices(app)[0].id,'confirm-context');
  assert.equal(app.requests.length,0);noActionsWritten(app);
  assert.match(app.run('deviceHTML()'),/confirmed text|confirmed meeting text/);
  assert.match(app.run('deviceHTML()'),/Saved notes and preferences stay out/);
});

test('confirmed context uses no saved memories even when the companion memory toggle is enabled',async()=>{
  const app=createApp(),privatePreference={id:'private-preference',title:'Private conversation preference',text:'Always append PRIVATE_PREFERENCE_SENTINEL.',
    memoryType:'preference',memoryVersion:1,enabled:true,createdAt:'2026-09-30T08:00:00Z'};
  app.seed(privatePreference);app.run('askUseMemory=true;hudIndex=0;view="meeting"');
  assert.equal(app.run('selectMemoryEvidence(memories,"What is this conversation about?").length'),1);
  await pinch(app);await choose(app,'confirm-context');
  assert.equal(app.requests.length,1);assert.deepEqual(app.requests[0].body.memories,[]);
  assert.equal(app.requests[0].body.context,otherMeeting.transcript);
  assert.doesNotMatch(JSON.stringify(app.requests[0].body),/PRIVATE_PREFERENCE_SENTINEL/);
  assert.equal(app.run('answer.memoryEvidence.length'),0);noActionsWritten(app);
});

test('a failed context request exposes its failure inside the glasses display',async()=>{
  const app=createApp({events:[{type:'error',error:{message:'The provider is temporarily unavailable.'}}]});
  app.run('hudIndex=0;view="meeting"');await pinch(app);await choose(app,'confirm-context');
  assert.equal(app.requests.length,1);assert.ok(app.run('hudFlow.notice'));assert.equal(app.run('hudDisplayState().kind'),'notice');
  assert.match(app.run('deviceHTML()'),/Could not explain/);assert.match(app.run('deviceHTML()'),/provider is temporarily unavailable/);
  assert.equal(app.run('busy'),false);assert.equal(app.run('answer'),null);noActionsWritten(app);
});

test('long general research stays a bounded excerpt with a separate sourced card',async()=>{
  const answer='A useful finding about offline retrieval. '.repeat(30)+'END_OF_FULL_ANSWER_SENTINEL';
  assert.ok(answer.length>1000);const app=createApp({events:[{type:'delta',text:'A useful finding about offline retrieval.'},completed({answer})]});
  app.run('view="research";research.query="Research local retrieval"');await app.run('launchResearch()');
  const cards=[],total=app.run('hudDisplayState().total');
  for(let i=0;i<total;i++){cards.push(structuredClone(app.run('hudDisplayState()')));await app.run('hudMove(1)');}
  const answerCards=cards.filter(card=>/answer/i.test(card.label)),sourceCards=cards.filter(card=>card.label==='Sources');
  assert.ok(answerCards.length);assert.ok(sourceCards.length);assert.ok(cards.every(card=>card.copy.length<=170));
  assert.ok(answerCards.reduce((length,card)=>length+card.copy.length,0)<=510);
  assert.ok(answerCards.every(card=>/excerpt/i.test(card.label)));assert.ok(sourceCards.some(card=>/example.com/.test(card.copy)));
  assert.doesNotMatch(cards.map(card=>card.copy).join(' '),/END_OF_FULL_ANSWER_SENTINEL/);
  assert.equal(app.run('research.run.answer'),answer);assert.equal(app.run('hudPage'),total-1);noActionsWritten(app);
});

test('a completed research response with no deltas appears as a readable answer',async()=>{
  const app=createApp({events:[completed()]}),record=reviewedRecord();app.seed(record);app.context.testBrief=structuredClone(record);
  app.run('hudResearchPreview(testBrief.id,"offline-question")');await choose(app,'confirm-research');
  assert.equal(app.requests.length,1);assert.equal(app.run('research.run.state'),'complete');assert.equal(app.run('hudAnswer'),true);
  assert.equal(app.run('hudDisplayState().kind'),'reading');assert.match(app.run('hudDisplayState().label'),/answer/i);
  assert.match(app.run('deviceHTML()'),/local index can retrieve/);noActionsWritten(app);
});

test('research failure before any delta remains visible inside the glasses',async()=>{
  const app=createApp({events:[{type:'error',error:{message:'Web research is unavailable right now.'}}]}),record=reviewedRecord();
  app.seed(record);app.context.testBrief=structuredClone(record);app.run('hudResearchPreview(testBrief.id,"offline-question")');
  await choose(app,'confirm-research');assert.equal(app.requests.length,1);assert.equal(app.run('research.busy'),false);
  assert.equal(app.run('research.run.state'),'error');assert.ok(app.run('hudFlow.notice'));assert.equal(app.run('hudDisplayState().kind'),'notice');
  assert.match(app.run('deviceHTML()'),/Research did not finish/);assert.match(app.run('deviceHTML()'),/Web research is unavailable/);
  noActionsWritten(app);
});

test('a late attachment for a deleted origin never reports that its answer was attached',async()=>{
  const gate=deferred();let app;
  app=createApp({attachImpl:(origin,research)=>{
    // Model a committed result arriving late, after the originating point has
    // been deleted from the UI and a later storage transaction.
    const original=app.records.get(origin.memoryId),result={brief:briefResearchCore.linkBriefResearch(original,origin,research),research:structuredClone(research)};
    return gate.promise.then(()=>result);
  }});
  const record=reviewedRecord();app.seed(record);app.prepare(record);await app.run('launchResearch()');await pinch(app);
  const operation=choose(app,'attach');await Promise.resolve();assert.equal(app.attachmentCalls.length,1);assert.equal(app.run('hudFlow.pending'),true);
  await app.run('handleAction("confirm-delete-memory",{dataset:{id:testBrief.id}})');
  assert.equal(app.run('memories.length'),0);assert.equal(app.run('research.run'),null);
  gate.resolve();await operation;
  assert.equal(app.run('memories.length'),0);assert.equal(app.run('research.run'),null);assert.equal(app.run('hudFlow.pending'),false);
  assert.ok(app.run('hudFlow.notice'));assert.match(app.run('deviceHTML()'),/Source unavailable/);
  assert.doesNotMatch(app.run('deviceHTML()'),/Answer attached/);assert.equal(app.writes.length,0);
});

test('a question longer than one glance requires companion review instead of a hidden send action',async()=>{
  const text='Which offline approach should we evaluate given our needs for local retrieval, transparent provenance, limited storage and intermittent connectivity? '.repeat(2).trim();
  assert.ok(text.length>170);const record=meetingBriefCore.editReviewedBriefItem(reviewedRecord(),'offline-question',{text}),app=createApp();
  app.seed(record);app.context.testBrief=structuredClone(record);app.run('hudResearchPreview(testBrief.id,"offline-question")');
  assert.equal(app.requests.length,0);noActionsWritten(app);
  assert.equal(choices(app).some(choice=>choice.id==='confirm-research'),false);assert.ok(choices(app).some(choice=>choice.id==='edit-query'));
  assert.match(app.run('deviceHTML()'),/Review on companion/);assert.equal(app.run('research.query'),text);
  await choose(app,'edit-query');assert.equal(app.run('view'),'research');assert.equal(app.run('hudFlow.menu'),null);
  assert.equal(app.run('research.query'),text);assert.equal(app.requests.length,0);noActionsWritten(app);
});

test('the companion sharing checkbox matches the question-only band preview',()=>{
  const app=createApp(),record=reviewedRecord();app.seed(record);
  app.context.testBrief=structuredClone(record);app.run('hudResearchPreview(testBrief.id,"offline-question")');
  const html=app.elements.get('#app').innerHTML;
  const checkbox=html.match(/<input[^>]*id="research-use-brief-context"[^>]*>/)?.[0];
  assert.ok(checkbox);assert.doesNotMatch(checkbox,/\bchecked\b/);
  assert.match(html,/No meeting quote shared/);
  assert.equal(app.requests.length,0);
});
