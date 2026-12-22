import test from 'node:test';
import assert from 'node:assert/strict';
import {readFileSync} from 'node:fs';
import vm from 'node:vm';
import {webcrypto} from 'node:crypto';
import * as core from '../core.js';
import * as researchCore from '../research-core.js';
import * as liveContext from '../live-context.js';
import * as memoryCore from '../memory-core.js';
import * as tools from '../tools.js';
import * as meetingBriefCore from '../meeting-brief-core.js';
import * as meetingBriefUI from '../meeting-brief-ui.js';
import * as briefResearchCore from '../brief-research-core.js';
import * as briefResearchUI from '../brief-research-ui.js';
import * as glanceUI from '../glance-ui.js';
import * as nextStepsCore from '../next-steps-core.js';
import {icon} from '../icons.js';

// Exercise the real app functions without a browser, bootstrap, network, or timers.
// Browser layout and event delivery remain covered by the separate UI checks.
const appSource=readFileSync(new URL('../app.js',import.meta.url),'utf8')
  .replace(/^import .*$/gm,'')
  .replace(/^init\(\)\.catch\(failure\);$/m,'');

function deferred(){
  let resolve,reject;
  const promise=new Promise((yes,no)=>{resolve=yes;reject=no;});
  return {promise,resolve,reject};
}

function createApp({streamAnswer,storage={},LiveCapture}){
  const elements=new Map();
  const element=()=>({
    innerHTML:'',textContent:'',className:'',style:{},
    classList:{add(){},remove(){}},
    querySelector(){return null;},addEventListener(){},close(){},focus(){},closest(){return null;},
    contains(node){return [...elements.values()].includes(node);},
    setSelectionRange(start,end){this.selectionStart=start;this.selectionEnd=end;}
  });
  const document={
    activeElement:null,
    querySelector(selector){
      if(!elements.has(selector))elements.set(selector,element());
      return elements.get(selector);
    },
    getElementById(id){return elements.get(`#${id}`)||null;},
    querySelectorAll(){return [];},addEventListener(){}
  };
  const context=vm.createContext({
    ...core,...researchCore,...liveContext,...memoryCore,...tools,...meetingBriefCore,...meetingBriefUI,...briefResearchCore,...briefResearchUI,...glanceUI,...nextStepsCore,e:core.escapeHTML,icon,LiveCapture,
    document,window:{addEventListener(){}},
    structuredClone,crypto:webcrypto,performance,AbortController,DOMException,
    setTimeout:()=>1,clearTimeout(){},setInterval:()=>1,
    storage:{...storage,async saveMemoryResult(record){
      if(storage.saveMemoryResult)return storage.saveMemoryResult(record);
      const sources=vm.runInContext('memories',context);
      if(!memoryCore.memoryEvidenceIsCurrent(record.memoryEvidence||record.evidence?.memories||[],sources))throw new Error('The saved information changed. Ask again before saving.');
      await storage.put?.('memories',record);
      return record;
    }},streamAnswer,
    // Unexpected HTTP requests must fail locally rather than reaching a provider.
    fetch(){throw new Error('Network access is forbidden in app state tests.');}
  });
  vm.runInContext(appSource,context,{filename:'app.js'});
  const run=code=>vm.runInContext(code,context);
  run(`
    status={configured:true,token:'test-token'};
    storageReady=true;
    current={id:'meeting-A',revision:1,contextEpoch:0,kind:'meeting',title:'Planning',
      transcript:'Private planning context.',createdAt:'2026-09-29T09:00:00Z',marks:[]};
    sessions=[current];
  `);
  return {run,document,elements};
}

