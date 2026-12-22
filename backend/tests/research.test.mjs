import test from 'node:test';
import assert from 'node:assert/strict';
import {relevantMemories,researchSnapshot,initialRun,applyResearchEvent,researchToMemory,runIsCurrent,AnswerCache,dependsOnSession,memoryDeletionIds,displayStreamText} from '../research-core.js';
import {formatAnswerHTML,plainAnswerText} from '../core.js';
import {consumeEvents,streamAnswer} from '../research-client.js';
import {selectMemoryEvidence,memoryState} from '../memory-core.js';

const session={id:'meeting',title:'Planning',revision:1,transcript:'An original meeting excerpt.'};
const memories=[{id:'a',title:'API budget',text:'Budget is 50 pounds a month.',label:'Your note'}, {id:'b',title:'Recording',text:'Use short clips.',label:'Your note'}];
test('research shares only selected context and relevant memory, preserving its evidence snapshot',()=>{
  const privateRun=researchSnapshot('API budget',session,memories,{});assert.equal(privateRun.context,'');assert.deepEqual(privateRun.memories,[]);
  const shared=researchSnapshot('API budget',session,memories,{useContext:true,useMemory:true});
  assert.equal(shared.context,session.transcript);assert.deepEqual(shared.memories.map(m=>m.id),['a']);
  memories[0].text='An edited budget.';assert.equal(shared.memories[0].text,'Budget is 50 pounds a month.');assert.equal(runIsCurrent(shared,session,memories),false);memories[0].text='Budget is 50 pounds a month.';
});
test('keyword memory tool does not return everything for vague filler words',()=>{assert.deepEqual(relevantMemories(memories,'what did we do'),[]);assert.equal(relevantMemories(memories,'recording')[0].id,'b');});
test('partial, cancelled, and failed research cannot be saved',()=>{
  let run=initialRun(researchSnapshot('Question',session,[],{}));run=applyResearchEvent(run,{type:'delta',text:'Partial'});
  assert.throws(()=>researchToMemory(run),/complete result/);run=applyResearchEvent(run,{type:'error',error:{message:'Offline'}});
  assert.equal(run.state,'error');assert.equal(run.answer,'Partial');assert.equal(applyResearchEvent(run,{type:'done',answer:'Late'}).state,'error');
});
test('completed research retains citations, tools, and timing when saved',()=>{
  const run=applyResearchEvent(initialRun(researchSnapshot('Budget',session,memories,{useContext:true,useMemory:true})),{type:'done',answer:'A complete answer',sources:[{title:'Primary',url:'https://example.com'}],toolsUsed:['web_search','calculate'],elapsedMs:2000,firstTokenMs:500});
  const memory=researchToMemory(run);assert.equal(memory.kind,'research');assert.equal(memory.firstTokenMs,500);assert.match(memory.sourceSnapshot,/original meeting/);assert.match(memory.sourceSnapshot,/Budget is 50/);assert.deepEqual(memory.toolsUsed,['web_search','calculate']);
  assert.equal(memory.evidence.memories[0].id,'a');assert.equal(memory.evidence.context,session.transcript);assert.equal(dependsOnSession(memory,session.id),true);
});
test('follow-up includes bounded prior answer and tracks deleted source dependencies',()=>{
  const run=researchSnapshot('Why is the second option cheaper?',session,[],{followup:{question:'Compare A and B',answer:'First A costs 40. Second B costs 20.',sources:[{url:'https://example.com'}],relatedSessionIds:['earlier-meeting']}});
  assert.match(run.context,/Second B costs 20/);assert.match(run.context,/unverified reference/);assert.match(run.context,/https:\/\/example.com/);assert.equal(dependsOnSession(run,'earlier-meeting'),true);assert.equal(dependsOnSession(run,'unrelated'),false);
});
test('copied memory and saved-result follow-ups retain transitive deletion dependencies',()=>{
  const selected=[{...memories[0],sessionId:'original-meeting',relatedSessionIds:['older-meeting'],relatedMemoryIds:['older-note']}];
  const snapshot=researchSnapshot('API budget',session,selected,{useMemory:true});
  assert.equal(snapshot.sessionId,null);assert.equal(dependsOnSession(snapshot,'original-meeting'),true);assert.equal(dependsOnSession(snapshot,'older-meeting'),true);
  assert.deepEqual(snapshot.relatedMemoryIds,['a','older-note']);
  const savedParent={id:'saved-result',title:'Budget',text:'50',relatedSessionIds:snapshot.relatedSessionIds,relatedMemoryIds:snapshot.relatedMemoryIds};
  const followup=researchSnapshot('Why?',session,[savedParent],{followup:{question:'Budget',answer:'50',savedMemoryId:'saved-result',relatedSessionIds:snapshot.relatedSessionIds,relatedMemoryIds:snapshot.relatedMemoryIds}});
  assert.equal(followup.relatedMemoryIds.includes('saved-result'),true);assert.equal(dependsOnSession(followup,'original-meeting'),true);
  const graph=[{id:'first',relatedMemoryIds:['a']},{id:'second',relatedMemoryIds:['first']},{id:'unrelated',relatedMemoryIds:['other']}];
  assert.deepEqual(memoryDeletionIds(graph,'a'),['a','first','second']);
});
test('research opt-in includes explicit preferences while local search excludes unusable and historical notes',()=>{
  const source={id:'budget',title:'Budget',text:'Use 50 pounds.'};
  const oldEvidence=selectMemoryEvidence([source],'budget');
  const correction={id:'corrected',title:'Updated amount',text:'Use 75 pounds.',memoryType:'correction',replacesId:source.id};
  const records=[source,correction,{id:'style',title:'Style',text:'Use short answers.',memoryType:'preference'},
    {id:'disabled',title:'Budget',text:'Use 100 pounds.',enabled:false},
    {id:'old-answer',title:'Budget answer',text:'It costs 50.',memoryEvidence:oldEvidence}];
  const snapshot=researchSnapshot('budget',session,records,{useMemory:true});
  assert.deepEqual(snapshot.memories.map(item=>item.id),['style','corrected']);
  assert.deepEqual(relevantMemories(records,'budget').map(item=>item.id),['corrected']);
  assert.deepEqual(researchSnapshot('budget',session,records).memories,[]);
  assert.equal(snapshot.relatedMemoryIds.includes('budget'),true);
  records[1].enabled=false;
  assert.equal(runIsCurrent(snapshot,session,records),false);
});
test('frozen evidence is cloned and never reselected after an asynchronous wait',()=>{
  const records=[{id:'note',title:'Budget',text:'50 pounds'}],frozen=selectMemoryEvidence(records,'budget');
  records.push({id:'style',title:'Style',text:'Detailed answers.',memoryType:'preference'});
  const snapshot=researchSnapshot('budget',session,records,{useMemory:true,memoryEvidence:frozen});
  assert.deepEqual(snapshot.memories.map(item=>item.id),['note']);
  frozen[0].text='Changed caller array';assert.equal(snapshot.memories[0].text,'50 pounds');
  assert.deepEqual(researchSnapshot('budget',session,records,{useMemory:false,memoryEvidence:frozen}).memories,[]);
  assert.throws(()=>researchSnapshot('budget',session,records,{useMemory:true,memoryEvidence:undefined}),/evidence is invalid/);
});
test('follow-up preserves inherited memory without resending notes, and cannot reuse a stale parent',()=>{
  const records=[{id:'note',title:'Budget',text:'50 pounds'}];
  const parent=applyResearchEvent(initialRun(researchSnapshot('budget',session,records,{useMemory:true})),{type:'done',answer:'50 pounds',sources:[]});
  const child=researchSnapshot('Explain why',session,records,{followup:parent});
  assert.deepEqual(child.memories,[]);assert.equal(child.memoryEvidence[0].id,'note');
  assert.equal(runIsCurrent(child,session,records),true);
  const saved=researchToMemory({...child,state:'complete',answer:'Based on the earlier answer.'});
  records[0].text='75 pounds';
  assert.equal(runIsCurrent(child,session,records),false);
  assert.equal(memoryState(saved,[...records,saved]).status,'historical');
  assert.throws(()=>researchSnapshot('Follow up',session,records,{followup:parent}),/follow-up changed/);
});
test('follow-up fingerprints a saved parent without sharing its body as a new provider memory',()=>{
  for(const mutation of ['edit','disable','correct']){
    const parent={id:'parent',kind:'research',title:'Earlier question',text:'An answer without notes.'},records=[parent];
    const prior={question:parent.title,answer:parent.text,savedMemoryId:parent.id};
    const child=researchSnapshot('Explain why',session,records,{followup:prior});
    assert.deepEqual(child.memories,[]);assert.equal(child.memoryEvidence[0].id,'parent');
    assert.equal(runIsCurrent(child,session,records),true);
    const saved=researchToMemory({...child,state:'complete',answer:'Child answer'});
    if(mutation==='edit')parent.text='Edited answer';
    if(mutation==='disable')parent.enabled=false;
    if(mutation==='correct')records.push({id:'correction',title:'Correction',text:'Corrected answer',memoryType:'correction',replacesId:'parent'});
    assert.equal(runIsCurrent(child,session,records),false);
    assert.equal(memoryState(saved,[...records,saved]).status,'historical');
    assert.throws(()=>researchSnapshot('Later',session,records,{followup:prior}));
  }
});
test('follow-up freshness checks inherited meetings after switching away and respects live epochs',()=>{
  const elsewhere={id:'elsewhere',revision:0,transcript:'',title:'Other'};
  const child=researchSnapshot('Explain',elsewhere,[],{followup:{question:'Earlier',answer:'Answer',sessionId:session.id,revision:1}});
  assert.equal(runIsCurrent(child,elsewhere,[],[session]),true);
  assert.equal(runIsCurrent(child,elsewhere,[],[{...session,revision:2}]),false);
  assert.equal(runIsCurrent(child,elsewhere,[],[]),false);
  const live=researchSnapshot('Explain',elsewhere,[],{followup:{question:'Earlier',answer:'Answer',sessionId:session.id,revision:1,contextEpoch:2}});
  assert.equal(runIsCurrent(live,elsewhere,[],[{...session,revision:4,contextEpoch:2}]),true);
  assert.equal(runIsCurrent(live,elsewhere,[],[{...session,revision:4,contextEpoch:3}]),false);
});
test('repeated follow-ups deduplicate inherited memory and meeting descriptors',()=>{
  let prior=researchSnapshot('budget',session,memories,{useMemory:true,useContext:true});
  for(let count=0;count<12;count++){
    prior=researchSnapshot('budget',session,memories,{useMemory:true,useContext:true,followup:{...prior,answer:'Prior answer'}});
    assert.equal(prior.memoryEvidence.length,1);assert.equal(prior.parentContextEvidence.length,1);
  }
});
test('saved research evidence and metadata are detached from the mutable run',()=>{
  const run=applyResearchEvent(initialRun(researchSnapshot('budget',session,memories,{useMemory:true,useContext:true})),{type:'done',answer:'Answer',sources:[{title:'Source',url:'https://example.com'}],toolsUsed:['web_search']});
  const saved=researchToMemory(run);
  run.memories[0].text='Changed';run.memoryEvidence[0].title='Changed';run.relatedMemoryIds.push('new');run.sources[0].title='Changed';run.toolsUsed.push('calculate');
  assert.equal(saved.kind,'research');assert.equal(saved.evidence.memories[0].text,'Budget is 50 pounds a month.');
  assert.equal(saved.memoryEvidence[0].title,'API budget');assert.deepEqual(saved.relatedMemoryIds,['a']);
  assert.equal(saved.sources[0].title,'Source');assert.deepEqual(saved.toolsUsed,['web_search']);
});
test('deletion follows copied snapshots transitively but retains independent corrections',()=>{
  const graph=[{id:'correction',memoryType:'correction',replacesId:'source'},
    {id:'answer',memoryEvidence:[{id:'correction',relatedMemoryIds:['source']}]},
    {id:'child',evidence:{memories:[{id:'answer'}]}},
    {id:'older',dependencyIds:['source']},
    {id:'elsewhere',relatedMemoryIds:['unrelated']}];
  assert.deepEqual(memoryDeletionIds(graph,'source'),['source','answer','child','older']);
});
test('a full meeting still leaves room for explicit follow-up context',()=>{
  const snapshot=researchSnapshot('Explain that', {...session,transcript:'m'.repeat(40000)},[],{useContext:true,followup:{question:'Earlier',answer:'The earlier answer.'}});
  assert.ok(snapshot.context.length<=40000);assert.match(snapshot.context,/The earlier answer\.$/m);
});
test('answer display formats links and emphasis without allowing HTML or unsafe URLs',()=>{
  const output=formatAnswerHTML('<img src=x onerror=alert(1)> **Useful** [Source](https://example.com/?a=1&b=2) [Bad](javascript:alert(1)) `x < y`');
  assert.match(output,/&lt;img/);assert.match(output,/<strong>Useful<\/strong>/);assert.match(output,/href="https:\/\/example.com\/\?a=1&amp;b=2"/);assert.doesNotMatch(output,/<img|href="javascript:/);assert.match(output,/<code>x &lt; y<\/code>/);
  assert.equal(plainAnswerText('**Useful** [Source](https://example.com) `term`'),'Useful Source term');
  assert.equal(displayStreamText('A\uE200cite\uE202source\uE201 B\uE200unfinished'),'A B');
});
test('exact context cache expires and never reuses web research',()=>{
  let now=0;const cache=new AnswerCache({now:()=>now,ttlMs:10,maxEntries:2});const task={question:'Q',context:'C',mode:'context',preference:'brief',speed:'quick'};
  cache.set(task,{answer:'A'});assert.equal(cache.get(task).answer,'A');assert.equal(cache.get({...task,context:'Edited'}),null);assert.equal(cache.get({...task,preference:'detail'}),null);
  cache.set({...task,mode:'research'},{answer:'Stale web'});assert.equal(cache.get({...task,mode:'research'}),null);now=11;assert.equal(cache.get(task),null);
});
function reader(chunks){let i=0;return {async read(){return i<chunks.length?{value:chunks[i++],done:false}:{done:true};},async cancel(){},releaseLock(){}};}
const bytes=text=>new TextEncoder().encode(text);
test('stream parser handles split frames, CRLF, and Unicode bytes',async()=>{
  const wire=bytes('event: delta\r\ndata: {"type":"delta","text":"café"}\r\n\r\ndata: {"type":"done","answer":"café"}\n\n');
  const events=[];await consumeEvents(reader(Array.from(wire,b=>Uint8Array.of(b))),e=>events.push(e));assert.equal(events[0].text,'café');assert.equal(events[1].type,'done');
});
test('stream parser fails closed when a connection ends before completion',async()=>{await assert.rejects(consumeEvents(reader([bytes('data: {"type":"delta","text":"Partial"}\n\n')]),()=>{}),/before the answer finished/);});
test('server errors and cancellation are surfaced without successful completion',async()=>{
  await assert.rejects(streamAnswer({}, {fetchImpl:async()=>({ok:false,json:async()=>({error:{message:'Key expired'}})})}),/Key expired/);
  const controller=new AbortController();controller.abort();await assert.rejects(consumeEvents(reader([]),()=>{},controller.signal),{name:'AbortError'});
});
test('stream parser rejects malformed payloads and text following completion',async()=>{
  await assert.rejects(consumeEvents(reader([bytes('data: not-json\n\n')]),()=>{}),/unreadable/);
  await assert.rejects(consumeEvents(reader([bytes('data: {"type":"done","answer":"A"}\n\ndata: {"type":"delta","text":"extra"}\n\n')]),()=>{}),/after the answer was finished/);
});
