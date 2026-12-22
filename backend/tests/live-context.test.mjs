import test from 'node:test';
import assert from 'node:assert/strict';
import {readFileSync} from 'node:fs';
import vm from 'node:vm';
import {appendLiveContext,recentLiveContext} from '../live-context.js';

const base={id:'meeting',title:'Planning',transcript:'Existing notes.',revision:3,contextEpoch:2,marks:[{id:'mark'}]};
const segment=(sequence=1,extra={})=>({id:`run:${sequence}`,runId:'run',sequence,
  startMs:(sequence-1)*12000,endMs:sequence*12000,
  createdAt:new Date(Date.UTC(2026,8,29,10,0,(sequence-1)*12)).toISOString(),...extra});

test('confirmed speech appends text and metadata without changing other meeting fields or retaining audio',()=>{
  const audio=segment(1,{blob:new Blob(['audio']),mimeType:'audio/webm'});
  const next=appendLiveContext(base,audio,'  Confirmed speech.  ');
  assert.equal(next.transcript,'Existing notes.\n\n[Live · 00:00] Confirmed speech.');
  assert.equal(next.revision,4);
  assert.equal(next.contextEpoch,2);
  assert.equal(next.title,base.title);
  assert.deepEqual(next.marks,base.marks);
  assert.equal(base.liveEntries,undefined);
  assert.equal(next.liveEntries[0].startedAt,'2026-09-29T10:00:00.000Z');
  assert.equal(next.liveEntries[0].endedAt,'2026-09-29T10:00:12.000Z');
  assert.equal(next.liveEntries[0].text,'Confirmed speech.');
  assert.equal('blob' in next.liveEntries[0],false);
  assert.equal('mimeType' in next.liveEntries[0],false);
});

test('empty speech and duplicate identity or sequence do not advance context',()=>{
  assert.equal(appendLiveContext(base,segment(),' \n '),base);
  const next=appendLiveContext(base,segment(),'First');
  assert.equal(appendLiveContext(next,segment(),'A retry'),next);
  assert.equal(appendLiveContext(next,segment(1,{id:'different-id'}),'Same sequence'),next);
  assert.equal(appendLiveContext(next,segment(2,{id:'run:1'}),'Same ID'),next);
  const {id,...withoutId}=segment(2);
  assert.equal(appendLiveContext(next,withoutId,'Second').liveEntries[1].id,'run:2');
  assert.equal(appendLiveContext(next,{id:'standalone',startMs:24000,endMs:36000},'Third').revision,5);
});

test('invalid metadata and transcript overflow fail without modifying confirmed context',()=>{
  assert.throws(()=>appendLiveContext(null,segment(),'Speech'),/no longer exists/);
  assert.throws(()=>appendLiveContext(base,{},'Speech'),/stable identity/);
  assert.throws(()=>appendLiveContext(base,segment(1,{startMs:100,endMs:50}),'Speech'),/timing/);
  const line='[Live · 00:00] A';
  const full={...base,transcript:'x'.repeat(40000-line.length-2)};
  assert.equal(appendLiveContext(full,segment(),'A').transcript.length,40000);
  assert.throws(()=>appendLiveContext(full,segment(),'AB'),/context is full/);
  assert.equal(full.revision,3);
  assert.equal(full.liveEntries,undefined);
});

test('recent context uses only confirmed entries and excludes old speech and manual notes',()=>{
  let session={...base,liveEntries:[]};
  for(let i=1;i<=12;i++)session=appendLiveContext(session,segment(i),`Speech ${i}`);
  const recent=recentLiveContext(session,24000);
  assert.deepEqual(recent.segments.map(entry=>entry.sequence),[10,11,12]);
  assert.equal(recent.throughMs,144000);
  assert.equal(recent.throughAt,'2026-09-29T10:02:24.000Z');
  assert.doesNotMatch(recent.context,/Existing notes|Speech 9\b/);
  assert.match(recent.context,/Speech 12/);
  recent.segments[0].text='Changed returned copy';
  assert.equal(session.liveEntries[9].text,'Speech 10');
  assert.deepEqual(recentLiveContext(base),{context:'',throughMs:null,throughAt:null,segments:[]});
});

test('wall timestamps define recent speech across run restarts and long pauses',()=>{
  let session=appendLiveContext(base,segment(),'Old run speech');
  session=appendLiveContext(session,segment(1,{id:'new:1',runId:'new',createdAt:'2026-09-29T10:10:00Z'}),'New run speech');
  const recent=recentLiveContext(session);
  assert.equal(recent.segments.length,1);
  assert.equal(recent.segments[0].runId,'new');
  assert.equal(recent.throughMs,12000);
  assert.equal(recent.throughAt,'2026-09-29T10:10:12.000Z');
  assert.doesNotMatch(recent.context,/Old run/);
});

test('recent context stays within 12000 characters and preserves the newest confirmed entry',()=>{
  let session=appendLiveContext({...base,transcript:''},segment(),'A'.repeat(7000));
  session=appendLiveContext(session,segment(2),'B'.repeat(7000));
  let recent=recentLiveContext(session);
  assert.ok(recent.context.length<=12000);
  assert.equal(recent.segments.length,1);
  assert.equal(recent.segments[0].sequence,2);
  session=appendLiveContext(session,segment(3),'C'.repeat(13000));
  recent=recentLiveContext(session);
  assert.equal(recent.context.length,12000);
  assert.equal(recent.segments[0].sequence,3);
  assert.equal(recent.segments[0].truncated,true);
  assert.throws(()=>recentLiveContext(session,-1),/nonnegative/);
});