class MockLiveCapture {
  constructor(options){this.options=options;this.state='idle';this.controller=new AbortController();this.runId='mock-live-run';this.sequence=0;this.flushCalls=[];}
  snapshot(){return {state:this.state,runId:this.runId,pending:0,error:'',canRetry:false};}
  elapsedMs(){return 12000;}
  change(state){this.state=state;this.options.onState(state,this.snapshot());}
  async start(){this.change('listening');return true;}
  async pause(){this.change('paused');return this.snapshot();}
  async stop(){this.change('idle');return this.snapshot();}
  async resume(){this.change('listening');return true;}
  cancel(){this.controller.abort();this.change('idle');}
  dispose(){this.cancel();}
  async flush({signal}={}){
    this.flushCalls.push({signal});
    if(this.state!=='listening')throw new Error('Not listening.');
    if(signal?.aborted)throw new DOMException('Cancelled','AbortError');
    let onAbort;
    const interrupted=new Promise((_,reject)=>{onAbort=()=>reject(new DOMException('Cancelled','AbortError'));signal?.addEventListener('abort',onAbort,{once:true});});
    const sequence=this.sequence+1;
    try{
      await Promise.race([this.emit('Newest speech confirmed by the flush',sequence),interrupted]);
      return {runId:this.runId,sequence,segmentId:`${this.runId}:${sequence}`,endMs:sequence*12000};
    }finally{signal?.removeEventListener('abort',onAbort);}
  }
  emit(text,sequence=1){
    this.sequence=Math.max(this.sequence,sequence);
    return this.options.onTranscript(text,{id:`${this.runId}:${sequence}`,runId:this.runId,sequence,
      startMs:(sequence-1)*12000,endMs:sequence*12000,
      createdAt:new Date(Date.UTC(2026,8,29,10,0,(sequence-1)*12)).toISOString()},this.controller.signal);
  }
}

function createLiveApp({streamAnswer=async()=>{throw new Error('Unexpected automatic answer.');},appendHook}={}){
  const records=new Map(),writes=[],appendCalls=[];
  const storage={
    async put(store,value){writes.push({store,value:structuredClone(value)});if(store==='sessions')records.set(value.id,structuredClone(value));},
    async setLiveState(id,value){
      const current=records.get(id);if(!current)throw new Error('The meeting no longer exists.');
      const updated={...current,liveStatus:typeof value==='string'?{state:value}:value};
      records.set(id,updated);return structuredClone(updated);
    },
    async appendLiveSegment(id,segment,text,signal){
      appendCalls.push({id,segment,text,signal});
      if(signal?.aborted)throw new DOMException('Cancelled','AbortError');
      if(appendHook)await appendHook({id,segment,text,signal});
      if(signal?.aborted)throw new DOMException('Cancelled','AbortError');
      const updated=liveContext.appendLiveContext(records.get(id),segment,text);
      records.set(id,updated);return structuredClone(updated);
    }
  };
  const app=createApp({streamAnswer,storage,LiveCapture:MockLiveCapture});
  records.set('meeting-A',app.run('structuredClone(current)'));
  return {...app,records,writes,appendCalls,async start(){await app.run('startLiveContext()');await app.run('liveStatusQueue');return app.run('liveController');}};
}

test('a failed new question cannot display or save the previous HUD answer',async()=>{
  let requests=0;
  const writes=[];
  const app=createApp({
    storage:{async put(store,value){writes.push({store,value});}},
    async streamAnswer(task,{onEvent}){
      requests++;
      if(requests===1){onEvent({type:'done',answer:'Previous complete answer',sources:[]});return;}
      onEvent({type:'delta',text:'Incomplete new answer'});
      throw new Error('Connection dropped');
    }
  });
  await app.run('ask("First question")');
  assert.match(app.run('deviceHTML()'),/Previous complete answer/);
  assert.match(app.run('deviceHTML()'),/Pinch · Actions/);

  await app.run('ask("New question")');
  assert.equal(app.run('busy'),false);
  assert.equal(app.run('liveDraft.question'),'New question');
  assert.equal(app.run('liveDraft.state'),'error');
  assert.match(app.run('answerHTML()'),/Incomplete new answer/);
  assert.doesNotMatch(app.run('deviceHTML()'),/Previous complete answer|Pinch to save/);
  await app.run('saveAnswer()');
  assert.equal(writes.length,0);
});

