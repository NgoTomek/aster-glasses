import test from 'node:test';
import assert from 'node:assert/strict';
import {EXAMPLE,EXAMPLE_ANSWERS,escapeHTML,safeURL,paginate,rankMemories,isCurrentAnswer,contextHasNewerSpeech,newMeeting,answerToMemory,formatTime,claimWorkspace} from '../core.js';

test('stale answers and answers from another meeting cannot be saved as current evidence',()=>{
  const answer={sessionId:EXAMPLE.id,revision:1};
  assert.equal(isCurrentAnswer(answer,EXAMPLE),true);
  assert.equal(isCurrentAnswer(answer,{...EXAMPLE,revision:2}),false);
  assert.equal(isCurrentAnswer(answer,{...EXAMPLE,id:'other'}),false);
  assert.equal(isCurrentAnswer(null,EXAMPLE),false);
});
test('memory keeps the answer-time evidence, source identity, and example provenance',()=>{
  const answer={...EXAMPLE_ANSWERS.term,context:'Original source text',sessionId:EXAMPLE.id,revision:1};
  const memory=answerToMemory(answer,{...EXAMPLE,transcript:'Later edited text'});
  assert.equal(memory.sourceSnapshot,'Original source text');
  assert.equal(memory.sessionId,EXAMPLE.id);
  assert.equal(memory.label,'Scripted example · explanation');
  assert.equal(memory.sources[0].url,'https://arxiv.org/abs/2005.11401');
});
test('epoch-aware answer snapshots remain valid after speech appends but not context edits',()=>{
  const session={...newMeeting('Live meeting'),revision:3};
  const answer={sessionId:session.id,revision:3,contextEpoch:0};
  assert.equal(isCurrentAnswer(answer,session),true);
  assert.equal(contextHasNewerSpeech(answer,session),false);
  const appended={...session,revision:4};
  assert.equal(isCurrentAnswer(answer,appended),true);
  assert.equal(contextHasNewerSpeech(answer,appended),true);
  assert.equal(isCurrentAnswer(answer,{...appended,contextEpoch:1}),false);
  assert.equal(contextHasNewerSpeech(answer,{...appended,contextEpoch:1}),false);
  assert.equal(isCurrentAnswer(answer,{...session,revision:2}),false);
  assert.equal(isCurrentAnswer({...answer,contextEpoch:undefined},appended),false);
  assert.equal(isCurrentAnswer(answer,{...appended,contextEpoch:undefined}),false);
});
test('saved answers retain their original live cutoff and context epoch',()=>{
  const session=newMeeting('Live meeting');
  const answer={sessionId:session.id,question:'Question',answer:'Answer',context:'Original confirmed speech',
    revision:1,contextEpoch:0,capturedThroughMs:12000,capturedThroughAt:'2026-09-29T10:00:12Z'};
  const memory=answerToMemory(answer,{...session,revision:2,transcript:'Newer speech'});
  assert.equal(memory.contextEpoch,0);
  assert.equal(memory.capturedThroughMs,12000);
  assert.equal(memory.capturedThroughAt,answer.capturedThroughAt);
  assert.equal(memory.sourceSnapshot,'Original confirmed speech');
});
test('search finds local text and provenance, without making up an AI answer',()=>{
  const memories=[{id:'a',title:'Audio',text:'Noise matters',createdAt:'2026-01-01'}, {id:'b',title:'RAG notes',text:'Sources and retrieval',sourceTitle:'Design meeting',createdAt:'2026-01-02'}];
  assert.deepEqual(rankMemories(memories,'retrieval meeting').map(m=>[m.id,m.score]),[['b',2]]);
  assert.deepEqual(rankMemories(memories,'unknown'),[]);
  assert.deepEqual(rankMemories(memories,'').map(m=>m.id),['b','a']);
});
test('display pagination retains every word and bounds all pages',()=>{
  const text=EXAMPLE_ANSWERS.term.answer;
  const pages=paginate(text);
  assert.ok(pages.length>1);
  assert.ok(pages.every(page=>page.length<=170));
  assert.equal(pages.join(' '),text.replace(/\s+/g,' '));
  assert.ok(paginate('x'.repeat(500)).every(page=>page.length<=170));
});
test('user and AI text cannot inject markup; source links accept only safe web URLs',()=>{
  assert.equal(escapeHTML('<script>"&\''),'&lt;script&gt;&quot;&amp;&#39;');
  assert.equal(safeURL('javascript:alert(1)'),'');
  assert.equal(safeURL('data:text/html,test'),'');
  assert.equal(safeURL('https://secret@example.com'),'');
  assert.equal(safeURL('https://example.com/paper'),'https://example.com/paper');
});
test('elapsed format supports long recordings without wrapping hours',()=>{
  assert.equal(formatTime(3661000),'61:01');
  assert.equal(formatTime(-1),'00:00');
});
test('a second writing tab cannot acquire the recording/recovery workspace lease',async()=>{
  let held=false;
  const locks={async request(name,options,callback){assert.equal(name,'aster-workspace-writer');assert.equal(options.ifAvailable,true);if(held)return callback(null);held=true;try{return await callback({name});}finally{held=false;}}};
  const first=await claimWorkspace(locks);assert.equal(first.acquired,true);
  const second=await claimWorkspace(locks);assert.equal(second.acquired,false);
  first.release();await new Promise(resolve=>setImmediate(resolve));
  const third=await claimWorkspace(locks);assert.equal(third.acquired,true);third.release();
});
test('browsers without safe workspace locking fail explicitly',async()=>{
  await assert.rejects(claimWorkspace({}),/does not support workspace locking/);
});