// This small fake models the IndexedDB rules needed here: reads happen inside
// serialized transactions, writes become visible only on commit, abort rolls back.
class SessionDatabase {
  constructor(records,{autoCommit=true}={}){
    this.records=new Map(records.map(record=>[record.id,structuredClone(record)]));
    this.autoCommit=autoCommit;this.queue=[];this.active=null;
  }
  transaction(stores,mode){
    assert.deepEqual(Array.from(stores),['sessions']);assert.equal(mode,'readwrite');
    const db=this,tx={state:'queued',writes:[],error:null};
    tx.objectStore=name=>{
      assert.equal(name,'sessions');
      return {
        get(id){const request={};tx.read={id,request};return request;},
        put(record){tx.writes.push(structuredClone(record));}
      };
    };
    tx.abort=()=>{
      if(['committed','aborted'].includes(tx.state))throw new DOMException('Transaction finished.','InvalidStateError');
      tx.state='aborted';
      queueMicrotask(()=>{tx.onabort?.();if(db.active===tx)db.active=null;db.pump();});
    };
    this.queue.push(tx);queueMicrotask(()=>this.pump());return tx;
  }
  pump(){
    if(this.active)return;
    const tx=this.queue.shift();if(!tx)return;
    if(tx.state==='aborted'){this.pump();return;}
    this.active=tx;tx.state='active';
    tx.read.request.result=structuredClone(this.records.get(tx.read.id));
    tx.read.request.onsuccess();
    if(tx.state==='active'&&this.autoCommit)this.commit();
  }
  commit(){
    const tx=this.active;assert.equal(tx.state,'active');
    for(const record of tx.writes)this.records.set(record.id,record);
    tx.state='committed';this.active=null;
    queueMicrotask(()=>{tx.oncomplete?.();this.pump();});
  }
}

function storageWith(database){
  const source=readFileSync(new URL('../storage.js',import.meta.url),'utf8')
    .replace(/^import .*$/gm,'').replace(/^export /gm,'');
  const context=vm.createContext({appendLiveContext,DOMException,testDatabase:database});
  vm.runInContext(source+'\ndatabase=testDatabase;',context);
  return vm.runInContext('({appendLiveSegment,setLiveState,addMark})',context);
}

test('atomic appends preserve concurrent marks and state updates without stale session overwrites',async()=>{
  const database=new SessionDatabase([base]),storage=storageWith(database);
  await Promise.all([
    storage.appendLiveSegment(base.id,segment(),'Confirmed'),
    storage.addMark(base.id,{id:'new-mark',label:'Important'}),
    storage.setLiveState(base.id,{state:'paused',runId:'run',updatedAt:'2026-09-29T10:00:13Z'})
  ]);
  const saved=database.records.get(base.id);
  assert.match(saved.transcript,/Confirmed/);
  assert.equal(saved.marks.length,2);
  assert.equal(saved.liveStatus.state,'paused');
  assert.equal(saved.revision,4);
  assert.equal(saved.contextEpoch,2);
  assert.equal(saved.title,'Planning');
  await storage.addMark(base.id,{id:'new-mark',label:'Retry'});
  assert.equal(database.records.get(base.id).marks.length,2);
});

test('atomic mutations never recreate missing meetings and active status migrates only legacy epoch',async()=>{
  const database=new SessionDatabase([{...base,contextEpoch:undefined}]),storage=storageWith(database);
  const paused=await storage.setLiveState(base.id,'paused');
  assert.equal(paused.contextEpoch,undefined);
  const active=await storage.setLiveState(base.id,{state:'active',runId:'run'});
  assert.equal(active.contextEpoch,0);
  assert.equal(active.revision,3);
  database.records.delete(base.id);
  await assert.rejects(storage.appendLiveSegment(base.id,segment(),'Late speech'),/no longer exists/);
  await assert.rejects(storage.setLiveState(base.id,'stopped'),/no longer exists/);
  await assert.rejects(storage.addMark(base.id,{id:'late-mark'}),/no longer exists/);
  assert.equal(database.records.size,0);
});

test('aborted live appends roll back pending writes while committed context remains confirmed',async()=>{
  const database=new SessionDatabase([base],{autoCommit:false}),storage=storageWith(database);
  const alreadyAborted=new AbortController();alreadyAborted.abort();
  await assert.rejects(storage.appendLiveSegment(base.id,segment(),'Never written',alreadyAborted.signal),{name:'AbortError'});
  assert.equal(database.queue.length,0);

  const controller=new AbortController();
  const pending=storage.appendLiveSegment(base.id,segment(),'Pending speech',controller.signal);
  const rejected=assert.rejects(pending,{name:'AbortError'});
  await new Promise(resolve=>setImmediate(resolve));
  assert.equal(database.active.writes.length,1);
  controller.abort();await rejected;
  assert.equal(database.records.get(base.id).transcript,base.transcript);

  const next=new AbortController();let settled=false;
  const confirmed=storage.appendLiveSegment(base.id,segment(),'Confirmed speech',next.signal).then(value=>{settled=true;return value;});
  await new Promise(resolve=>setImmediate(resolve));
  assert.equal(settled,false);
  database.commit();const committed=await confirmed;
  next.abort();
  assert.match(committed.transcript,/Confirmed speech/);
  assert.equal(database.records.get(base.id).revision,4);
});