test('meeting deletion aborts before storage waits and rejects late answer events',async()=>{
  const stream=deferred(),deletion=deferred();
  let activeSignal,sendEvent,abortedWhenDeletionStarted=false;
  const app=createApp({
    storage:{
      deleteSession(id){
        assert.equal(id,'meeting-A');
        abortedWhenDeletionStarted=activeSignal.aborted;
        return deletion.promise;
      }
    },
    streamAnswer(task,{signal,onEvent}){
      activeSignal=signal;
      sendEvent=onEvent;
      // Deliberately deliver after cancellation to test the app's serial guard.
      return stream.promise;
    }
  });
  const asking=app.run('ask("Question during deletion")');
  assert.equal(activeSignal.aborted,false);
  const deleting=app.run('handleAction("confirm-delete-session",{dataset:{id:"meeting-A"}})');
  assert.equal(abortedWhenDeletionStarted,true);
  sendEvent({type:'delta',text:'Late private text'});
  sendEvent({type:'done',answer:'Late private answer',sources:[]});
  stream.resolve();
  await asking;
  assert.equal(app.run('answerCache.entries.size'),0);
  assert.equal(app.run('answer'),null);

  deletion.resolve();
  await deleting;
  assert.equal(app.run('current.id'),core.EXAMPLE.id);
  assert.equal(app.run('sessions.length'),0);
  assert.equal(app.run('answerCache.entries.size'),0);
  assert.equal(app.run('liveDraft'),null);
});

test('a fresh workspace web question clears previous follow-up and memory selection',async()=>{
  const requests=[];
  const app=createApp({
    async streamAnswer(task,{onEvent}){
      requests.push(structuredClone(task));
      onEvent({type:'done',answer:'Fresh research answer',sources:[]});
    }
  });
  app.run(`
    research.useMemory=true;
    research.followup={question:'Earlier private question',answer:'Earlier private answer',
      sources:[],savedMemoryId:'prior-result',relatedMemoryIds:['private-note']};
    memories=[{id:'private-note',title:'Budget',text:'Private budget memory.',
      createdAt:'2026-09-29T09:00:00Z'}];
  `);
  await app.run('ask("Budget options", "research")');
  assert.equal(requests.length,1);
  assert.equal(requests[0].mode,'research');
  assert.equal(requests[0].context,'Private planning context.');
  assert.deepEqual(requests[0].memories,[]);
  assert.equal(app.run('research.followup'),null);
  assert.equal(app.run('research.useMemory'),false);
  assert.equal(app.run('research.useContext'),true);
  assert.equal(app.run('research.run.relatedMemoryIds.length'),0);
});

test('confirmed live speech preserves a typed question and does not ask automatically',async()=>{
  let asks=0;
  const app=createLiveApp({streamAnswer:async()=>{asks++;}}),capture=await app.start();
  app.run('question="What did they mean by"');
  const input=app.document.querySelector('#question');
  Object.assign(input,{id:'question',tagName:'TEXTAREA',selectionStart:9,selectionEnd:9});
  app.document.activeElement=input;
  await capture.emit('A newly confirmed decision');
  assert.equal(app.run('question'),'What did they mean by');
  assert.match(app.elements.get('#app').innerHTML,/What did they mean by/);
  assert.equal(input.selectionStart,9);
  assert.equal(input.selectionEnd,9);
  assert.match(app.run('current.transcript'),/A newly confirmed decision/);
  assert.equal(asks,0);
});

test('speech arriving during an answer does not change its evidence or prevent saving',async()=>{
  const stream=deferred();let finish,request;
  const app=createLiveApp({streamAnswer:(task,{onEvent})=>{request=task;finish=()=>{onEvent({type:'done',answer:'Answer to the original speech',sources:[]});stream.resolve();};return stream.promise;}});
  const capture=await app.start();
  await capture.emit('First confirmed speech',1);
  const originalContext=app.run('current.transcript');
  const asking=app.run('ask("Explain that point")');
  await capture.emit('Later confirmed speech',2);
  assert.equal(request.context,originalContext);
  assert.equal(app.run('liveDraft.context'),originalContext);
  finish();await asking;
  assert.equal(app.run('answer.context'),originalContext);
  assert.equal(app.run('answer.capturedThroughMs'),12000);
  assert.equal(app.run('isCurrentAnswer(answer,current)'),true);
  assert.equal(app.run('contextHasNewerSpeech(answer,current)'),true);
  assert.match(app.run('answerHTML()'),/Newer speech is available/);
  await app.run('saveAnswer()');
  const saved=app.writes.find(write=>write.store==='memories').value;
  assert.equal(saved.sourceSnapshot,originalContext);
  assert.doesNotMatch(saved.sourceSnapshot,/Later confirmed speech/);
  assert.equal(saved.capturedThroughMs,12000);
  assert.equal(saved.contextEpoch,0);
});

test('manual notes edits invalidate an earlier live answer and clear recent speech',async()=>{
  const app=createLiveApp({streamAnswer:async(task,{onEvent})=>onEvent({type:'done',answer:'Earlier answer',sources:[]})});
  const capture=await app.start();await capture.emit('Earlier confirmed speech');
  await app.run('ask("Explain this")');
  await app.run('stopLiveContext()');
  app.run('editing=true;editDraft="Corrected meeting notes"');
  await app.run('saveContext()');
  assert.equal(app.run('current.contextEpoch'),1);
  assert.equal(app.run('current.liveEntries.length'),0);
  assert.equal(app.run('isCurrentAnswer(answer,current)'),false);
  assert.match(app.run('answerHTML()'),/class="stale".*Ask again/);
  await app.run('saveAnswer()');
  assert.equal(app.writes.filter(write=>write.store==='memories').length,0);
});

test('pause and stop change capture state without generating answers or clearing confirmed context',async()=>{
  let asks=0;
  const app=createLiveApp({streamAnswer:async()=>{asks++;}}),capture=await app.start();
  await capture.emit('Keep this confirmed speech');
  await app.run('pauseLiveContext()');await app.run('liveStatusQueue');
  assert.equal(capture.state,'paused');
  assert.equal(app.run('current.liveStatus.state'),'paused');
  await app.run('stopLiveContext()');
  assert.equal(capture.state,'idle');
  assert.equal(app.run('current.liveStatus.state'),'stopped');
  assert.match(app.run('current.transcript'),/Keep this confirmed speech/);
  assert.equal(asks,0);
  assert.equal(app.run('answer'),null);
});

test('discarding live work rejects old generation callbacks and cancels an uncommitted append',async()=>{
  const commit=deferred();
  const app=createLiveApp({appendHook:()=>commit.promise}),capture=await app.start();
  const original=app.run('current.transcript');
  const pending=capture.emit('Must not be saved');
  const rejected=assert.rejects(pending,{name:'AbortError'});
  await app.run('discardLivePending()');
  commit.resolve();await rejected;
  assert.equal(app.run('current.transcript'),original);
  assert.equal(app.records.get('meeting-A').transcript,original);
  assert.equal(app.appendCalls[0].signal.aborted,true);
  // A fresh non-aborted signal still cannot bypass the old generation guard.
  await assert.rejects(capture.options.onTranscript('Late callback',{id:'late'},new AbortController().signal),{name:'AbortError'});
  assert.equal(app.appendCalls.length,1);
});

test('selecting the active meeting keeps listening and pending live work alive',async()=>{
  const commit=deferred();
  const app=createLiveApp({appendHook:()=>commit.promise}),capture=await app.start();
  const generation=app.run('liveGeneration');
  const pending=capture.emit('Pending speech that must finish');
  app.run('view="research"');
  await app.run('handleAction("session",{dataset:{id:"meeting-A"}})');
  assert.equal(app.run('view'),'meeting');
  assert.equal(app.run('liveController'),capture);
  assert.equal(app.run('liveGeneration'),generation);
  assert.equal(capture.state,'listening');
  assert.equal(capture.controller.signal.aborted,false);
  assert.equal(app.appendCalls[0].signal.aborted,false);
  commit.resolve();await pending;
  assert.match(app.run('current.transcript'),/Pending speech that must finish/);
  assert.equal(capture.state,'listening');
});

const seedPersonalMemory=app=>app.run(`memories=[
  {id:'preference-A',title:'Answer format',text:'I prefer a short list of concrete steps.',memoryType:'preference',enabled:true,memoryVersion:1,authoredBy:'user',createdAt:'2026-09-29T09:00:00Z'},
  {id:'budget-note',title:'Project budget',text:'My project budget is 500 pounds.',memoryType:'note',enabled:true,memoryVersion:1,authoredBy:'user',createdAt:'2026-09-29T09:00:00Z'},
  {id:'unrelated-note',title:'Lunch choice',text:'I saved a soup recipe.',memoryType:'note',enabled:true,memoryVersion:1,authoredBy:'user',createdAt:'2026-09-29T09:00:00Z'},
  {id:'disabled-note',title:'Project budget',text:'This disabled secret must never be shared.',memoryType:'note',enabled:false,memoryVersion:1,authoredBy:'user',createdAt:'2026-09-29T09:00:00Z'}
]`);

test('meeting questions exclude memory by default and explicit opt-in freezes only selected evidence',async()=>{
  const requests=[];
  const app=createApp({streamAnswer:async(task,{onEvent})=>{
    requests.push(structuredClone(task));onEvent({type:'done',answer:'A complete answer',sources:[]});
  }});
  seedPersonalMemory(app);
  assert.equal(app.run('askUseMemory'),false);
  await app.run('ask("What is my project budget?")');
  assert.deepEqual(requests[0].memories||[],[]);
  assert.deepEqual(Array.from(app.run('answer.memoryEvidence||[]')),[]);
  app.run('askUseMemory=true');
  await app.run('ask("What is my project budget?")');
  assert.equal(requests.length,2,'the no-memory cache cannot satisfy an opted-in request');
  assert.deepEqual(requests[1].memories.map(item=>item.id),['preference-A','budget-note']);
  assert.equal(requests[1].memories[0].kind,'preference');
  assert.equal(requests[1].context,'Private planning context.');
  assert.deepEqual(Array.from(app.run('answer.memoryEvidence.map(item=>item.id)')),['preference-A','budget-note']);
  assert.deepEqual(Array.from(app.run('answer.relatedMemoryIds')).sort(),['budget-note','preference-A']);
  app.run('memories.find(item=>item.id==="budget-note").text="Changed after answering"');
  assert.equal(app.run('answer.memoryEvidence.find(item=>item.id==="budget-note").text'),'My project budget is 500 pounds.');
});

test('selected saved information can answer an empty meeting while an empty unselected request cannot',async()=>{
  const requests=[];
  const app=createApp({streamAnswer:async(task,{onEvent})=>{
    requests.push(structuredClone(task));onEvent({type:'done',answer:'The saved budget is 500 pounds.',sources:[]});
  }});
  seedPersonalMemory(app);
  app.run('current={...current,transcript:""};sessions=[current]');
  await app.run('ask("What is my project budget?")');
  assert.equal(requests.length,0);
  app.run('askUseMemory=true');
  await app.run('ask("What is my project budget?")');
  assert.equal(requests.length,1);
  assert.equal(requests[0].context,'');
  assert.deepEqual(requests[0].memories.map(item=>item.id),['preference-A','budget-note']);
  assert.equal(app.run('answer.context'),'');
});

test('editing a selected memory during a response cannot cache or save the stale result',async()=>{
  const pending=deferred(),writes=[];let request,finish;
  const app=createApp({storage:{async put(store,value){writes.push({store,value});}},streamAnswer:(task,{onEvent})=>{
    request=structuredClone(task);finish=()=>{onEvent({type:'done',answer:'The original budget answer',sources:[]});pending.resolve();};return pending.promise;
  }});
  seedPersonalMemory(app);app.run('askUseMemory=true');
  const asking=app.run('ask("What is my project budget?")');
  app.run('memories=memories.map(item=>item.id==="budget-note"?{...item,text:"The budget is now 900 pounds.",memoryVersion:2}:item);personalMemoryChanged()');
  finish();await asking;
  assert.equal(request.memories.find(item=>item.id==='budget-note').text,'My project budget is 500 pounds.');
  assert.equal(app.run('answerCache.entries.size'),0);
  assert.equal(app.run('answerEvidenceCurrent(answer)'),false);
  await app.run('saveAnswer()');
  assert.equal(writes.filter(item=>item.store==='memories').length,0);
});

test('a completed answer keeps its evidence snapshot but becomes unsaveable when a source is disabled',async()=>{
  const writes=[];
  const app=createApp({storage:{async put(store,value){writes.push({store,value});}},streamAnswer:async(task,{onEvent})=>onEvent({type:'done',answer:'Saved information answer',sources:[]})});
  seedPersonalMemory(app);app.run('askUseMemory=true');
  await app.run('ask("What is my project budget?")');
  app.run('memories=memories.map(item=>item.id==="budget-note"?{...item,enabled:false,memoryVersion:2}:item);personalMemoryChanged()');
  assert.equal(app.run('answer.answer'),'Saved information answer');
  assert.equal(app.run('answer.memoryEvidence.find(item=>item.id==="budget-note").text'),'My project budget is 500 pounds.');
  assert.equal(app.run('answerEvidenceCurrent(answer)'),false);
  assert.doesNotMatch(app.run('deviceHTML()'),/Pinch to save/);
  await app.run('saveAnswer()');
  assert.equal(writes.filter(item=>item.store==='memories').length,0);
});

test('the saved-memory assistant shares and saves selected evidence without meeting text',async()=>{
  const requests=[],writes=[];
  const app=createApp({storage:{async put(store,value){writes.push({store,value:structuredClone(value)});}},streamAnswer:async(task,{onEvent})=>{
    requests.push(structuredClone(task));onEvent({type:'done',answer:'Your saved budget is 500 pounds.',sources:[]});
  }});
  seedPersonalMemory(app);app.run('memoryAssistant.query="What project budget did I save?";view="memory"');
  await app.run('askMemory()');
  assert.equal(requests.length,1);
  assert.equal(requests[0].context,'');
  assert.equal(requests[0].mode,'context');
  assert.deepEqual(requests[0].memories.map(item=>item.id),['preference-A','budget-note']);
  assert.doesNotMatch(JSON.stringify(requests[0]),/Private planning context/);
  assert.equal(app.run('memoryAssistant.run.state'),'complete');
  await app.run('saveMemoryAnswer()');
  const saved=writes.find(item=>item.store==='memories').value;
  assert.deepEqual(saved.memoryEvidence.map(item=>item.id),['preference-A','budget-note']);
  assert.deepEqual(saved.relatedMemoryIds.sort(),['budget-note','preference-A']);
  assert.doesNotMatch(saved.sourceSnapshot,/Private planning context/);
  assert.equal(saved.sessionId,undefined);
});

test('include latest speech waits for its commit and freezes the question and chosen memories',async()=>{
  const commit=deferred(),requests=[];
  const app=createLiveApp({appendHook:()=>commit.promise,streamAnswer:async(task,{onEvent})=>{
    requests.push(structuredClone(task));onEvent({type:'done',answer:'Answer with the newest confirmed speech',sources:[]});
  }}),capture=await app.start();
  seedPersonalMemory(app);app.run('askUseMemory=true;question="What is my project budget?"');
  const asking=app.run('askWithLatestSpeech()');
  assert.equal(capture.flushCalls.length,1);
  assert.equal(requests.length,0);
  assert.doesNotMatch(app.run('current.transcript'),/Newest speech confirmed/);
  app.run('question="A different question typed later";memories.unshift({id:"new-preference",title:"A new style",text:"Use rhymes.",memoryType:"preference",memoryVersion:1,enabled:true,createdAt:"2026-09-29T11:00:00Z"})');
  commit.resolve();await asking;
  assert.equal(requests.length,1);
  assert.equal(requests[0].question,'What is my project budget?');
  assert.match(requests[0].context,/Newest speech confirmed by the flush/);
  assert.deepEqual(requests[0].memories.map(item=>item.id),['preference-A','budget-note']);
  assert.equal(app.run('answer.capturedThroughMs'),12000);
  assert.equal(app.run('answer.context'),app.records.get('meeting-A').transcript);
  assert.equal(capture.state,'listening');
});

test('cancelling include-latest stops the question but preserves capture and its confirmed speech',async()=>{
  const commit=deferred();let requests=0;
  const app=createLiveApp({appendHook:()=>commit.promise,streamAnswer:async()=>{requests++;}}),capture=await app.start();
  app.run('question="What was just decided?"');
  const asking=app.run('askWithLatestSpeech()');
  assert.equal(app.appendCalls.length,1);
  await app.run('handleAction("cancel-ask",{dataset:{}})');
  await asking;
  assert.equal(capture.flushCalls[0].signal.aborted,true);
  assert.equal(capture.controller.signal.aborted,false);
  assert.equal(capture.state,'listening');
  commit.resolve();await Promise.resolve();await Promise.resolve();await Promise.resolve();
  assert.match(app.records.get('meeting-A').transcript,/Newest speech confirmed by the flush/);
  assert.equal(requests,0);
  assert.equal(app.run('answer'),null);
  assert.equal(app.run('answerCache.entries.size'),0);
});

test('include-latest does not send a question if its selected memory changes before speech commits',async()=>{
  const commit=deferred();let requests=0;
  const app=createLiveApp({appendHook:()=>commit.promise,streamAnswer:async()=>{requests++;}});await app.start();
  seedPersonalMemory(app);app.run('askUseMemory=true;question="What is my project budget?"');
  const asking=app.run('askWithLatestSpeech()');
  app.run('memories=memories.map(item=>item.id==="budget-note"?{...item,text:"Changed budget",memoryVersion:2}:item)');
  commit.resolve();await asking;
  assert.equal(requests,0);
  assert.match(app.run('askError'),/memory changed/i);
  assert.equal(app.run('busy'),false);
});

test('include latest speech in web mode preserves the selected memory snapshot across the flush',async()=>{
  const commit=deferred(),requests=[];
  const app=createLiveApp({appendHook:()=>commit.promise,streamAnswer:async(task,{onEvent})=>{
    requests.push(structuredClone(task));onEvent({type:'done',answer:'Research using the selected budget.',sources:[]});
  }});await app.start();
  seedPersonalMemory(app);app.run('askUseMemory=true;askMode="research";question="What options fit my project budget?"');
  const asking=app.run('askWithLatestSpeech()');
  assert.equal(requests.length,0);
  app.run('memories.unshift({id:"late-preference",title:"Later preference",text:"Give a long explanation.",memoryType:"preference",memoryVersion:1,enabled:true,createdAt:"2026-09-29T11:00:00Z"})');
  commit.resolve();await asking;
  assert.equal(requests.length,1);
  assert.equal(requests[0].mode,'research');
  assert.match(requests[0].context,/Newest speech confirmed by the flush/);
  assert.deepEqual(requests[0].memories.map(item=>item.id),['preference-A','budget-note']);
  assert.deepEqual(Array.from(app.run('research.run.memories.map(item=>item.id)')),['preference-A','budget-note']);
});

test('research follow-up stays tied to inherited memory evidence even with new memory sharing off',async()=>{
  const pending=deferred(),requests=[],writes=[];let finish;
  const app=createApp({storage:{async put(store,value){writes.push({store,value});}},streamAnswer:(task,{onEvent})=>{
    requests.push(structuredClone(task));
    if(requests.length===1){onEvent({type:'done',answer:'Options within the saved 500 pound budget.',sources:[]});return Promise.resolve();}
    finish=()=>{onEvent({type:'done',answer:'More details about the earlier budget options.',sources:[]});pending.resolve();};return pending.promise;
  }});
  seedPersonalMemory(app);app.run('research.query="What options fit my project budget?";research.useMemory=true');
  await app.run('launchResearch()');
  await app.run('handleAction("research-followup",{dataset:{}})');
  app.run('research.query="Compare those options";research.useMemory=false;research.useContext=false');
  const asking=app.run('launchResearch()');
  assert.deepEqual(requests[1].memories,[],'inherited answer evidence is not newly selected memory');
  assert.match(requests[1].context,/Options within the saved 500 pound budget/);
  app.run('memories=memories.map(item=>item.id==="budget-note"?{...item,text:"The budget changed to 900 pounds.",memoryVersion:2}:item);personalMemoryChanged()');
  finish();await asking;
  assert.equal(app.run('research.run.state'),'complete');
  assert.equal(app.run('runIsCurrent(research.run,current,memories,sessions)'),false);
  assert.ok(app.run('research.run.relatedMemoryIds.includes("budget-note")'));
  await app.run('saveResearch()');
  assert.equal(writes.filter(item=>item.store==='memories').length,0);
});

test('a research follow-up retains freshness checks for inherited meeting context',async()=>{
  const writes=[];
  const app=createApp({storage:{async put(store,value){writes.push({store,value});}},streamAnswer:async(task,{onEvent})=>onEvent({type:'done',answer:'Research based on the supplied meeting.',sources:[]})});
  app.run('research.query="Research this plan";research.useContext=true');
  await app.run('launchResearch()');
  await app.run('handleAction("research-followup",{dataset:{}})');
  app.run('research.query="Explain that answer";research.useContext=false');
  await app.run('launchResearch()');
  app.run('current={...current,transcript:"Edited plan",revision:2,contextEpoch:1};sessions=[current]');
  assert.equal(app.run('runIsCurrent(research.run,current,memories,sessions)'),false);
  await app.run('saveResearch()');
  assert.equal(writes.filter(item=>item.store==='memories').length,0);
});

test('pausing an AI saved note preserves its provenance and evidence',async()=>{
  const writes=[];
  const app=createApp({storage:{async put(store,value){writes.push({store,value:structuredClone(value)});}}});
  app.run('memories=[{id:"ai-note",title:"Earlier answer",text:"An AI-generated result.",kind:"answer",memoryType:"note",enabled:true,memoryVersion:3,label:"AI answer · selected context",authoredBy:"ai",answerId:"answer-A",memoryEvidence:[],sourceSnapshot:"Original evidence",createdAt:"2026-09-29T09:00:00Z"}]');
  await app.run('toggleMemoryEnabled("ai-note")');
  const updated=writes[0].value;
  assert.equal(updated.enabled,false);
  assert.equal(updated.memoryVersion,4);
  assert.equal(updated.label,'AI answer · selected context');
  assert.equal(updated.authoredBy,'ai');
  assert.equal(updated.sourceSnapshot,'Original evidence');
  assert.deepEqual(updated.memoryEvidence,[]);
});

for(const editTiming of ['before launch','during child request']){
  test(`a saved research parent edited ${editTiming} cannot produce a current saved follow-up`,async()=>{
    const requests=[],writes=[],pending=deferred();let finish;
    const app=createApp({storage:{async put(store,value){writes.push({store,value});}},streamAnswer:(task,{onEvent})=>{
      requests.push(structuredClone(task));
      finish=()=>{onEvent({type:'done',answer:'Child answer based on the earlier saved result.',sources:[]});pending.resolve();};
      if(editTiming==='before launch')finish();
      return pending.promise;
    }});
    app.run(`
      memories=[{id:'saved-parent',kind:'research',memoryType:'note',enabled:true,memoryVersion:1,
        title:'Original research question',text:'Original saved research answer.',sources:[],
        label:'Saved research',createdAt:'2026-09-29T09:00:00Z'}];
      research.run={id:'parent-run',question:'Original research question',answer:'Original saved research answer.',
        state:'complete',context:'',memories:[],memoryEvidence:[],relatedMemoryIds:[],relatedSessionIds:[],
        sessionId:null,revision:null,sources:[],savedMemoryId:'saved-parent'};
    `);
    await app.run('handleAction("research-followup",{dataset:{}})');
    assert.ok(app.run('research.followup.memoryEvidence.some(item=>item.id==="saved-parent")'),'capture the saved parent when composing the follow-up');
    app.run('research.query="Explain the saved answer";research.useMemory=false;research.useContext=false');
    const editParent=()=>app.run('memories=memories.map(item=>({...item,text:"The saved parent was corrected.",memoryVersion:2}));personalMemoryChanged()');
    if(editTiming==='before launch')editParent();
    const asking=app.run('launchResearch()');
    if(editTiming==='during child request'){
      assert.equal(requests.length,1);
      assert.deepEqual(requests[0].memories,[]);
      assert.match(requests[0].context,/Original saved research answer/);
      editParent();finish();
    }
    await asking;
    if(editTiming==='before launch')assert.equal(requests.length,0,'the parent must be revalidated before provider access');
    else{
      assert.equal(app.run('research.run.state'),'complete');
      assert.equal(app.run('runIsCurrent(research.run,current,memories,sessions)'),false);
    }
    await app.run('saveResearch()');
    assert.equal(writes.filter(item=>item.store==='memories').length,0);
  });
}
